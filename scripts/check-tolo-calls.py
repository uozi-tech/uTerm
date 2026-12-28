#!/usr/bin/env python3
"""界面能请 uTerm 做的事，四处要一致：界面的代码、embed/calls.json、编出来的权限清单、uTerm 的实现。
少一处，引擎就悄悄拒绝，按钮点了没反应（2026-12-28 的 2379 就是这样）。scripts/build-tolo-ui.sh 每次都查。

  scripts/check-tolo-calls.py <tolo 源码目录> <编好的 capabilities.json>
"""
import json, pathlib, re, sys

tolo, built = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
here = pathlib.Path(__file__).resolve().parent.parent
asked = set()
for file in (tolo / "client/src").rglob("*.ts*"):
    asked |= set(re.findall(r"(?:callApp|(?:embeddingApp|\bapp)\??\.(?:call|post)(?:<[^>]*>)?)\(\s*'(\w+)'", file.read_text()))
declared = set(json.loads((tolo / "client/embed/calls.json").read_text()))
allowed = set(json.loads(built.read_text()).get("host", []))
extension, app = (here / "ToloUI/ToloUI.swift").read_text(), (here / "uTerm/Features/Tolo/ToloAppCalls.swift").read_text()
answered = set(re.findall(r'if name == "(\w+)"', extension)) | set(re.findall(r'case "(\w+)"', app.split("static func perform", 1)[1].split("\n    }\n", 1)[0]))

lists = {"界面会用的": asked, "calls.json": declared, "权限清单": allowed, "uTerm 实现的": answered}
bad = [f"{name} 不在「{where}」里" for name in sorted(set().union(*lists.values())) for where, names in lists.items() if name not in names]
if bad:
    sys.exit("界面和 uTerm 对不上，按钮会点了没反应：\n  " + "\n  ".join(bad))
print("界面能请 uTerm 做的 %d 件事都对得上：%s" % (len(asked), "、".join(sorted(asked))))
