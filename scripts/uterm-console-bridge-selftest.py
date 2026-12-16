#!/usr/bin/env python3
"""Offline self-test for scripts/uterm-console-bridge (run by `make check-console-bridge`).

Starts a fake console.sock (same wire shape as ConsoleChatService: one JSON
request line per connection, SCM_RIGHTS for file contents), drives the bridge's
MCP stdio side with in-memory streams, and checks:

* initialize advertises the channel + permission capabilities and instructions;
* tools/list matches the tool names the console skill relies on;
* reply / notify upload file contents through passed fds;
* inbound messages become notifications/claude/channel, images are fetched into
  the inbox and exposed as image_path, other files listed in meta;
* plan actions become "[plan-action] <verb> <key> plan=<id>" with meta;
* permission requests are relayed, verdicts come back as channel/permission;
* the bridge refuses to send its own state files and relative paths;
* the reserved IM transport fails tool calls cleanly.
"""

import hashlib
import importlib.machinery
import importlib.util
import io
import json
import os
import socket
import sys
import tempfile
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
BRIDGE_PATH = os.path.join(HERE, "uterm-console-bridge")
CONSOLE_ID = "6F1C2A2E-0000-4000-8000-000000000001"


def load_bridge():
    loader = importlib.machinery.SourceFileLoader("uterm_console_bridge", BRIDGE_PATH)
    spec = importlib.util.spec_from_loader(loader.name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class FakeConsole:
    """console.sock stand-in. Records every request; serves scripted events."""

    def __init__(self, path, attachments):
        self.path = path
        self.attachments = attachments  # id -> (name, mime, bytes)
        self.requests = []
        self.hellos = []
        self.posts = []
        self.events = []
        self.cursor_seen = []
        self.lock = threading.Lock()
        self.event_ready = threading.Event()
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.bind(path)
        self.sock.listen(16)
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def push(self, event):
        with self.lock:
            event = dict(event, seq=len(self.events) + 1)
            self.events.append(event)
        self.event_ready.set()

    def serve(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self.handle, args=(conn,), daemon=True).start()

    def handle(self, conn):
        data, fds = b"", []
        while True:
            msg, received, _flags, _addr = socket.recv_fds(conn, 65536, 16)
            fds.extend(received)
            if not msg:
                break
            data += msg
        request = json.loads(data.decode())
        payload = request.get("console") or {}
        action = request["action"]
        with self.lock:
            self.requests.append(action)
        result = {}
        if action == "console-hello":
            with self.lock:
                self.hellos.append(payload.get("hello") or {})
            result = {"name": "demo", "cursor": 0}
        elif action == "console-poll":
            cursor = payload.get("cursor", 0)
            self.cursor_seen.append(cursor)
            deadline = time.time() + 2
            while time.time() < deadline:
                with self.lock:
                    pending = [e for e in self.events if e["seq"] > cursor]
                if pending:
                    break
                self.event_ready.wait(0.05)
                self.event_ready.clear()
            result = {"events": pending, "cursor": pending[-1]["seq"] if pending else cursor}
        elif action == "console-post":
            post = payload["post"]
            if post.get("kind") == "card_update" and (post.get("update") or {}).get("planID") == "no-such-plan":
                # The app refuses an update for a card it does not have.
                conn.sendall(b"\n" + json.dumps({"ok": False, "code": "operation_failed",
                                                  "message": "no plan card with plan_id \"no-such-plan\""}).encode()
                             + b"\n")
                conn.close()
                return
            contents = []
            for fd in fds:
                with os.fdopen(fd, "rb") as handle:
                    contents.append(handle.read())
            fds = []
            with self.lock:
                self.posts.append((post, contents))
        elif action == "console-fetch":
            name, mime, blob = self.attachments[payload["attachment"]]
            fd = fds.pop(0)
            os.write(fd, blob)
            os.close(fd)
            result = {"attachment": {"id": payload["attachment"], "name": name, "mime": mime,
                                     "size": len(blob), "kind": "image" if mime.startswith("image/") else "file"}}
        for fd in fds:
            os.close(fd)
        response = {"ok": True, "code": "ok", "message": "ok", "console": result}
        conn.sendall(b"\n" + json.dumps(response).encode() + b"\n")
        conn.close()

    def close(self):
        self.sock.close()


class Harness:
    def __init__(self, bridge_module, transport, inbox):
        self.out = io.StringIO()
        self.bridge = bridge_module.Bridge(transport, inbox, out=self.out)
        self.consumed = 0

    def call(self, message):
        self.bridge.handle(message)

    def messages(self):
        lines = [l for l in self.out.getvalue().split("\n") if l.strip()]
        return [json.loads(l) for l in lines]

    def wait_for(self, predicate, timeout=5):
        deadline = time.time() + timeout
        while time.time() < deadline:
            for message in self.messages():
                if predicate(message):
                    return message
            time.sleep(0.02)
        raise AssertionError("timed out waiting for a bridge message")

    def result(self, msg_id):
        return self.wait_for(lambda m: m.get("id") == msg_id)


failures = []


def check(condition, label):
    if condition:
        print("ok   %s" % label)
    else:
        print("FAIL %s" % label)
        failures.append(label)


def main():
    bridge_module = load_bridge()
    tmp = tempfile.mkdtemp(prefix="ucb-")
    sock_path = os.path.join(tmp, "c.sock")
    state_dir = os.path.join(tmp, "state")
    inbox = os.path.join(state_dir, "inbox")
    os.makedirs(state_dir)
    secret = os.path.join(state_dir, "mcp.json")
    with open(secret, "w") as handle:
        handle.write("{}")
    png = b"\x89PNG\r\n\x1a\nfake"
    fake = FakeConsole(sock_path, {"img1": ("shot.png", "image/png", png),
                                   "doc1": ("log.txt", "text/plain", b"hello log")})
    transport = bridge_module.UTermTransport(sock_path, CONSOLE_ID)
    h = Harness(bridge_module, transport, inbox)

    # initialize
    h.call({"jsonrpc": "2.0", "id": 1, "method": "initialize",
            "params": {"protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "t"}}})
    init = h.result(1)["result"]
    check(init["capabilities"]["experimental"] == {"claude/channel": {}, "claude/channel/permission": {}},
          "initialize declares channel + permission relay")
    check("tools" in init["capabilities"], "initialize declares tools")
    check(init["protocolVersion"] == "2025-06-18", "echoes a known protocol version")
    check("[plan-action]" in init["instructions"], "instructions explain plan actions")
    check("[message-recalled]" in init["instructions"] and "message_edit" in init["instructions"],
          "instructions explain edited and recalled messages")
    h.call({"jsonrpc": "2.0", "id": 9, "method": "initialize", "params": {"protocolVersion": "2099-01-01"}})
    check(h.result(9)["result"]["protocolVersion"] == bridge_module.FALLBACK_PROTOCOL_VERSION,
          "unknown protocol version falls back")

    h.call({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
    names = [t["name"] for t in h.result(2)["result"]["tools"]]
    check(names == ["reply", "notify", "send_plan_card", "update_plan_item", "compact", "download_attachment"], "tool names")

    # start polling
    h.call({"jsonrpc": "2.0", "method": "notifications/initialized"})
    deadline = time.time() + 3
    while "console-hello" not in fake.requests and time.time() < deadline:
        time.sleep(0.02)
    check("console-hello" in fake.requests, "hello on start")
    expected_digest = hashlib.sha256(open(BRIDGE_PATH, "rb").read()).hexdigest()[:16]
    check(bridge_module.BRIDGE_DIGEST == expected_digest and len(expected_digest) == 16, "script digest matches file")
    check(fake.hellos and fake.hellos[-1].get("digest") == expected_digest, "hello carries script digest")
    check(fake.hellos and fake.hellos[-1].get("claudePid") == os.getppid(),
          "hello carries the pid of the Claude Code it serves (its parent)")

    # reply with a file
    attachment = os.path.join(tmp, "report.txt")
    with open(attachment, "w") as handle:
        handle.write("report body")
    h.call({"jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": {"name": "reply", "arguments": {"text": "**done**", "files": [attachment], "reply_to": "m1"}}})
    r3 = h.result(3)["result"]
    check(not r3["isError"], "reply succeeds")
    post, contents = fake.posts[-1]
    check(post["kind"] == "reply" and post["text"] == "**done**" and post["replyTo"] == "m1", "reply post shape")
    check(post["files"] == [{"name": "report.txt"}] and contents == [b"report body"], "reply file passed as fd")

    # refuses own state and relative paths
    h.call({"jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": {"name": "reply", "arguments": {"text": "x", "files": [secret]}}})
    check(h.result(4)["result"]["isError"], "refuses to send the bridge state file")
    h.call({"jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": {"name": "notify", "arguments": {"text": "x", "files": ["relative.txt"]}}})
    check(h.result(5)["result"]["isError"], "refuses relative paths")

    # plan card + update
    h.call({"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "send_plan_card", "arguments": {
        "plan_id": "20261127T1500Z", "title": "Triage", "items": [
            {"key": "pr#123", "summary": "merge", "draft": "Thanks!", "contested": False},
            {"key": "ghsa:GHSA-xxxx-xxxx-xxxx", "summary": "publish", "contested": True}]}}})
    check(not h.result(6)["result"]["isError"], "plan card sent")
    plan = fake.posts[-1][0]
    check(plan["kind"] == "plan_card" and plan["plan"]["planID"] == "20261127T1500Z"
          and len(plan["plan"]["items"]) == 2 and plan["plan"]["items"][1]["contested"] is True
          and "contested" not in plan["plan"]["items"][0], "plan card shape")
    h.call({"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "update_plan_item", "arguments": {
        "plan_id": "20261127T1500Z", "item_key": "pr#123", "status": "executed", "note": "merged"}}})
    check(fake.posts[-1][0] == {"kind": "card_update", "update": {
        "planID": "20261127T1500Z", "itemKey": "pr#123", "status": "executed", "note": "merged"}}, "card update shape")

    # multiple choice: options pass through; malformed options are refused so Claude fixes them
    tools = {t["name"]: t for t in h.result(2)["result"]["tools"]}
    item_schema = tools["send_plan_card"]["inputSchema"]["properties"]["items"]["items"]
    check("options" in item_schema["properties"] and "option" in tools["update_plan_item"]["inputSchema"]["properties"],
          "schemas offer options")
    hide_keep = [{"id": "hide", "label": "隐藏", "detail": "read-only tokens stop seeing it", "recommended": True},
                 {"id": "keep", "label": "保持"}]
    h.call({"jsonrpc": "2.0", "id": 12, "method": "tools/call", "params": {"name": "send_plan_card", "arguments": {
        "plan_id": "P2", "title": "Decide", "items": [{"key": "probe_config", "summary": "probe_config", "options": hide_keep}]}}})
    check(not h.result(12)["result"]["isError"], "choice card sent")
    check(fake.posts[-1][0]["plan"]["items"][0]["options"] == [
        {"id": "hide", "label": "隐藏", "detail": "read-only tokens stop seeing it", "recommended": True},
        {"id": "keep", "label": "保持"}], "options shape")
    bad_options = [
        [{"id": "hide", "label": "隐藏"}],
        [{"id": "hide", "label": "隐藏"}, {"id": "hide", "label": "又一个"}],
        [{"id": "hide it", "label": "隐藏"}, {"id": "keep", "label": "保持"}],
        [{"id": "hide", "label": " "}, {"id": "keep", "label": "保持"}],
        [{"id": "o%d" % n, "label": "选项 %d" % n} for n in range(5)],
    ]
    for index, options in enumerate(bad_options):
        before = len(fake.posts)
        h.call({"jsonrpc": "2.0", "id": 20 + index, "method": "tools/call", "params": {"name": "send_plan_card", "arguments": {
            "plan_id": "P3", "title": "Decide", "items": [{"key": "probe_config", "summary": "s", "options": options}]}}})
        check(h.result(20 + index)["result"]["isError"] and len(fake.posts) == before,
              "malformed options refused (%d)" % index)
    h.call({"jsonrpc": "2.0", "id": 13, "method": "tools/call", "params": {"name": "update_plan_item", "arguments": {
        "plan_id": "P2", "item_key": "probe_config", "status": "approved", "option": "keep"}}})
    check(fake.posts[-1][0]["update"].get("option") == "keep", "card update carries the chosen option")
    # contested can be cleared (or set); other values for it are not forwarded
    check("contested" in tools["update_plan_item"]["inputSchema"]["properties"]
          and "in_progress" in tools["update_plan_item"]["inputSchema"]["properties"]["status"]["enum"]
          and "superseded" in tools["update_plan_item"]["inputSchema"]["properties"]["status"]["enum"],
          "update schema offers contested, in_progress and superseded")
    h.call({"jsonrpc": "2.0", "id": 14, "method": "tools/call", "params": {"name": "update_plan_item", "arguments": {
        "plan_id": "20261127T1500Z", "item_key": "ghsa:GHSA-xxxx-xxxx-xxxx", "status": "pending", "contested": False,
        "note": "re-verified"}}})
    check(not h.result(14)["result"]["isError"]
          and fake.posts[-1][0]["update"].get("contested") is False, "card update clears contested")
    h.call({"jsonrpc": "2.0", "id": 15, "method": "tools/call", "params": {"name": "update_plan_item", "arguments": {
        "plan_id": "20261127T1500Z", "item_key": "pr#123", "status": "in_progress", "contested": "no"}}})
    check("contested" not in fake.posts[-1][0]["update"], "a non-boolean contested is not forwarded")
    # an update the app refuses comes back to Claude as an error, not as "updated"
    h.call({"jsonrpc": "2.0", "id": 16, "method": "tools/call", "params": {"name": "update_plan_item", "arguments": {
        "plan_id": "no-such-plan", "item_key": "pr#123", "status": "executed"}}})
    refused = h.result(16)["result"]
    check(refused["isError"] and "no-such-plan" in refused["content"][0]["text"], "refused card update is an error")

    # permission request relay
    h.call({"jsonrpc": "2.0", "method": "notifications/claude/channel/permission_request", "params": {
        "request_id": "abcde", "tool_name": "Bash", "description": "run gh", "input_preview": "gh pr merge"}})
    check(fake.posts[-1][0] == {"kind": "permission_request", "permission": {
        "requestID": "abcde", "toolName": "Bash", "description": "run gh", "inputPreview": "gh pr merge"}},
        "permission request relayed")

    # inbound: message with image + file
    fake.push({"kind": "message", "messageID": "m2", "text": "look", "sentAt": "2026-11-27T10:00:00Z",
               "attachments": [{"id": "img1", "name": "shot.png", "mime": "image/png", "size": len(png), "kind": "image"},
                               {"id": "doc1", "name": "log.txt", "mime": "text/plain", "size": 9, "kind": "file"}]})
    note = h.wait_for(lambda m: m.get("method") == "notifications/claude/channel"
                      and m["params"]["meta"].get("message_id") == "m2")
    meta = note["params"]["meta"]
    check(note["params"]["content"] == "look", "message content")
    check(meta["chat_id"] == CONSOLE_ID and meta["event_kind"] == "message", "message meta")
    check(os.path.isfile(meta.get("image_path", "")) and open(meta["image_path"], "rb").read() == png,
          "image fetched into the inbox")
    check(meta["image_path"].startswith(inbox), "image saved under the inbox")
    check(meta.get("attachment_count") == "1" and "id doc1" in meta.get("attachments", ""), "file listed in meta")
    receipt, deadline = None, time.time() + 5
    while receipt is None and time.time() < deadline:
        receipt = next((p for p, _ in reversed(fake.posts) if p.get("kind") == "receipt"), None)
        time.sleep(0.02)
    check(receipt == {"kind": "receipt", "receipt": {"messageIDs": ["m2"], "state": "read"}},
          "handing a message to Claude posts a read receipt")
    check(all(k.replace("_", "").isalnum() for k in meta), "meta keys are letters/digits/underscore")

    # download_attachment
    h.call({"jsonrpc": "2.0", "id": 8, "method": "tools/call",
            "params": {"name": "download_attachment", "arguments": {"attachment_id": "doc1"}}})
    path = h.result(8)["result"]["content"][0]["text"]
    check(os.path.isfile(path) and open(path, "rb").read() == b"hello log" and path.endswith("log.txt"),
          "download_attachment writes the file")
    h.call({"jsonrpc": "2.0", "id": 10, "method": "tools/call",
            "params": {"name": "download_attachment", "arguments": {"attachment_id": "../x"}}})
    check(h.result(10)["result"]["isError"], "rejects odd attachment ids")

    # inbound: plan action (edit) and verdict
    fake.push({"kind": "plan_action", "messageID": "card1", "planID": "20261127T1500Z", "itemKey": "pr#123",
               "action": "edit", "actionID": "a1b2", "text": "New ```text```"})
    act = h.wait_for(lambda m: m.get("method") == "notifications/claude/channel"
                     and m["params"]["meta"].get("event_kind") == "plan_action")
    check(act["params"]["content"].startswith("[plan-action] edit pr#123 plan=20261127T1500Z"), "plan action text")
    check("```\nNew '''text'''\n```" in act["params"]["content"], "edited wording fenced without breaking the fence")
    check(act["params"]["meta"]["item_key"] == "pr#123" and act["params"]["meta"]["action"] == "edit",
          "plan action meta")
    fake.push({"kind": "plan_action", "messageID": "card2", "planID": "P2", "itemKey": "probe_config",
               "action": "choose", "option": "hide", "actionID": "c1"})
    chose = h.wait_for(lambda m: m.get("method") == "notifications/claude/channel"
                       and m["params"]["meta"].get("action") == "choose")
    check(chose["params"]["content"] == "[plan-action] choose probe_config option=hide plan=P2", "choice text")
    check(chose["params"]["meta"]["item_key"] == "probe_config" and chose["params"]["meta"]["option"] == "hide"
          and chose["params"]["meta"]["actions"] == "choose probe_config option=hide", "choice meta")
    fake.push({"kind": "plan_action", "messageID": "card2", "planID": "P2", "itemKey": "probe_config",
               "action": "choose", "option": "bad option", "actionID": "c2"})
    fake.push({"kind": "plan_action", "messageID": "card1", "planID": "20261127T1500Z", "itemKey": "pr#123",
               "action": "skip", "actionID": "c3"})
    after = h.wait_for(lambda m: m.get("method") == "notifications/claude/channel"
                       and m["params"]["meta"].get("action_id") == "c3")
    check("bad option" not in json.dumps(h.messages()) and after["params"]["content"].startswith("[plan-action] skip"),
          "a choice without a usable option is dropped")
    fake.push({"kind": "permission_verdict", "requestID": "abcde", "behavior": "allow"})
    verdict = h.wait_for(lambda m: m.get("method") == "notifications/claude/channel/permission")
    check(verdict["params"] == {"request_id": "abcde", "behavior": "allow"}, "verdict relayed")
    check(max(fake.cursor_seen) >= 2, "cursor advances")

    # unknown method with id
    h.call({"jsonrpc": "2.0", "id": 11, "method": "resources/list"})
    check(h.result(11).get("error", {}).get("code") == -32601, "unknown method errors")

    # reserved IM transport
    im = Harness(bridge_module, bridge_module.IMTransport(), inbox)
    im.call({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
             "params": {"name": "reply", "arguments": {"text": "x"}}})
    res = im.result(1)["result"]
    check(res["isError"] and "reserved" in res["content"][0]["text"], "IM transport reports it is reserved")

    # dormant copy (the console directory's local-scope entry, run by ordinary sessions)
    dormant = Harness(bridge_module, None, "")
    dormant.bridge.dormant = True
    dormant.call({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18"}})
    init = dormant.result(1)["result"]
    check("experimental" not in init["capabilities"] and "instructions" not in init, "dormant declares no channel")
    dormant.call({"jsonrpc": "2.0", "method": "notifications/initialized"})
    check(not dormant.bridge.started, "dormant does not poll uTerm")
    dormant.call({"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
    check(dormant.result(2)["result"]["tools"] == [], "dormant lists no tools")
    dormant.call({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "reply", "arguments": {"text": "x"}}})
    check(dormant.result(3)["result"]["isError"], "dormant refuses tool calls")

    # held until Claude is waiting at the prompt (presses mid-turn would be marked untrusted)
    class Recorder:
        name = "uterm"

        def __init__(self):
            self.posts = []

        def post(self, post, fds=None):
            self.posts.append(post)

    recorder = Recorder()
    held = Harness(bridge_module, recorder, inbox)

    def receipts():
        return [p["receipt"] for p in recorder.posts if p.get("kind") == "receipt"]
    state = {"status": "busy", "statusUpdatedAt": 1000}
    held.bridge.session_record = lambda: dict(state)

    def channel_notes():
        return [m for m in held.messages() if m.get("method") == "notifications/claude/channel"]

    def press(action, key, action_id):
        return {"kind": "plan_action", "messageID": "card-1", "planID": "P1", "itemKey": key, "action": action,
                "actionID": action_id, "sentAt": "2026-11-28T04:15:08Z"}

    held.bridge.deliver(press("approve", "issue#2150", "a1"))
    held.bridge.deliver(press("skip", "issue#2145", "a2"))
    held.bridge.deliver({"kind": "message", "messageID": "m9", "text": "also check 2123", "sentAt": "x"})
    check(channel_notes() == [] and len(held.bridge.held) == 3, "nothing delivered while Claude is busy")
    check(receipts() == [{"messageIDs": ["m9"], "state": "queued"}], "a held message gets a queued receipt (presses don't)")
    held.bridge.flush_held()
    check(len(receipts()) == 1, "queued receipt is sent once")
    state["status"] = "idle"
    held.bridge.flush_held()
    notes = channel_notes()
    check(len(notes) == 1, "presses in a row go out as one turn")
    meta = notes[0]["params"]["meta"]
    check(notes[0]["params"]["content"].splitlines() == [
        "[plan-action] approve issue#2150 plan=P1", "[plan-action] skip issue#2145 plan=P1"], "one line per press")
    check(meta["event_kind"] == "plan_action" and meta["plan_id"] == "P1"
          and meta["actions"] == "approve issue#2150, skip issue#2145", "batch meta lists the presses")
    check(meta["message_id"] == "a1" and meta["card_id"] == "card-1" and "item_key" not in meta,
          "each delivery has its own message_id, the card goes in card_id")
    held.bridge.flush_held()
    check(len(channel_notes()) == 1, "next one waits until Claude has taken the last delivery")
    state["status"] = "busy"
    state["statusUpdatedAt"] = int(time.time() * 1000) + 5
    held.bridge.flush_held()
    check(len(channel_notes()) == 1, "still waiting while Claude works on it")
    state["status"] = "shell"
    held.bridge.flush_held()
    notes = channel_notes()
    check(len(notes) == 2 and notes[1]["params"]["content"] == "also check 2123"
          and notes[1]["params"]["meta"]["message_id"] == "m9", "then the typed message, as its own turn")
    check(receipts()[-1] == {"messageIDs": ["m9"], "state": "read"}, "read receipt once it is handed over")
    held.bridge.session_record = lambda: None
    held.bridge.deliver(press("approve", "pr#2123", "a3"))
    notes = channel_notes()
    check(len(notes) == 3 and notes[2]["params"]["meta"]["item_key"] == "pr#2123"
          and notes[2]["params"]["meta"]["action"] == "approve", "unknown status delivers at once (single press keeps item_key)")

    # "busy" only because background subagents run: the main turn has ended, so presses go out
    # (2026-11-29: two choices sat held behind a review subagent while Claude waited at the prompt)
    bg = Harness(bridge_module, Recorder(), inbox)
    bg_state = {"status": "busy", "statusUpdatedAt": 1000, "sessionId": "S1"}
    bg.bridge.session_record = lambda: dict(bg_state)
    bg_turn = {"ended": None}
    bg.bridge.turn_ended_at = lambda session: bg_turn["ended"] if session == "S1" else None

    def bg_notes():
        return [m for m in bg.messages() if m.get("method") == "notifications/claude/channel"]
    bg.bridge.deliver(press("approve", "ssl-engine", "c1"))
    check(bg_notes() == [] and len(bg.bridge.held) == 1, "busy mid-turn: held")
    bg_turn["ended"] = time.time() - 30
    bg.bridge.flush_held()
    check(len(bg_notes()) == 1, "busy with the main turn ended (background subagents only): delivered")
    bg.bridge.deliver(press("skip", "master-process", "c2"))
    check(len(bg_notes()) == 1, "next one waits: the turn that ended before the delivery is not a pickup")
    bg_turn["ended"] = time.time() + 1
    bg.bridge.flush_held()
    check(len(bg_notes()) == 2, "delivered once a later turn has ended")
    bg_state["status"] = "waiting"
    bg.bridge.deliver(press("skip", "x", "c3"))
    check(len(bg_notes()) == 2, "waiting / blocked (a prompt on screen) still holds")

    # edited / recalled messages (bridge 5): changed in place while held, a notice once handed over
    rev = Harness(bridge_module, Recorder(), inbox)
    rev_state = {"status": "busy", "statusUpdatedAt": 1000}
    rev.bridge.session_record = lambda: dict(rev_state)

    def rev_notes():
        return [m for m in rev.messages() if m.get("method") == "notifications/claude/channel"]

    def revision(message_id, action, text=None):
        event = {"kind": "message_revision", "messageID": message_id, "action": action, "sentAt": "y"}
        if text is not None:
            event["text"] = text
        return event
    rev.bridge.deliver_batch([{"kind": "message", "messageID": "e1", "text": "deploy to prod", "sentAt": "x"},
                              revision("e1", "edit", "deploy to staging")])
    rev.bridge.deliver({"kind": "message", "messageID": "r1", "text": "secret token abc", "sentAt": "x"})
    rev.bridge.deliver(revision("r1", "recall"))
    rev.bridge.deliver(revision("e1", "edit", "   "))
    check([e.get("messageID") for e in rev.bridge.held] == ["e1"] and rev.bridge.held[0]["text"] == "deploy to staging",
          "held message edited in place, recalled one dropped, blank edit ignored")
    rev_state["status"] = "idle"
    rev.bridge.flush_held()
    check([n["params"]["content"] for n in rev_notes()] == ["deploy to staging"], "Claude only sees the final text")
    rev.bridge.session_record = lambda: None
    rev.bridge.held.append(revision("e1", "edit", "first"))
    rev.bridge.apply_revision(revision("e1", "edit", "use ```fences``` too"))
    check(len(rev.bridge.held) == 1 and rev.bridge.held[0]["text"] == "use ```fences``` too",
          "a newer notice for the same message replaces the held one")
    rev.bridge.flush_held()
    edited = rev_notes()[-1]["params"]
    check(edited["content"].startswith("[message-edited] message_id=e1\n")
          and "```\nuse '''fences''' too\n```" in edited["content"], "edit notice carries the new text fenced")
    check(edited["meta"]["event_kind"] == "message_edit" and edited["meta"]["message_id"] == "e1", "edit notice meta")
    rev.bridge.deliver(revision("e1", "recall"))
    recalled = rev_notes()[-1]["params"]
    check(recalled["content"].startswith("[message-recalled] message_id=e1\n")
          and recalled["meta"]["event_kind"] == "message_recall", "recall notice once handed over")
    rev.bridge.deliver(revision("", "recall"))
    rev.bridge.deliver(revision("x1", "delete"))
    check(len(rev_notes()) == 3 and rev.bridge.held == [], "revisions without an id or with an unknown action are dropped")

    # steer (bridge 6, reasons and results 7): a held message goes into the running turn, typed by uTerm,
    # only while Claude works on its main turn (a prompt on screen would take the keypresses)
    steer_recorder = Recorder()
    st = Harness(bridge_module, steer_recorder, inbox)
    st_state = {"status": "busy", "statusUpdatedAt": 1000}
    st.bridge.session_record = lambda: dict(st_state)

    def steers():
        return [p for p in steer_recorder.posts if p.get("kind") == "steer"]

    def st_notes():
        return [m for m in st.messages() if m.get("method") == "notifications/claude/channel"]
    st.bridge.deliver({"kind": "message", "messageID": "s1", "text": "also look at #2226", "sentAt": "x"})
    st.bridge.deliver({"kind": "message", "messageID": "s2", "text": "and this", "sentAt": "x",
                       "attachments": [{"id": "f1", "name": "a.txt", "kind": "file"}]})
    st.bridge.deliver({"kind": "message_steer", "messageID": "s1"})
    check(steers() == [{"kind": "steer", "replyTo": "s1", "status": "steer"}]
          and [e["messageID"] for e in st.bridge.held] == ["s2"] and list(st.bridge.steering) == ["s1"],
          "busy: taken out of the queue for uTerm to type, watched until uTerm says what it did")
    st.bridge.deliver({"kind": "message_steer", "messageID": "s2"})
    check(steers()[-1] == {"kind": "steer", "replyTo": "s2", "status": "blocked", "reason": "attachments"}
          and len(st.bridge.held) == 1, "a message with attachments cannot be typed: stays held, says why")
    st.bridge.deliver({"kind": "message", "messageID": "s3", "text": "wait", "sentAt": "x"})
    st_state["status"] = "waiting"
    st.bridge.deliver({"kind": "message_steer", "messageID": "s3"})
    check(steers()[-1] == {"kind": "steer", "replyTo": "s3", "status": "blocked", "reason": "prompt"}
          and [e["messageID"] for e in st.bridge.held] == ["s2", "s3"], "a prompt waits on an answer: stays held")
    st.bridge.deliver({"kind": "message_steer", "messageID": "gone"})
    check(len(steers()) == 3, "a message no longer held is ignored (it went out already)")
    st_state["status"] = "idle"
    st.bridge.deliver({"kind": "message_steer", "messageID": "s3"})
    check(len(steers()) == 3 and st_notes() and st_notes()[0]["params"]["content"] == "and this",
          "ready: no steer, the queue goes out as usual")
    check(st_notes()[0]["params"]["content"] != "also look at #2226" and all(
        n["params"]["meta"].get("message_id") != "s1" for n in st_notes()), "the steered one is never delivered twice")

    # just handed a message over, Claude has not picked it up yet: not "a prompt" (2026-12-16: the chat said
    # Claude waited on a confirmation when it was only about to start the next turn)
    pk_recorder = Recorder()
    pk = Harness(bridge_module, pk_recorder, inbox)
    pk_state = {"status": "idle", "statusUpdatedAt": 1000}
    pk.bridge.session_record = lambda: dict(pk_state)
    pk.bridge.deliver({"kind": "message", "messageID": "p1", "text": "first", "sentAt": "x"})
    pk.bridge.deliver({"kind": "message", "messageID": "p2", "text": "second", "sentAt": "x"})
    pk.bridge.deliver({"kind": "message_steer", "messageID": "p2"})
    pk_steers = [p for p in pk_recorder.posts if p.get("kind") == "steer"]
    check(pk_steers == [{"kind": "steer", "replyTo": "p2", "status": "blocked", "reason": "pickup"}],
          "waiting for Claude to pick up the previous message: blocked for that reason, not a prompt")

    # uTerm's result: "kept" puts it back where it was, "sent" forgets it, "pasted" is watched in the transcript
    rs_recorder = Recorder()
    rs = Harness(bridge_module, rs_recorder, inbox)
    rs_state = {"status": "busy", "statusUpdatedAt": 1000, "sessionId": "S9"}
    rs.bridge.session_record = lambda: dict(rs_state)
    rs.bridge.turn_ended_at = lambda _session: None
    for mid in ("r1", "r2", "r3"):
        rs.bridge.deliver({"kind": "message", "messageID": mid, "text": "text " + mid, "sentAt": "x"})
    rs.bridge.deliver({"kind": "message_steer", "messageID": "r2"})
    rs.bridge.deliver({"kind": "message_steer_result", "messageID": "r2", "action": "kept"})
    check([e["messageID"] for e in rs.bridge.held] == ["r1", "r2", "r3"] and not rs.bridge.steering,
          "kept: held again in its place")
    rs.bridge.deliver({"kind": "message_steer", "messageID": "r1"})
    rs.bridge.deliver({"kind": "message_steer_result", "messageID": "r1", "action": "sent"})
    check(not rs.bridge.steering and [e["messageID"] for e in rs.bridge.held] == ["r2", "r3"],
          "sent: forgotten, never delivered again")
    rs.bridge.deliver({"kind": "message_steer", "messageID": "r3"})
    rs.bridge.deliver({"kind": "message_steer_result", "messageID": "r3", "action": "pasted"})
    seen = {"ids": set()}
    rs.bridge.submitted_steers = lambda session, ids: {i for i in ids if i in seen["ids"]} if session == "S9" else set()
    rs.bridge.watch_steers()
    check("r3" in rs.bridge.steering and not [p for p in rs_recorder.posts if p.get("kind") == "receipt"
                                              and p["receipt"]["state"] == "read"],
          "pasted: left in the input box, watched")
    seen["ids"].add("r3")
    rs.bridge.watch_steers()
    check(not rs.bridge.steering and {"messageIDs": ["r3"], "state": "read"} in
          [p["receipt"] for p in rs_recorder.posts if p.get("kind") == "receipt"],
          "the maintainer sent it from the terminal: read receipt, no longer watched")
    rs.bridge.deliver({"kind": "message", "messageID": "r4", "text": "x", "sentAt": "x"})
    rs.bridge.deliver({"kind": "message_steer", "messageID": "r4"})
    rs.bridge.deliver({"kind": "message_revision", "messageID": "r4", "action": "recall"})
    check("r4" not in rs.bridge.steering, "a recalled one is no longer watched")

    # the transcript says which steered messages reached Claude as typed words
    sp_projects = os.path.join(tmp, "steer-projects")
    os.makedirs(os.path.join(sp_projects, "-srv"))
    with open(os.path.join(sp_projects, "-srv", "S7.jsonl"), "w") as handle:
        for row in [
            {"type": "user", "message": {"content": "[uterm-chat message_id=a-1] look at #2"}},
            {"type": "user", "message": {"content": [{"type": "text", "text": "x [uterm-chat message_id=b-2] y"}]}},
            {"type": "user", "message": {"content": [{"type": "tool_result", "content": "[uterm-chat message_id=c-3]"}]}},
            {"type": "assistant", "message": {"content": [{"type": "text", "text": "[uterm-chat message_id=d-4]"}]}},
            {"type": "user", "isSidechain": True, "message": {"content": "[uterm-chat message_id=e-5]"}},
        ]:
            handle.write(json.dumps(row) + "\n")
    found = bridge_module.submitted_steers("S7", ["a-1", "b-2", "c-3", "d-4", "e-5", "f-6"], sp_projects)
    check(found == {"a-1", "b-2"}, "typed user text counts; tool output, Claude's own words and subagents do not")
    check(bridge_module.submitted_steers(None, ["a-1"], sp_projects) == set(), "no session: nothing found")

    class FailingRecorder(Recorder):
        def post(self, post, fds=None):
            if post.get("kind") == "steer":
                raise OSError("gone")
            super().post(post, fds)
    sf = Harness(bridge_module, FailingRecorder(), inbox)
    sf.bridge.session_record = lambda: {"status": "busy", "statusUpdatedAt": 1000}
    sf.bridge.deliver({"kind": "message", "messageID": "f1", "text": "x", "sentAt": "x"})
    sf.bridge.deliver({"kind": "message_steer", "messageID": "f1"})
    check([e["messageID"] for e in sf.bridge.held] == ["f1"] and not sf.bridge.steering,
          "uTerm did not hear the steer: it stays held")

    # compact: Claude cannot run /compact itself; uTerm types it once the turn that asked has ended
    comp_recorder = Recorder()
    comp = Harness(bridge_module, comp_recorder, inbox)
    comp_state = {"status": "busy", "statusUpdatedAt": int(time.time() * 1000) - 5000}
    comp.bridge.session_record = lambda: dict(comp_state)

    def compacts():
        return [p for p in comp_recorder.posts if p.get("kind") == "compact"]
    comp.call({"jsonrpc": "2.0", "id": 40, "method": "tools/list"})
    check(any(t["name"] == "compact" for t in comp.result(40)["result"]["tools"]), "compact is listed")
    comp.call({"jsonrpc": "2.0", "id": 41, "method": "tools/call",
               "params": {"name": "compact", "arguments": {"keep": "  state.json 路径\n pending_plan\x1b[2J  "}}})
    check(not comp.result(41)["result"]["isError"], "compact accepted")
    check(comp.bridge.pending_compact[0] == "state.json 路径 pending_plan [2J", "keep folded to one printable line")
    comp.bridge.flush_compact()
    check(compacts() == [], "not typed mid-turn")
    comp_state["status"] = "idle"
    comp.bridge.flush_compact()
    check(compacts() == [], "an idle status from before the request does not count")
    comp.bridge.held.append({"kind": "message", "messageID": "m1", "text": "hi"})
    comp_state["statusUpdatedAt"] = int(time.time() * 1000) + 1000
    comp.bridge.flush_compact()
    check(compacts() == [], "the maintainer's held message goes first")
    comp.bridge.held.clear()
    comp_state["status"] = "shell"
    comp.bridge.flush_compact()
    check(compacts() == [{"kind": "compact", "text": "state.json 路径 pending_plan [2J"}],
          "typed once the turn has ended (shell = background task running is fine)")
    comp.bridge.flush_compact()
    check(len(compacts()) == 1 and comp.bridge.pending_compact is None, "typed once")
    comp.call({"jsonrpc": "2.0", "id": 42, "method": "tools/call",
               "params": {"name": "compact", "arguments": {"keep": "   "}}})
    check(comp.result(42)["result"]["isError"], "empty keep is refused")
    comp.call({"jsonrpc": "2.0", "id": 43, "method": "tools/call",
               "params": {"name": "compact", "arguments": {"keep": "x" * 1001}}})
    check(comp.result(43)["result"]["isError"], "overlong keep is refused")
    comp.bridge.session_record = lambda: None
    comp.call({"jsonrpc": "2.0", "id": 44, "method": "tools/call",
               "params": {"name": "compact", "arguments": {"keep": "x"}}})
    check(comp.result(44)["result"]["isError"] and comp.bridge.pending_compact is None,
          "without a session status Claude is told to ask the maintainer")

    # reading the main loop's transcript tail
    projects = os.path.join(tmp, "projects", "-srv-console")
    os.makedirs(projects)
    transcript = os.path.join(projects, "S2.jsonl")

    def write_transcript(rows):
        with open(transcript, "w") as handle:
            for row in rows:
                handle.write(json.dumps(row) + "\n")
    ended = bridge_module.main_turn_ended_at
    projects_dir = os.path.dirname(projects)
    write_transcript([
        {"type": "user", "message": {"content": "go"}, "timestamp": "2026-11-29T02:20:00Z"},
        {"type": "assistant", "message": {"stop_reason": "end_turn"}, "timestamp": "2026-11-29T02:22:28.282Z"},
        {"type": "system", "subtype": "turn_duration", "timestamp": "2026-11-29T02:22:28.293Z"},
        {"type": "data-flow-records"},
        {"type": "user", "isSidechain": True, "message": {"content": []}, "timestamp": "2026-11-29T02:25:00Z"},
    ])
    check(abs((ended("S2", projects_dir) or 0) - 1795918948.293) < 0.01,
          "turn_duration ends the turn; bookkeeping rows and subagent rows are skipped")
    write_transcript([
        {"type": "assistant", "message": {"stop_reason": "end_turn"}, "timestamp": "2026-11-29T02:22:28Z"},
        {"type": "user", "message": {"content": [{"type": "text", "text": "next"}]}, "timestamp": "2026-11-29T02:23:00Z"},
    ])
    check(ended("S2", projects_dir) is None, "a user record after it: a turn is running")
    write_transcript([
        {"type": "assistant", "message": {"stop_reason": "tool_use"}, "timestamp": "2026-11-29T02:23:01Z"},
    ])
    check(ended("S2", projects_dir) is None, "waiting on a tool: mid-turn")
    write_transcript([
        {"type": "assistant", "message": {"stop_reason": "end_turn"}, "timestamp": "2026-11-29T02:30:00Z"},
    ])
    check(ended("S2", projects_dir) is not None, "end_turn alone ends the turn")
    check(ended("missing", projects_dir) is None and ended("../S2", projects_dir) is None and ended(None, projects_dir) is None,
          "unknown or odd session ids: not ended")

    # multiple presses returned in the same poll while Claude is idle still go out as one batch
    batch_recorder = Recorder()
    batched = Harness(bridge_module, batch_recorder, inbox)
    batch_state = {"status": "idle", "statusUpdatedAt": 1000}
    batched.bridge.session_record = lambda: dict(batch_state)
    batched.bridge.deliver_batch([
        press("approve", "pr#2161", "b1"),
        press("approve", "pr#2162", "b2"),
        {"kind": "message", "messageID": "m10", "text": "after batch", "sentAt": "x"},
    ])
    batch_notes = [m for m in batched.messages() if m.get("method") == "notifications/claude/channel"]
    batch_receipts = [p["receipt"] for p in batch_recorder.posts if p.get("kind") == "receipt"]
    check(len(batch_notes) == 1
          and batch_notes[0]["params"]["meta"]["actions"] == "approve pr#2161, approve pr#2162"
          and batch_notes[0]["params"]["meta"]["message_id"] == "b1",
          "same-poll plan actions while idle are batched into one turn")
    check(batch_receipts == [{"messageIDs": ["m10"], "state": "queued"}],
          "trailing message in the same poll gets queued receipt while batch runs")

    # leading invalid action in a batch must not poison meta or delivered_at
    bad_first = Harness(bridge_module, Recorder(), inbox)
    bad_first.bridge.session_record = lambda: {"status": "idle", "statusUpdatedAt": 1000}
    bad_first.bridge.deliver_batch([
        {"kind": "plan_action", "messageID": "card-1", "planID": "P1", "itemKey": "k",
         "action": "choose", "option": "bad option", "actionID": "bad1"},
    ])
    check(bad_first.bridge.delivered_at is None, "all-invalid plan action batch does not set delivered_at")
    bad_first.bridge.deliver_batch([
        {"kind": "plan_action", "messageID": "card-1", "planID": "P1", "itemKey": "k",
         "action": "choose", "option": "bad option", "actionID": "bad2"},
        press("approve", "pr#9", "ok1"),
    ])
    bf_notes = [m for m in bad_first.messages() if m.get("method") == "notifications/claude/channel"]
    check(len(bf_notes) == 1 and bf_notes[0]["params"]["meta"]["message_id"] == "ok1"
          and bf_notes[0]["params"]["meta"]["action_id"] == "ok1",
          "meta uses the first valid delivered action when earlier ones were dropped")

    # the Claude Code session that started the bridge (~/.claude/sessions/<parent pid>.json)
    sessions = os.path.join(tmp, "sessions")
    os.makedirs(sessions)
    with open(os.path.join(sessions, "4242.json"), "w") as handle:
        json.dump({"pid": 4242, "sessionId": "76fd5f39-e134-4613-bdd0-c2504d4bc7d4", "cwd": "/x"}, handle)
    with open(os.path.join(sessions, "4343.json"), "w") as handle:
        json.dump({"pid": 1, "sessionId": "other"}, handle)
    with open(os.path.join(sessions, "4444.json"), "w") as handle:
        handle.write("{not json")
    check(bridge_module.claude_session_id(sessions, 4242) == "76fd5f39-e134-4613-bdd0-c2504d4bc7d4",
          "session id from the parent's session file")
    check(bridge_module.claude_session_id(sessions, 4343) is None, "session file of another pid is ignored")
    check(bridge_module.claude_session_id(sessions, 4444) is None, "broken session file is ignored")
    check(bridge_module.claude_session_id(sessions, 4545) is None, "missing session file is ignored")

    check(bridge_module.safe_name("../a<b>[c];d.png") == "a_b__c__d.png", "safe_name")
    long_name = bridge_module.safe_name("长" * 400 + ".png")
    check(len(long_name.encode("utf-8")) <= 180 and long_name.endswith(".png"), "safe_name truncates by bytes")

    fake.close()
    h.bridge.stopping.set()
    if failures:
        print("\n%d failure(s)" % len(failures))
        sys.exit(1)
    print("\nall bridge checks passed")


if __name__ == "__main__":
    main()
