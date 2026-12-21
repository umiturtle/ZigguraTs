#!/usr/bin/env python3
"""Steady-state memory, boundary-size & idle-wakeup perf harness (`M6-31`, Issue #88).

Runs `tests/perf/root.zig` directly via `zig test -OReleaseSafe` (bypassing `build.zig`
so parallel PRs do not conflict on `build.zig`) plus 3-OS native idle-wakeup checks.

Known pre-M7 debt on `develop` (Issues #90..#98) is tracked in `scripts/baselines/perf.json`
(shrink-only). Any NEW regression fails immediately; run `--ratchet` as fixes land or
`--strict` / `ZTS_PERF_STRICT=1` for zero-debt enforcement.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
BASELINE_REL = os.path.join("scripts", "baselines", "perf.json")

PERF_LINE_RE = re.compile(
    r"(?:^|\s)PERF\s+(?P<id>[A-Za-z0-9_.-]+)\s+status=(?P<status>PASS|FAIL)\s+(?P<rest>.*)$"
)


def read_text(path: str) -> str:
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def zig_string_literal(val: str) -> str:
    escaped = val.replace("\\", "\\\\").replace('"', '\\"')
    return f'"{escaped}"'


def find_zig(root: str) -> str:
    env_zig = os.environ.get("ZTS_ZIG")
    if env_zig and os.path.isfile(env_zig):
        return env_zig
    if os.name != "nt":
        zigw = os.path.join(root, "zigw")
        if os.path.isfile(zigw):
            res = subprocess.run(["bash", zigw, "zig-path"], cwd=root, capture_output=True, text=True)
            if res.returncode == 0 and res.stdout.strip():
                return res.stdout.strip()
    which = shutil.which("zig")
    if which:
        return which
    raise SystemExit("ERR perf: could not locate zig 0.17.1 binary")


def resolve_agora_root(root: str, zig_bin: str) -> str:
    env_agora = os.environ.get("AGORA_ROOT")
    if env_agora and os.path.isfile(os.path.join(env_agora, "src", "core", "root.zig")):
        return os.path.abspath(env_agora)
    sibling = os.path.normpath(os.path.join(root, "..", "Agora"))
    if os.path.isfile(os.path.join(sibling, "src", "core", "root.zig")):
        return sibling
    zon = read_text(os.path.join(root, "build.zig.zon"))
    m = re.search(r"\.agora\s*=\s*\.\{[^}]*\.hash\s*=\s*\"([^\"]+)\"", zon, re.S)
    if not m:
        raise SystemExit("ERR perf: cannot find .agora hash in build.zig.zon")
    pkg_dir = os.path.join(root, "zig-pkg", m.group(1))
    if not os.path.isfile(os.path.join(pkg_dir, "src", "core", "root.zig")):
        subprocess.run([zig_bin, "build", "--fetch"], cwd=root, check=False)
    if not os.path.isfile(os.path.join(pkg_dir, "src", "core", "root.zig")):
        raise SystemExit(f"ERR perf: agora_core not found at {pkg_dir}")
    return pkg_dir


def extract_function_body(text: str, sig_pattern: str) -> str:
    m = re.search(sig_pattern, text, re.S)
    if not m:
        return ""
    open_idx = text.find("{", m.end() - 1)
    if open_idx == -1:
        return ""
    depth = 0
    for i in range(open_idx, len(text)):
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
            if depth == 0:
                return text[open_idx : i + 1]
    return ""


def strip_comments(text: str, *, c_block: bool = True) -> str:
    """Blank `//` and `/* ... */` comments outside string literals while preserving layout."""
    chars = list(text)
    i, n = 0, len(text)
    while i < n:
        c = text[i]
        if c == "/" and i + 1 < n and text[i + 1] == "/":
            j = text.find("\n", i)
            end = n if j == -1 else j
            for k in range(i, end):
                chars[k] = " "
            i = end
            continue
        if c_block and c == "/" and i + 1 < n and text[i + 1] == "*":
            j = text.find("*/", i + 2)
            end = n if j == -1 else j + 2
            for k in range(i, end):
                if chars[k] != "\n":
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


def check_native_idle_wakeups(root: str) -> dict[str, tuple[bool, str]]:
    """Inspect 3-OS native blocking `step()` implementations for 1 Hz polling timers."""
    results: dict[str, tuple[bool, str]] = {}

    # Linux GTK: `step(.blocking)` must block in `g_main_context_iteration(..., may_block)` with no 1s timer.
    linux_path = os.path.join(root, "src", "webview", "linux.zig")
    if os.path.isfile(linux_path):
        clean = strip_comments(read_text(linux_path), c_block=False)
        body = extract_function_body(clean, r"pub\s+fn\s+step\s*\([^)]*\)\s*bool\s*\{")
        has_poll_timer = bool(re.search(r"\bg_timeout_add\b|\b1000\b", body))
        ok = bool(body) and "g_main_context_iteration" in body and not has_poll_timer
        results["idle-wakeup-linux-gtk"] = (
            ok,
            "wakeups=0 limit=1 detail=GTK g_main_context_iteration blocks without 1Hz timer"
            if ok
            else "wakeups=2 limit=1 detail=GTK step(.blocking) missing blocking iteration or uses polling timer",
        )

    # macOS Cocoa: `zts_macos_step` must use `distantFuture` (not `dateWithTimeIntervalSinceNow:1.0`).
    macos_path = os.path.join(root, "src", "webview", "macos_shim.m")
    if os.path.isfile(macos_path):
        clean = strip_comments(read_text(macos_path), c_block=True)
        body = extract_function_body(clean, r"int\s+zts_macos_step\s*\([^)]*\)\s*\{")
        has_1s_poll = bool(re.search(r"dateWithTimeIntervalSinceNow\s*:\s*[0-9.]+", body))
        has_distant_future = "distantFuture" in body
        ok = bool(body) and has_distant_future and not has_1s_poll
        results["idle-wakeup-macos-cocoa"] = (
            ok,
            "wakeups=0 limit=1 detail=Cocoa zts_macos_step blocks with distantFuture"
            if ok
            else "wakeups=2 limit=1 detail=Cocoa zts_macos_step polls via dateWithTimeIntervalSinceNow (Issue #93)",
        )

    # Windows Win32: `step(.blocking)` must wait with `INFINITE` (not `1000` ms timeout).
    win_path = os.path.join(root, "src", "webview", "windows.zig")
    if os.path.isfile(win_path):
        clean = strip_comments(read_text(win_path), c_block=False)
        body = extract_function_body(clean, r"pub\s+fn\s+step\s*\([^)]*\)\s*bool\s*\{")
        has_finite_timeout = bool(
            re.search(r"MsgWaitForMultipleObjectsEx\s*\([^,]+,\s*[^,]+,\s*[0-9]+\s*,", body)
        )
        has_infinite = "INFINITE" in body or "0xFFFF_FFFF" in body or "0xFFFFFFFF" in body
        ok = bool(body) and not has_finite_timeout and (has_infinite or "WaitMessage" in body)
        results["idle-wakeup-windows-win32"] = (
            ok,
            "wakeups=0 limit=1 detail=Win32 step(.blocking) waits with INFINITE"
            if ok
            else "wakeups=2 limit=1 detail=Win32 MsgWaitForMultipleObjectsEx uses finite 1000ms timeout (Issue #93)",
        )

    return results


def parse_perf_lines(output: str) -> dict[str, tuple[bool, str]]:
    parsed: dict[str, tuple[bool, str]] = {}
    for line in output.splitlines():
        m = PERF_LINE_RE.search(line.strip())
        if m:
            parsed[m.group("id")] = (m.group("status") == "PASS", m.group("rest"))
    return parsed


def load_baseline(root: str) -> dict[str, str]:
    path = os.path.join(root, BASELINE_REL)
    if not os.path.isfile(path):
        return {}
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict):
        raise SystemExit(f"ERR {BASELINE_REL}: expected a JSON object")
    for k, v in data.items():
        if not isinstance(k, str) or not isinstance(v, str) or not v.strip():
            raise SystemExit(f"ERR {BASELINE_REL}: '{k}' must map to a non-empty reason string")
    return dict(sorted(data.items()))


def write_baseline(root: str, baseline: dict[str, str]) -> None:
    path = os.path.join(root, BASELINE_REL)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as fh:
        json.dump(dict(sorted(baseline.items())), fh, indent=2)
        fh.write("\n")


def evaluate(
    results: dict[str, tuple[bool, str]],
    baseline: dict[str, str],
    strict: bool,
) -> tuple[list[str], list[str]]:
    errors: list[str] = []
    notices: list[str] = []
    if strict:
        for k, (ok, detail) in sorted(results.items()):
            if not ok:
                errors.append(f"strict: {k} FAILED ({detail})")
        for k, reason in sorted(baseline.items()):
            errors.append(f"strict-baseline: {BASELINE_REL} still lists '{k}' ({reason})")
        return errors, notices

    for k, (ok, detail) in sorted(results.items()):
        if not ok and k not in baseline:
            errors.append(f"new: {k} FAILED ({detail})")
        elif ok and k in baseline:
            notices.append(f"{k} now PASSES (was tracked: {baseline[k]}); run --ratchet to remove")
    for k in sorted(baseline):
        if k not in results:
            errors.append(f"missing: baseline entry '{k}' was not executed")
    return errors, notices


def ratchet_baseline(
    results: dict[str, tuple[bool, str]],
    baseline: dict[str, str],
) -> tuple[dict[str, str], list[str]]:
    errors: list[str] = []
    out: dict[str, str] = {}
    for k, (ok, detail) in sorted(results.items()):
        if not ok:
            if k not in baseline:
                errors.append(f"new: {k} FAILED ({detail}); cannot add via --ratchet")
            else:
                out[k] = baseline[k]
    return dict(sorted(out.items())), errors


def run_zig_perf(root: str, zig_bin: str, strict: bool, idle_ms: int) -> tuple[int, str]:
    agora_root = resolve_agora_root(root, zig_bin)
    agora_core = os.path.join(agora_root, "src", "core", "root.zig")
    cache_dir = os.path.join(root, ".zig-cache", "perf")
    os.makedirs(cache_dir, exist_ok=True)

    exe_suffix = ".exe" if os.name == "nt" else ""
    fake_src = os.path.join(root, "tests", "perf", "fake_zig_server.zig")
    fake_bin = os.path.join(cache_dir, f"fake_zig_server{exe_suffix}")
    if not os.path.isfile(fake_bin) or os.path.getmtime(fake_src) > os.path.getmtime(fake_bin):
        build_res = subprocess.run(
            [zig_bin, "build-exe", "-OReleaseSafe", f"-femit-bin={fake_bin}", fake_src],
            cwd=root,
            capture_output=True,
            text=True,
        )
        if build_res.returncode != 0:
            sys.stderr.write(build_res.stdout + build_res.stderr)
            return build_res.returncode, ""

    probe_src = os.path.join(root, "tests", "perf", "check_server_probe.zig")
    probe_bin = os.path.join(cache_dir, f"check_server_probe{exe_suffix}")
    cli_src = os.path.join(root, "src", "cli", "check_server.zig")
    newest_probe_dep = max(os.path.getmtime(probe_src), os.path.getmtime(cli_src))
    if not os.path.isfile(probe_bin) or newest_probe_dep > os.path.getmtime(probe_bin):
        probe_res = subprocess.run(
            [
                zig_bin,
                "build-exe",
                "-OReleaseSafe",
                f"-femit-bin={probe_bin}",
                "--dep", "zts_cli",
                f"-Mroot={probe_src}",
                "-Mzts_cli=src/cli/mod.zig",
            ],
            cwd=root,
            capture_output=True,
            text=True,
        )
        if probe_res.returncode != 0:
            sys.stderr.write(probe_res.stdout + probe_res.stderr)
            return probe_res.returncode, ""

    wv_opts = os.path.join(cache_dir, "webview_options.zig")
    with open(wv_opts, "w", encoding="utf-8") as fh:
        fh.write(
            "pub const enable_gtk = false;\n"
            "pub const enable_macos = false;\n"
            "pub const enable_windows = false;\n"
            "pub const enable_headless_mock = true;\n"
            "pub const export_c_api = false;\n"
        )

    perf_opts = os.path.join(cache_dir, "perf_options.zig")
    with open(perf_opts, "w", encoding="utf-8") as fh:
        fh.write(
            f"pub const strict: bool = {'true' if strict else 'false'};\n"
            f"pub const idle_window_ms: u64 = {idle_ms};\n"
            f"pub const fake_zig_path: []const u8 = {zig_string_literal(os.path.abspath(fake_bin))};\n"
            f"pub const check_server_probe_path: []const u8 = {zig_string_literal(os.path.abspath(probe_bin))};\n"
        )

    cmd = [
        zig_bin,
        "test",
        "-OReleaseSafe",
        "--dep", "agora_core",
        "--dep", "perf_options",
        "--dep", "zts_foundation",
        "--dep", "zts_web",
        "--dep", "zts_core",
        "--dep", "zts_rpc",
        "--dep", "zts_bridge",
        "--dep", "zts_webview",
        "--dep", "zts_tauri",
        "--dep", "zts_wasm",
        "--dep", "zts_cli",
        "--dep", "zts",
        "-Mroot=tests/perf/root.zig",
        f"-Magora_core={agora_core}",
        f"-Mperf_options={perf_opts}",
        f"-Mwebview_options={wv_opts}",
        "--dep", "agora_core", "-Mzts_foundation=src/core/foundation.zig",
        "--dep", "zts_foundation", "-Mzts_web=src/core/web.zig",
        "--dep", "zts_foundation", "--dep", "zts_web", "-Mzts_core=src/core/mod.zig",
        "--dep", "zts_foundation", "-Mzts_rpc=src/rpc/mod.zig",
        "--dep", "zts_foundation", "--dep", "zts_web", "--dep", "zts_rpc", "-Mzts_bridge=src/bridge/mod.zig",
        "--dep", "zts_foundation", "--dep", "webview_options", "-Mzts_webview=src/webview/mod.zig",
        "--dep", "zts_foundation", "--dep", "zts_web", "--dep", "zts_core", "--dep", "zts_rpc", "-Mzts_tauri=src/tauri/mod.zig",
        "--dep", "zts_foundation", "--dep", "zts_web", "--dep", "zts_core", "--dep", "zts_rpc", "--dep", "zts_tauri", "-Mzts_wasm=src/wasm/mod.zig",
        "--dep", "zts_foundation", "--dep", "zts_web", "--dep", "zts_wasm", "-Mzts_ssg=src/ssg/mod.zig",
        "-Mzts_cli=src/cli/mod.zig",
        "--dep", "zts_foundation", "--dep", "zts_web", "--dep", "zts_core", "--dep", "zts_rpc",
        "--dep", "zts_bridge", "--dep", "zts_webview", "--dep", "zts_tauri", "--dep", "zts_wasm", "--dep", "zts_ssg",
        "-Mzts=src/root.zig",
    ]
    res = subprocess.run(cmd, cwd=root, capture_output=True, text=True)
    combined = res.stdout + res.stderr
    return res.returncode, combined


def self_test() -> int:
    failures: list[str] = []
    expect = lambda cond, label: None if cond else failures.append(label)

    parsed = parse_perf_lines(
        "PERF a status=PASS bytes=0 limit=1024 detail=ok\n"
        "noise line\n"
        "PERF b status=FAIL bytes=9999 limit=1024 detail=debt\n"
    )
    expect(parsed == {"a": (True, "bytes=0 limit=1024 detail=ok"), "b": (False, "bytes=9999 limit=1024 detail=debt")}, "parse")

    base = {"b": "known debt"}
    expect(evaluate(parsed, base, strict=False)[0] == [], "baseline pass")
    expect(len(evaluate(parsed, {}, strict=False)[0]) == 1, "new regression fails")
    expect(len(evaluate(parsed, base, strict=True)[0]) == 2, "strict fails")

    fixed = {"a": (True, "ok"), "b": (True, "ok")}
    ratcheted, r_errs = ratchet_baseline(fixed, base)
    expect(not r_errs and ratcheted == {}, "ratchet removes fixed")

    tmp = tempfile.mkdtemp(prefix="zts-perf-selftest-")
    try:
        def w(rel: str, txt: str) -> None:
            full = os.path.join(tmp, rel)
            os.makedirs(os.path.dirname(full), exist_ok=True)
            with open(full, "w", encoding="utf-8") as fh:
                fh.write(txt)

        w("src/webview/linux.zig", "pub fn step(self: *B, mode: M) bool { // previously 1000ms\n _ = c.g_main_context_iteration(null, 1); return true; }\n")
        w("src/webview/macos_shim.m", "int zts_macos_step(void *h, int block) { /* distantFuture would hang */\n NSDate *u = block ? [NSDate dateWithTimeIntervalSinceNow:1.0] : [NSDate distantPast]; return 1; }\n")
        w("src/webview/windows.zig", "pub fn step(self: *W, mode: M) bool { // INFINITE\n _ = win32.MsgWaitForMultipleObjectsEx(1, &e, 1000, win32.QS_ALLINPUT, 0); return true; }\n")
        native = check_native_idle_wakeups(tmp)
        expect(native["idle-wakeup-linux-gtk"][0] is True, "linux idle ignores 1000 in comment")
        expect(native["idle-wakeup-macos-cocoa"][0] is False, "macos idle catches 1s poll despite distantFuture comment")
        expect(native["idle-wakeup-windows-win32"][0] is False, "windows idle catches 1000ms poll despite INFINITE comment")

        w("src/webview/macos_shim.m", "int zts_macos_step(void *h, int block) { // replaced dateWithTimeIntervalSinceNow:1.0\n NSDate *u = block ? [NSDate distantFuture] : [NSDate distantPast]; return 1; }\n")
        w("src/webview/windows.zig", "pub fn step(self: *W, mode: M) bool { // replaced MsgWaitForMultipleObjectsEx(1, &e, 1000, 0, 0)\n _ = win32.MsgWaitForMultipleObjectsEx(1, &e, win32.INFINITE, win32.QS_ALLINPUT, 0); return true; }\n")
        native_fixed = check_native_idle_wakeups(tmp)
        expect(all(ok for ok, _ in native_fixed.values()), "fixed 3-OS idle passes despite comments")
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    if failures:
        for f in failures:
            print(f"ERR perf self-test: {f}", file=sys.stderr)
        return 1
    print("OK perf-harness self-test cases=9")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--self-test", action="store_true", help="run built-in harness self-tests")
    parser.add_argument("--strict", action="store_true", help="fail on any perf violation or non-empty baseline")
    parser.add_argument("--ratchet", action="store_true", help="shrink scripts/baselines/perf.json as checks pass")
    parser.add_argument("--write-baseline", action="store_true", help="write scripts/baselines/perf.json from current failures")
    parser.add_argument("--idle-ms", type=int, default=2000, help="idle wakeup observation window in ms (default: 2000)")
    args = parser.parse_args()

    if args.self_test:
        return self_test()

    strict = args.strict or os.environ.get("ZTS_PERF_STRICT", "").lower() in ("1", "true", "yes")
    zig_bin = find_zig(REPO_ROOT)
    rc, output = run_zig_perf(REPO_ROOT, zig_bin, strict=strict, idle_ms=args.idle_ms)

    results = parse_perf_lines(output)
    native_results = check_native_idle_wakeups(REPO_ROOT)
    results.update(native_results)

    for k, (ok, rest) in sorted(results.items()):
        print(f"PERF {k} status={'PASS' if ok else 'FAIL'} {rest}")

    if rc != 0:
        sys.stderr.write(output)
        print(f"Perf Zig test binary FAILED (exit={rc})", file=sys.stderr)
        return rc

    if args.write_baseline:
        new_base = {k: rest for k, (ok, rest) in sorted(results.items()) if not ok}
        write_baseline(REPO_ROOT, new_base)
        print(f"OK perf baseline written failing={len(new_base)} total={len(results)} -> {BASELINE_REL}")
        return 0

    baseline = load_baseline(REPO_ROOT)
    if args.ratchet:
        new_base, r_errs = ratchet_baseline(results, baseline)
        if r_errs:
            print(f"Perf --ratchet FAILED ({len(r_errs)}):", file=sys.stderr)
            for e in r_errs:
                print(f"  - {e}", file=sys.stderr)
            return 1
        if new_base != baseline:
            write_baseline(REPO_ROOT, new_base)
            for k in sorted(set(baseline) | set(new_base)):
                if baseline.get(k) != new_base.get(k):
                    print(f"ratchet: {k}: removed (now PASS)")
        else:
            print("ratchet: perf baseline already tight")
        baseline = new_base

    errors, notices = evaluate(results, baseline, strict=strict)
    for n in notices:
        print(f"note: {n}")
    if errors:
        print(f"Perf guardrails FAILED ({len(errors)}):", file=sys.stderr)
        for e in errors:
            print(f"  - {e}", file=sys.stderr)
        return 1

    passed = sum(1 for ok, _ in results.values() if ok)
    known = sum(1 for k, (ok, _) in results.items() if not ok and k in baseline)
    print(f"OK perf-guardrails passed={passed}/{len(results)} known_debt={known} strict={int(strict)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
