#!/usr/bin/env python3
"""Mechanical anti-bloat gate: no source file may grow past 800 lines.

Scope: every `.zig`, `.m`, `.py` and `.sh` file under `src/` and `scripts/`, plus the root
`build.zig`. Lines are counted like `wc -l` (plus one for a final line without `\\n`).

Rules
-----
1. ceiling        — a file NOT listed in `scripts/file-size-baseline.json` must be <= 800 lines.
                    Split it into focused siblings (re-export the public API from the old path).
2. ratchet-grow   — a legacy file listed in the baseline must not grow past its recorded count.
3. ratchet-stale  — every baseline entry must exist, be in scope, and still be > 800 lines.
                    Once a legacy file is split to <= 800 lines its entry has to go.
4. split-core     — the already-split core files (`SPLIT_CORE`) may never be re-baselined.

The baseline only ever shrinks. A legacy file that got smaller prints a notice; run
`--ratchet` to lower its entry (and drop entries that are <= 800 or gone). `--ratchet` never
raises a count and never adds a file, so new bloat cannot be blessed with it.

Usage:
    python3 scripts/check-file-sizes.py
    python3 scripts/check-file-sizes.py --ratchet     # shrink scripts/file-size-baseline.json
    python3 scripts/check-file-sizes.py --self-test
"""

from __future__ import annotations

import argparse
import contextlib
import io
import json
import os
import sys
import tempfile

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
BASELINE = os.path.join("scripts", "file-size-baseline.json")
LIMIT = 800
SCAN_DIRS = ("src", "scripts")
SCAN_FILES = ("build.zig",)
EXTENSIONS = (".zig", ".m", ".py", ".sh")
# Build output, caches and vendored trees are never ours to split.
SKIP_DIRS = {"__pycache__", "node_modules", "zig-out", "zig-pkg"}
# Core files that were split into siblings; re-adding them to the baseline is a regression.
SPLIT_CORE = ("src/rpc/codec.zig", "src/tauri/window.zig")


def count_lines(path: str) -> int:
    with open(path, "rb") as f:
        data = f.read()
    if not data:
        return 0
    return data.count(b"\n") + (0 if data.endswith(b"\n") else 1)


def in_scope(rel: str) -> bool:
    rel = rel.replace(os.sep, "/")
    if rel in SCAN_FILES:
        return True
    return rel.split("/", 1)[0] in SCAN_DIRS and rel.endswith(EXTENSIONS)


def scan(root: str) -> dict[str, int]:
    """Returns `{repo-relative posix path: line count}` for every in-scope file under `root`."""
    sizes: dict[str, int] = {}
    for name in SCAN_FILES:
        path = os.path.join(root, name)
        if os.path.isfile(path):
            sizes[name] = count_lines(path)
    for top in SCAN_DIRS:
        for base, dirs, files in os.walk(os.path.join(root, top)):
            dirs[:] = sorted(d for d in dirs if not d.startswith(".") and d not in SKIP_DIRS)
            for name in sorted(files):
                if not name.endswith(EXTENSIONS):
                    continue
                path = os.path.join(base, name)
                if os.path.islink(path) or not os.path.isfile(path):
                    continue
                rel = os.path.relpath(path, root).replace(os.sep, "/")
                sizes[rel] = count_lines(path)
    return sizes


def check(sizes: dict[str, int], baseline: dict[str, int]) -> tuple[list[str], list[str]]:
    """Returns `(errors, notices)`. Pure, so the self-test can drive it with fabricated trees."""
    errors: list[str] = []
    notices: list[str] = []
    for path, recorded in sorted(baseline.items()):
        if not isinstance(recorded, int) or isinstance(recorded, bool) or recorded <= 0:
            errors.append(f"ratchet-stale: {BASELINE}: '{path}' must map to a positive line count")
            continue
        if path in SPLIT_CORE:
            errors.append(f"split-core: {path} was split into siblings and must not be baselined")
        if not in_scope(path):
            errors.append(f"ratchet-stale: {BASELINE}: '{path}' is outside the scanned scope")
            continue
        actual = sizes.get(path)
        if actual is None:
            errors.append(f"ratchet-stale: {path} is in the baseline but does not exist (run --ratchet)")
        elif actual <= LIMIT:
            errors.append(
                f"ratchet-stale: {path} is {actual} lines (<= {LIMIT}); remove it from the baseline (run --ratchet)"
            )
        elif actual > recorded:
            errors.append(
                f"ratchet-grow: {path} grew to {actual} lines (baseline {recorded}); "
                f"split it instead of growing it"
            )
        elif actual < recorded:
            notices.append(f"{path} shrank {recorded} -> {actual}; run --ratchet to lock it in")
    for path, actual in sorted(sizes.items()):
        if path not in baseline and actual > LIMIT:
            errors.append(
                f"ceiling: {path} is {actual} lines (> {LIMIT}); split it into focused sibling files"
            )
    return errors, notices


def ratchet(sizes: dict[str, int], baseline: dict[str, int]) -> dict[str, int]:
    """Lowers every entry to its current size and drops entries that are gone or <= LIMIT."""
    out: dict[str, int] = {}
    for path, recorded in sorted(baseline.items()):
        actual = sizes.get(path)
        if actual is None or actual <= LIMIT or not in_scope(path) or path in SPLIT_CORE:
            continue
        out[path] = min(actual, recorded) if isinstance(recorded, int) else actual
    return out


def load_baseline(root: str) -> dict[str, int]:
    path = os.path.join(root, BASELINE)
    if not os.path.isfile(path):
        return {}
    with open(path, encoding="utf-8") as f:
        data = json.load(f)
    if not isinstance(data, dict):
        raise SystemExit(f"ERR {BASELINE}: expected a JSON object of path -> line count")
    return data


def write_baseline(root: str, baseline: dict[str, int]) -> None:
    with open(os.path.join(root, BASELINE), "w", encoding="utf-8") as f:
        json.dump(dict(sorted(baseline.items())), f, indent=2)
        f.write("\n")


def run(root: str, do_ratchet: bool) -> int:
    sizes = scan(root)
    baseline = load_baseline(root)
    if do_ratchet:
        new = ratchet(sizes, baseline)
        if new != baseline:
            write_baseline(root, new)
            for path in sorted(set(baseline) | set(new)):
                before, after = baseline.get(path), new.get(path)
                if before != after:
                    print(f"ratchet: {path}: {before} -> {after if after is not None else '(removed)'}")
        else:
            print("ratchet: baseline already tight")
        baseline = new
    errors, notices = check(sizes, baseline)
    for n in notices:
        print(f"note: {n}")
    if errors:
        print(f"File size check FAILED ({len(errors)}):")
        for e in errors:
            print(f"  - {e}")
        return 1
    print(
        f"OK file sizes: {len(sizes)} files scanned, all <= {LIMIT} lines except "
        f"{len(baseline)} legacy file(s) held (shrink-only) by {BASELINE}"
    )
    return 0


def self_test() -> int:
    failures: list[str] = []

    def expect(cond: bool, what: str) -> None:
        if not cond:
            failures.append(what)

    def kinds(errors: list[str]) -> list[str]:
        return sorted(e.split(":", 1)[0] for e in errors)

    big, small = LIMIT + 50, LIMIT - 1
    # 1. ceiling: an unlisted file over the limit fails; exactly LIMIT passes.
    errs, _ = check({"src/a.zig": LIMIT + 1, "src/b.zig": LIMIT}, {})
    expect(kinds(errs) == ["ceiling"], f"ceiling: {errs!r}")
    # 2. ratchet-grow vs. unchanged vs. shrink notice.
    errs, notes = check({"src/a.zig": big + 1}, {"src/a.zig": big})
    expect(kinds(errs) == ["ratchet-grow"], f"grow: {errs!r}")
    errs, notes = check({"src/a.zig": big}, {"src/a.zig": big})
    expect(errs == [] and notes == [], f"unchanged: {errs!r} {notes!r}")
    errs, notes = check({"src/a.zig": big - 10}, {"src/a.zig": big})
    expect(errs == [] and len(notes) == 1, f"shrink: {errs!r} {notes!r}")
    # 3. ratchet-stale: missing file, file already <= LIMIT, out-of-scope path, bad value.
    errs, _ = check({}, {"src/gone.zig": big})
    expect(kinds(errs) == ["ratchet-stale"], f"missing: {errs!r}")
    errs, _ = check({"src/a.zig": small}, {"src/a.zig": big})
    expect(kinds(errs) == ["ratchet-stale"], f"split: {errs!r}")
    errs, _ = check({}, {"docs/a.md": big})
    expect(kinds(errs) == ["ratchet-stale"], f"scope: {errs!r}")
    errs, _ = check({"src/a.zig": big}, {"src/a.zig": "900"})
    expect(kinds(errs) == ["ratchet-stale"], f"value: {errs!r}")
    # 4. split-core can never come back through the baseline, even when it is big again.
    errs, _ = check({SPLIT_CORE[0]: big}, {SPLIT_CORE[0]: big})
    expect(kinds(errs) == ["split-core"], f"split-core: {errs!r}")
    # 5. --ratchet only lowers and removes; it never raises or adds.
    new = ratchet(
        {"src/a.zig": big - 5, "src/b.zig": big + 5, "src/c.zig": small, "src/new.zig": big},
        {"src/a.zig": big, "src/b.zig": big, "src/c.zig": big, "src/gone.zig": big},
    )
    expect(new == {"src/a.zig": big - 5, "src/b.zig": big}, f"ratchet: {new!r}")

    # 6. scan() on a real tree: scope, extensions, skipped dirs and `wc -l` counting.
    with tempfile.TemporaryDirectory() as tmp:
        def write(rel: str, text: str) -> None:
            path = os.path.join(tmp, rel)
            os.makedirs(os.path.dirname(path) or tmp, exist_ok=True)
            with open(path, "w", encoding="utf-8") as f:
                f.write(text)

        write("build.zig", "a\nb\n")
        write("src/x/y.zig", "a\nb\nc")  # no trailing newline still counts the last line
        write("src/z.m", "")
        write("src/w.ts", "a\n")  # out of scope extension
        write("scripts/s.sh", "a\n")
        write("scripts/__pycache__/p.py", "a\n")
        write("src/.zig-cache/o.zig", "a\n")
        write("examples/e.zig", "a\n")  # out of scope directory
        sizes = scan(tmp)
        want = {"build.zig": 2, "src/x/y.zig": 3, "src/z.m": 0, "scripts/s.sh": 1}
        expect(sizes == want, f"scan: {sizes!r}")
        write("src/big.zig", "x\n" * (LIMIT + 1))
        write(BASELINE, json.dumps({"src/big.zig": LIMIT + 5, "src/x/y.zig": 900}))
        with contextlib.redirect_stdout(io.StringIO()):
            stale_rc = run(tmp, do_ratchet=False)
            ratchet_rc = run(tmp, do_ratchet=True)
        expect(stale_rc == 1, "run: stale entry must fail")
        expect(ratchet_rc == 0, "run --ratchet: must recover")
        expect(load_baseline(tmp) == {"src/big.zig": LIMIT + 1}, f"run --ratchet: {load_baseline(tmp)!r}")

    if failures:
        for f in failures:
            print(f"ERR self-test {f}")
        return 1
    print("OK file-size self-test cases=6")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--ratchet", action="store_true", help="shrink the baseline to current sizes")
    parser.add_argument("--self-test", action="store_true", help="run the checker's own test cases")
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    return run(REPO_ROOT, args.ratchet)


if __name__ == "__main__":
    sys.exit(main())
