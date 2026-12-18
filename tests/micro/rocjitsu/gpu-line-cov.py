#!/usr/bin/env python3
# Copyright (c) Advanced Micro Devices, Inc. All rights reserved.
#
# SPDX-License-Identifier: MIT
"""Source-line coverage of GPU device code, from rocjitsu's pc-coverage
plugin.

  gpu-line-cov.py --binary BIN [--loaded ELF] --log LOG [--log LOG ...]
                  [--binary BIN2 --log LOG ...]
                  [--only PREFIX ...] [--map OLD=NEW ...]
                  [--lcov OUT.info] [--json OUT.json]
  gpu-line-cov.py --extract BIN OUT
  gpu-line-cov.py --self-test

BIN is a HIP executable whose device code was compiled with a line table
(`-Xarch_device -g` or `-Xarch_device -gline-tables-only`), or that device
code by itself, which --extract writes to OUT. LOG is a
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

--loaded ELF is the device code of the BIN before it as it was loaded,
for a runtime that translates a code object on the way: ROCr's hotswap
does, from gfx1250 revision B0 to A0, wherever its translator is
installed (rj_pretranslate of the rocjitsu image makes the same code
object from the one in BIN). The translation gives a function another
address and another length and leaves the line table as it was, so a
record, which is of the translated code, is matched against ELF, and each
address in it is taken back to one in BIN before its line is looked up. A
function of the one is aligned with the function of that name in the
other on their 32-bit words; a word the translation put in stands for the
one after it. A record that is laid out as BIN is, because nothing
translated that run, is still read as one of BIN.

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
import difflib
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


EM_AMDGPU = 224


def device_objects(data):
    """The amdgcn code objects clang embedded in a HIP executable, or the
    image itself if it is one."""
    if data[:4] == b"\x7fELF" and \
            struct.unpack_from("<H", data, 0x12)[0] == EM_AMDGPU:
        return [data]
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


def code_words(obj, addr, size):
    """The 32-bit words of obj at addr, an address in one of its sections
    that have contents."""
    for sec in elf_sections(obj)[1]:
        if sec[1] == 1 and sec[3] <= addr and addr + size <= sec[3] + sec[5]:
            return struct.unpack_from(f"<{size // 4}I", obj,
                                      sec[4] + addr - sec[3])
    return ()


def word_map(old, new):
    """For each word of new, the index of the word of old it stands for:
    itself where the two agree, its counterpart where a run of words was
    replaced by one as long, and otherwise the word of old that follows,
    or the last."""
    out = [0] * len(new)
    matcher = difflib.SequenceMatcher(None, old, new, autojunk=False)
    for tag, i1, i2, j1, j2 in matcher.get_opcodes():
        for j in range(j1, j2):
            i = i1 + j - j1 if tag == "equal" or i2 - i1 == j2 - j1 else i1
            out[j] = min(i, len(old) - 1)
    return out


class Translation:
    """The addresses of a code object as it was loaded, as addresses of
    the code object it was translated from."""

    def __init__(self, original, fns, loaded, loaded_fns):
        self.original, self.loaded = original, loaded
        self.old = {name: (addr, size) for addr, size, name in fns}
        self.fns = loaded_fns
        self.starts = [f[0] for f in loaded_fns]
        self.maps = {}

    def address(self, addr):
        """addr of the loaded code in the original, or None when it is
        in no function the original has."""
        i = bisect.bisect_right(self.starts, addr) - 1
        if i < 0 or addr >= self.fns[i][0] + self.fns[i][1]:
            return None
        start, size, name = self.fns[i]
        if name not in self.old:
            return None
        if name not in self.maps:
            self.maps[name] = word_map(
                code_words(self.original, *self.old[name]),
                code_words(self.loaded, start, size))
        index = (addr - start) // 4
        if index >= len(self.maps[name]):
            return None
        return self.old[name][0] + 4 * self.maps[name][index]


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

    def __init__(self, path, data, line_table, loaded=None):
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
        # A record is of the code as it was loaded: that is where its
        # kernel is looked for and what its addresses are of.
        self.translation = None
        self.loaded_kds, loaded_fns = self.kds, self.fns
        if loaded is not None:
            self.loaded_kds, loaded_fns = symbols(loaded)
            if not self.loaded_kds:
                die(f"{path}: the code object given as loaded has no "
                    "kernels")
            self.translation = Translation(objs[0], self.fns, loaded,
                                           loaded_fns)
        self.fn_addr = {f[2]: f[0] for f in loaded_fns}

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

    def original(self, addr):
        """An address of the loaded code in the code the line table is
        of, or None."""
        if self.translation is None:
            return addr
        return self.translation.address(addr)

    def match(self, sym, kernel_object, entry_offset):
        """[(kernel, where its descriptor is, whether that is in the
        translated code)] a record can be: of that name, if the record
        has one, and laid out the way the record says, which is as the
        code was loaded or, failing that, as it was built."""
        def laid_out(kds, fn_addr):
            return [(name, kd) for name, kd in sorted(kds.items())
                    if sym in ("?", name) and name in fn_addr
                    and name in self.kds
                    and kd % PAGE == kernel_object % PAGE
                    and kd + entry_offset == fn_addr[name]]
        found = [(name, kd, self.translation is not None)
                 for name, kd in laid_out(self.loaded_kds, self.fn_addr)]
        if not found and self.translation is not None:
            found = [(name, kd, False) for name, kd in laid_out(
                self.kds, {f[2]: f[0] for f in self.fns})]
        return found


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
    found = [(owner, kernel) for kernel in owner.match(*key)]
    if not found:
        found = [(b, kernel) for b in binaries.values() if b is not owner
                 for kernel in b.match(*key)]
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
                        "be any of " + ", ".join(f"{b.path}:{kernel[0]}"
                                                 for b, kernel in found))
                    continue
                b, (name, kd, translated) = found[0]
                info["resolved_by_layout"] += sym == "?"
                seen = offsets.setdefault((b.path, name), set())
                seen.update(pcs)
                k = report["binaries"][b.path]["kernels"][name]
                k["dispatched"] = True
                k["pcs"] = len(seen)
                k["executions"] += sum(pcs.values())
                for offset, count in pcs.items():
                    addr = kd + offset
                    if translated:
                        addr = b.original(addr)
                    if addr is not None and b.row(addr) and \
                            b.function(addr):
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

def _elf(sections, syms=(), addrs=None):
    """A 64-bit ELF image with the given {name: bytes} sections, at the
    addresses of {name: address}, and [(name, info, value, size)] symbols;
    only what this tool reads."""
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
            "<IIQQQQIIQQ", name_off[name], 1, 0, (addrs or {}).get(name, 0),
            64 + len(body), len(sections[name]), link, 0, 1, entsize))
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


def _record(symbol, kernel_object, pcs, record="dispatch", entry=0xfc0):
    return json.dumps({
        "schema": RECORD_SCHEMA, "record": record,
        "kernel_symbol": symbol, "kernel_object": kernel_object,
        "entry_offset": entry, "pcs": pcs})


def _bundle(obj):
    """A HIP executable holding obj as its one device code object."""
    triple = b"hip-amdgcn-amd-amdhsa--gfx1250"
    host = b"host-x86_64-unknown-linux-gnu"
    head = BUNDLE_MAGIC + struct.pack("<Q", 2)
    entries = len(head) + 2 * 24 + len(host) + len(triple)
    bundle = (head + struct.pack("<QQQ", entries, 0, len(host)) + host
              + struct.pack("<QQQ", entries, len(obj), len(triple))
              + triple + obj)
    return _elf({".text": b"\0" * 8, ".hip_fatbin": bundle})


def self_test():
    # kern: descriptor at 0x1040, code 0x2000..0x2020, calls helper at
    # 0x2020..0x2030. other is never dispatched.
    obj = _elf({".text": b"\0" * 8}, [
        ("kern.kd", 1, 0x1040, 64), ("kern", 2, 0x2000, 0x20),
        ("helper", 2, 0x2020, 0x10), ("other.kd", 1, 0x1080, 64),
        ("other", 2, 0x2100, 8)])
    binary = Binary("/xmt/bin/xmt-t", _bundle(obj),
                    lambda _: _TEST_LINE_TABLE)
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

    # A code object that was translated on the way to the GPU: kern has
    # two words more at its start and another in place of its fourth, and
    # so it and helper are elsewhere. The records are of that code; the
    # lines are those of the code it was made from.
    assert word_map((1, 2, 3, 4), (9, 9, 1, 2, 8, 4)) == [0, 0, 0, 1, 2, 3]
    assert word_map((1, 2, 3), (1, 2, 3, 7)) == [0, 1, 2, 2]
    kern = struct.pack("<8I", *range(1, 9))
    helper = struct.pack("<4I", *range(11, 15))
    moved = struct.pack("<10I", 91, 92, 1, 2, 3, 93, 5, 6, 7, 8)
    old = _elf({".text": kern + helper}, [
        ("kern.kd", 1, 0x1040, 64), ("kern", 2, 0x2000, 0x20),
        ("helper", 2, 0x2020, 0x10)], {".text": 0x2000})
    new = _elf({".text": moved + helper}, [
        ("kern.kd", 1, 0x1040, 64), ("kern", 2, 0x3000, 0x28),
        ("helper", 2, 0x3028, 0x10)], {".text": 0x3000})
    binary = Binary("/xmt/bin/xmt-t", _bundle(old),
                    lambda _: _TEST_LINE_TABLE, new)
    assert binary.original(0x3004) == 0x2000 and \
        binary.original(0x3014) == 0x200c and \
        binary.original(0x3028) == 0x2020 and \
        binary.original(0x3038) is None, binary.translation.maps
    served = "\n".join([
        _record("?", 0x800000401040, [[0x1fc0, 1], [0x1fc8, 1], [0x1fd4, 2],
                                      [0x1fe8, 3]], entry=0x1fc0),
        # Of a run that nothing translated: laid out as it was built.
        _record("?", 0x800000401040, [[0xfd0, 4]])])
    report, _ = cover([("/xmt/bin/xmt-t", ["served.log"])],
                      {"/xmt/bin/xmt-t": binary}, {"served.log": served},
                      only=["/src/"])
    assert report["files"] == {
        "/src/src/include/xio.h": {"lines": 1, "hit": 1, "missed": []},
        "/src/tests/micro/cases/xmt-t.hip": {
            "lines": 4, "hit": 3, "missed": [12]}}, report["files"]
    assert report["logs"]["served.log"]["foreign_kernels"] == 0
    assert report["logs"]["served.log"]["resolved_by_layout"] == 2

    # The device code by itself is a binary too.
    assert device_objects(obj) == [] and device_objects(
        obj[:0x12] + struct.pack("<H", EM_AMDGPU) + obj[0x14:]) != []
    print("gpu-line-cov: self-test passed")


# --------------------------------------------------------------------------

class Paired(argparse.Action):
    """--binary starts a group; --log adds to the last one and --loaded
    says how its binary was loaded."""

    def __call__(self, parser, namespace, value, option_string=None):
        pairs = namespace.pairs
        if self.dest == "binary":
            pairs.append((value, []))
        elif not pairs:
            parser.error(f"{option_string} needs a --binary before it")
        elif self.dest == "loaded":
            namespace.as_loaded[pairs[-1][0]] = value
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
    p.set_defaults(pairs=[], as_loaded={})
    p.add_argument("--binary", action=Paired, metavar="BIN",
                   help="a HIP executable; may be repeated")
    p.add_argument("--loaded", action=Paired, metavar="ELF",
                   help="the device code of the binary before it as it was "
                        "loaded, where the runtime translated it")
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
    p.add_argument("--extract", nargs=2, metavar=("BIN", "OUT"),
                   help="write the device code object of BIN to OUT")
    p.add_argument("--self-test", action="store_true",
                   help="check this tool against data made up here")
    a = p.parse_args()
    if a.self_test:
        self_test()
        return
    if a.extract:
        try:
            objs = device_objects(Path(a.extract[0]).read_bytes())
            if len(objs) != 1:
                die(f"{a.extract[0]}: {len(objs)} device code objects, "
                    "want 1")
            Path(a.extract[1]).write_bytes(objs[0])
        except OSError as err:
            die(err)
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
                loaded = a.as_loaded.get(path)
                binaries[path] = Binary(
                    path, Path(path).read_bytes(),
                    lambda obj: dwarfdump_line_table(obj, tool),
                    Path(loaded).read_bytes() if loaded else None)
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
