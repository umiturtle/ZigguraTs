#!/usr/bin/env python3
"""Static hygiene & build-bloat gate for ziggurats (`M6-31`).

Rules
-----
1. page-allocator         -- `std.heap.page_allocator` in production `src/**/*.zig`
                             (outside `test` blocks / `is_test` guards).
2. recording-host-prod    -- `RecordingHost` in `src/wasm/**/*.zig` (outside `test` /
                             `is_test` / `!is_wasm`) or `src/bridge_host.zig` (outside `test` / `is_test`).
3. objc-autoreleasepool   -- non-static `zts_*` Objective-C C-ABI entry points in `src/**/*.m`
                             missing `@autoreleasepool`.
4. build-debug-optimize   -- `.optimize = .debug` on build-time host tools (`embed_main`,
                             `docsite`, `tsgen`, `assets_manifest`) in `build.zig`,
                             `src/build_tools/*.zig`, `examples/*/build.zig`, `src/cli/template.zig`.
5. wasm-dep-optimize      -- `wasm32` executable modules importing host-`.optimize` modules
                             instead of dedicated `wasm_optimize` dependency modules.
6. rodata-html-gz-source  -- `src/build_tools/assets.zig` generating `.html.gz` twins
                             unconditionally when head-injected HTML cannot use gzip twins.
7. wasm-debug-section     -- built `.wasm` artifacts containing `name` / `.debug_*` sections
                             (checked with `--check-artifacts`).
8. rodata-html-gz-binary  -- built native binaries / generated `assets_manifest.zig` embedding
                             unreachable `.html.gz` twins in `.rodata` (checked with `--check-artifacts`).

9. capability-token-forge -- sealed capability tokens forged via `undefined` / `@ptrFromInt`
                             (see `scripts/lib/capability-hygiene.py`).
10. tauri-raw-cwd-fs      -- raw `cwd().openFile/readFileAlloc` in `src/tauri/` outside
                             `fs/scope.zig` / `fs/pinned.zig`
                             (see `scripts/lib/capability-hygiene.py`).
11. mutex-blocking-io     -- blocking I/O while holding a `*mu*.lock(` critical section
                             (see `scripts/lib/guardrail-hygiene.py`).
12. duplicate-security-header -- `host` / `origin` / invoke-key extraction without a
                             duplicate-header guard (see `scripts/lib/guardrail-hygiene.py`).
13. scattered-target-mode-branch -- `builtin.os.tag` / `builtin.mode` / `ZTS_DEV_` outside the
                             OS boundary files (see `scripts/lib/guardrail-hygiene.py`).

Known debt on `develop` is held in `scripts/baselines/static-hygiene.json` (shrink-only).
Run `--ratchet` as M6-33..M6-41 burn down each violation to 0, or `--strict` for zero-debt mode.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import re
import shutil
import struct
import sys
import tempfile
import zlib

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
BASELINE = os.path.join("scripts", "baselines", "static-hygiene.json")
LIB_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lib")


def load_lib(stem: str):
    """Load `scripts/lib/<stem>.py` by path — kebab-case module names are not importable."""
    name = stem.replace("-", "_")
    path = os.path.normpath(os.path.join(LIB_DIR, f"{stem}.py"))
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise SystemExit(f"ERR cannot load {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


capability_hygiene = load_lib("capability-hygiene")
guardrail_hygiene = load_lib("guardrail-hygiene")

WASM_DEBUG_SECTIONS = {"name", "sourceMappingURL", "external_debug_info"}
SKIP_DIRS = {".git", ".zig-cache", "zig-cache", "zig-out", "zig-pkg", "node_modules", "vendor", "__pycache__"}

OBJC_ENTRY_RE = re.compile(
    r"^(?!static\b|typedef\b|extern\b)[A-Za-z_][\w\s\*]*?\b(zts_[A-Za-z0-9_]+)\s*\([^;{}]*\)\s*\{",
    re.M,
)
DEBUG_OPT_RE = re.compile(r"\.optimize\s*=\s*\.debug\b")
TEST_KW_RE = re.compile(r"\btest\b")
WASM_TARGET_RE = re.compile(r"\.(?:target\s*=\s*wasm_target|cpu_arch\s*=\s*\.wasm32)\b")
ARTIFACT_PREFIXES = ("wasm-debug-section|", "rodata-html-gz-manifest|", "rodata-html-gz-binary|")


def read_text(path: str) -> str:
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def strip_comments_and_strings(text: str, *, zig_multiline: bool = True, c_block: bool = False) -> str:
    """Blank comments and literals while preserving line numbers."""
    chars = list(text)
    i, n = 0, len(text)
    at_line_start = True

    def blank(a: int, b: int) -> None:
        for k in range(a, min(b, n)):
            if chars[k] != "\n":
                chars[k] = " "

    while i < n:
        c = text[i]
        if c == "\n":
            at_line_start = True
            i += 1
            continue
        if at_line_start and c in " \t\r":
            i += 1
            continue
        if zig_multiline and at_line_start and c == "\\" and i + 1 < n and text[i + 1] == "\\":
            j = text.find("\n", i)
            end = n if j == -1 else j
            blank(i, end)
            i = end
            continue
        at_line_start = False
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            j = text.find("\n", i)
            end = n if j == -1 else j
            blank(i, end)
            i = end
            continue
        if c_block and c == "/" and i + 1 < n and text[i + 1] == "*":
            j = text.find("*/", i + 2)
            end = n if j == -1 else j + 2
            blank(i, end)
            i = end
            continue
        if c in ('"', "'"):
            quote, j = c, i + 1
            while j < n:
                if text[j] == "\\":
                    j += 2
                    continue
                if text[j] == quote:
                    j += 1
                    break
                j += 1
            blank(i, j)
            i = j
            continue
        i += 1
    return "".join(chars)


def match_brace(text: str, open_idx: int) -> int | None:
    depth = 0
    for i in range(open_idx, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return i + 1
    return None


def strip_zig_test_blocks(sanitized: str) -> str:
    """Blank `test { ... }` and `test "..." { ... }` blocks from sanitized Zig code."""
    chars = list(sanitized)
    i, n = 0, len(sanitized)
    while i < n:
        m = TEST_KW_RE.search(sanitized, i)
        if not m:
            break
        start, j = m.start(), m.end()
        while j < n and sanitized[j] in " \t\r\n":
            j += 1
        if j < n and sanitized[j] == "{":
            end = match_brace(sanitized, j)
            if end is not None:
                for k in range(start, end):
                    if chars[k] != "\n":
                        chars[k] = " "
                i = end
                continue
        i = m.end()
    return "".join(chars)


def is_test_guarded(prod_code: str, match_start: int, allow_non_wasm: bool = False) -> bool:
    line_start = prod_code.rfind("\n", 0, match_start) + 1
    ctx_start = prod_code.rfind("\n", 0, max(0, line_start - 1)) + 1
    window = prod_code[ctx_start:match_start]
    for pat in (r"\bif\s*\([^)!]*\bis_test\b",) + ((r"\bif\s*\([^)]*!\s*is_wasm\b",) if allow_non_wasm else ()):
        m = re.search(pat, window)
        if m and "else" not in window[m.start():]:
            return True
    return False


def walk_files(root: str, top_dir: str, suffix: str) -> list[str]:
    base_dir = os.path.join(root, top_dir)
    if not os.path.isdir(base_dir):
        return []
    out: list[str] = []
    for base, dirs, files in os.walk(base_dir):
        dirs[:] = sorted(d for d in dirs if not d.startswith(".") and d not in SKIP_DIRS)
        for name in sorted(files):
            if name.endswith(suffix):
                full = os.path.join(base, name)
                if os.path.isfile(full) and not os.path.islink(full):
                    out.append(os.path.relpath(full, root).replace(os.sep, "/"))
    return out


def build_dir_modules(root: str) -> list[str]:
    """`build/*.zig` — the split build modules, when the project has them."""
    return [rel for rel in walk_files(root, "build", ".zig") if rel.count("/") == 1]


def check_page_allocator(root: str) -> dict[str, int]:
    counts: dict[str, int] = {}
    pat = re.compile(r"\bstd\s*\.\s*heap\s*\.\s*page_allocator\b")
    for rel in walk_files(root, "src", ".zig"):
        if rel.endswith("_test.zig"):
            continue
        code = strip_zig_test_blocks(strip_comments_and_strings(read_text(os.path.join(root, rel))))
        hits = [m for m in pat.finditer(code) if not is_test_guarded(code, m.start())]
        if hits:
            counts[f"page-allocator|{rel}"] = len(hits)
    return counts


def check_recording_host(root: str) -> dict[str, int]:
    counts: dict[str, int] = {}
    pat = re.compile(r"\bRecordingHost\b")
    targets = [(rel, True) for rel in walk_files(root, "src/wasm", ".zig")]
    if os.path.isfile(os.path.join(root, "src/bridge_host.zig")):
        targets.append(("src/bridge_host.zig", False))
    for rel, allow_non_wasm in targets:
        if rel.endswith("_test.zig"):
            continue
        code = strip_zig_test_blocks(strip_comments_and_strings(read_text(os.path.join(root, rel))))
        hits = [m for m in pat.finditer(code) if not is_test_guarded(code, m.start(), allow_non_wasm)]
        if hits:
            counts[f"recording-host-prod|{rel}"] = len(hits)
    return counts


def check_objc_autoreleasepool(root: str) -> dict[str, int]:
    counts: dict[str, int] = {}
    for rel in walk_files(root, "src", ".m"):
        raw = read_text(os.path.join(root, rel))
        clean = strip_comments_and_strings(raw, zig_multiline=False, c_block=True)
        for m in OBJC_ENTRY_RE.finditer(clean):
            fn_name, brace_open = m.group(1), m.end() - 1
            brace_end = match_brace(clean, brace_open)
            if brace_end is None:
                continue
            body = clean[brace_open:brace_end]
            if any(tok in body for tok in ("[", "@", "__bridge", "NS", "WK", "CG")) and "@autoreleasepool" not in body:
                counts[f"objc-autoreleasepool|{rel}|{fn_name}"] = 1
    return counts


def extract_zig_multiline(text: str, const_name: str) -> str:
    m = re.search(rf"\bconst\s+{re.escape(const_name)}\s*=\s*\n", text)
    if not m:
        return ""
    lines: list[str] = []
    for line in text[m.end():].splitlines():
        s = line.lstrip()
        if s.startswith("\\\\"):
            lines.append(s[2:])
        elif s == ";":
            break
    return "\n".join(lines)


def check_build_debug_optimize(root: str) -> dict[str, int]:
    counts: dict[str, int] = {}
    files = (["build.zig"] if os.path.isfile(os.path.join(root, "build.zig")) else []) + walk_files(root, "src/build_tools", ".zig")
    files += build_dir_modules(root)
    files += [p for p in walk_files(root, "examples", "build.zig") if os.path.basename(p) == "build.zig"]
    for rel in sorted(set(files)):
        code = strip_zig_test_blocks(strip_comments_and_strings(read_text(os.path.join(root, rel))))
        n = len(DEBUG_OPT_RE.findall(code))
        if n > 0:
            counts[f"build-debug-optimize|{rel}"] = n
    tmpl = os.path.join(root, "src/cli/template.zig")
    if os.path.isfile(tmpl):
        embedded = extract_zig_multiline(read_text(tmpl), "build_zig")
        if embedded:
            n = len(DEBUG_OPT_RE.findall(strip_comments_and_strings(embedded)))
            if n > 0:
                counts["build-debug-optimize|src/cli/template.zig"] = n
    return counts


def check_wasm_dep_optimize(root: str) -> dict[str, int]:
    counts: dict[str, int] = {}
    candidates = ["build.zig"] + build_dir_modules(root)
    candidates += [p for p in walk_files(root, "examples", "build.zig") if os.path.basename(p) == "build.zig"]
    for rel in candidates:
        full = os.path.join(root, rel)
        if not os.path.isfile(full):
            continue
        code = strip_zig_test_blocks(strip_comments_and_strings(read_text(full)))
        host_deps = set(re.findall(r"\bconst\s+([A-Za-z_]\w*)\s*=\s*b\.dependency\([^;]*?\.optimize\s*=\s*optimize\b", code, re.S))
        host_mods = set(re.findall(r"\bconst\s+([A-Za-z_]\w*)\s*=\s*b\.addModule\([^;]*?\.optimize\s*=\s*optimize\b", code, re.S))
        for hd in host_deps:
            host_mods.update(re.findall(rf"\bconst\s+([A-Za-z_]\w*)\s*=\s*{re.escape(hd)}\.module\(", code))
        host_lists: set[str] = set()
        for m in re.finditer(r"\bconst\s+([A-Za-z_]\w*)\s*:[^=]*=\s*&\.\{", code):
            end = match_brace(code, m.end() - 1)
            if not end:
                continue
            body = code[m.end() - 1 : end]
            if any(re.search(rf"\b{re.escape(hm)}\b", body) for hm in host_mods) or any(
                re.search(rf"\b{re.escape(hd)}\.module\(", body) for hd in host_deps
            ):
                host_lists.add(m.group(1))
        for m in re.finditer(r"\bb\.createModule\s*\(\s*\.\{", code):
            end = match_brace(code, m.end() - 1)
            if not end:
                continue
            body = code[m.end() - 1 : end]
            if not WASM_TARGET_RE.search(body):
                continue
            imp_m = re.search(r"\.imports\s*=\s*([A-Za-z_]\w*|&\.\{)", body)
            if not imp_m:
                continue
            rhs = imp_m.group(1)
            bad = rhs in host_lists
            if not bad and rhs == "&.{":
                ib_end = match_brace(body, imp_m.end() - 1)
                ib = body[imp_m.end() - 1 : ib_end] if ib_end else ""
                bad = any(re.search(rf"\.module\s*=\s*{re.escape(hm)}\b", ib) for hm in host_mods) or any(
                    re.search(rf"\b{re.escape(hd)}\.module\(", ib) for hd in host_deps
                )
            if bad:
                counts[f"wasm-dep-optimize|{rel}"] = counts.get(f"wasm-dep-optimize|{rel}", 0) + 1
    return counts


def strip_line_comments(text: str) -> str:
    """Blank Zig `//` comments while preserving string literals and line positions."""
    chars = list(text)
    i, n = 0, len(text)
    at_line_start = True
    while i < n:
        c = text[i]
        if c == "\n":
            at_line_start = True
            i += 1
            continue
        if at_line_start and c in " \t\r":
            i += 1
            continue
        if at_line_start and c == "\\" and i + 1 < n and text[i + 1] == "\\":
            j = text.find("\n", i)
            i = n if j == -1 else j
            continue
        at_line_start = False
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            j = text.find("\n", i)
            end = n if j == -1 else j
            for k in range(i, end):
                chars[k] = " "
            i = end
            continue
        if c in ('"', "'"):
            quote, j = c, i + 1
            while j < n:
                if text[j] == "\\":
                    j += 2
                    continue
                if text[j] == quote:
                    j += 1
                    break
                j += 1
            i = j
            continue
        i += 1
    return "".join(chars)


def check_rodata_html_gz_source(root: str) -> dict[str, int]:
    rel = "src/build_tools/assets.zig"
    full = os.path.join(root, rel)
    if not os.path.isfile(full):
        return {}
    raw = read_text(full)
    code = strip_zig_test_blocks(strip_comments_and_strings(raw))
    m = re.search(r"\bif\s*\(\s*opts\s*\.\s*gzip\s*\)\s*\{", code)
    if not m:
        return {}
    end = match_brace(code, m.end() - 1)
    if end is None:
        return {}
    no_comments_block = strip_line_comments(raw)[m.start():end]
    if any(tok in no_comments_block for tok in (".html", "shouldGzip", "shouldCompress", "isCompressible", "isIncompressible")):
        return {}
    return {f"rodata-html-gz-source|{rel}": 1}


def read_uleb128(data: bytes, pos: int) -> tuple[int, int]:
    val = shift = 0
    while pos < len(data):
        b = data[pos]
        pos += 1
        val |= (b & 0x7F) << shift
        if (b & 0x80) == 0:
            return val, pos
        shift += 7
    raise ValueError("truncated uleb128")


def scan_wasm_debug_sections(wasm_bytes: bytes) -> list[str]:
    if len(wasm_bytes) < 8 or wasm_bytes[:8] != b"\x00asm\x01\x00\x00\x00":
        return []
    found: list[str] = []
    pos = 8
    while pos < len(wasm_bytes):
        sec_id = wasm_bytes[pos]
        pos += 1
        sec_len, pos = read_uleb128(wasm_bytes, pos)
        sec_end = pos + sec_len
        if sec_end > len(wasm_bytes):
            break
        if sec_id == 0:
            name_len, npos = read_uleb128(wasm_bytes, pos)
            if npos + name_len <= sec_end:
                name = wasm_bytes[npos : npos + name_len].decode("utf-8", errors="replace")
                if name in WASM_DEBUG_SECTIONS or name.startswith(".debug_"):
                    found.append(name)
        pos = sec_end
    return sorted(set(found))


def extract_elf_rodata(elf_bytes: bytes) -> bytes | None:
    if len(elf_bytes) < 64 or elf_bytes[:4] != b"\x7fELF" or elf_bytes[4] != 2:
        return None
    endian = "<" if elf_bytes[5] == 1 else ">" if elf_bytes[5] == 2 else ""
    if not endian:
        return None
    e_shoff = struct.unpack_from(f"{endian}Q", elf_bytes, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from(f"{endian}HHH", elf_bytes, 58)
    if e_shoff == 0 or e_shnum == 0 or e_shstrndx >= e_shnum:
        return None
    str_hdr_off = e_shoff + e_shstrndx * e_shentsize
    if str_hdr_off + e_shentsize > len(elf_bytes):
        return None
    shstr_off, shstr_size = struct.unpack_from(f"{endian}QQ", elf_bytes, str_hdr_off + 24)
    shstr = elf_bytes[shstr_off : shstr_off + shstr_size]
    for idx in range(e_shnum):
        hdr_off = e_shoff + idx * e_shentsize
        if hdr_off + e_shentsize > len(elf_bytes):
            break
        sh_name = struct.unpack_from(f"{endian}I", elf_bytes, hdr_off)[0]
        end_name = shstr.find(b"\x00", sh_name)
        if shstr[sh_name : len(shstr) if end_name == -1 else end_name] == b".rodata":
            off, sz = struct.unpack_from(f"{endian}QQ", elf_bytes, hdr_off + 24)
            return elf_bytes[off : off + sz]
    return None


def has_embedded_html_gz(blob: bytes) -> bool:
    rodata = extract_elf_rodata(blob)
    haystack = rodata if rodata is not None else blob
    magic = b"\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03"
    pos = 0
    while (idx := haystack.find(magic, pos)) >= 0:
        try:
            sample = zlib.decompressobj(16 + zlib.MAX_WBITS).decompress(haystack[idx : idx + 256 * 1024], 4096).lower()
            if b"<!doctype html" in sample or b"<html" in sample:
                return True
        except zlib.error:
            pass
        pos = idx + 1
    return False


def discover_artifacts(root: str, scan_cache: bool) -> tuple[list[str], list[str], list[str]]:
    wasms: list[str] = []
    bins: list[str] = []
    manifests: list[str] = []
    search_roots = ["zig-out"]
    ex_dir = os.path.join(root, "examples")
    if os.path.isdir(ex_dir):
        search_roots += sorted(
            os.path.relpath(p, root).replace(os.sep, "/")
            for p in (os.path.join(ex_dir, d, "zig-out") for d in os.listdir(ex_dir))
            if os.path.isdir(p)
        )
    if scan_cache:
        search_roots.append(".zig-cache/o")
    for sr in search_roots:
        full_sr = os.path.join(root, sr)
        if not os.path.isdir(full_sr):
            continue
        for base, _dirs, files in os.walk(full_sr):
            for name in sorted(files):
                full = os.path.join(base, name)
                if not os.path.isfile(full) or os.path.islink(full):
                    continue
                rel = os.path.relpath(full, root).replace(os.sep, "/")
                if name.endswith(".wasm"):
                    wasms.append(rel)
                elif name == "assets_manifest.zig":
                    manifests.append(rel)
                elif os.path.basename(base) == "bin" and not name.endswith((".d", ".pdb", ".o", ".a")):
                    bins.append(rel)
    return sorted(set(wasms)), sorted(set(bins)), sorted(set(manifests))


def check_artifacts(root: str, scan_cache: bool) -> dict[str, int]:
    counts: dict[str, int] = {}
    wasms, bins, manifests = discover_artifacts(root, scan_cache)
    for rel in wasms:
        with open(os.path.join(root, rel), "rb") as fh:
            for sec in scan_wasm_debug_sections(fh.read()):
                counts[f"wasm-debug-section|{rel}|{sec}"] = 1
    for rel in manifests:
        hits = re.findall(r'@embedFile\("files/[^"]+\.html\.gz"\)', read_text(os.path.join(root, rel)))
        if hits:
            counts[f"rodata-html-gz-manifest|{rel}"] = len(hits)
    for rel in bins:
        with open(os.path.join(root, rel), "rb") as fh:
            if has_embedded_html_gz(fh.read()):
                counts[f"rodata-html-gz-binary|{rel}"] = 1
    return counts


def sanitize(text: str) -> str:
    """Production view of a Zig file: comments, literals and `test` bodies removed."""
    return strip_zig_test_blocks(strip_comments_and_strings(text))


def capability_helpers() -> capability_hygiene.Helpers:
    return capability_hygiene.Helpers(walk_files, read_text, sanitize)


def guardrail_helpers() -> guardrail_hygiene.Helpers:
    return guardrail_hygiene.Helpers(walk_files, read_text, sanitize)


def collect_findings(root: str, include_artifacts: bool, scan_cache: bool) -> dict[str, int]:
    counts: dict[str, int] = {}
    for fn in (
        check_page_allocator,
        check_recording_host,
        check_objc_autoreleasepool,
        check_build_debug_optimize,
        check_wasm_dep_optimize,
        check_rodata_html_gz_source,
    ):
        counts.update(fn(root))
    counts.update(capability_hygiene.check_capability_token_forge(root, capability_helpers()))
    counts.update(capability_hygiene.check_tauri_raw_cwd_fs(root, capability_helpers()))
    counts.update(guardrail_hygiene.check_all(root, guardrail_helpers()))
    if include_artifacts:
        counts.update(check_artifacts(root, scan_cache))
    return dict(sorted(counts.items()))


def load_baseline(root: str) -> dict[str, int]:
    path = os.path.join(root, BASELINE)
    if not os.path.isfile(path):
        return {}
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict):
        raise SystemExit(f"ERR {BASELINE}: expected a JSON object")
    for k, v in data.items():
        if not isinstance(k, str) or not isinstance(v, int) or isinstance(v, bool) or v <= 0:
            raise SystemExit(f"ERR {BASELINE}: '{k}' must map to a positive integer")
    return dict(sorted(data.items()))


def write_baseline(root: str, baseline: dict[str, int]) -> None:
    path = os.path.join(root, BASELINE)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(dict(sorted(baseline.items())), fh, indent=2)
        fh.write("\n")


def evaluate(
    findings: dict[str, int],
    baseline: dict[str, int],
    strict: bool,
    check_artifacts_active: bool,
) -> tuple[list[str], list[str]]:
    errors: list[str] = []
    notices: list[str] = []
    if strict:
        for k, n in sorted(findings.items()):
            errors.append(f"strict: {k} (count={n})")
        for k, rec in sorted(baseline.items()):
            errors.append(f"strict-baseline: {BASELINE} still contains '{k}' (count={rec})")
        return errors, notices
    for k, actual in sorted(findings.items()):
        rec = baseline.get(k)
        if rec is None:
            errors.append(f"new: {k} (count={actual})")
        elif actual > rec:
            errors.append(f"grew: {k} grew {rec} -> {actual}")
        elif actual < rec:
            notices.append(f"{k} shrank {rec} -> {actual}; run --ratchet to lock it in")
    for k, rec in sorted(baseline.items()):
        if k.startswith(ARTIFACT_PREFIXES) and not check_artifacts_active:
            continue
        if k not in findings:
            notices.append(f"{k} resolved (was {rec}); run --ratchet to remove from baseline")
    return errors, notices


def ratchet_baseline(
    findings: dict[str, int],
    baseline: dict[str, int],
    check_artifacts_active: bool,
) -> tuple[dict[str, int], list[str]]:
    errors: list[str] = []
    out: dict[str, int] = {}
    for k, actual in sorted(findings.items()):
        rec = baseline.get(k)
        if rec is None:
            errors.append(f"new: {k} (count={actual}) cannot be added via --ratchet")
        elif actual > rec:
            errors.append(f"grew: {k} grew {rec} -> {actual}; fix growth before --ratchet")
        else:
            out[k] = actual
    if not check_artifacts_active:
        for k, rec in sorted(baseline.items()):
            if k.startswith(ARTIFACT_PREFIXES):
                out.setdefault(k, rec)
    return dict(sorted(out.items())), errors


def run(root: str, args: argparse.Namespace) -> int:
    findings = collect_findings(root, args.check_artifacts, args.scan_cache)
    if args.write_baseline:
        write_baseline(root, findings)
        print(f"OK static-hygiene baseline written entries={len(findings)} total={sum(findings.values())} -> {BASELINE}")
        return 0
    baseline = load_baseline(root)
    if args.ratchet:
        new_base, r_errs = ratchet_baseline(findings, baseline, args.check_artifacts)
        if r_errs:
            print(f"Static hygiene --ratchet FAILED ({len(r_errs)}):", file=sys.stderr)
            for e in r_errs:
                print(f"  - {e}", file=sys.stderr)
            return 1
        if new_base != baseline:
            write_baseline(root, new_base)
            for k in sorted(set(baseline) | set(new_base)):
                if baseline.get(k) != new_base.get(k):
                    print(f"ratchet: {k}: {baseline.get(k)} -> {new_base.get(k, '(removed)')}")
        else:
            print("ratchet: static-hygiene baseline already tight")
        baseline = new_base
    errors, notices = evaluate(findings, baseline, args.strict, args.check_artifacts)
    for n in notices:
        print(f"note: {n}")
    if errors:
        print(f"Static hygiene check FAILED ({len(errors)}):", file=sys.stderr)
        for e in errors:
            print(f"  - {e}", file=sys.stderr)
        return 1
    print(
        f"OK static-hygiene findings={sum(findings.values())} ({len(findings)} entries) "
        f"known={sum(baseline.values())} ({len(baseline)} entries) strict={int(args.strict)}"
    )
    return 0


def build_synthetic_wasm(sections: list[tuple[int, bytes]]) -> bytes:
    out = bytearray(b"\x00asm\x01\x00\x00\x00")
    for sec_id, payload in sections:
        out.append(sec_id)
        n = len(payload)
        while True:
            b = n & 0x7F
            n >>= 7
            out.append(b | (0x80 if n else 0))
            if not n:
                break
        out.extend(payload)
    return bytes(out)


def build_synthetic_elf_rodata(rodata: bytes) -> bytes:
    shstr = b"\x00.shstrtab\x00.rodata\x00"
    ro_off, shstr_off = 64, 64 + len(rodata)
    shoff = shstr_off + len(shstr)
    ehdr, sh0, sh1, sh2 = bytearray(64), bytearray(64), bytearray(64), bytearray(64)
    ehdr[0:4], ehdr[4], ehdr[5] = b"\x7fELF", 2, 1
    struct.pack_into("<H", ehdr, 16, 2)
    struct.pack_into("<Q", ehdr, 40, shoff)
    struct.pack_into("<HHH", ehdr, 58, 64, 3, 1)
    struct.pack_into("<IIQQQQ", sh1, 0, 1, 3, 0, 0, shstr_off, len(shstr))
    struct.pack_into("<IIQQQQ", sh2, 0, 11, 1, 2, 0, ro_off, len(rodata))
    return bytes(ehdr) + rodata + shstr + bytes(sh0) + bytes(sh1) + bytes(sh2)


def self_test() -> int:
    failures: list[str] = []
    expect = lambda cond, label: None if cond else failures.append(label)
    tmp = tempfile.mkdtemp(prefix="zts-static-hygiene-")
    try:
        def write(rel: str, text: str | bytes) -> None:
            full = os.path.join(tmp, rel)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "wb" if isinstance(text, bytes) else "w", **({} if isinstance(text, bytes) else {"encoding": "utf-8"})) as fh:
                fh.write(text)

        write("src/prod.zig", 'const a = std.heap.page_allocator;\n// std.heap.page_allocator\nconst s = "std.heap.page_allocator";\nfn ok() Allocator { return if (builtin.is_test) std.heap.page_allocator else gpa; }\nfn bad_neg() Allocator { return if (!builtin.is_test) std.heap.page_allocator else gpa; }\ntest "ok" { _ = std.heap.page_allocator; }\n')
        write("src/wasm/host.zig", "pub const H = struct { rec: RecordingHost };\ntest { _ = RecordingHost; }\n")
        write("src/bridge_host.zig", "pub const B = struct { rec: RecordingHost };\ntest { _ = RecordingHost; }\n")
        write("src/webview/macos_shim.m", "static void zts_helper(void) { [NSObject new]; }\n// void zts_commented(void) { [NSObject new]; }\nvoid zts_pure_c(void *p) { free(p); }\nvoid zts_good(void) { @autoreleasepool { [NSObject new]; } }\nvoid zts_bad(void) { [NSObject new]; }\n")
        write("build.zig", 'pub fn build(b: *std.Build) void { const core_mod = b.addModule("zts_core", .{ .optimize = optimize }); const doc_exe = b.addExecutable(.{ .root_module = b.createModule(.{ .optimize = .debug }) }); const wasm_mod = b.createModule(.{ .target = wasm_target, .optimize = wasm_optimize, .imports = &.{ .{ .name = "zts_core", .module = core_mod } } }); _ = doc_exe; _ = wasm_mod; }\n')
        write("examples/demo/build.zig", 'pub fn build(b: *std.Build) void { const dep = b.dependency("z_ts", .{ .target = target, .optimize = optimize }); const zts_core = dep.module("zts_core"); const app_imports: []const Import = &.{ .{ .name = "zts_core", .module = zts_core } }; const wm = b.createModule(.{ .target = wasm_target, .optimize = wasm_optimize, .imports = app_imports }); _ = wm; }\n')
        write("src/build_tools/assets.zig", "pub fn build(opts: Opts) void { if (opts.gzip) { // TODO: skip .html\n _ = gzipAlloc(); } }\n")

        findings = collect_findings(tmp, include_artifacts=False, scan_cache=False)
        want = {
            "page-allocator|src/prod.zig": 2,
            "recording-host-prod|src/wasm/host.zig": 1,
            "recording-host-prod|src/bridge_host.zig": 1,
            "objc-autoreleasepool|src/webview/macos_shim.m|zts_bad": 1,
            "build-debug-optimize|build.zig": 1,
            "wasm-dep-optimize|build.zig": 1,
            "wasm-dep-optimize|examples/demo/build.zig": 1,
            "rodata-html-gz-source|src/build_tools/assets.zig": 1,
        }
        expect(findings == want, f"findings mismatch: {findings!r} vs {want!r}")

        bad_wasm = build_synthetic_wasm([(0, b"\x04name\x01\x00"), (0, b"\x0b.debug_info\x00")])
        expect(scan_wasm_debug_sections(bad_wasm) == [".debug_info", "name"], "wasm debug sections")
        expect(scan_wasm_debug_sections(build_synthetic_wasm([(1, b"\x00")])) == [], "clean wasm")

        comp = zlib.compressobj(6, zlib.DEFLATED, 16 + zlib.MAX_WBITS)
        gz = comp.compress(b"<!doctype html><html><body>hi</body></html>") + comp.flush()
        gz = gz[:4] + b"\x00\x00\x00\x00\x00\x03" + gz[10:]
        expect(has_embedded_html_gz(build_synthetic_elf_rodata(b"pad" + gz + b"tail")), "elf rodata html.gz")
        expect(not has_embedded_html_gz(build_synthetic_elf_rodata(b"plain text")), "clean elf")

        expect(len(evaluate(findings, findings, strict=True, check_artifacts_active=False)[0]) > 0, "strict fails")
        expect(evaluate(findings, findings, strict=False, check_artifacts_active=False)[0] == [], "baseline passes")
        expect(len(evaluate(dict(findings, **{"page-allocator|src/prod.zig": 3}), findings, strict=False, check_artifacts_active=False)[0]) == 1, "growth fails")
        shrunk = {k: v for k, v in findings.items() if k != "rodata-html-gz-source|src/build_tools/assets.zig"}
        ratcheted, r_errs = ratchet_baseline(shrunk, findings, check_artifacts_active=False)
        expect(not r_errs and "rodata-html-gz-source|src/build_tools/assets.zig" not in ratcheted, "ratchet drops")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    failures.extend(capability_hygiene.self_test(capability_helpers()))
    failures.extend(guardrail_hygiene.self_test(guardrail_helpers()))
    if failures:
        for f in failures:
            print(f"ERR self-test {f}", file=sys.stderr)
        return 1
    print("OK static-hygiene self-test cases=12 guardrail-rules=3")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--self-test", action="store_true", help="run built-in self-tests")
    parser.add_argument("--ratchet", action="store_true", help="tighten baseline to current counts (shrink-only)")
    parser.add_argument("--strict", action="store_true", help="fail on any violation or non-empty baseline")
    parser.add_argument("--write-baseline", action="store_true", help="write baseline from current findings")
    parser.add_argument("--check-artifacts", action="store_true", help="scan built .wasm and binaries in zig-out/")
    parser.add_argument("--scan-cache", action="store_true", help="also scan .zig-cache/o/ for artifacts")
    args = parser.parse_args()
    return self_test() if args.self_test else run(REPO_ROOT, args)


if __name__ == "__main__":
    sys.exit(main())
