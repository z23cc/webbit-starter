import asyncio
import json
import os
import platform
import re
import signal
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path

import httpx
from mcp import ClientSession, StdioServerParameters
from mcp.client.stdio import stdio_client
from mcp.client.streamable_http import streamable_http_client


def is_tool_error(result) -> bool:
    if hasattr(result, "isError"):
        return bool(result.isError)
    return bool(getattr(result, "is_error", False))


def tool_data(result):
    sc = getattr(result, "structuredContent", None)
    if sc is None:
        sc = getattr(result, "structured_content", None)
    if sc is not None:
        return sc
    return json.loads(result.content[0].text)


def fault_meta(result):
    meta = getattr(result, "meta", None) or {}
    return meta.get("webbit_fault")


def start_http(binary: str, db_path: str, extra_env=None, report_stats: bool = False):
    env = os.environ.copy()
    if extra_env:
        env.update(extra_env)
    cmd = [binary, "--http", "--db", db_path, "--addr", "127.0.0.1:0"]
    if report_stats:
        cmd.append("--report-stats")
    proc = subprocess.Popen(
        cmd,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    assert proc.stderr is not None
    for _ in range(20):
        line = proc.stderr.readline()
        if not line:
            break
        m = re.search(r"http://127\.0\.0\.1:(\d+)", line)
        if m:
            return proc, m.group(0)
    proc.kill()
    raise RuntimeError("failed to read bound HTTP URL from starter stderr")


async def run_suite(binary: str, db_path: str, guard_malloc: bool = False):
    extra_env = (
        {"DYLD_INSERT_LIBRARIES": "/usr/lib/libgmalloc.dylib"} if guard_malloc else None
    )
    editor_headers = {"Authorization": "Bearer flag-editor-token"}
    create_payload = {
        "key": "ai_assist",
        "env": "staging",
        "enabled": True,
        "rollout_pct": 50,
        "description": "Persistent AI drafting assistant",
        "owner": "platform",
    }
    create_key = "persist-create-ai-assist-v02"

    # === Process 1 (--http): write via REST, then SIGKILL! ===
    p1, url1 = start_http(binary, db_path, extra_env=extra_env)
    try:
        async with httpx.AsyncClient(base_url=url1, timeout=10.0) as http:
            res = await http.post(
                "/flags",
                headers={**editor_headers, "Idempotency-Key": create_key},
                json=create_payload,
            )
            assert res.status_code == 201, res.text
            assert res.json()["revision"] == 1
    finally:
        # Simulate abrupt crash (SIGKILL) right after HTTP 201 commit!
        p1.send_signal(signal.SIGKILL)
        p1.wait(timeout=5)

    # === Process 2 (--stdio, mcp SDK 1.30.0): replay HTTP write from disk after SIGKILL! ===
    params = StdioServerParameters(
        command=binary,
        args=[
            "--stdio",
            "--db",
            db_path,
            "--subject",
            "editor",
            "--tenant",
            "acme",
            "--scopes",
            "flags:read,flags:write",
        ],
        env={**os.environ, **(extra_env or {})},
    )
    promote_args = {
        "key": "checkout_v2",
        "enabled": True,
        "rollout_pct": 100,
        "description": "Full production rollout persisted",
        "expected_revision": 1,
        "change_ticket": "CHG-2026",
    }
    promote_key = "promote-checkout-100-中文-🚀"
    async with stdio_client(params) as (read, write):
        async with ClientSession(read, write) as session:
            await session.initialize()

            # Cross-process + cross-transport replay after SIGKILL!
            replayed = await session.call_tool(
                "flags_create",
                create_payload,
                meta={"idempotencyKey": create_key},
            )
            assert not is_tool_error(replayed), replayed
            assert tool_data(replayed)["key"] == "ai_assist"
            assert tool_data(replayed)["revision"] == 1

            # 0.2/0.3 Fault::validation with suggested_ops=["flags_get"]
            no_ticket = await session.call_tool(
                "flags_update",
                {"key": "checkout_v2", "enabled": True, "rollout_pct": 100, "expected_revision": 1},
                meta={"idempotencyKey": "upd-no-ticket"},
            )
            assert is_tool_error(no_ticket)
            f = fault_meta(no_ticket)
            assert f and f["code"] == "flag.prod_ticket_required", f
            assert f["suggested_ops"] == ["flags_get"], f

            # Valid prod rollout -> revision 2 committed to SQLite (Unicode UTF-8 key)
            promoted = await session.call_tool(
                "flags_update",
                promote_args,
                meta={"idempotencyKey": promote_key},
            )
            assert not is_tool_error(promoted), promoted
            assert tool_data(promoted)["revision"] == 2

    # === Process 3 (--http --report-stats): verify persisted state + Streamable HTTP replay + SIGTERM graceful stats! ===
    p3, url3 = start_http(binary, db_path, extra_env=extra_env, report_stats=True)
    try:
        async with httpx.AsyncClient(base_url=url3, timeout=10.0) as http:
            got = await http.get("/flags/checkout_v2", headers=editor_headers)
            assert got.status_code == 200, got.text
            assert got.json()["revision"] == 2 and got.json()["rollout_pct"] == 100

        async with httpx.AsyncClient(headers=editor_headers, timeout=10.0) as mcp_http:
            async with streamable_http_client(
                f"{url3}/mcp", http_client=mcp_http
            ) as streams:
                read, write = streams[0], streams[1]
                async with ClientSession(read, write) as session:
                    await session.initialize()
                    # Replay the STDIO write over Streamable HTTP with original expected_revision=1!
                    replayed = await session.call_tool(
                        "flags_update",
                        promote_args,
                        meta={"idempotencyKey": promote_key},
                    )
                    assert not is_tool_error(replayed), replayed
                    assert tool_data(replayed)["revision"] == 2
    finally:
        p3.terminate()
        _, p3_stderr = p3.communicate(timeout=5)
    p3_stats = [
        json.loads(line)["runtime_stats"]
        for line in p3_stderr.splitlines()
        if line.strip().startswith("{") and "runtime_stats" in line
    ]
    assert p3_stats, f"expected SIGTERM graceful runtime_stats on stderr, got: {p3_stderr!r}"
    assert p3_stats[-1]["http_requests_completed"] >= 2, p3_stats
    assert p3_stats[-1]["http_shutdowns_completed"] == 1, p3_stats

    # === Process 4 (--stdio --report-stats): verify v0.3 RuntimeObserver stderr stats ===
    proc4 = subprocess.run(
        [
            binary,
            "--stdio",
            "--db",
            db_path,
            "--report-stats",
        ],
        input='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-11-25","capabilities":{},"clientInfo":{"name":"stats-check","version":"1.0"}}}\n',
        text=True,
        capture_output=True,
        env={**os.environ, **(extra_env or {})},
        timeout=10,
        check=True,
    )
    stats_lines = [
        json.loads(line)
        for line in proc4.stderr.splitlines()
        if line.strip().startswith("{")
    ]
    assert any("runtime_stats" in item for item in stats_lines), proc4.stderr

    # Verify framework NEVER hijacked PRAGMA user_version
    con = sqlite3.connect(db_path)
    try:
        (user_version,) = con.execute("PRAGMA user_version").fetchone()
        assert user_version == 0, f"expected PRAGMA user_version == 0, got {user_version}"
        (receipt_count,) = con.execute(
            "SELECT COUNT(*) FROM webbit_idempotency_receipts"
        ).fetchone()
        assert receipt_count == 2, f"expected 2 durable receipts, got {receipt_count}"
    finally:
        con.close()


async def main():
    binary = sys.argv[1]
    assert Path(binary).is_file(), f"binary not found: {binary}"
    with tempfile.TemporaryDirectory(prefix="webbit-starter-") as tmp:
        await run_suite(binary, str(Path(tmp) / "flags.sqlite"), guard_malloc=False)
        print("PASS Persistent Starter E2E: HTTP -> SIGKILL -> MCP STDIO replay -> Streamable HTTP -> SIGTERM graceful stats + PRAGMA user_version untouched")
        if platform.system() == "Darwin" and Path("/usr/lib/libgmalloc.dylib").exists():
            await run_suite(binary, str(Path(tmp) / "flags-gmalloc.sqlite"), guard_malloc=True)
            print("PASS Persistent Starter Guard Malloc: clean native SQLite #external handle lifecycle")


if __name__ == "__main__":
    asyncio.run(main())
