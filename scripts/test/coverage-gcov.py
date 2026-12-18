#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
"""Line coverage of host code as lcov, from a build tree that was configured
with -DXIO_USE_CODE_COVERAGE=ON and whose tests have run.

  scripts/test/coverage-gcov.py --build build-coverage --lcov unit.lcov
                                [--table unit.txt] [--root DIR]
                                [--only PREFIX ...] [--llvm-cov TOOL]
  scripts/test/coverage-gcov.py --self-test

The build leaves a .gcno file beside every object, which lists the lines
of its source that have code, and each program that runs adds its counts
to a .gcda file beside that. This reads every pair through `llvm-cov gcov`
and adds them up by source line: a header's line is in every source that
includes it. An object no test ran has no .gcda, and its lines count as
not run, which is what makes this a figure of the whole build and not
only of what the tests touched.

--build     the build tree. Third-party code (_deps) and the examples the
            integration tests build (_install_test_builds) are left out.
--root      the checkout the paths are written relative to
            (default: the one this script is in)
--only      keep the files under this path of the checkout; may be
            repeated (default: src/)
--lcov      where to write the lcov: SF, DA, LF, LH records
--table     where to write a table by file
--llvm-cov  the llvm-cov to use. It has to read what the compiler wrote,
            so the default is the first of these that does: the one of
            $ROCM_PATH (default /opt/rocm), those of /usr/lib/llvm-*,
            newest first, and the one on PATH.
--self-test checks the reading of gcov's output against text made up here
"""

import argparse
import glob
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

SKIP_DIRS = ("_deps", "_install_test_builds")


def die(msg):
    print(f"coverage-gcov: {msg}", file=sys.stderr)
    sys.exit(1)


def parse_gcov(text):
    """{source: {line: count}} from the output of `llvm-cov gcov -t`, which
    is every source of one object in turn, a line of it to a line of
    output: `count:line:text`. The count is `-` where the line has no
    code and `#####` or `=====` where it has code that did not run; line
    0 is for what gcov says about the file, its name first."""
    out, lines = {}, None
    for raw in text.splitlines():
        parts = raw.split(":", 2)
        if len(parts) < 3:
            continue
        count, number = parts[0].strip(), parts[1].strip()
        if number == "0":
            if parts[2].startswith("Source:"):
                lines = out.setdefault(parts[2][len("Source:"):], {})
            continue
        if lines is None or count == "-" or not number.isdigit():
            continue
        digits = re.match(r"\d+", count)
        lines[int(number)] = lines.get(int(number), 0) + (
            int(digits.group()) if digits else 0)
    return out


def run_gcov(tool, gcno):
    """The output of llvm-cov gcov for one object, or None if the tool
    cannot read it. It is run where the object is, since that is where it
    looks for the .gcda."""
    try:
        p = subprocess.run([tool, "gcov", "-t", gcno.name], cwd=gcno.parent,
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                           text=True, errors="replace")
    except OSError:
        return None
    if p.returncode or ":Source:" not in p.stdout:
        return None
    return p.stdout


def candidates(given):
    if given:
        return [given]
    found = [os.path.join(os.environ.get("ROCM_PATH", "/opt/rocm"),
                          "llvm/bin/llvm-cov")]

    def version(path):
        m = re.search(r"llvm-(\d+)", path)
        return int(m.group(1)) if m else 0
    found += sorted(glob.glob("/usr/lib/llvm-*/bin/llvm-cov"), key=version,
                    reverse=True)
    if shutil.which("llvm-cov"):
        found.append(shutil.which("llvm-cov"))
    return found


def objects(build):
    """(the .gcno files of the build, how many of them have a .gcda)."""
    gcnos = sorted(p for p in build.rglob("*.gcno")
                   if not any(part in SKIP_DIRS for part in p.parts))
    return gcnos, sum(1 for p in gcnos if p.with_suffix(".gcda").exists())


def collect(build, root, only, given):
    """({file: {line: count}} for the files under `only`, the tool used,
    the number of objects, the number of them a test ran)."""
    gcnos, ran = objects(build)
    if not gcnos:
        die(f"no .gcno under {build}: was it built with "
            "-DXIO_USE_CODE_COVERAGE=ON?")
    if not ran:
        die(f"no .gcda under {build}: the tests left no counts")
    # Try a tool on an object that has counts, so that it is known to read
    # both files.
    probe = next(p for p in gcnos if p.with_suffix(".gcda").exists())
    tried = candidates(given)
    tool = next((t for t in tried if run_gcov(t, probe)), None)
    if not tool:
        die("no llvm-cov that reads what the compiler wrote (tried: "
            f"{', '.join(tried)})")
    lines = {}
    for gcno in gcnos:
        text = run_gcov(tool, gcno)
        if text is None:
            die(f"{tool} cannot read {gcno}")
        for source, counts in parse_gcov(text).items():
            path = source if os.path.isabs(source) else \
                os.path.join(gcno.parent, source)
            name = os.path.relpath(os.path.realpath(path), root)
            if not any(name.startswith(prefix) for prefix in only):
                continue
            per_file = lines.setdefault(name, {})
            for number, count in counts.items():
                per_file[number] = per_file.get(number, 0) + count
    return lines, tool, len(gcnos), ran


def write_lcov(lines, path):
    with open(path, "w") as f:
        for name in sorted(lines):
            per_file = lines[name]
            f.write(f"TN:\nSF:{name}\n")
            for number in sorted(per_file):
                f.write(f"DA:{number},{per_file[number]}\n")
            f.write(f"LF:{len(per_file)}\n"
                    f"LH:{sum(1 for c in per_file.values() if c)}\n"
                    "end_of_record\n")


def table(lines):
    rows = [(name, len(per_file), sum(1 for c in per_file.values() if c))
            for name, per_file in sorted(lines.items())]
    width = max([len(r[0]) for r in rows] + [5])
    out = [f"{'File':{width}}  {'Lines':>7}  {'Run':>7}  {'%':>6}"]
    for name, total, hit in rows + [
            ("TOTAL", sum(r[1] for r in rows), sum(r[2] for r in rows))]:
        pct = 100.0 * hit / total if total else 0.0
        out.append(f"{name:{width}}  {total:7}  {hit:7}  {pct:6.1f}")
    return "\n".join(out) + "\n"


def self_test():
    text = "\n".join([
        "        -:    0:Source:/w/src/a.cpp",
        "        -:    0:Graph:a.gcno",
        "        -:    1:// a comment: with a colon",
        "        3:    2:int f(int x) {",
        "       2*:    3:  return x ? 1 : 2;",
        "    #####:    4:  dead();",
        "    =====:    5:  thrown();",
        "        -:    0:Source:/w/src/a.h",
        "        1:    7:inline int g() { return 1; }",
        "        -:    0:Source:/w/src/a.cpp",
        "        4:    2:int f(int x) {",
        "    1234*:    9:}", ""])
    got = parse_gcov(text)
    assert got == {"/w/src/a.cpp": {2: 7, 3: 2, 4: 0, 5: 0, 9: 1234},
                   "/w/src/a.h": {7: 1}}, got
    assert parse_gcov("no colons here\n   -:  1:before any source\n") == {}
    rows = table({"src/a.cpp": {1: 0, 2: 5}, "src/b.h": {4: 1}})
    assert rows.splitlines()[1].split() == ["src/a.cpp", "2", "1", "50.0"]
    assert rows.splitlines()[-1].split() == ["TOTAL", "3", "2", "66.7"]
    print("coverage-gcov: self-test passed")


def main():
    p = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    p.add_argument("--build", metavar="DIR")
    p.add_argument("--root", metavar="DIR",
                   default=str(Path(__file__).resolve().parents[2]))
    p.add_argument("--only", action="append", metavar="PREFIX")
    p.add_argument("--lcov", metavar="FILE")
    p.add_argument("--table", metavar="FILE")
    p.add_argument("--llvm-cov", metavar="TOOL")
    p.add_argument("--self-test", action="store_true")
    a = p.parse_args()
    if a.self_test:
        self_test()
        return 0
    if not a.build or not a.lcov:
        p.error("give --build and --lcov")
    build = Path(a.build).resolve()
    if not build.is_dir():
        die(f"{a.build} is not a directory")
    lines, tool, count, ran = collect(
        build, os.path.realpath(a.root), a.only or ["src/"], a.llvm_cov)
    if not lines:
        die(f"no source under {', '.join(a.only or ['src/'])} in {build}")
    write_lcov(lines, a.lcov)
    text = table(lines)
    if a.table:
        Path(a.table).write_text(text)
    print(f"coverage-gcov: {count} objects, {ran} of them run, read with "
          f"{tool}")
    print(text.splitlines()[-1])
    return 0


if __name__ == "__main__":
    sys.exit(main())
