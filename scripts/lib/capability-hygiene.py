"""Capability-hygiene rules for `scripts/checks/check-static-hygiene.py` (M6-45, Issue #108).

Rules
-----
9.  capability-token-forge -- constructing a sealed capability token (`AuthorizedCall`,
                              `ValidatedOrigin`, `PinnedDir`, `PinnedTarget`,
                              `AuthorizedHttpTarget`, `ValidatedUrl`) from `undefined` or
                              `@ptrFromInt` in production `src/**/*.zig`, outside the owning
                              gate files (`ingress.zig`, `fs/pinned.zig`, `http/target.zig`).
10. tauri-raw-cwd-fs        -- `Io.Dir.cwd().openFile` / `.readFileAlloc` in production
                              `src/tauri/**/*.zig` outside `fs/scope.zig` and `fs/pinned.zig`.
                              User-controlled paths must go through `PinnedTarget`.

The host script injects its own helpers (`walk_files`, `read_text`, `sanitize`) through
`Helpers` so this module has no import cycle with the hyphenated entry point.
"""

from __future__ import annotations

import os
import re
import shutil
import tempfile
from typing import Callable, NamedTuple

TOKEN_TYPES = (
    "AuthorizedCall",
    "ValidatedOrigin",
    "PinnedDir",
    "PinnedTarget",
    "AuthorizedHttpTarget",
    "ValidatedUrl",
)
TOKEN_OWNERS = frozenset({"src/tauri/ingress.zig", "src/tauri/fs/pinned.zig", "src/tauri/http/target.zig"})
RAW_FS_OWNERS = frozenset({"src/tauri/fs/scope.zig", "src/tauri/fs/pinned.zig"})

_TOKEN_RE = re.compile(r"\b(?:" + "|".join(TOKEN_TYPES) + r")\b")
_AS_FORGE_RE = re.compile(r"@as\s*\(\s*(?:\w+\s*\.\s*)*(?:" + "|".join(TOKEN_TYPES) + r")\s*,\s*(?:undefined\b|@ptrFromInt\b)")
_FORGE_WORD_RE = re.compile(r"\bundefined\b|@ptrFromInt\b")
_RAW_FS_RE = re.compile(r"\bDir\s*\.\s*cwd\s*\(\s*\)\s*\.\s*(?:openFile|readFileAlloc)\b")


class Helpers(NamedTuple):
    """Host-script callbacks shared with the capability rules."""

    walk_files: Callable[[str, str, str], list]
    read_text: Callable[[str], str]
    sanitize: Callable[[str], str]  # strips comments, strings and `test` blocks


def _statement_window(code: str, start: int) -> str:
    """Text from `start` to the end of the enclosing expression/statement."""
    depth = 0
    for i in range(start, len(code)):
        c = code[i]
        if c in "([{":
            depth += 1
        elif c in ")]}":
            depth -= 1
            if depth < 0:
                return code[start:i]
        elif depth == 0 and c in ";,":
            return code[start:i]
    return code[start:]


def check_capability_token_forge(root: str, h: Helpers) -> dict:
    """Count forged sealed-token constructions per production file."""
    counts: dict = {}
    for rel in h.walk_files(root, "src", ".zig"):
        if rel in TOKEN_OWNERS or rel.endswith("_test.zig"):
            continue
        code = h.sanitize(h.read_text(os.path.join(root, rel)))
        starts = {m.start() for m in _AS_FORGE_RE.finditer(code)}
        for m in _TOKEN_RE.finditer(code):
            header = code[max(code.rfind(c, 0, m.start()) for c in ";{}") + 1 : m.start()]
            if re.search(r"\bfn\b", header) and ")" in header:
                continue  # function return type, not a construction
            if _FORGE_WORD_RE.search(_statement_window(code, m.start())):
                starts.add(m.start())
        if starts:
            counts[f"capability-token-forge|{rel}"] = len(starts)
    return counts


def check_tauri_raw_cwd_fs(root: str, h: Helpers) -> dict:
    """Count raw `cwd().openFile/readFileAlloc` calls per production `src/tauri` file."""
    counts: dict = {}
    for rel in h.walk_files(root, "src/tauri", ".zig"):
        if rel in RAW_FS_OWNERS or rel.endswith("_test.zig"):
            continue
        code = h.sanitize(h.read_text(os.path.join(root, rel)))
        hits = len(_RAW_FS_RE.findall(code))
        if hits:
            counts[f"tauri-raw-cwd-fs|{rel}"] = hits
    return counts


def self_test(h: Helpers) -> list:
    """Return failure labels (empty on success)."""
    failures: list = []
    tmp = tempfile.mkdtemp(prefix="zts-capability-hygiene-")
    try:
        def write(rel: str, text: str) -> None:
            full = os.path.join(tmp, rel)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8") as fh:
                fh.write(text)

        write("src/tauri/ingress.zig", "pub fn mint() AuthorizedCall { return .{ .x = undefined }; }\n")
        write("src/tauri/fs/pinned.zig", "const std = @import(\"std\");\nfn f() void { var d: PinnedDir = undefined; _ = Io.Dir.cwd().openFile(io, p, .{}); }\n")
        write("src/forge.zig", "fn a() void { var t: AuthorizedCall = undefined; _ = t; }\nfn b() PinnedTarget { return @as(PinnedTarget, undefined); }\nconst c: ValidatedUrl = @ptrFromInt(8);\nconst ok_field = struct { call: AuthorizedCall, other: u8 };\nfn d() void { var n: u8 = undefined; _ = n; }\n// const x: PinnedDir = undefined;\nconst s = \"ValidatedOrigin = undefined\";\ntest \"t\" { var t: PinnedDir = undefined; _ = t; }\n")
        write("src/forge_test.zig", "fn a() void { var t: PinnedDir = undefined; _ = t; }\n")
        write("src/tauri/raw.zig", "fn a() void { _ = Io.Dir.cwd().readFileAlloc(io, p, a, .unlimited); _ = Io.Dir.cwd().openFile(io, p, .{}); }\n// Io.Dir.cwd().openFile(io, p, .{})\ntest \"t\" { _ = Io.Dir.cwd().openFile(io, p, .{}); }\n")
        write("src/tauri/fs/scope.zig", "fn a() void { _ = Io.Dir.cwd().openFile(io, p, .{}); }\n")
        write("src/other/raw.zig", "fn a() void { _ = Io.Dir.cwd().openFile(io, p, .{}); }\n")
        write("src/tauri/clean.zig", "fn a() void { _ = Io.Dir.cwd().createFile(io, p, .{}); _ = Io.Dir.cwd().realPathFileAlloc(io, p, a); }\n")

        got = check_capability_token_forge(tmp, h)
        if got != {"capability-token-forge|src/forge.zig": 3}:
            failures.append(f"capability-token-forge: {got!r}")
        got = check_tauri_raw_cwd_fs(tmp, h)
        if got != {"tauri-raw-cwd-fs|src/tauri/raw.zig": 2}:
            failures.append(f"tauri-raw-cwd-fs: {got!r}")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return failures
