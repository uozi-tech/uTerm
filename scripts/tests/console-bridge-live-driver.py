#!/usr/bin/env python3
"""Live driver for ConsoleLiveBridgeTests: plays Claude Code against the real bridge.

Starts scripts/uterm-console-bridge with the environment uTerm would put in the
MCP config, pointing at the Debug test host's console socket, then:
  1. initialize / initialized -> the bridge says hello to the test host;
  2. waits for the user's message, reads the image from image_path, replies with a file;
  3. sends a plan card, waits for the approve plan_action, marks the item executed;
  4. relays a permission request, waits for the verdict, sends a closing notify.

Run at the same time as:
  TEST_RUNNER_UTERM_CONSOLE_LIVE=1 xcodebuild test-without-building ... -only-testing:uTermTests/ConsoleLiveBridgeTests
"""

import json
import os
import subprocess
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
BRIDGE = os.path.join(HERE, "..", "uterm-console-bridge")
CONSOLE_ID = "C0A50000-0000-4000-8000-00000000C0A5"
DEFAULT_SOCKET = os.path.expanduser(
    "~/Library/Containers/com.uozi.uTerm/Data/Library/Application Support/uTerm/console-dev.sock")


def main():
    socket_path = os.environ.get("UTERM_CONSOLE_SOCKET", DEFAULT_SOCKET)
    # Same layout as ConsoleRuntime: <state dir>/inbox (the bridge treats the parent as its own state).
    inbox = os.path.join(tempfile.mkdtemp(prefix="console-live-state-"), "inbox")
    env = dict(os.environ, UTERM_CONSOLE_ID=CONSOLE_ID, UTERM_CONSOLE_SOCKET=socket_path,
               UTERM_CONSOLE_INBOX=inbox, UTERM_CONSOLE_TRANSPORT="uterm")
    bridge = subprocess.Popen([sys.executable, BRIDGE], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              env=env, text=True, bufsize=1)
    incoming = []
    lock = threading.Condition()

    def reader():
        for line in bridge.stdout:
            line = line.strip()
            if line:
                with lock:
                    incoming.append(json.loads(line))
                    lock.notify_all()

    threading.Thread(target=reader, daemon=True).start()
    next_id = [100]

    def send(message):
        bridge.stdin.write(json.dumps(message) + "\n")
        bridge.stdin.flush()

    def wait_for(predicate, timeout, label):
        deadline = time.time() + timeout
        with lock:
            while True:
                for message in incoming:
                    if predicate(message):
                        incoming.remove(message)
                        return message
                remaining = deadline - time.time()
                if remaining <= 0:
                    raise SystemExit("timed out waiting for %s" % label)
                lock.wait(remaining)

    def call(name, arguments):
        next_id[0] += 1
        msg_id = next_id[0]
        send({"jsonrpc": "2.0", "id": msg_id, "method": "tools/call", "params": {"name": name, "arguments": arguments}})
        result = wait_for(lambda m: m.get("id") == msg_id, 30, "%s result" % name)["result"]
        if result.get("isError"):
            raise SystemExit("%s failed: %s" % (name, result["content"][0]["text"]))
        return result

    def channel(predicate, timeout, label):
        return wait_for(lambda m: m.get("method") == "notifications/claude/channel" and predicate(m["params"]),
                        timeout, label)["params"]

    send({"jsonrpc": "2.0", "id": 1, "method": "initialize",
          "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "live-driver"}}})
    wait_for(lambda m: m.get("id") == 1, 10, "initialize")
    send({"jsonrpc": "2.0", "method": "notifications/initialized"})
    print("bridge started; waiting for the test host at %s" % socket_path)

    message = channel(lambda p: p["content"] == "look", 180, "the user's message")
    image = message["meta"]["image_path"]
    with open(image, "rb") as handle:
        size = len(handle.read())
    print("got image %s (%d bytes)" % (image, size))
    # Outside the bridge's state directory (it refuses to send its own state files).
    report = os.path.join(tempfile.mkdtemp(prefix="console-live-out-"), "report.txt")
    with open(report, "w") as handle:
        handle.write("image bytes: %d" % size)
    call("reply", {"text": "got the image", "files": [os.path.abspath(report)],
                   "reply_to": message["meta"].get("message_id", "")})

    call("send_plan_card", {"plan_id": "live-plan", "title": "Live plan", "items": [
        {"key": "pr#123", "summary": "merge the fix", "draft": "Thanks!"},
        {"key": "issue#118", "summary": "reply"}]})
    action = channel(lambda p: p["meta"].get("event_kind") == "plan_action", 60, "plan action")
    assert action["content"] == "[plan-action] approve pr#123 plan=live-plan", action["content"]
    call("update_plan_item", {"plan_id": "live-plan", "item_key": "pr#123", "status": "executed", "note": "done"})
    print("plan action round trip ok")

    send({"jsonrpc": "2.0", "method": "notifications/claude/channel/permission_request",
          "params": {"request_id": "abcde", "tool_name": "Bash", "description": "run gh", "input_preview": "gh pr list"}})
    verdict = wait_for(lambda m: m.get("method") == "notifications/claude/channel/permission", 60, "verdict")["params"]
    assert verdict == {"request_id": "abcde", "behavior": "allow"}, verdict
    call("notify", {"text": "verdict received: %s" % verdict["behavior"]})
    print("permission relay ok")

    os.remove(report)
    bridge.stdin.close()
    bridge.wait(timeout=10)
    print("live driver: all steps passed")


if __name__ == "__main__":
    main()
