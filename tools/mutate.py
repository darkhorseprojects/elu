#!/usr/bin/env python3
"""Targeted semantic mutation testing gate for Elu."""
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
ZIG = shutil.which("zig") or "/home/spark/tools/zig/zig"

MUTANTS = [
    ("elu:invoke-skip-grants", "src/elu.zig",
     "if (hid >= self.rt.hosts.items.len or !hasGrant(self.grants, hid)) return error.AuthorityDenied;",
     "if (hid >= self.rt.hosts.items.len or hid >= 64) return error.AuthorityDenied;"),
    ("elu:validateValue-skip-normScalar", "src/elu.zig",
     "if (!types.isRef(expected)) return if (ty.normScalar(d, val.bits) == val.bits) {} else error.InvalidCast;",
     "if (!types.isRef(expected)) return {};"),
    ("elu:ownUnit-skip-cap", "src/elu.zig",
     "if (self.memUsed() + sz > self.allowance.bytes) return error.MemoryExhausted;",
     "if (false and self.memUsed() + sz > self.allowance.bytes) return error.MemoryExhausted;"),
    ("elu:allocBytes-skip-utf8", "src/elu.zig",
     "if (str_ty == ty.TEXT and !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidUtf8;",
     "// mutant: skip utf8"),
    ("elu:set-skip-cycle-check", "src/elu.zig",
     "if (et == ty.ANY and Pool.containsPtr(types, nv, obj)) return error.InvalidReference;",
     "// mutant: skip cycle check"),
    ("elu:copy-skip-cycle-check", "src/elu.zig",
     "if (et == ty.ANY and Pool.containsPtr(types, v, dst_o)) return error.InvalidReference;",
     "// mutant: skip copy cycle check"),
    ("elu:spawn-leak-grants", "src/elu.zig",
     ".compile = .{ .env = if (env_graph.len > 0) .{ .graph = env_graph } else .none, .grants = 0 },",
     ".compile = .{ .env = if (env_graph.len > 0) .{ .graph = env_graph } else .none, .grants = m.grants },"),
    ("elu:step-skip-handle-reject", "src/elu.zig",
     "if (dv.ty == ty.HANDLE) return error.UnserializableValue;",
     "// mutant: allow handle escape"),
    ("mem:Pool-skip-budget", "src/mem.zig",
     "if (next > budget) return error.MemoryExhausted;",
     "if (false and next > budget) return error.MemoryExhausted;"),
    ("type:normScalar-signed", "src/type.zig",
     ".int => if (d.bits >= 64) raw else if (d.signed) @bitCast(sext(raw, d.bits)) else raw & maskBits(d.bits),",
     ".int => if (d.bits >= 64) raw else raw & maskBits(d.bits),"),
    ("graph:skip-magic", "src/graph.zig",
     "if (!std.mem.eql(u8, &hdr.magic, MAGIC) or hdr.ver != VERSION or hdr.kind != (exp_kind orelse hdr.kind) or hdr.kind > 1) return error.MalformedGraph;",
     "if (hdr.ver != VERSION or hdr.kind != (exp_kind orelse hdr.kind) or hdr.kind > 1) return error.MalformedGraph;"),
    ("graph:viewMachine-skip-grants", "src/graph.zig",
     "if (depth > MAX_CHILD_DEPTH or ch.grants != 0 or ch.state != .ready) return error.UnserializableValue;",
     "if (depth > MAX_CHILD_DEPTH or ch.state != .ready) return error.UnserializableValue;"),
]


def main() -> int:
    killed = 0
    survived = []
    skipped = []
    for name, rel, old, new in MUTANTS:
        path = ROOT / rel
        orig = path.read_text()
        if old not in orig:
            print(f"[SKIP] {name}: pattern not found in {rel}")
            skipped.append(name)
            continue
        try:
            path.write_text(orig.replace(old, new, 1))
            res = subprocess.run([ZIG, "build", "test"], cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            if res.returncode != 0:
                killed += 1
                print(f"[KILL] {name}")
            else:
                survived.append(name)
                print(f"[SURV] {name}")
        finally:
            path.write_text(orig)

    tested = len(MUTANTS) - len(skipped)
    pct = (killed / tested * 100.0) if tested else 0.0
    print(f"\nMutation summary: {killed}/{tested} killed ({pct:.1f}%), {len(survived)} survived, {len(skipped)} skipped")
    if survived:
        print("Survived:", ", ".join(survived))
    return 0 if pct >= 90.0 else 1


if __name__ == "__main__":
    sys.exit(main())
