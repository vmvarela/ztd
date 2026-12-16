"""Measure one synthetic agent session, excluding setup and the MCP catalog."""

import json
import os
from pathlib import Path
import subprocess
import tempfile


def journey(server):
    total = 0
    sequence = 0

    def request(method, **params):
        nonlocal sequence
        sequence += 1
        frame = dict(jsonrpc="2.0", id=sequence, method=method, params=params)
        server.stdin.write(json.dumps(frame).encode() + b"\n")
        server.stdin.flush()
        reply = json.loads(server.stdout.readline())
        assert reply["id"] == sequence and "result" in reply, reply
        return reply["result"]

    def call(name, **arguments):
        nonlocal total
        result = request("tools/call", name=name, arguments=arguments)
        assert not result.get("isError"), result
        data = result["structuredContent"]
        size = len(json.dumps(data, separators=(",", ":"), ensure_ascii=False).encode())
        print(f"{name:20} {size:5} bytes")
        total += size
        return data

    request("initialize", protocolVersion="2025-06-18", capabilities={},
            clientInfo={"name": "daily", "version": "1"})
    server.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
    assert call("status")["profile"] == "benchmark"
    cap = call("capture", idempotency_key="capture", text="Check example issue")
    ref = dict(provider="example", id="42", url="https://example.org/issues/42")
    work = call("process_capture", idempotency_key="process", capture_id=cap["id"],
                outcome="work_items", titles=["Verify fix"], external_ref=ref)
    item = work["work_items"][0]["id"]
    packet = call("prepare", packet=True)
    assert packet["candidates"][0]["id"] == item
    call("commit_plan", idempotency_key="plan", kind="daily", period=packet["date"],
         items=[dict(work_item_id=item, role="mit")])
    call("focus_start", idempotency_key="start", work_item_id=item)
    call("checkpoint", idempotency_key="checkpoint", work_item_id=item,
         result="Reproduced", next_action="Test fix")
    resumed = call("read", ids=[item])
    assert resumed["work_items"][0]["external_ref"] == ref
    assert resumed["checkpoints"][item]["next_action"] == "Test fix"
    print(f"{'total':20} {total:5} bytes")


if __name__ == "__main__":
    binary = Path(__file__).resolve().parents[1] / "zig-out/bin/ztd"
    with tempfile.TemporaryDirectory() as home:
        config = Path(home) / ".ztd/config.json"
        config.parent.mkdir()
        config.write_text('{"profile":"benchmark"}')
        env = dict(HOME=home, USER="test", PATH=os.environ["PATH"], TZ="UTC")
        cmd = [binary, "--workspace"]
        subprocess.run([*cmd, "init", "--scope", "id=personal,kind=personal"],
                       cwd=home, env=env, stdout=subprocess.DEVNULL, check=True)
        with subprocess.Popen([*cmd, "mcp"], cwd=home, env=env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE) as server:
            journey(server)
        assert server.returncode == 0
