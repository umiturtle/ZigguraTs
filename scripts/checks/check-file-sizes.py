#!/usr/bin/env python3
"""Mechanical anti-bloat gate: implementation files stay <= 800 lines, tests <= 1000.

Scope: every `.zig`, `.m`, `.py` and `.sh` file under `src/`, `scripts/`, `build/` and `tests/`,
plus the root `build.zig`.

Counting
--------
A non-test `.zig` file is measured by its **implementation lines**: the bodies of top-level
`test ... { ... }` blocks are excluded (the `test "..." {` header and the closing `}` stay). A test
block is not implementation: it is the evidence *for* it, and counting it would push a module over
the ceiling just for being well tested. Everything else (test-only `.zig`, `.m`, `.py`, `.sh`) is
measured with a plain line count.

Rules
-----
1. ceiling        — a file NOT listed in `scripts/baselines/file-size.json` must be within its
                    limit (800 implementation lines, 1000 for test-only files). Split it into
                    focused siblings and re-export the public API from the old path.
2. ratchet-grow   — a legacy file listed in the baseline must not grow past its recorded count.
3. ratchet-stale  — every baseline entry must exist, be in scope, and still be over its limit.
                    Once a legacy file is split under the limit its entry has to go.
4. split-core     — the already-split files (`SPLIT_CORE`) may never be re-baselined.

The baseline only ever shrinks. A legacy file that got smaller prints a notice; run
`--ratchet` to lower its entry (and drop entries that are gone or under the limit). `--ratchet`
never raises a count and never adds a file, so new bloat cannot be blessed with it.

Usage:
    python3 scripts/checks/check-file-sizes.py
    python3 scripts/checks/check-file-sizes.py --ratchet     # shrink scripts/baselines/file-size.json
    python3 scripts/checks/check-file-sizes.py --self-test
"""

from __future__ import annotations

import argparse
import contextlib
import io
import json
import os
import sys
import tempfile

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
BASELINE = os.path.join("scripts", "baselines", "file-size.json")
IMPL_LIMIT = 800
TEST_LIMIT = 1000
SCAN_DIRS = ("src", "scripts", "build", "tests")
SCAN_FILES = ("build.zig",)
EXTENSIONS = (".zig", ".m", ".py", ".sh")
# Build output, caches and vendored trees are never ours to split.
SKIP_DIRS = {"__pycache__", "node_modules", "zig-out", "zig-pkg", ".zig-cache", "zig-cache"}
# Core files that were split into siblings; re-adding them to the baseline is a regression.
SPLIT_CORE = ("build.zig", "scripts/checks/check-docs.py", "src/rpc/codec.zig", "src/tauri/window.zig")
TEST_ONLY_NAMES = ("tests.zig", "server_tests.zig")


def is_test_only_zig(rel: str) -> bool:
    """True for files that hold only tests: they are evidence, not shipped implementation."""
    rel = rel.replace(os.sep, "/")
    return rel.endswith(".zig") and (
        rel.startswith("tests/")
        or rel.endswith("_test.zig")
        or rel.endswith("_tests.zig")
        or os.path.basename(rel) in TEST_ONLY_NAMES
    )


def limit_for(rel: str) -> int:
    return TEST_LIMIT if is_test_only_zig(rel) else IMPL_LIMIT


def count_lines(path: str) -> int:
    with open(path, "rb") as f:
        data = f.read()
    if not data:
        return 0
    return data.count(b"\n") + (0 if data.endswith(b"\n") else 1)


def test_body_regions(text: str) -> list[tuple[int, int]]:
    """Character ranges that form the *body* of each top-level `test` block.

    Comments, multiline strings (`\\\\`), string literals and char literals are skipped so a
    `test {` or stray quote inside prose/fixtures cannot corrupt brace depth.
    """
    regions: list[tuple[int, int]] = []
    i, n = 0, len(text)
    depth = 0
    expect_test = False
    body_start: int | None = None
    while i < n:
        c = text[i]
        if text.startswith("//", i) or text.startswith("\\\\", i):
            newline = text.find("\n", i)
            if newline < 0:
                break
            i = newline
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
        if c.isspace():
            i += 1
            continue
        if c.isalpha() or c == "_":
            j = i
            while j < n and (text[j].isalnum() or text[j] == "_"):
                j += 1
            if text[i:j] == "test" and depth == 0 and (i == 0 or text[i - 1] != "."):
                expect_test = True
            # Other identifiers keep an open `test` header alive: `test Foo {` / `test foo.bar {`.
            i = j
            continue
        if c == "{":
            depth += 1
            if expect_test and depth == 1:
                body_start = i + 1
                expect_test = False
            i += 1
            continue
        if c == "}":
            depth -= 1
            if body_start is not None and depth == 0:
                regions.append((body_start, i))
                body_start = None
            i += 1
            continue
        if expect_test and depth == 0 and c != ".":
            expect_test = False
        i += 1
    return regions


def count_zig_impl_lines(text: str) -> int:
    """Count lines of a Zig file, excluding the bodies of top-level `test` blocks."""
    regions = test_body_regions(text)
    lines = text.splitlines(keepends=True)
    if not regions:
        return len(lines)
    excluded = 0
    offset = 0
    for line in lines:
        start, end = offset, offset + len(line)
        offset = end
        if any(start >= rs and end <= rz for rs, rz in regions):
            excluded += 1
    return len(lines) - excluded


def in_scope(rel: str) -> bool:
    rel = rel.replace(os.sep, "/")
    if rel in SCAN_FILES:
        return True
    return rel.split("/", 1)[0] in SCAN_DIRS and rel.endswith(EXTENSIONS)


def scan(root: str) -> dict[str, int]:
    """`{repo-relative posix path: measured lines}` for every in-scope file under `root`."""
    sizes: dict[str, int] = {}
    for name in SCAN_FILES:
        path = os.path.join(root, name)
        if os.path.isfile(path):
            sizes[name] = measure(path, name)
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
                sizes[rel] = measure(path, rel)
    return sizes


def measure(path: str, rel: str) -> int:
    """Implementation lines for production `.zig`, plain lines for tests and other languages."""
    if not is_test_only_zig(rel) and rel.endswith(".zig"):
        with open(path, encoding="utf-8", errors="replace") as f:
            return count_zig_impl_lines(f.read())
    return count_lines(path)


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
        limit = limit_for(path)
        actual = sizes.get(path)
        if actual is None:
            errors.append(f"ratchet-stale: {path} is in the baseline but does not exist (run --ratchet)")
        elif actual <= limit:
            errors.append(
                f"ratchet-stale: {path} is {actual} lines (<= {limit}); remove it from the baseline (run --ratchet)"
            )
        elif actual > recorded:
            errors.append(
                f"ratchet-grow: {path} grew to {actual} lines (baseline {recorded}); "
                f"split it instead of growing it"
            )
        elif actual < recorded:
            notices.append(f"{path} shrank {recorded} -> {actual}; run --ratchet to lock it in")
    for path, actual in sorted(sizes.items()):
        if path in baseline:
            continue
        limit = limit_for(path)
        if actual > limit:
            errors.append(
                f"ceiling: {path} is {actual} lines (> {limit}); split it into focused sibling files"
            )
    return errors, notices


def ratchet(sizes: dict[str, int], baseline: dict[str, int]) -> dict[str, int]:
    """Lowers every entry to its current size and drops entries that are gone or under the limit."""
    out: dict[str, int] = {}
    for path, recorded in sorted(baseline.items()):
        actual = sizes.get(path)
        if actual is None or actual <= limit_for(path) or not in_scope(path) or path in SPLIT_CORE:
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
    path = os.path.join(root, BASELINE)
    os.makedirs(os.path.dirname(path) or root, exist_ok=True)
    with open(path, "w", encoding="utf-8") as f:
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
        f"OK file sizes: {len(sizes)} files scanned, all <= {IMPL_LIMIT} implementation lines "
        f"(tests <= {TEST_LIMIT}) except {len(baseline)} legacy file(s) held (shrink-only) by {BASELINE}"
    )
    return 0


def self_test() -> int:
    failures: list[str] = []

    def expect(cond: bool, what: str) -> None:
        if not cond:
            failures.append(what)

    def kinds(errors: list[str]) -> list[str]:
        return sorted(e.split(":", 1)[0] for e in errors)

    big, small = IMPL_LIMIT + 50, IMPL_LIMIT - 1
    # 1. count_zig_impl_lines: only the bodies of top-level `test` blocks are excluded.
    src = (
        '// test "fake" { this comment must not open a block }\n'
        'const label = "test {";\n'
        "const A = struct {\n    x: u8,\n};\n\n"
        'test "a" {\n    const y = 1;\n    {\n        const z = 2;\n    }\n}\n'
        "fn tail() void {}\n"
    )
    expect(count_zig_impl_lines(src) == 9, f"impl-lines: {count_zig_impl_lines(src)}")
    expect(count_zig_impl_lines("a\nb\nc") == 3, "impl-lines: no trailing newline")
    expect(count_zig_impl_lines('test { inline(); }\nfn f() void {}\n') == 2, "impl-lines: one-line test")
    expect(count_zig_impl_lines("") == 0, "impl-lines: empty")
    ident = "const T = struct {};\ntest Foo {\n    const a = 1;\n    const b = 2;\n}\ntest foo.bar {\n    const c = 3;\n}\nfn tail() void {}\n"
    expect(count_zig_impl_lines(ident) == 6, f"impl-lines: identifier-named tests: {count_zig_impl_lines(ident)}")
    field = "const v = x.test;\nfn f() void {\n    const a = 1;\n}\n"
    expect(count_zig_impl_lines(field) == 4, "impl-lines: `.test` field access is not a test block")
    # 2. Test-only files are recognised by directory, suffix and the two known names.
    expect(is_test_only_zig("tests/suite.zig"), "test-only: tests/")
    expect(is_test_only_zig("src/core/foo_test.zig"), "test-only: _test.zig")
    expect(is_test_only_zig("src/rpc/tests.zig"), "test-only: tests.zig")
    expect(not is_test_only_zig("src/rpc/codec.zig"), "test-only: implementation")
    expect(not is_test_only_zig("tests/suite.ts"), "test-only: not zig")
    expect(limit_for("tests/suite.zig") == TEST_LIMIT and limit_for("src/a.zig") == IMPL_LIMIT, "limit_for")
    # 3. ceiling: an unlisted implementation file over 800 fails; exactly 800 passes; a 900-line
    #    test-only file is fine because it is measured against TEST_LIMIT.
    errs, _ = check({"src/a.zig": IMPL_LIMIT + 1, "src/b.zig": IMPL_LIMIT}, {})
    expect(kinds(errs) == ["ceiling"], f"ceiling: {errs!r}")
    errs, _ = check({"tests/big_test.zig": 900}, {})
    expect(errs == [], f"ceiling test-only: {errs!r}")
    errs, _ = check({"tests/big_test.zig": TEST_LIMIT + 1}, {})
    expect(kinds(errs) == ["ceiling"], f"ceiling test-only over: {errs!r}")
    # 4. ratchet-grow vs. unchanged vs. shrink notice, per-file limit.
    errs, _ = check({"src/a.zig": big + 1}, {"src/a.zig": big})
    expect(kinds(errs) == ["ratchet-grow"], f"grow: {errs!r}")
    errs, notes = check({"src/a.zig": big}, {"src/a.zig": big})
    expect(errs == [] and notes == [], f"unchanged: {errs!r} {notes!r}")
    errs, notes = check({"src/a.zig": big - 10}, {"src/a.zig": big})
    expect(errs == [] and len(notes) == 1, f"shrink: {errs!r} {notes!r}")
    # 5. ratchet-stale: missing file, file already under the limit, out-of-scope path, bad value.
    errs, _ = check({}, {"src/gone.zig": big})
    expect(kinds(errs) == ["ratchet-stale"], f"missing: {errs!r}")
    errs, _ = check({"src/a.zig": small}, {"src/a.zig": big})
    expect(kinds(errs) == ["ratchet-stale"], f"split: {errs!r}")
    errs, _ = check({}, {"docs/a.md": big})
    expect(kinds(errs) == ["ratchet-stale"], f"scope: {errs!r}")
    errs, _ = check({"src/a.zig": big}, {"src/a.zig": "900"})
    expect(kinds(errs) == ["ratchet-stale"], f"value: {errs!r}")
    # 6. split-core can never come back through the baseline, even when it is big again.
    errs, _ = check({SPLIT_CORE[0]: big}, {SPLIT_CORE[0]: big})
    expect(kinds(errs) == ["split-core"], f"split-core: {errs!r}")
    # 7. --ratchet only lowers and removes; it never raises or adds.
    new = ratchet(
        {"src/a.zig": big - 5, "src/b.zig": big + 5, "src/c.zig": small, "src/new.zig": big},
        {"src/a.zig": big, "src/b.zig": big, "src/c.zig": big, "src/gone.zig": big},
    )
    expect(new == {"src/a.zig": big - 5, "src/b.zig": big}, f"ratchet: {new!r}")

    # 8. scan() on a real tree: scope (src/ scripts/ build/ tests/ + build.zig), extensions,
    #    skipped dirs, `wc -l` counting and test-block exclusion for production Zig.
    with tempfile.TemporaryDirectory() as tmp:
        def write(rel: str, text: str) -> None:
            path = os.path.join(tmp, rel)
            os.makedirs(os.path.dirname(path) or tmp, exist_ok=True)
            with open(path, "w", encoding="utf-8") as f:
                f.write(text)

        write("build.zig", "a\nb\n")
        write("src/x/y.zig", "a\nb\nc")  # no trailing newline still counts the last line
        write("tested.zig", "")  # root files other than build.zig are out of scope
        write("src/z.m", "")
        write("src/w.ts", "a\n")  # out of scope extension
        write("scripts/s.sh", "a\n")
        write("scripts/__pycache__/p.py", "a\n")
        write("src/.zig-cache/o.zig", "a\n")
        write("examples/e.zig", "a\n")  # out of scope directory
        write("build/mod.zig", "a\n")
        write("tests/suite_test.zig", 'const a = 1;\ntest "x" {\n    const b = 2;\n}\n')
        sizes = scan(tmp)
        want = {
            "build.zig": 2,
            "src/x/y.zig": 3,
            "src/z.m": 0,
            "scripts/s.sh": 1,
            "build/mod.zig": 1,
            "tests/suite_test.zig": 4,  # test-only: total lines, not implementation lines
        }
        expect(sizes == want, f"scan: {sizes!r}")

        # A module whose `test` bodies hold 100 of its 901 lines is 801 implementation lines: one
        # over the ceiling. The same text in a `_test.zig` is measured at 901 and passes.
        inner = 100
        tests = 'test "big" {\n' + "".join(f"    const t{i} = {i};\n" for i in range(inner)) + "}\n"
        body = "".join(f"const v{i} = {i};\n" for i in range(IMPL_LIMIT - 1))
        total = (inner + 2) + (IMPL_LIMIT - 1)
        write("src/impl.zig", tests + body)
        write("tests/impl_test.zig", tests + body)
        sizes = scan(tmp)
        expect(sizes["src/impl.zig"] == IMPL_LIMIT + 1, f"impl exclude: {sizes['src/impl.zig']}")
        expect(sizes["tests/impl_test.zig"] == total, f"test total: {sizes['tests/impl_test.zig']}")
        errs, _ = check(sizes, {})
        expect(kinds(errs) == ["ceiling"] and "src/impl.zig" in errs[0], f"scan ceiling: {errs!r}")
        write("src/impl.zig", "const a = 1;\n")  # back under the ceiling for the run()/ratchet case

        write("src/big.zig", "x\n" * (IMPL_LIMIT + 1))
        write(BASELINE, json.dumps({"src/big.zig": IMPL_LIMIT + 5, "src/x/y.zig": 900}))
        with contextlib.redirect_stdout(io.StringIO()):
            stale_rc = run(tmp, do_ratchet=False)
            ratchet_rc = run(tmp, do_ratchet=True)
        expect(stale_rc == 1, "run: stale entry must fail")
        expect(ratchet_rc == 0, "run --ratchet: must recover")
        expect(load_baseline(tmp) == {"src/big.zig": IMPL_LIMIT + 1}, f"run --ratchet: {load_baseline(tmp)!r}")

    if failures:
        for f in failures:
            print(f"ERR self-test {f}")
        return 1
    print("OK file-size self-test cases=8")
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
