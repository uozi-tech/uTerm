#!/usr/bin/env python3
"""列出内嵌 Tolo 用到的第三方组件和许可原文，写到 build/tolo/THIRD_PARTY_LICENSES.txt（build-tolo.sh 会调用）。

  scripts/tolo-licenses.py <tolo 源码目录> <build/tolo> [执行程序 agentd]

从产物倒推，不靠手抄：Go 模块读程序里的构建信息，网页读 node_modules 的依赖关系，界面读 Cargo.lock，
连接器里带的 Cursor 程序包直接拆开看。有一个找不到许可原文就停下，由人补。
"""
import io, json, os, re, subprocess, sys, tarfile, zlib

NAME = re.compile(r"(?i)^(licen[cs]e|copying|notice|copyright|unlicense)")
# 包里没有许可文件的，写明从哪里核对过。
KNOWN = {}


def files(directory):
    return [(n, open(os.path.join(directory, n), errors="replace").read().strip())
            for n in sorted(os.listdir(directory)) if NAME.match(n) and os.path.isfile(os.path.join(directory, n))]


def go_modules(binary):
    out = subprocess.run(["go", "version", "-m", binary], capture_output=True, text=True, check=True).stdout
    return {tuple(line.split()[1:3]) for line in out.splitlines() if line.split()[:1] == ["dep"]}


def go_licenses(source, binaries):
    env = dict(os.environ, GOWORK="off")
    cache = subprocess.run(["go", "env", "GOMODCACHE"], capture_output=True, text=True, check=True).stdout.strip()
    escape = lambda s: re.sub("[A-Z]", lambda m: "!" + m[0].lower(), s)
    for name, version in sorted(set().union(*map(go_modules, binaries))):
        directory = f"{cache}/{escape(name)}@{escape(version)}"
        if not os.path.isdir(directory):
            subprocess.run(["go", "mod", "download", f"{name}@{version}"], cwd=source, env=env, check=True)
        yield "Go", name, version, None, files(directory)


def node_licenses(root, names):
    """从 names 出发沿 dependencies 走，和 Node 找包的办法一样。"""
    seen, queue = {}, [(root, n) for n in names]
    while queue:
        base, name = queue.pop()
        directory = base
        while not os.path.isfile(f"{directory}/node_modules/{name}/package.json"):
            if directory == root or len(directory) <= len(root):
                directory = None
                break
            directory = os.path.dirname(directory)
        if directory is None:
            continue  # 可选依赖，这台机器上没装，也就没进产物
        directory = f"{directory}/node_modules/{name}"
        if directory in seen:
            continue
        package = json.load(open(f"{directory}/package.json"))
        seen[directory] = package
        queue += [(directory, n) for n in package.get("dependencies", {})]
    for directory, package in sorted(seen.items(), key=lambda x: x[1]["name"]):
        yield "npm", package["name"], package.get("version", ""), license_name(package), files(directory)


def license_name(package):
    value = package.get("license") or package.get("licenses")
    if isinstance(value, dict): value = value.get("type")
    if isinstance(value, list): value = " / ".join(x.get("type", "") if isinstance(x, dict) else str(x) for x in value)
    return value


def cargo_licenses(directory):
    out = subprocess.run(["cargo", "metadata", "--format-version", "1", "--locked", "--offline", "--filter-platform", "aarch64-apple-darwin"],
                         cwd=directory, capture_output=True, text=True, check=True).stdout
    for package in sorted(json.loads(out)["packages"], key=lambda p: p["name"]):
        if package["source"]:
            yield "Rust", package["name"], package["version"], package["license"], files(os.path.dirname(package["manifest_path"]))


def cursor_licenses(connector):
    """连接器里嵌着一个 tgz（Cursor 的程序包）。"""
    data = open(connector, "rb").read()
    for match in re.finditer(b"\x1f\x8b\x08", data):
        try:
            if b"package.json" not in zlib.decompressobj(31).decompress(data[match.start():match.start() + 65536], 600): continue
        except zlib.error:
            continue
        raw = zlib.decompressobj(31).decompress(data[match.start():])
        packages, texts = {}, {}
        for member in tarfile.open(fileobj=io.BytesIO(raw)):
            directory, _, name = member.name.rpartition("/")
            if not member.isfile() or not re.search(r"node_modules/(@[^/]+/)?[^/]+$", directory): continue
            if name == "package.json": packages[directory] = json.load(tar_open(raw, member))
            elif NAME.match(name): texts.setdefault(directory, []).append((name, tar_open(raw, member).read().decode(errors="replace").strip()))
        for directory, package in sorted(packages.items(), key=lambda x: x[1]["name"]):
            yield "npm", package["name"], package.get("version", ""), license_name(package), texts.get(directory, [])
        return
    raise SystemExit("tolo-licenses: 连接器里没找到 Cursor 的程序包，核对一下是不是换了打包办法")


def tar_open(raw, member):
    return io.BytesIO(raw[member.offset_data:member.offset_data + member.size])


def main(source, output, *more):
    connector = f"{output}/connectors/tolo-connect-darwin-arm64"
    root = json.load(open(f"{source}/package.json"))
    claude = json.load(open(f"{source}/tools/claude-sdk/package.json"))
    items = [*go_licenses(source, [f"{output}/tolo-server", connector, *more]),
             *node_licenses(source, root["dependencies"]),
             *node_licenses(f"{source}/tools/claude-sdk", claude["dependencies"]),
             *cursor_licenses(connector),
             *cargo_licenses(f"{source}/client/embed")]
    unique = {(k, n, v): (l, t) for k, n, v, l, t in items}
    missing = [f"{k} {n} {v} ({l})" for (k, n, v), (l, t) in unique.items() if not t and not l and (k, n) not in KNOWN]
    if missing: raise SystemExit("tolo-licenses: 找不到许可说明：\n  " + "\n  ".join(missing))
    texts = {}
    with open(f"{output}/THIRD_PARTY_LICENSES.txt", "w") as f:
        f.write("Third-party components in the bundled Tolo / 内嵌的 Tolo 用到的第三方组件\n\n")
        for (kind, name, version), (license, found) in sorted(unique.items()):
            f.write(f"{kind}  {name} {version}" + (f"  {license}" if license else "") + "\n")
            for file, text in found: texts.setdefault(text, []).append(f"{name} {version} ({file})")
        for text, owners in texts.items():
            f.write("\n" + "=" * 78 + "\n" + "\n".join(owners) + "\n" + "-" * 78 + "\n" + text + "\n")
    print(f"tolo-licenses: {len(unique)} 个组件，{len(texts)} 份原文")
    for (kind, name, version), (license, found) in sorted(unique.items()):
        blob = " ".join([license or "", *(t for _, t in found)])
        if re.search(r"All rights reserved\. Use is subject|SEE LICENSE IN|AGPL|GNU (AFFERO |LESSER )?GENERAL PUBLIC|\bL?GPL|Eclipse Public|EPL-|UNLICENSED", blob):
            print(f"  要人看：{kind} {name} {version}  {license or ''}")
        elif not found:
            print(f"  只有许可名，没有原文：{kind} {name} {version}  {license}")


if __name__ == "__main__":
    if len(sys.argv) < 3: raise SystemExit(__doc__)
    main(*sys.argv[1:])
