"""Guardrail-hygiene rules for `scripts/checks/check-static-hygiene.py` (M6-46).

Rules
-----
11. mutex-blocking-io           -- blocking I/O inside a `*mu*.lock(` / `.lockUncancelable(`
                                   critical section. A thread that holds the mutex while it waits
                                   on the filesystem stops every other thread from reading state
                                   the seal depends on. Allowed calls: everything that does not
                                   block (`io.operate`, `writeFile`, `writeAtomic`,
                                   `readFileAlloc`, `readSlice*`, `writeStreaming*`, `sync`,
                                   `shutdown` are the ones flagged).
12. duplicate-security-header   -- a header-extraction struct/loop that reads `host`, `origin`,
                                   `tauri-invoke-key` or `x-zts-invoke-key` and assigns
                                   `.host =` / `.origin =` / `.invoke_key =` at once. A request
                                   that carries the header twice must not let the second value
                                   win; the extraction has to go through a duplicate guard
                                   (`recordUniqueHeader` or a `duplicate_` tracker).
13. scattered-target-mode-branch -- `builtin.os.tag`, `builtin.mode` or `ZTS_DEV_` outside the
                                   boundary files. Target and optimization branches belong to
                                   the OS layer (`src/webview/*`, `src/runtime_native/*`,
                                   `src/app_runtime.zig`, ...) and to the few `*_os.zig` files
                                   that exist to hide them; everywhere else they are a hidden
                                   portability hole.

The host script injects its own helpers (`walk_files`, `read_text`, `sanitize`) through
`Helpers` so this module has no import cycle with the hyphenated entry point. Call
`check_all(root, h)` from `collect_findings()` and `self_test(h)` from `self_test()`.
"""

from __future__ import annotations

import fnmatch
import os
import re
import shutil
import tempfile
from typing import Callable, NamedTuple

PROD_TEST_SUFFIXES = ("_test.zig",)
PROD_TEST_NAMES = frozenset({"tests.zig", "server_tests.zig"})

# `state_mu.lock()`, `self.mu.lock()`, `self.mutex.lockUncancelable(io)`, `mu.lock()`: name contains "mu".
_LOCK_START_RE = re.compile(r"\b\w*mu\w*\s*\.\s*lock\w*\s*\(|\.\s*lockUncancelable\w*\s*\(")
_UNLOCK_RE = re.compile(r"\.\s*unlock\w*\s*\(")
_BLOCKING_RE = re.compile(
    r"(?:\bio\s*\.\s*operate\s*\(|"
    r"\.\s*(?:shutdown|writeFile|writeAtomic|readFileAlloc|readSlice\w*|writeStreaming\w*|sync)\s*\()"
)

SECURITY_HEADERS = ('"host"', '"origin"', '"tauri-invoke-key"', '"x-zts-invoke-key"')
_HEADER_ASSIGN_RE = re.compile(r"\.\s*(?:host|origin|invoke_key)\s*=(?!=)")
_GUARD_TOKENS = ("recordUniqueHeader", "duplicate_")

TARGET_MODE_CODE_RE = re.compile(r"\bbuiltin\s*\.\s*os\s*\.\s*tag\b|\bbuiltin\s*\.\s*mode\b")
ZTS_DEV_RE = re.compile(r"\bZTS_DEV_")
# The only places allowed to branch on the target, the build mode or a dev-only switch.
ALLOWED_BOUNDARIES = (
    "src/app_runtime.zig",
    "src/runtime_native/*",
    "src/webview/*",
    "src/tauri/platform_support.zig",
    "src/tauri/native*.zig",
    "src/tauri/*/native*.zig",
    "src/tauri/os_info.zig",
    "src/tauri/opener_os.zig",
    "src/tauri/deep_link_os.zig",
    "src/tauri/path.zig",
)


class Helpers(NamedTuple):
    """Host-script callbacks shared with the capability rules."""

    walk_files: Callable[[str, str, str], list]
    read_text: Callable[[str], str]
    sanitize: Callable[[str], str]  # strips comments, strings and `test` blocks


def _is_production(rel: str) -> bool:
    base = os.path.basename(rel)
    return not rel.endswith(PROD_TEST_SUFFIXES) and base not in PROD_TEST_NAMES


def _strip_comments_keep_strings(text: str) -> str:
    """Blank Zig `//` comments while preserving string literals, newlines, and exact length."""
    out = list(text)
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            nl = text.find("\n", i)
            end = n if nl < 0 else nl
            for k in range(i, end):
                out[k] = " "
            i = end
            continue
        if c == "\\" and i + 1 < n and text[i + 1] == "\\":
            nl = text.find("\n", i)
            i = n if nl < 0 else nl + 1
            continue
        if c in ('"', "'"):
            j = i + 1
            while j < n:
                if text[j] == "\\":
                    j += 2
                    continue
                if text[j] == c:
                    j += 1
                    break
                j += 1
            i = j
            continue
        i += 1
    return "".join(out)


def _depth_between(code: str, start: int, stop: int) -> int:
    """Brace depth of `code[start:stop]`; negative when the enclosing block already closed."""
    depth = 0
    for i in range(start, min(stop, len(code))):
        c = code[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth -= 1
            if depth < 0:
                return -1
    return depth


def _block_end(code: str, start: int) -> int:
    """Index of the `}` that closes the block enclosing `start` (or `len(code)`)."""
    depth = 0
    for i in range(start, len(code)):
        c = code[i]
        if c == "{":
            depth += 1
        elif c == "}":
            if depth == 0:
                return i
            depth -= 1
    return len(code)


def _is_defer_unlock(code: str, pos: int) -> bool:
    line_start = code.rfind("\n", 0, pos) + 1
    return bool(re.search(r"\b(?:err)?defer\b", code[line_start:pos]))


def _critical_section(code: str, start: int) -> str:
    """The locked region: up to the matching non-defer `unlock`, else to the enclosing block's end."""
    for m in _UNLOCK_RE.finditer(code, start):
        depth = _depth_between(code, start, m.start())
        if depth < 0:
            break
        if depth == 0 and not _is_defer_unlock(code, m.start()):
            return code[start:m.end()]
    return code[start:_block_end(code, start)]


def _brace_pairs(code: str) -> list:
    """`(open, close)` index pairs for every balanced brace block, in source order."""
    pairs, stack = [], []
    for i, c in enumerate(code):
        if c == "{":
            stack.append(i)
        elif c == "}" and stack:
            pairs.append((stack.pop(), i))
    return pairs


def _region(code: str, pos: int, pairs: list) -> tuple:
    """The innermost block holding `pos`, widened by one level so a sibling guard counts."""
    inside = [(open_i, close_i) for open_i, close_i in pairs if open_i < pos < close_i]
    if not inside:
        return (0, len(code))
    inner = max(inside, key=lambda pair: pair[0])
    outer = [pair for pair in inside if pair[0] < inner[0] and pair[1] > inner[1]]
    return max(outer, key=lambda pair: pair[0]) if outer else inner


def check_mutex_blocking_io(root: str, h: Helpers) -> dict:
    """Count blocking calls inside a held mutex, per production `src/**/*.zig` file."""
    counts: dict = {}
    for rel in h.walk_files(root, "src", ".zig"):
        if not _is_production(rel):
            continue
        code = h.sanitize(h.read_text(os.path.join(root, rel)))
        hits: set = set()
        for m in _LOCK_START_RE.finditer(code):
            section = _critical_section(code, m.end())
            for blocking in _BLOCKING_RE.finditer(section):
                hits.add(m.end() + blocking.start())
        if hits:
            counts[f"mutex-blocking-io|{rel}"] = len(hits)
    return counts


def check_duplicate_security_header(root: str, h: Helpers) -> dict:
    """Count unguarded security-header extractions, per production `src/**/*.zig` file."""
    counts: dict = {}
    for rel in h.walk_files(root, "src", ".zig"):
        if not _is_production(rel):
            continue
        # Header names are string literals (blanked by `sanitize`), so locate them in the
        # comment-stripped text (string literals intact, exact offsets preserved).
        raw = h.read_text(os.path.join(root, rel))
        lower_check = raw.lower()
        if not any(header in lower_check for header in SECURITY_HEADERS):
            continue
        no_comments = _strip_comments_keep_strings(raw)
        no_comments_lower = no_comments.lower()
        code = h.sanitize(raw)
        pairs = _brace_pairs(code)
        regions: set = set()
        for header in SECURITY_HEADERS:
            for pos in _matches(no_comments_lower, header):
                if not any(open_i < pos < close_i for open_i, close_i in pairs):
                    continue  # inside a blanked `test` block or outside any code block
                span = _region(code, pos, pairs)
                body = code[span[0]:span[1]]
                if any(guard in body for guard in _GUARD_TOKENS):
                    continue
                if not _HEADER_ASSIGN_RE.search(body):
                    continue
                regions.add(span)
        if regions:
            counts[f"duplicate-security-header|{rel}"] = len(regions)
    return counts


def _matches(code: str, needle: str) -> list:
    """Every index at which `needle` (a literal with quotes) occurs in `code`."""
    out, start = [], code.find(needle)
    while start >= 0:
        out.append(start)
        start = code.find(needle, start + 1)
    return out


def _test_block_spans(raw: str) -> list:
    """`(test keyword start, closing brace + 1)` for every top-level `test ... { ... }` block.

    Comments, `\\\\` multiline strings and string/char literals are skipped. `.test` field access
    never starts a block; `test "name" {`, `test Foo {` and `test {` all do.
    """
    spans: list = []
    i, n = 0, len(raw)
    depth = 0
    expect_start: int | None = None
    body_start: int | None = None
    while i < n:
        c = raw[i]
        if raw.startswith("//", i) or raw.startswith("\\\\", i):
            nl = raw.find("\n", i)
            if nl < 0:
                break
            i = nl
            continue
        if c in ('"', "'"):
            j = i + 1
            while j < n:
                if raw[j] == "\\":
                    j += 2
                    continue
                if raw[j] == c:
                    j += 1
                    break
                j += 1
            i = j
            continue
        if c.isspace():
            i += 1
            continue
        if c.isalpha() or c == "_":
            j = i
            while j < n and (raw[j].isalnum() or raw[j] == "_"):
                j += 1
            if raw[i:j] == "test" and depth == 0 and (i == 0 or raw[i - 1] != "."):
                expect_start = i
            i = j
            continue
        if c == "{":
            depth += 1
            if expect_start is not None and depth == 1:
                body_start = expect_start
                expect_start = None
            i += 1
            continue
        if c == "}":
            depth -= 1
            if body_start is not None and depth == 0:
                spans.append((body_start, i + 1))
                body_start = None
            i += 1
            continue
        if expect_start is not None and depth == 0 and c != ".":
            expect_start = None
        i += 1
    return spans


def check_scattered_target_mode_branch(root: str, h: Helpers) -> dict:
    """Count `builtin.os.tag` / `builtin.mode` / `ZTS_DEV_` uses outside the boundary files."""
    counts: dict = {}
    for rel in h.walk_files(root, "src", ".zig"):
        if not _is_production(rel):
            continue
        if any(fnmatch.fnmatchcase(rel, pattern) for pattern in ALLOWED_BOUNDARIES):
            continue
        raw = h.read_text(os.path.join(root, rel))
        code = h.sanitize(raw)
        hits = len(TARGET_MODE_CODE_RE.findall(code))
        if "ZTS_DEV_" in raw:
            no_comments = _strip_comments_keep_strings(raw)
            spans = _test_block_spans(raw)
            for m in ZTS_DEV_RE.finditer(no_comments):
                pos = m.start()
                if not any(ts <= pos < te for ts, te in spans):
                    hits += 1
        if hits:
            counts[f"scattered-target-mode-branch|{rel}"] = hits
    return counts


def check_all(root: str, h: Helpers) -> dict:
    """Every guardrail rule, merged into one `{finding key: count}` map."""
    counts: dict = {}
    counts.update(check_mutex_blocking_io(root, h))
    counts.update(check_duplicate_security_header(root, h))
    counts.update(check_scattered_target_mode_branch(root, h))
    return dict(sorted(counts.items()))


def self_test(h: Helpers) -> list:
    """Return failure labels (empty on success)."""
    failures: list = []
    tmp = tempfile.mkdtemp(prefix="zts-guardrail-hygiene-")
    try:
        def write(rel: str, text: str) -> None:
            full = os.path.join(tmp, rel)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8") as fh:
                fh.write(text)

        # (1) mutex-blocking-io: inside the lock -> hit; outside it -> clean; test-only -> ignored.
        write(
            "src/store.zig",
            "fn save(self: *Store, io: Io) !void {\n"
            "    self.state_mu.lock();\n"
            "    defer self.state_mu.unlock();\n"
            "    try io.operate(.{ .file = f, .buffer = buf });\n"
            "    self.state_mu.unlock();\n"
            "    self.other_mutex.lockUncancelable(io) catch {};\n"
            "    try file.writeFile(io, path, .{ .data = \"x\" });\n"
            "    self.other_mutex.unlock();\n"
            "    self.mu.lock();\n"
            "    errdefer self.mu.unlock();\n"
            "    try file.sync();\n"
            "}\n"
            "test \"looks like io\" {\n"
            "    mu.lock();\n"
            "    try io.operate(.{});\n"
            "}\n",
        )
        write(
            "src/unlocked.zig",
            "fn save(io: Io) !void {\n"
            "    try io.operate(.{});\n"
            "    try file.writeFile(io, p, .{});\n"
            "    try file.sync();\n"
            "}\n"
            "fn locked(self: *S, io: Io) !void {\n"
            "    self.mu.lock();\n"
            "    defer self.mu.unlock();\n"
            "    const n = self.count + 1;\n"
            "}\n",
        )
        write("src/store_test.zig", "fn f(self: *S, io: Io) !void {\n    self.mu.lock();\n    try io.operate(.{});\n}\n")

        # (2) duplicate-security-header: unguarded -> hit; guarded -> clean; no header -> clean.
        write(
            "src/headers_bad.zig",
            "fn extract(headers: []Header) Headers {\n"
            "    var out: Headers = .{};\n"
            "    for (headers) |hdr| {\n"
            "        if (std.mem.eql(u8, hdr.name, \"host\")) {\n"
            "            out.host = hdr.value;\n"
            "        }\n"
            "    }\n"
            "    return out;\n"
            "}\n",
        )
        write(
            "src/headers_ok.zig",
            "fn extract(headers: []Header) Headers {\n"
            "    var out: Headers = .{};\n"
            "    var seen = Seen{};\n"
            "    for (headers) |hdr| {\n"
            "        if (std.mem.eql(u8, hdr.name, \"origin\")) {\n"
            "            if (!recordUniqueHeader(&seen, \"origin\")) return error.Duplicate;\n"
            "            out.origin = hdr.value;\n"
            "        }\n"
            "    }\n"
            "    return out;\n"
            "}\n",
        )
        write("src/headers_plain.zig", "fn f(h: Header) void {\n    var out: H = .{};\n    out.host = h.value;\n}\n")
        write("src/headers_test.zig", "fn f(h: []H) void {\n    for (h) |x| {\n        if (eq(x.n, \"host\")) out.host = x.v;\n    }\n}\n")

        # (3) scattered-target-mode-branch: outside the boundary -> hits; boundary -> clean.
        write("src/random.zig", "fn f() bool {\n    return builtin.os.tag == .macos;\n}\n")
        write(
            "src/random_bad.zig",
            "const TOP = \"ZTS_DEV_TOP\";\n"
            "fn f() void {\n"
            "    if (builtin.mode == .Debug) devMode();\n"
            "    const dev = ZTS_DEV_SOCKET;\n"
            "    const env = getenv(\"ZTS_DEV_TOKEN\");\n"
            "}\n"
            "test \"dev\" { const x = \"ZTS_DEV_IGNORED\"; }\n",
        )
        write("src/app_runtime.zig", "fn f() bool {\n    return builtin.os.tag == .windows or builtin.mode == .Debug;\n}\n")
        write("src/webview/linux.zig", "fn f() bool {\n    return builtin.os.tag == .linux;\n}\n")
        write("src/tauri/native_menu.zig", "fn f() bool {\n    return builtin.os.tag == .macos;\n}\n")
        write("src/tauri/plugins/menu.zig", "fn f() bool {\n    return builtin.os.tag == .macos;\n}\n")

        # Verify sanitize preserves exact string length (required for offset reuse).
        probe = "fn f() void { const s = \"http://x\"; // c\n }\n"
        if len(h.sanitize(probe)) != len(probe):
            failures.append("sanitize-length-invariant")

        want_mutex = {"mutex-blocking-io|src/store.zig": 3}
        got_mutex = check_mutex_blocking_io(tmp, h)
        if got_mutex != want_mutex:
            failures.append(f"mutex-blocking-io: {got_mutex!r}")

        want_headers = {"duplicate-security-header|src/headers_bad.zig": 1}
        got_headers = check_duplicate_security_header(tmp, h)
        if got_headers != want_headers:
            failures.append(f"duplicate-security-header: {got_headers!r}")

        want_scatter = {
            "scattered-target-mode-branch|src/random.zig": 1,
            "scattered-target-mode-branch|src/random_bad.zig": 4,
            "scattered-target-mode-branch|src/tauri/plugins/menu.zig": 1,
        }
        got_scatter = check_scattered_target_mode_branch(tmp, h)
        if got_scatter != want_scatter:
            failures.append(f"scattered-target-mode-branch: {got_scatter!r}")

        if set(check_all(tmp, h)) != set(want_mutex) | set(want_headers) | set(want_scatter):
            failures.append(f"check_all: {check_all(tmp, h)!r}")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    return failures
