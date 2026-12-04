#!/usr/bin/env python3
"""subset-strings：辅助进程的包里只留它自己用到的文案。

远控进程（uTermRemoteHost）与 uTermShellAgent.xpc 只用文案目录里的一小部分（3300 多条里的两百来条），
Xcode 却把整份 `Localizable.xcstrings` 按 18 种语言编进每个包，一份 7 MB 以上。这个脚本在它们的
Resources 阶段之后跑：按本 target 编译时吐出的 `.stringsdata`（代码里实际用到的键）从目录里取出子集，
用 `xcstringstool compile` 编好，换掉 Xcode 编出的那份全量。

每次构建都从目录和 `.stringsdata` 重新算，不读上一次的产物：Xcode 发现自己的产物被改过，下次构建会先把
全量拷回来，这里再换一次；辅助进程新用了一条目录里已有的文案时也靠这里补上。产物逐字节稳定（键排过序）。

用法：
  subset-strings.py --catalog <Localizable.xcstrings> --stringsdata-dir <Objects-normal> \\
      --resources <包的 Resources 目录> --work-dir <临时目录> [--binary]
"""

import argparse
import filecmp
import json
import plistlib
import shutil
import subprocess
import sys
from pathlib import Path
from typing import NoReturn

TABLE = "Localizable"
OUTPUT_NAMES = (f"{TABLE}.strings", f"{TABLE}.stringsdict")


def fail(message: str) -> NoReturn:
    print(f"error: subset-strings: {message}", file=sys.stderr)
    sys.exit(1)


def used_keys(directories: list[Path]) -> set[str]:
    """本 target 的代码里用到的键：编译器按 SWIFT_EMIT_LOC_STRINGS 给每个源文件吐一份 .stringsdata。"""
    keys: set[str] = set()
    for directory in directories:
        # 只有编译器从源文件抽出来的那些带 "source"；Xcode 另外生成的（App Shortcuts 元数据）不算。
        from_sources = 0
        for path in sorted(directory.rglob("*.stringsdata")):
            try:
                data = json.loads(path.read_text(encoding="utf-8"))
            except (OSError, ValueError) as error:
                fail(f"解析失败：{path}（{error}）")
            if str(data.get("source", "")).endswith(".swift"):
                from_sources += 1
            for entry in data.get("tables", {}).get(TABLE, []):
                if isinstance(entry.get("key"), str):
                    keys.add(entry["key"])
        if from_sources == 0:
            fail(
                f"{directory} 下没有源文件的 .stringsdata。这个 target 的 SWIFT_EMIT_LOC_STRINGS 要开着，"
                "否则算不出它用到哪些文案，包里会一条翻译都没有"
            )
    return keys


def languages(catalog: dict) -> set[str]:
    found = {catalog["sourceLanguage"]}
    for entry in catalog["strings"].values():
        found.update(entry.get("localizations", {}))
    return found


def compile_subset(catalog: dict, keys: set[str], work: Path, binary: bool) -> Path:
    subset = dict(catalog)
    subset["strings"] = {key: catalog["strings"][key] for key in sorted(keys)}
    shutil.rmtree(work, ignore_errors=True)
    output = work / "out"
    output.mkdir(parents=True)
    source = work / f"{TABLE}.xcstrings"
    source.write_text(json.dumps(subset, ensure_ascii=False), encoding="utf-8")
    # xcstringstool 写二进制 plist 时键的顺序每次不同；统一读回来按键排序重写，产物才逐字节稳定。
    command = ["xcrun", "xcstringstool", "compile", str(source), "--output-directory", str(output)]
    command += ["--serialization-format", "binary"]
    result = subprocess.run(command, capture_output=True, text=True)
    if result.returncode != 0:
        fail(f"xcstringstool compile 失败：{result.stderr.strip() or result.stdout.strip()}")
    for path in output.rglob(f"{TABLE}.strings*"):
        write_plist(path, plistlib.loads(path.read_bytes()), binary)
    return output


def write_plist(path: Path, value: dict, binary: bool) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("wb") as handle:
        plistlib.dump(value, handle, fmt=plistlib.FMT_BINARY if binary else plistlib.FMT_XML, sort_keys=True)


def install(output: Path, resources: Path, all_languages: set[str], binary: bool) -> int:
    """把编好的子集放进包里，返回动过的文件数。"""
    changed = 0
    for language in sorted(all_languages):
        compiled = output / f"{language}.lproj"
        destination = resources / f"{language}.lproj"
        destination.mkdir(parents=True, exist_ok=True)
        # 每种语言都留一份 Localizable.strings（哪怕是空的）：.lproj 没了或空了，系统就认为包不支持这种语言，
        # 改用别的语言（简体中文的用户会看到繁体或英文）。
        strings = compiled / OUTPUT_NAMES[0]
        if not strings.exists():
            write_plist(strings, {}, binary)
        for name in OUTPUT_NAMES:
            source, target = compiled / name, destination / name
            if source.exists():
                if not (target.exists() and filecmp.cmp(source, target, shallow=False)):
                    shutil.copyfile(source, target)
                    changed += 1
            elif target.exists():
                target.unlink()
                changed += 1
    return changed


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--catalog", required=True, type=Path)
    parser.add_argument("--stringsdata-dir", required=True, type=Path, action="append")
    parser.add_argument("--resources", required=True, type=Path)
    parser.add_argument("--work-dir", required=True, type=Path)
    parser.add_argument("--binary", action="store_true", help="编成二进制 plist（STRINGS_FILE_OUTPUT_ENCODING = binary）")
    options = parser.parse_args()

    try:
        catalog = json.loads(options.catalog.read_text(encoding="utf-8"))
    except (OSError, ValueError) as error:
        fail(f"读不了目录 {options.catalog}（{error}）")
    if not options.resources.is_dir():
        fail(f"{options.resources} 不是目录")

    used = used_keys(options.stringsdata_dir)
    known = used & catalog["strings"].keys()
    # 代码里有、目录里还没有的键：刚写的文案，还没 `make sync-strings`。主程序里它同样没有翻译，这里不拦构建。
    for key in sorted(used - known):
        print(f"warning: subset-strings: 文案目录里没有「{key}」，先 make sync-strings 再翻译", file=sys.stderr)

    output = compile_subset(catalog, known, options.work_dir, options.binary)
    changed = install(output, options.resources, languages(catalog), options.binary)
    print(
        f"subset-strings: {options.resources.parent.parent.name} 留 {len(known)} / {len(catalog['strings'])} 条文案"
        f"（{'更新' if changed else '无变化'}）"
    )


if __name__ == "__main__":
    main()
