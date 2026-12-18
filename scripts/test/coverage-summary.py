#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
"""Merge lcov files into the coverage figures of the library.

  scripts/test/coverage-summary.py \\
      --host build-coverage/coverage/unit.lcov \\
      --host-hits build-micro/results/coverage/host.lcov \\
      --gpu build-micro/results/coverage/gpu.lcov \\
      [--min-host PCT] [--min-gpu PCT]
      [--markdown FILE] [--badges DIR] [--json FILE]

--host       lcov of host code from scripts/test/coverage-gcov.py: the
             tests that need no hardware (scripts/test/coverage-unit.sh)
             and each lane of the VM tests write one. These say which
             lines there are. A line is covered when any file says it ran.
--host-hits  lcov of host code that was measured another way, as the
             micro tests' is (tests/micro): by clang's source-based
             coverage, which counts more of a function's lines as lines.
             A line of it counts only where a --host file has that line,
             as one that ran; so it adds to what is covered and not to
             what there is to cover.
--gpu        lcov of device code, from tests/micro/rocjitsu/gpu-line-cov.py:
             the micro tests write one, and so does each lane of the VM
             tests that runs kernels.

Only files under --only (default: src/) count: the tests' own code is not
the library's. Of those, the paths listed in --exclude-from (default:
coverage-exclude.txt beside this script) are left out, which is code no
test without its hardware can run; --all counts them too.

The two figures are not alike. Host code is every line with code in an
object of a coverage build, run or not. Device code is every line a kernel
has in its line table, for the kernels of the programs that were measured:
a __device__ function that none of them uses has no code, and so is
absent rather than uncovered.

--min-host  fail when the host figure is below this percentage
--min-gpu   the same for the device figure. A floor is set a little under
            what is measured, so that the figure cannot slide; raise it as
            tests are added. Nothing is written to --badges when a floor
            is not met, so a badge keeps the last figure that met it.
--markdown  the figures as tables, by directory
--badges    a shields.io endpoint file for each figure there is:
            coverage.json and coverage-gpu.json
--json      the figures as numbers
--self-test checks this script against lcov it makes up
"""

import argparse
import json
import sys
import tempfile
from pathlib import Path


def read_exclusions(path):
    """The paths a file of exclusions lists: one to a line, with # comments
    and blank lines between them."""
    out = []
    for raw in Path(path).read_text().splitlines():
        entry = raw.split("#", 1)[0].strip()
        if entry:
            out.append(entry)
    return out


def read_lcov(path, strip, only, lines, exclude=()):
    """Add the DA records of an lcov file to lines: {file: {line: count}},
    for the files under `only`, and under none of `exclude`, once a prefix
    of `strip` is taken off."""
    name = None
    for raw in Path(path).read_text().splitlines():
        if raw.startswith("SF:"):
            name = raw[3:]
            for prefix in strip:
                if name.startswith(prefix):
                    name = name[len(prefix):]
                    break
            if not name.startswith(only) or \
                    any(name.startswith(prefix) for prefix in exclude):
                name = None
        elif raw.startswith("DA:") and name is not None:
            line, count = raw[3:].split(",")[:2]
            per_file = lines.setdefault(name, {})
            per_file[int(line)] = per_file.get(int(line), 0) + int(count)
        elif raw == "end_of_record":
            name = None


def group_of(name):
    """src/endpoints/<endpoint> for an endpoint's file, else the first two
    parts of the path."""
    parts = name.split("/")
    depth = 3 if parts[:2] == ["src", "endpoints"] else 2
    return "/".join(parts[:min(depth, len(parts) - 1)]) or parts[0]


def figures(lines):
    """{"lines", "covered", "groups": {group: [lines, covered]}}."""
    groups = {}
    for name, per_file in lines.items():
        g = groups.setdefault(group_of(name), [0, 0])
        g[0] += len(per_file)
        g[1] += sum(1 for count in per_file.values() if count > 0)
    return {"lines": sum(g[0] for g in groups.values()),
            "covered": sum(g[1] for g in groups.values()),
            "groups": dict(sorted(groups.items()))}


def percent(fig):
    return 100.0 * fig["covered"] / fig["lines"] if fig["lines"] else 0.0


def colour(pct):
    for least, name in ((90, "brightgreen"), (80, "green"),
                        (70, "yellowgreen"), (60, "yellow"), (50, "orange")):
        if pct >= least:
            return name
    return "red"


# The labels of the two README badges.
HOST_LABEL = "Host Code Cov."
GPU_LABEL = "GPU Code Cov."


def badge(label, message, pct):
    return {"schemaVersion": 1, "label": label, "message": message,
            "color": colour(pct)}


def table(fig):
    md = ["| | lines | covered | % |", "|---|---|---|---|"]
    for group, (total, hit) in fig["groups"].items():
        md.append(f"| `{group}` | {total} | {hit} | "
                  f"{100.0 * hit / total:.1f} |")
    md.append(f"| Total | {fig['lines']} | {fig['covered']} | "
              f"{percent(fig):.1f} |")
    return md


def markdown(host, gpu, only, exclude=()):
    md = ["## Code coverage", ""]
    if exclude:
        md += ["Left out, as code no test without its hardware can run: "
               + ", ".join(f"`{prefix}`" for prefix in exclude) + ".", ""]
    if host:
        md += [f"### Host code of `{only}`: {percent(host):.1f}%", "",
               "Lines with code in an object of a coverage build, and "
               "those a test ran.", ""]
        md += table(host) + [""]
    if gpu:
        md += [f"### Device code of `{only}`: {percent(gpu):.1f}% "
               f"of {gpu['lines']} lines", "",
               "Lines the kernels of the measured programs have in their "
               "line tables, and those that ran on the emulated GPU. A "
               "`__device__` function none of those kernels uses is not "
               "counted.", ""]
        md += table(gpu) + [""]
    return "\n".join(md)


def below_floor(name, fig, floor):
    """The message for a figure under its floor, or None."""
    if floor is None or fig is None or percent(fig) >= floor:
        return None
    return (f"{name} coverage of {fig['covered']} of {fig['lines']} lines "
            f"is {percent(fig):.1f}%, below the floor of {floor:g}%")


def summarize(host_files, gpu_files, strip, only, hits_files=(),
              exclude=()):
    out = []
    for files in (host_files, gpu_files):
        lines = {}
        for path in files:
            read_lcov(path, strip, only, lines, exclude)
        if files is host_files:
            # Hits only: on the lines the files above have.
            hits = {}
            for path in hits_files:
                read_lcov(path, strip, only, hits, exclude)
            for name, per_file in hits.items():
                known = lines.get(name, {})
                for line, count in per_file.items():
                    if line in known:
                        known[line] += count
        out.append(figures(lines) if lines else None)
    return out


def self_test():
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp)
        (tmp / "a.lcov").write_text(
            "SF:src/common/a.cpp\nDA:1,1\nDA:2,0\nDA:3,0\nend_of_record\n"
            "SF:tests/unit/t.hip\nDA:1,5\nend_of_record\n")
        (tmp / "b.lcov").write_text(
            "SF:/src/src/common/a.cpp\nDA:2,4\nDA:4,0\nend_of_record\n"
            "SF:/src/src/endpoints/nvme-ep/n.h\nDA:9,1\nend_of_record\n")
        (tmp / "g.lcov").write_text(
            "TN:gpu\nSF:/src/src/include/xio.h\nDA:7,3\nDA:8,0\n"
            "end_of_record\n")
        host, gpu = summarize([tmp / "a.lcov", tmp / "b.lcov"],
                              [tmp / "g.lcov"], ["/src/"], "src/")
        assert host["lines"] == 5 and host["covered"] == 3, host
        assert host["groups"] == {"src/common": [4, 2],
                                  "src/endpoints/nvme-ep": [1, 1]}, host
        assert gpu["lines"] == 2 and gpu["covered"] == 1, gpu
        assert badge(HOST_LABEL, "60%", percent(host)) == {
            "schemaVersion": 1, "label": "Host Code Cov.", "message": "60%",
            "color": "yellow"}
        assert colour(49.9) == "red" and colour(90) == "brightgreen"
        text = markdown(host, gpu, "src/")
        assert "| `src/common` | 4 | 2 | 50.0 |" in text, text
        assert "50.0% of 2 lines" in text, text
        none, _ = summarize([], [tmp / "g.lcov"], ["/src/"], "src/")
        assert none is None
        # Hits only: a line the --host files do not have is not a line,
        # and one that did not run takes nothing away.
        (tmp / "h.lcov").write_text(
            "SF:/src/src/common/a.cpp\nDA:1,0\nDA:3,2\nDA:5,9\n"
            "end_of_record\nSF:/src/src/common/new.cpp\nDA:1,1\n"
            "end_of_record\n")
        more, _ = summarize([tmp / "a.lcov", tmp / "b.lcov"], [], ["/src/"],
                            "src/", [tmp / "h.lcov"])
        assert more["lines"] == 5 and more["covered"] == 4, more
        (tmp / "x.txt").write_text(
            "# why\n\nsrc/endpoints/nvme-ep/  # and why\n")
        exclude = read_exclusions(tmp / "x.txt")
        assert exclude == ["src/endpoints/nvme-ep/"], exclude
        less, _ = summarize([tmp / "a.lcov", tmp / "b.lcov"], [], ["/src/"],
                            "src/", exclude=exclude)
        assert less["lines"] == 4 and less["covered"] == 2, less
        assert "Left out" in markdown(less, None, "src/", exclude)
        assert "Left out" not in text
        assert below_floor("Host", host, 60.0) is None
        assert below_floor("Host", host, None) is None
        assert below_floor("Host", None, 60.0) is None
        assert "60.0%, below the floor of 60.1%" in \
            below_floor("Host", host, 60.1)
    print("coverage-summary: self-test passed")


def main():
    p = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    p.add_argument("--host", action="append", default=[], metavar="LCOV")
    p.add_argument("--host-hits", action="append", default=[],
                   metavar="LCOV")
    p.add_argument("--gpu", action="append", default=[], metavar="LCOV")
    p.add_argument("--strip", action="append", metavar="PREFIX",
                   help="take this off the front of a file's path; "
                        "default: /src/, where the micro tests mount the "
                        "repository")
    p.add_argument("--only", default="src/", metavar="PREFIX")
    p.add_argument("--exclude-from", metavar="FILE",
                   default=str(Path(__file__).with_name(
                       "coverage-exclude.txt")))
    p.add_argument("--all", action="store_true",
                   help="count the files --exclude-from leaves out too")
    p.add_argument("--min-host", type=float, metavar="PCT")
    p.add_argument("--min-gpu", type=float, metavar="PCT")
    p.add_argument("--markdown", metavar="FILE")
    p.add_argument("--badges", metavar="DIR")
    p.add_argument("--json", metavar="FILE")
    p.add_argument("--self-test", action="store_true")
    a = p.parse_args()
    if a.self_test:
        self_test()
        return 0
    if not a.host and not a.gpu:
        p.error("give --host or --gpu")
    if a.host_hits and not a.host:
        p.error("--host-hits adds to the lines of --host: give that too")
    for path in a.host + a.host_hits + a.gpu + (
            [] if a.all else [a.exclude_from]):
        if not Path(path).is_file():
            print(f"coverage-summary: {path} is not there", file=sys.stderr)
            return 1
    exclude = [] if a.all else read_exclusions(a.exclude_from)
    host, gpu = summarize(a.host, a.gpu, a.strip or ["/src/"], a.only,
                          a.host_hits, exclude)
    if a.host and not host or a.gpu and not gpu:
        print(f"coverage-summary: no file under {a.only} in the lcov given",
              file=sys.stderr)
        return 1

    text = markdown(host, gpu, a.only, exclude)
    print(text)
    if a.markdown:
        with open(a.markdown, "a") as f:
            f.write(text + "\n")
    failures = [m for m in (below_floor("Host", host, a.min_host),
                            below_floor("Device", gpu, a.min_gpu)) if m]
    for message in failures:
        # The form GitHub Actions shows as an error on the run.
        print(f"::error::{message}")
    if failures:
        return 1
    if a.badges:
        out = Path(a.badges)
        out.mkdir(parents=True, exist_ok=True)
        if host:
            (out / "coverage.json").write_text(json.dumps(badge(
                HOST_LABEL, f"{percent(host):.0f}%", percent(host))) + "\n")
        if gpu:
            (out / "coverage-gpu.json").write_text(json.dumps(badge(
                GPU_LABEL,
                f"{percent(gpu):.0f}% of {gpu['lines']} lines",
                percent(gpu))) + "\n")
    if a.json:
        Path(a.json).write_text(json.dumps(
            {"only": a.only, "excluded": exclude, "host": host, "gpu": gpu},
            indent=1) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
