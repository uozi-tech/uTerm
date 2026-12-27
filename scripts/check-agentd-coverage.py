#!/usr/bin/env python3
"""核对 `agentd` 给的每一项 App 接没接：没登记的、登记了却没接的都报错。

`agentd` 加了事件或字段，App 不认识也不会出错，只是用户看不到。所以两份文件一起放在 scripts/agentd/：
  contract.json  协议清单，`agentd contract` 的输出，不手改；
  coverage.json  登记表，清单里每一项归一类：
                   wired  已接，源码里要找得到；
                   todo   还没接，写明用户少了什么；
                   skip   不接，写明原因。整个类型都不接时直接写 "skip": "原因"。
                 relay 是经 Mac 转发给远控设备的那一层（AgentdRelay.methods）：另有一份放行名单，漏了设备上就没有。

用法：
    scripts/check-agentd-coverage.py                          # 核对（make check-agentd）
    scripts/check-agentd-coverage.py --list                   # 列出还没接的
    scripts/check-agentd-coverage.py --compare <清单>         # 和一份 agentd 的清单比，不一样就报错（build-agentd.sh 用）
    scripts/check-agentd-coverage.py --update <清单>          # 换成这份清单，再列出要登记的

查不了的：工具名称和审批内容由各个编码工具自己定，清单里没有；「已接」只看源码里有没有用到这个名字，画得对不对靠测试。
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

FEATURE = "uTerm/Features/AgentSession"
GROUPS = ("wired", "todo", "skip")
# 只在 App 和转发之间用、`agentd` 不认识的参数（写的是源码里的名字）。
RELAY_ONLY = {"AgentSessionUse.ignoresSuspicion"}


class Checker:
    def __init__(self, root: Path, contract: dict, coverage: dict):
        self.root, self.contract, self.coverage = root, contract, coverage
        self.errors: list[str] = []
        self.texts: dict[str, str] = {}

    def source(self, name: str) -> str:
        """登记表里的文件名：先在 AgentSession 里找，再找 Bots。"""
        if name not in self.texts:
            paths = [self.root / FEATURE / name, self.root / "uTerm/Features/Bots" / name]
            path = next((path for path in paths if path.is_file()), None)
            if path is None:
                self.errors.append(f"登记表里的 {name} 不存在")
            self.texts[name] = without_comments(path.read_text(encoding="utf-8")) if path else ""
        return self.texts[name]

    def group(self, where: str, known: list[str], entry: dict | None, uses) -> None:
        """一组项目：每一项恰好登记一次，「已接」的确实用到了。"""
        if entry is None:
            self.errors.append(f"{where} 没有登记")
            return
        if isinstance(entry.get("skip"), str):
            if not entry["skip"].strip() or "wired" in entry or "todo" in entry:
                self.errors.append(f"{where} 整个不接时只写原因")
            return
        seen: dict[str, str] = {}
        for kind in GROUPS:
            for item in entry.get(kind, []):
                if item in seen:
                    self.errors.append(f"{where}.{item} 同时登记在 {seen[item]} 和 {kind}")
                seen[item] = kind
                if item not in known:
                    self.errors.append(f"{where}.{item} 已经不在协议清单里，从登记表删掉")
                elif kind == "wired" and not uses(item):
                    self.errors.append(f"{where}.{item} 登记为已接，但源码里没有用到")
                elif kind != "wired" and not entry[kind][item].strip():
                    self.errors.append(f"{where}.{item} 没有写原因")
        for item in known:
            if item not in seen:
                self.errors.append(f"{where}.{item} 是新的，还没有登记")

    def quoted(self, entry: dict | None):
        files = (entry or {}).get("in", [])
        return lambda item: any(f'"{item}"' in self.source(name) for name in files)

    def named(self, entry: dict | None):
        """枚举的取值可以不带引号：`case completed, failed`。"""
        files, quoted = (entry or {}).get("in", []), self.quoted(entry)
        return lambda item: quoted(item) or any(
            re.search(rf"^\s*case [^:=\n]*\b{re.escape(item)}\b", self.source(name), re.MULTILINE) for name in files)

    def check(self) -> list[str]:
        for part, use in (("types", self.quoted), ("values", self.named)):
            entries = self.coverage.get(part, {})
            for name, items in self.contract[part].items():
                self.group(name, list(items), entries.get(name), use(entries.get(name)))
            for name in entries.keys() - self.contract[part].keys():
                self.errors.append(f"{name} 已经不在协议清单里，从登记表删掉")
        everything = "\n".join(without_comments(path.read_text(encoding="utf-8"))
                               for path in sorted((self.root / FEATURE).rglob("*.swift")))
        decoder = re.search(r"func event\(_ type: String.*?\n        \}\n", self.source("AgentdWire.swift"), re.DOTALL)
        handled = set(re.findall(r'"([a-zA-Z.]+)"', "\n".join(
            re.findall(r"^            case (.*):$", decoder.group(0), re.MULTILINE)))) if decoder else set()
        if not decoder:
            self.errors.append("AgentdWire.swift 里找不到 event(_ type:)，解析的写法变了，这个脚本要跟着改")
        requested = set(re.findall(r'"((?:' + "|".join(sorted({name.split(".")[0] for name in self.contract["methods"]}))
                                   + r')\.[a-zA-Z]+)"', without_relay(everything)))
        # response 是答复，不算事件。
        self.group("events", sorted(self.contract["events"]), self.coverage.get("events"), handled.__contains__)
        self.group("methods", sorted(self.contract["methods"]), self.coverage.get("methods"), requested.__contains__)
        self.group("capabilities", self.contract["capabilities"], self.coverage.get("capabilities"),
                   lambda item: f'"{item}"' in everything or item in self.contract["values"].get("provider", []))
        for name in sorted(handled - self.contract["events"].keys() - {"response"}):
            self.errors.append(f"AgentdWire 解析的 {name} 不在协议清单里")
        self.relay()
        return self.errors

    def relay(self) -> None:
        table = re.search(r"static let methods: \[String: Set<String>\] = \[(.*?)\n    \]", self.source("Remote/AgentdRelay.swift"), re.DOTALL)
        if not table:
            self.errors.append("AgentdRelay.swift 里找不到 methods，写法变了，这个脚本要跟着改")
            return
        passed = {name: {quoted or bare for quoted, bare in re.findall(r'"([^"]+)"|([A-Z][\w.]+)', params)}
                  for name, params in re.findall(r'"([^"]+)": \[([^\]]*)\]', table.group(1))}
        methods, types = self.contract["methods"], self.contract["types"]
        register = self.coverage.get("relay", {})
        allowed: dict[str, set[str]] = {}
        for name, params in passed.items():
            if name not in methods:
                self.errors.append(f"AgentdRelay 放行的 {name} 不在协议清单里")
                continue
            kind = methods[name]
            allowed.setdefault(kind, set()).update(params)
            for param in sorted(params - types.get(kind, {}).keys() - RELAY_ONLY):
                self.errors.append(f"AgentdRelay 给 {name} 放行的 {param} 不在协议清单里")
        # App 自己用的，设备上也要有；没有的写明原因。
        wanted = self.coverage.get("methods", {}).get("wired", [])
        self.exempt("relay.methods", [name for name in wanted if name not in passed], register.get("methods", {}))
        missing = [f"{kind}.{param}" for kind, params in allowed.items() if kind
                   for param in self.coverage.get("types", {}).get(kind, {}).get("wired", []) if param not in params]
        self.exempt("relay.params", missing, register.get("params", {}))

    def exempt(self, where: str, missing: list[str], entry: dict) -> None:
        reasons = {**entry.get("todo", {}), **entry.get("skip", {})}
        for item in missing:
            if not reasons.get(item, "").strip():
                self.errors.append(f"{item} 在 Mac 上接了，但 AgentdRelay 不放行，手机上没有。放行它，或在 {where} 里写明原因")
        for item in reasons.keys() - set(missing):
            self.errors.append(f"{where}.{item} 已经放行或不再用到，从登记表删掉")


def without_comments(text: str) -> str:
    """去掉整行的和行尾的注释，免得只在注释里提到也算接了。"""
    return re.sub(r"(?m)(^|\s)//.*$", "", text)


def without_relay(text: str) -> str:
    return re.sub(r"static let methods: \[String: Set<String>\] = \[.*?\n    \]", "", text, flags=re.DOTALL)


def todo(coverage: dict) -> list[tuple[str, str]]:
    found = []
    for part in ("types", "values"):
        for name, entry in coverage.get(part, {}).items():
            found += [(f"{name}.{item}", note) for item, note in entry.get("todo", {}).items()]
    for name in ("events", "methods", "capabilities"):
        found += list(coverage.get(name, {}).get("todo", {}).items())
    for name, entry in coverage.get("relay", {}).items():
        found += [(f"relay.{item}", note) for item, note in entry.get("todo", {}).items()]
    return found


def difference(old: dict, new: dict) -> list[str]:
    def flat(value, path=""):
        if isinstance(value, dict):
            for key, inner in value.items():
                yield from flat(inner, f"{path}.{key}" if path else key)
        elif isinstance(value, list):
            for item in value:
                yield f"{path}.{item}"
        else:
            yield f"{path} = {value}"
    before, after = set(flat(old)), set(flat(new))
    return [f"  少了 {item}" for item in sorted(before - after)] + [f"  多了 {item}" for item in sorted(after - before)]


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent)
    action = parser.add_mutually_exclusive_group()
    action.add_argument("--list", action="store_true")
    action.add_argument("--compare", type=Path)
    action.add_argument("--update", type=Path)
    options = parser.parse_args()
    folder = options.root / "scripts/agentd"
    contract = json.loads((folder / "contract.json").read_text(encoding="utf-8"))
    coverage = json.loads((folder / "coverage.json").read_text(encoding="utf-8"))
    if options.list:
        for item, note in todo(coverage):
            print(f"{item}\t{note}")
        return 0
    if options.compare:
        changes = difference(contract, json.loads(options.compare.read_text(encoding="utf-8")))
        if changes:
            print("这一份 agentd 的协议和 scripts/agentd/contract.json 不一样：", *changes, sep="\n", file=sys.stderr)
            print(f"换成它的清单，再登记变化的每一项：\n  scripts/check-agentd-coverage.py --update {options.compare}", file=sys.stderr)
            return 1
    if options.update:
        text = options.update.read_text(encoding="utf-8")
        contract = json.loads(text)
        (folder / "contract.json").write_text(text, encoding="utf-8")
    errors = Checker(options.root, contract, coverage).check()
    if errors:
        print("agentd 的能力没有登记清楚（scripts/agentd/coverage.json，写法见 docs/agent-session.md 的「能力登记」）：", file=sys.stderr)
        print(*(f"  {error}" for error in errors), sep="\n", file=sys.stderr)
        return 1
    print(f"agentd 的能力都登记了，还没接的 {len(todo(coverage))} 项（--list 列出）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
