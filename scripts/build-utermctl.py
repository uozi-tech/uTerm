#!/usr/bin/env python3
"""Deterministically assemble scripts/utermctl from scripts/utermctl_src/*.py.

scripts/utermctl MUST remain a single standalone executable script at runtime:
- uTerm bundles and installs it directly into ~/.local/bin/utermctl;
- SkillDefinitionTests verifies exact byte parity between repo and app bundle;
- mothership_agent_rules_script() uses inspect.getsource() to ship helper
  functions to the remote Mac over SSH/RDMA.

Edit the modular sources in scripts/utermctl_src/ and run:
    python3 scripts/build-utermctl.py
CI / `make check-cli` runs `--check` to prevent drift between sources and output.
"""

import argparse
import os
import re
import stat
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent
SRC_DIR = ROOT / "utermctl_src"
OUTPUT = ROOT / "utermctl"
PART_RE = re.compile(r"^(\d{2})_.+\.py$")


def list_parts(src_dir: Path = SRC_DIR) -> list[Path]:
    py_files = sorted(p for p in src_dir.glob("*.py") if p.is_file())
    if not py_files:
        raise SystemExit(f"no source parts found in {src_dir}")
    seen_prefixes: dict[str, Path] = {}
    for p in py_files:
        m = PART_RE.match(p.name)
        if not m:
            raise SystemExit(
                f"unexpected module filename in {src_dir}: {p.name} (expected NN_name.py)"
            )
        prefix = m.group(1)
        if prefix in seen_prefixes:
            raise SystemExit(
                f"duplicate numeric prefix {prefix} in {src_dir}: "
                f"{seen_prefixes[prefix].name} and {p.name}"
            )
        seen_prefixes[prefix] = p
    return py_files


def assemble(src_dir: Path = SRC_DIR) -> str:
    chunks = []
    for part in list_parts(src_dir):
        text = part.read_text(encoding="utf-8")
        if not text.strip():
            continue
        chunks.append(text.rstrip("\n") + "\n")
    combined = "\n\n".join(chunks)
    # Fail fast if any part introduced a syntax error before touching scripts/utermctl.
    compile(combined, str(OUTPUT), "exec")
    return combined


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description="Assemble scripts/utermctl from scripts/utermctl_src/")
    parser.add_argument("--check", action="store_true",
                        help="Verify scripts/utermctl matches scripts/utermctl_src/ without writing")
    args = parser.parse_args(argv)

    expected = assemble()
    current = OUTPUT.read_text(encoding="utf-8") if OUTPUT.exists() else None

    if args.check:
        if current != expected:
            print(
                "ERROR: scripts/utermctl is out of sync with scripts/utermctl_src/.\n"
                "Run `python3 scripts/build-utermctl.py` (or `make build-utermctl`) to regenerate.",
                file=sys.stderr,
            )
            return 1
        mode = OUTPUT.stat().st_mode
        if not (mode & stat.S_IXUSR):
            print("ERROR: scripts/utermctl is missing executable bit (+x).", file=sys.stderr)
            return 1
        return 0

    if current == expected and OUTPUT.exists() and (OUTPUT.stat().st_mode & stat.S_IXUSR):
        return 0

    fd, tmp_path = tempfile.mkstemp(prefix=".utermctl.", dir=str(ROOT))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(expected)
        os.chmod(tmp_path, 0o755)
        os.replace(tmp_path, OUTPUT)
    except Exception:
        try:
            os.unlink(tmp_path)
        except OSError:
            pass
        raise
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
