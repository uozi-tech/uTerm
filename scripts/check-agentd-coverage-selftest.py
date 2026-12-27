#!/usr/bin/env python3
"""scripts/check-agentd-coverage.py 的离线自测：在仓库的副本上改一处，看它报不报。"""

import json
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TOOL = ROOT / "scripts/check-agentd-coverage.py"
PARTS = ["scripts/agentd", "uTerm/Features/AgentSession", "uTerm/Features/Bots", "uTerm/Features/ClaudeHistory/AgentHistoryTool.swift"]


class CoverageTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        for part in PARTS:
            target = self.root / part
            target.parent.mkdir(parents=True, exist_ok=True)
            (shutil.copytree if (ROOT / part).is_dir() else shutil.copy)(ROOT / part, target)

    def run_tool(self, *arguments):
        result = subprocess.run([sys.executable, "-I", TOOL, "--root", self.root, *arguments], capture_output=True, text=True)
        return result.returncode, result.stdout + result.stderr

    def edit(self, name, change):
        path = self.root / "scripts/agentd" / name
        value = json.loads(path.read_text(encoding="utf-8"))
        change(value)
        path.write_text(json.dumps(value, ensure_ascii=False), encoding="utf-8")
        return path

    def swift(self, name, old, new):
        path = self.root / "uTerm/Features/AgentSession" / name
        text = path.read_text(encoding="utf-8")
        self.assertIn(old, text)
        path.write_text(text.replace(old, new), encoding="utf-8")

    def rejects(self, *expected):
        code, output = self.run_tool()
        self.assertEqual(code, 1, output)
        for text in expected:
            self.assertIn(text, output)

    def test_repository_is_registered(self):
        code, output = self.run_tool()
        self.assertEqual(code, 0, output)

    def test_new_items(self):
        def change(contract):
            contract["types"]["ToolCall"]["progress"] = "string"
            contract["types"]["quota"] = {"left": "int"}
            contract["events"]["quota.updated"] = "quota"
            contract["methods"]["session.fork"] = "turnParams"
            contract["capabilities"].append("fork")
            contract["values"]["partType"].append("image")
        self.edit("contract.json", change)
        self.rejects("ToolCall.progress 是新的", "quota 没有登记", "events.quota.updated 是新的", "methods.session.fork 是新的",
                     "capabilities.fork 是新的", "partType.image 是新的")

    def test_removed_items(self):
        self.edit("contract.json", lambda contract: contract["types"]["ToolCall"].pop("status"))
        self.rejects("ToolCall.status 已经不在协议清单里")

    def test_wired_needs_code(self):
        # 只在注释里提到不算。
        self.swift("AgentdTranscript.swift", 'call["exitCode"]', 'call["code"] // "exitCode"\n')
        self.swift("AgentdWire.swift", 'case "turn.steered":', 'case "turn.other":')
        self.rejects("ToolCall.exitCode 登记为已接", "events.turn.steered 登记为已接", "turn.other 不在协议清单里")

    def test_register_mistakes(self):
        def change(coverage):
            coverage["types"]["ToolCall"]["todo"]["plan"] = " "
            coverage["types"]["ToolCall"]["skip"]["status"] = "重复"
        self.edit("coverage.json", change)
        self.rejects("ToolCall.plan 没有写原因", "ToolCall.status 同时登记")

    def test_relay(self):
        self.swift("Remote/AgentdRelay.swift", '"planMode", "queue"', '"queue"')
        self.swift("Remote/AgentdRelay.swift", '"queue.remove": ["sessionId", "messageId"],', "")
        self.swift("Remote/AgentdRelay.swift", '"models.list": ["provider"]', '"models.list": ["provider", "all"]')
        self.rejects("turnParams.planMode 在 Mac 上接了", "queue.remove 在 Mac 上接了", "放行的 all 不在协议清单里")

    def test_compare_and_update(self):
        current = self.root / "scripts/agentd/contract.json"
        self.assertEqual(self.run_tool("--compare", current)[0], 0)
        newer = self.root / "newer.json"
        contract = json.loads(current.read_text(encoding="utf-8"))
        contract["types"]["ToolCall"]["progress"] = "string"
        newer.write_text(json.dumps(contract), encoding="utf-8")
        code, output = self.run_tool("--compare", newer)
        self.assertEqual(code, 1)
        self.assertIn("多了 types.ToolCall.progress", output)
        code, output = self.run_tool("--update", newer)
        self.assertEqual(code, 1)
        self.assertIn("ToolCall.progress 是新的", output)
        self.edit("coverage.json", lambda coverage: coverage["types"]["ToolCall"]["todo"].update(progress="进度"))
        self.assertEqual(self.run_tool()[0], 0)
        self.assertRegex(self.run_tool("--list")[1], re.compile("^ToolCall.progress\t进度$", re.MULTILINE))


if __name__ == "__main__":
    unittest.main()
