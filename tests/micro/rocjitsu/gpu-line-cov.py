#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
"""Source-line coverage of GPU device code, from rocjitsu's pc-coverage
plugin.

  gpu-line-cov.py --binary BIN --log LOG [--log LOG ...]
                  [--binary BIN2 --log LOG ...]
                  [--only PREFIX ...] [--map OLD=NEW ...]
                  [--lcov OUT.info] [--json OUT.json]
  gpu-line-cov.py --self-test

BIN is a HIP executable whose device code was compiled with a line table
(`-Xarch_device -g` or `-Xarch_device -gline-tables-only`). LOG is a
pc-coverage.log written by a rocjitsu that ran it; each --log belongs to
the --binary before it. A log is matched against its own binary first and
against the others only for kernels that binary does not have, so a log
of several binaries can be given under any one of them.

The plugin records, for every dispatch, how often each instruction of the
kernel ran, as offsets from the kernel descriptor. This tool takes the
device code object out of BIN, reads its symbols and, through
llvm-dwarfdump, its line table, and reports:

  lines that could run  every line-table row inside a function of the
                        code object, which includes code inlined into a
                        kernel from a header
  lines that ran        those with at least one executed instruction

A line's count is the largest count of any one of its instructions, with
the executions of every log added up first. A `__device__` function that
no kernel uses has no code, so it is in neither set.

Dispatch records are added up, because a rocjitsu that is killed, as the
ones serving a micro VM are, writes no summary; a log that has summary
records is read from those instead. A kernel recorded without a symbol
(`?`, which is every kernel of a served guest) is found by its layout:
the descriptor keeps its offset within a page when the code object is
loaded, and the entry keeps its distance from the descriptor. A kernel
that is in none of the binaries, such as the runtime's own
`__amd_rocclr_*` kernels, is counted as foreign and otherwise ignored.

--only keeps the source files whose path starts with PREFIX. --map
rewrites a path prefix in what is written, to turn the paths of the
build container into those of a checkout. Both may be repeated.

The JSON summary (schema `xio-micro.gpu_line_coverage.v1`):

  lines, lines_hit   totals over the files kept
  files              {path: {lines, hit, missed: [line, ...]}}
  binaries           {BIN: {kernels: {symbol: {dispatched, pcs,
                     executions}}}}: for every kernel BIN defines, whether
                     a log has it, how many distinct instructions ran and
                     how many wave instructions in all
  logs               {LOG: {complete, kernels, foreign_kernels,
                     resolved_by_layout, unmapped_pcs,
                     unmapped_executions, bad_lines}}; unmapped is an
                     instruction outside every function of the code
                     object, bad_lines the lines that are not JSON
  problems           [text, ...]: kernels that could not be attributed

llvm-dwarfdump is taken from --dwarfdump, else $ROCM/llvm/bin, else PATH.
The exit status is 0 when the report was written, whatever it says.
"""

import argparse
import bisect
import collections
import io
import json
import os
import re
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

SCHEMA = "xio-micro.gpu_line_coverage.v1"
RECORD_SCHEMA = "rocjitsu.pc_coverage.v1"
BUNDLE_MAGIC = b"__CLANG_OFFLOAD_BUNDLE__"
PAGE = 4096


def die(msg):
    sys.exit(f"gpu-line-cov: error: {msg}")


# --------------------------------------------------------------------------
# The device code object: sections, symbols and the line table
# --------------------------------------------------------------------------

def elf_sections(data):
    """({name: header}, [header]) of a 64-bit little-endian ELF image; a
    header is (name, type, flags, addr, offset, size, link, info, align,
    entsize)."""
    if data[:4] != b"\x7fELF" or data[4] != 2:
        return {}, []
    shoff, = struct.unpack_from("<Q", data, 0x28)
    shentsize, shnum, shstrndx = struct.unpack_from("<HHH", data, 0x3A)
    secs = [struct.unpack_from("<IIQQQQIIQQ", data, shoff + i * shentsize)
            for i in range(shnum)]
    if not secs:
        return {}, []
    names = secs[shstrndx][4]
    by_name = {}
    for sec in secs:
        end = data.index(b"\0", names + sec[0])
        by_name[data[names + sec[0]:end].decode()] = sec
    return by_name, secs


def device_objects(data):
    """The amdgcn code objects clang embedded in a HIP executable."""
    fat = elf_sections(data)[0].get(".hip_fatbin")
    if not fat:
        return []
    blob = data[fat[4]:fat[4] + fat[5]]
    if not blob.startswith(BUNDLE_MAGIC):
        return []
    count, = struct.unpack_from("<Q", blob, len(BUNDLE_MAGIC))
    pos = len(BUNDLE_MAGIC) + 8
    out = []
    for _ in range(count):
        off, size, tlen = struct.unpack_from("<QQQ", blob, pos)
        triple = blob[pos + 24:pos + 24 + tlen].decode()
        pos += 24 + tlen
        if "amdgcn" in triple:
            out.append(blob[off:off + size])
    return out


def symbols(obj):
    """({kernel: address of its descriptor}, [(address, size, name)] of
    the functions, by address)."""
    by_name, secs = elf_sections(obj)
    tab = by_name.get(".symtab") or by_name.get(".dynsym")
    if not tab:
        return {}, []
    strings = secs[tab[6]][4]
    kds, funcs = {}, []
    for i in range(tab[5] // tab[9]):
        name, info, _, _, value, size = struct.unpack_from(
            "<IBBHQQ", obj, tab[4] + i * tab[9])
        end = obj.index(b"\0", strings + name)
        sym = obj[strings + name:end].decode()
        if sym.endswith(".kd"):
            kds[sym[:-3]] = value
        elif info & 0xF == 2 and size:          # STT_FUNC
            funcs.append((value, size, sym))
    return kds, sorted(funcs)


def dwarfdump_line_table(obj, tool):
    """llvm-dwarfdump's rendering of the line table of a code object."""
    with tempfile.NamedTemporaryFile(suffix=".elf") as f:
        f.write(obj)
        f.flush()
        try:
            return subprocess.run(
                [tool, "--debug-line", f.name], check=True,
                stdout=subprocess.PIPE, text=True).stdout
        except (OSError, subprocess.CalledProcessError) as err:
            die(f"cannot run {tool}: {err}")


ROW = re.compile(r"^0x([0-9a-f]+)\s+(\d+)\s+\d+\s+(\d+)\s+\d+\s+\d+"
                 r"(?:\s+\d+)?\s*(.*)$")


def parse_line_table(text):
    """[(start, end, file, line)] by address, from llvm-dwarfdump
    --debug-line. A row runs to the next row of its sequence."""
    rows, dirs, files, current, pending = [], {}, {}, None, None
    for line in text.splitlines():
        if line.startswith("debug_line["):       # a new line program
            dirs, files, current, pending = {}, {}, None, None
            continue
        m = re.match(r'^include_directories\[\s*(\d+)\] = "(.*)"', line)
        if m:
            dirs[int(m.group(1))] = m.group(2)
            continue
        m = re.match(r"^file_names\[\s*(\d+)\]:", line)
        if m:
            current = int(m.group(1))
            files[current] = ["?", 0]
            continue
        m = re.match(r'^\s+name: "(.*)"', line)
        if m and current is not None:
            files[current][0] = m.group(1)
            continue
        m = re.match(r"^\s+dir_index: (\d+)", line)
        if m and current is not None:
            files[current][1] = int(m.group(1))
            continue
        m = ROW.match(line)
        if not m:
            continue
        addr, lno, fidx = int(m.group(1), 16), int(m.group(2)), \
            int(m.group(3))
        if pending:
            rows.append((pending[0], addr, pending[1], pending[2]))
            pending = None
        if "end_sequence" in m.group(4):
            continue
        name, d = files.get(fidx, ["?", 0])
        if not name.startswith("/"):
            name = f"{dirs.get(d, '')}/{name}"
        pending = (addr, os.path.normpath(name), lno)
    return sorted(r for r in rows if r[1] > r[0])


class Binary:
    """The device code of one HIP executable."""

    def __init__(self, path, data, line_table):
        self.path = path
        objs = device_objects(data)
        if len(objs) != 1:
            die(f"{path}: {len(objs)} device code objects, want 1")
        self.kds, self.fns = symbols(objs[0])
        self.rows = parse_line_table(line_table(objs[0]))
        if not self.rows:
            die(f"{path}: the device code has no line table; compile with "
                "-Xarch_device -g")
        self.row_starts = [r[0] for r in self.rows]
        self.fn_starts = [f[0] for f in self.fns]
        self.fn_addr = {f[2]: f[0] for f in self.fns}

    def function(self, addr):
        i = bisect.bisect_right(self.fn_starts, addr) - 1
        if i >= 0 and addr < self.fns[i][0] + self.fns[i][1]:
            return self.fns[i]
        return None

    def row(self, addr):
        i = bisect.bisect_right(self.row_starts, addr) - 1
        if i >= 0 and addr < self.rows[i][1]:
            return self.rows[i]
        return None

    def match(self, sym, kernel_object, entry_offset):
        """Kernels of this binary a record can be: of that name, if the
        record has one, and loaded the way the record says."""
        return [name for name, kd in sorted(self.kds.items())
                if sym in ("?", name) and name in self.fn_addr
                and kd % PAGE == kernel_object % PAGE
                and kd + entry_offset == self.fn_addr[name]]


# --------------------------------------------------------------------------
# The plugin's records
# --------------------------------------------------------------------------

def read_log(text):
    """({(symbol, kernel_object, entry_offset): {offset: executions}},
    whether every summary says it is complete, lines that are not JSON)
    of one pc-coverage.log."""
    dispatches, summaries, bad = [], [], 0
    for line in text.splitlines():
        if not line.strip():
            continue
        try:
            rec = json.loads(line)
        except ValueError:
            bad += 1
            continue
        if not isinstance(rec, dict) or rec.get("schema") != RECORD_SCHEMA:
            continue
        if rec.get("record") == "summary":
            summaries.append(rec)
        elif rec.get("record") == "dispatch":
            dispatches.append(rec)
    # A summary holds every dispatch of its run, the ones that never ended
    # included, so it replaces the dispatch records rather than adding to
    # them.
    kernels = [k for s in summaries for k in s["kernels"]] if summaries \
        else dispatches
    out = {}
    for k in kernels:
        pcs = out.setdefault((k["kernel_symbol"], k["kernel_object"],
                              k["entry_offset"]), collections.Counter())
        for offset, count in k["pcs"]:
            pcs[offset] += count
    complete = bool(summaries) and all(s["complete"] for s in summaries)
    return out, complete, bad


# --------------------------------------------------------------------------
# Coverage
# --------------------------------------------------------------------------

def attribute(owner, binaries, key):
    """[(binary, kernel)] a record's kernel can be: in the binary the log
    was given for if it has it, else in any other."""
    found = [(owner, name) for name in owner.match(*key)]
    if not found:
        found = [(b, name) for b in binaries.values() if b is not owner
                 for name in b.match(*key)]
    return found


def collect(pairs, binaries, logs):
    """The report, without its line totals, and {binary: {address:
    executions}}. pairs is [(binary path, [log path])], binaries {path:
    Binary}, logs {path: text}."""
    report = {"schema": SCHEMA, "binaries": {}, "logs": {}, "problems": []}
    hits = {path: collections.Counter() for path in binaries}
    offsets = {}
    for path, b in binaries.items():
        report["binaries"][path] = {"kernels": {
            k: {"dispatched": False, "pcs": 0, "executions": 0}
            for k in sorted(b.kds)}}
    for owner_path, log_paths in pairs:
        owner = binaries[owner_path]
        for log in log_paths:
            if log in report["logs"]:
                continue
            kernels, complete, bad = read_log(logs[log])
            info = report["logs"][log] = {
                "complete": complete, "kernels": len(kernels),
                "foreign_kernels": 0, "resolved_by_layout": 0,
                "unmapped_pcs": 0, "unmapped_executions": 0,
                "bad_lines": bad}
            for key, pcs in sorted(kernels.items()):
                sym, kernel_object = key[0], key[1]
                found = attribute(owner, binaries, key)
                if not found:
                    info["foreign_kernels"] += 1
                    if sym in owner.kds:
                        report["problems"].append(
                            f"{log}: kernel {sym} is not laid out as in "
                            f"{owner_path}: the log is of another build")
                    continue
                if len(found) > 1:
                    report["problems"].append(
                        f"{log}: kernel {sym} at {kernel_object:#x} could "
                        "be any of " + ", ".join(f"{b.path}:{name}"
                                                 for b, name in found))
                    continue
                b, name = found[0]
                info["resolved_by_layout"] += sym == "?"
                seen = offsets.setdefault((b.path, name), set())
                seen.update(pcs)
                k = report["binaries"][b.path]["kernels"][name]
                k["dispatched"] = True
                k["pcs"] = len(seen)
                k["executions"] += sum(pcs.values())
                for offset, count in pcs.items():
                    addr = b.kds[name] + offset
                    if b.row(addr) and b.function(addr):
                        hits[b.path][addr] += count
                    else:
                        info["unmapped_pcs"] += 1
                        info["unmapped_executions"] += count
    return report, hits


def line_coverage(binaries, hits):
    """({(file, line): count}, {(file, line, function): count}) over
    every binary. The keys are what could run."""
    lines, funcs = {}, {}
    for path, b in binaries.items():
        for start, _, src, lno in b.rows:
            if lno and b.function(start):
                lines.setdefault((src, lno), 0)
        for addr, _, name in b.fns:
            row = b.row(addr)
            if row and row[3]:
                key = (row[2], row[3], name)
                funcs[key] = funcs.get(key, 0) + hits[path][addr]
        for addr, count in hits[path].items():
            _, _, src, lno = b.row(addr)
            if lno:
                lines[(src, lno)] = max(lines.get((src, lno), 0), count)
    return lines, funcs


def remap(path, maps):
    for old, new in maps:
        if path.startswith(old):
            return new + path[len(old):]
    return path


def finish(report, lines, funcs, only, maps):
    """Add the per-file figures to report and return the lcov text."""
    per_file = collections.defaultdict(dict)
    for (path, lno), count in lines.items():
        if not only or any(path.startswith(p) for p in only):
            per_file[path][lno] = count
    report["files"] = {
        remap(path, maps): {
            "lines": len(d), "hit": sum(1 for c in d.values() if c),
            "missed": sorted(lno for lno, c in d.items() if not c)}
        for path, d in sorted(per_file.items())}
    report["lines"] = sum(f["lines"] for f in report["files"].values())
    report["lines_hit"] = sum(f["hit"] for f in report["files"].values())
    out = io.StringIO()
    for path, d in sorted(per_file.items()):
        out.write(f"TN:gpu\nSF:{remap(path, maps)}\n")
        fns = sorted(k for k in funcs if k[0] == path)
        for _, lno, name in fns:
            out.write(f"FN:{lno},{name}\n")
        for key in fns:
            out.write(f"FNDA:{funcs[key]},{key[2]}\n")
        out.write(f"FNF:{len(fns)}\n"
                  f"FNH:{sum(1 for k in fns if funcs[k])}\n")
        for lno in sorted(d):
            out.write(f"DA:{lno},{d[lno]}\n")
        out.write(f"LF:{len(d)}\nLH:{sum(1 for c in d.values() if c)}\n"
                  "end_of_record\n")
    return out.getvalue()


def cover(pairs, binaries, logs, only=(), maps=()):
    """(report, lcov text) for [(binary path, [log path])]."""
    report, hits = collect(pairs, binaries, logs)
    lines, funcs = line_coverage(binaries, hits)
    lcov = finish(report, lines, funcs, only, maps)
    return report, lcov


# --------------------------------------------------------------------------
# Self-test: a code object, a line table and two logs made here, so it
# needs no GPU, no compiler and no llvm-dwarfdump.
# --------------------------------------------------------------------------

def _elf(sections, syms=()):
    """A 64-bit ELF image with the given {name: bytes} sections and
    [(name, info, value, size)] symbols; only what this tool reads."""
    strtab = b"\0"
    symtab = b"\0" * 24
    for name, info, value, size in syms:
        symtab += struct.pack("<IBBHQQ", len(strtab), info, 0, 1, value,
                              size)
        strtab += name.encode() + b"\0"
    sections = dict(sections)
    if syms:
        sections[".symtab"] = symtab
        sections[".strtab"] = strtab
    names = list(sections) + [".shstrtab"]
    shstr = b"\0"
    name_off = {}
    for name in names:
        name_off[name] = len(shstr)
        shstr += name.encode() + b"\0"
    sections[".shstrtab"] = shstr
    body = b""
    headers = [struct.pack("<IIQQQQIIQQ", *([0] * 10))]
    for name in names:
        link = names.index(".strtab") + 1 if name == ".symtab" else 0
        entsize = 24 if name == ".symtab" else 0
        headers.append(struct.pack(
            "<IIQQQQIIQQ", name_off[name], 1, 0, 0, 64 + len(body),
            len(sections[name]), link, 0, 1, entsize))
        body += sections[name]
    head = bytearray(64)
    head[:5] = b"\x7fELF\x02"
    struct.pack_into("<Q", head, 0x28, 64 + len(body))
    struct.pack_into("<HHH", head, 0x3A, 64, len(headers), len(names))
    return bytes(head) + body + b"".join(headers)


_TEST_LINE_TABLE = """\
debug_line[0x00000000]
include_directories[  0] = "/src/tests/micro/cases"
include_directories[  1] = "/src/src/include"
file_names[  0]:
           name: "xmt-t.hip"
      dir_index: 0
file_names[  1]:
           name: "xio.h"
      dir_index: 1

Address            Line   Column File   ISA Discriminator OpIndex Flags
------------------ ------ ------ ------ --- ------------- ------- ---------
0x0000000000002000     10      0      0   0             0       0  is_stmt
0x0000000000002008     50      0      1   0             0       0  is_stmt
0x0000000000002010     11      0      0   0             0       0  is_stmt
0x0000000000002018     12      0      0   0             0       0  is_stmt
0x0000000000002020     20      0      0   0             0       0  is_stmt
0x0000000000002030     20      0      0   0             0       0  end_sequence
debug_line[0x00000080]
include_directories[  0] = "/src/tests/micro/cases"
file_names[  0]:
           name: "xmt-t.hip"
      dir_index: 0
0x0000000000002100     30      0      0   0             0       0  is_stmt
0x0000000000002108     30      0      0   0             0       0  end_sequence
"""


def _record(symbol, kernel_object, pcs, record="dispatch"):
    return json.dumps({
        "schema": RECORD_SCHEMA, "record": record,
        "kernel_symbol": symbol, "kernel_object": kernel_object,
        "entry_offset": 0xfc0, "pcs": pcs})


def self_test():
    # kern: descriptor at 0x1040, code 0x2000..0x2020, calls helper at
    # 0x2020..0x2030. other is never dispatched.
    obj = _elf({".text": b"\0" * 8}, [
        ("kern.kd", 1, 0x1040, 64), ("kern", 2, 0x2000, 0x20),
        ("helper", 2, 0x2020, 0x10), ("other.kd", 1, 0x1080, 64),
        ("other", 2, 0x2100, 8)])
    triple = b"hip-amdgcn-amd-amdhsa--gfx1250"
    host = b"host-x86_64-unknown-linux-gnu"
    head = BUNDLE_MAGIC + struct.pack("<Q", 2)
    entries = len(head) + 2 * 24 + len(host) + len(triple)
    bundle = (head + struct.pack("<QQQ", entries, 0, len(host)) + host
              + struct.pack("<QQQ", entries, len(obj), len(triple))
              + triple + obj)
    exe = _elf({".text": b"\0" * 8, ".hip_fatbin": bundle})
    binary = Binary("/xmt/bin/xmt-t", exe, lambda _: _TEST_LINE_TABLE)
    assert binary.kds == {"kern": 0x1040, "other": 0x1080}, binary.kds
    assert len(binary.rows) == 6, binary.rows

    # As the local tier writes it: named kernels, the runtime's own
    # kernel, and a last line cut short by a kill.
    local = "\n".join([
        _record("kern", 0x7f0000001040,
                [[0xfc0, 2], [0xfc8, 2], [0xfd0, 1], [0xfe0, 1]]),
        _record("kern", 0x7f0000001040, [[0xfc0, 1], [0xfc8, 4]]),
        _record("__amd_rocclr_copyBuffer", 0x7f0000200040, [[0x100, 9]]),
        '{"schema":"rocjitsu.pc_coverage.v1","record":"disp'])
    # As a served guest's GPU writes it: no symbols, another load address,
    # an instruction outside the code object, and a foreign kernel.
    vm = "\n".join([
        _record("?", 0x800000401040, [[0xfc0, 1], [0x5000, 3]]),
        _record("?", 0x800000600100, [[0xfc0, 5]])])
    pairs = [("/xmt/bin/xmt-t", ["local.log", "vm.log", "local.log"])]
    binaries = {"/xmt/bin/xmt-t": binary}
    logs = {"local.log": local, "vm.log": vm}
    report, lcov = cover(pairs, binaries, logs, only=["/src/"],
                         maps=[("/src", "/repo")])

    hip, xio = "/repo/tests/micro/cases/xmt-t.hip", "/repo/src/include/xio.h"
    assert report["files"] == {
        xio: {"lines": 1, "hit": 1, "missed": []},
        hip: {"lines": 5, "hit": 3, "missed": [12, 30]}}, report["files"]
    assert (report["lines"], report["lines_hit"]) == (6, 4)
    kernels = report["binaries"]["/xmt/bin/xmt-t"]["kernels"]
    assert kernels == {
        "kern": {"dispatched": True, "pcs": 5, "executions": 15},
        "other": {"dispatched": False, "pcs": 0, "executions": 0}}, kernels
    assert report["logs"] == {
        "local.log": {"complete": False, "kernels": 2, "foreign_kernels": 1,
                      "resolved_by_layout": 0, "unmapped_pcs": 0,
                      "unmapped_executions": 0, "bad_lines": 1},
        "vm.log": {"complete": False, "kernels": 2, "foreign_kernels": 1,
                   "resolved_by_layout": 1, "unmapped_pcs": 1,
                   "unmapped_executions": 3, "bad_lines": 0}}, report["logs"]
    assert report["problems"] == [], report["problems"]
    assert lcov == (
        f"TN:gpu\nSF:{xio}\nFNF:0\nFNH:0\nDA:50,6\nLF:1\nLH:1\n"
        "end_of_record\n"
        f"TN:gpu\nSF:{hip}\nFN:10,kern\nFN:20,helper\nFN:30,other\n"
        "FNDA:4,kern\nFNDA:1,helper\nFNDA:0,other\nFNF:3\nFNH:2\n"
        "DA:10,4\nDA:11,1\nDA:12,0\nDA:20,1\nDA:30,0\nLF:5\nLH:3\n"
        "end_of_record\n"), lcov

    # --only keeps a subtree; without --map the paths are the build's.
    report, _ = cover(pairs, binaries, logs, only=["/src/src/"])
    assert list(report["files"]) == ["/src/src/include/xio.h"]

    # A summary replaces the dispatch records of its run.
    summary = json.dumps({
        "schema": RECORD_SCHEMA, "record": "summary", "complete": True,
        "kernels": [{"kernel_symbol": "kern", "kernel_object": 0x1040,
                     "entry_offset": 0xfc0, "pcs": [[0xfc0, 7]]}]})
    got, complete, bad = read_log(local + "\n" + summary)
    assert got == {("kern", 0x1040, 0xfc0): {0xfc0: 7}}, got
    assert complete and bad == 1

    # A log of another build of the binary is said to be one.
    stale = _record("kern", 0x7f0000001080, [[0xfc0, 1]])
    report, _ = cover([("/xmt/bin/xmt-t", ["stale.log"])], binaries,
                      {"stale.log": stale})
    assert report["lines_hit"] == 0 and len(report["problems"]) == 1
    print("gpu-line-cov: self-test passed")


# --------------------------------------------------------------------------

class Paired(argparse.Action):
    """--binary starts a group; --log adds to the last one."""

    def __call__(self, parser, namespace, value, option_string=None):
        pairs = namespace.pairs
        if self.dest == "binary":
            pairs.append((value, []))
        elif not pairs:
            parser.error("--log needs a --binary before it")
        else:
            pairs[-1][1].append(value)


def find_dwarfdump(given):
    if given:
        return given
    rocm = os.environ.get("ROCM")
    if rocm and (Path(rocm) / "llvm/bin/llvm-dwarfdump").exists():
        return str(Path(rocm) / "llvm/bin/llvm-dwarfdump")
    return "llvm-dwarfdump"


def main():
    p = argparse.ArgumentParser(
        prog="gpu-line-cov.py", description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter)
    p.set_defaults(pairs=[])
    p.add_argument("--binary", action=Paired, metavar="BIN",
                   help="a HIP executable; may be repeated")
    p.add_argument("--log", action=Paired, metavar="LOG",
                   help="a pc-coverage.log of the binary before it; may "
                        "be repeated")
    p.add_argument("--only", action="append", default=[], metavar="PREFIX",
                   help="report only source paths that start with PREFIX")
    p.add_argument("--map", action="append", default=[], metavar="OLD=NEW",
                   help="rewrite a source path prefix in the output")
    p.add_argument("--lcov", metavar="FILE", help="write an lcov tracefile")
    p.add_argument("--json", metavar="FILE", help="write the JSON summary")
    p.add_argument("--dwarfdump", metavar="TOOL",
                   help="llvm-dwarfdump to use")
    p.add_argument("--self-test", action="store_true",
                   help="check this tool against data made up here")
    a = p.parse_args()
    if a.self_test:
        self_test()
        return
    if not a.pairs:
        p.error("at least one --binary is needed")
    maps = []
    for m in a.map:
        if "=" not in m:
            p.error(f"--map {m}: want OLD=NEW")
        maps.append(tuple(m.split("=", 1)))

    tool = find_dwarfdump(a.dwarfdump)
    binaries, logs = {}, {}
    try:
        for path, log_paths in a.pairs:
            if path not in binaries:
                binaries[path] = Binary(
                    path, Path(path).read_bytes(),
                    lambda obj: dwarfdump_line_table(obj, tool))
            for log in log_paths:
                logs[log] = Path(log).read_text(errors="replace")
    except OSError as err:
        die(err)

    report, lcov = cover(a.pairs, binaries, logs, a.only, maps)
    if a.lcov:
        Path(a.lcov).write_text(lcov)
    if a.json:
        Path(a.json).write_text(json.dumps(report, indent=1) + "\n")
    for path, f in report["files"].items():
        pct = 100.0 * f["hit"] / f["lines"] if f["lines"] else 0.0
        print(f"{f['hit']:5d} / {f['lines']:5d}  {pct:5.1f}%  {path}")
    total = report["lines"]
    pct = 100.0 * report["lines_hit"] / total if total else 0.0
    print(f"{report['lines_hit']:5d} / {total:5d}  {pct:5.1f}%  total")
    for problem in report["problems"]:
        print(f"gpu-line-cov: {problem}", file=sys.stderr)


if __name__ == "__main__":
    main()
