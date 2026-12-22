#!/usr/bin/env python3
"""Mechanical lint for the ziggurats documentation set (rules 1-12 and 14).

The point of this file is **drift**: every rule below exists because a human edit could
otherwise leave the prose describing a library that no longer exists. The rules are all
cheap (regexes over checked-in text), so they run in CI on every push and locally in
`./zigw docs-check`.

1. Layout           — forbidden monolithic files, required hub files, task-sheet headers.
2. Links            — relative Markdown links must resolve (generated pages understood).
3. Layers           — `///` and `//!` in the *published* trees must not leak milestone IDs or
                      ADR numbers. Rationale lives in `docs/decisions/`, usage lives in `///`.
4. CLI              — the flags parsed by `src/cli/args.zig` and the flags documented in
                      `docs/reference/cli.md` must be the same set.
5. Packages         — every `zts_*` mentioned in the docs must be a real module.
6. Glossary         — every `### Term` is unique (it is used as a link anchor).
7. Structure        — every reader-facing page has exactly one H1, and guides carry the
                      `> **対象読者**` / `> **Audience**` banner that tells the reader whether the
                      page is for them.
8. Parity           — `docs/learn/ja/` and `docs/learn/en/` hold the same file names.
9. Tool wrapper      — every `./zigw <verb>` in the docs must be a verb `zigw` actually
                      implements, or a real `zig` subcommand it forwards.
10. Reader toolchain — reader-facing docs must not mention `zigw` at all: it is a bootstrap for
                      *this* checkout, not a distributed artifact.
11. Index coverage   — every page a reader can reach must be linked from its language's index.
12. Path budget      — the minutes quoted in README, the index and both learning hubs come from
                      `learn_path.zig`, and the sidebar's first six groups are the five numbered
                      steps plus the learning hub.
14. Project name     — the full name is `ziggurats`, always lowercase. The legacy hyphenated name
                      may remain only inside repository URLs / checkout paths and in source test
                      data / demo fixtures.

Rules 13 (the bilingual sync ledger) and 15-19 (the generated surfaces) live in the sibling
modules `check-docs-sync.py` and `check-docs-gates.py`. Their file names are kebab-case, so they
are loaded by path with `importlib.util` instead of being imported as packages.

Run: `python3 scripts/checks/check-docs.py` (or `./zigw docs-check`).
"""

import glob
import importlib.util
import os
import re
import sys

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
os.chdir(REPO_ROOT)

errors: list[str] = []
warnings: list[str] = []

# ---------------------------------------------------------------------------
# 1. Layout
# ---------------------------------------------------------------------------

FORBIDDEN_FILES = ["memory.md", "MEMORY.md", "PROGRESS.md", "TODO.md"]
for f in FORBIDDEN_FILES:
    if os.path.exists(f):
        errors.append(
            f"Forbidden monolithic file '{f}' exists. "
            "Use sharded files under 'internal/tasks/<ID>-<slug>.md' instead to prevent parallel merge conflicts."
        )

REQUIRED_DOCS = [
    "AGENTS.md",
    "docs/INDEX.md",
    "docs/glossary.md",
    "internal/README.md",
    "internal/architecture/00-overview.md",
    "internal/roadmap/milestones.md",
    "internal/tasks/TEMPLATE.md",
    "internal/environment/arena-and-caching.md",
    "internal/environment/github-actions.md",
]
for req in REQUIRED_DOCS:
    if not os.path.isfile(req):
        errors.append(f"Missing required documentation file: '{req}'")

REQUIRED_TASK_KEYS = ["Status", "Branch", "Scope", "Next Step"]
for path in sorted(glob.glob("internal/tasks/*.md")):
    if os.path.basename(path) == "TEMPLATE.md":
        continue
    content = open(path, encoding="utf-8").read()
    for key in REQUIRED_TASK_KEYS:
        if not re.search(rf"^- \*\*{re.escape(key)}\*\*:\s*.+$", content, re.M):
            errors.append(f"{path}: missing required header field '- **{key}**: ...'")

# Finished shards live in `internal/tasks/archive/` so `status.sh` only lists live work.
TASK_STATUS_RE = re.compile(r"^-? *\**Status\**:\s*`?([a-z_]+)`?", re.M)
for path in sorted(glob.glob("internal/tasks/*.md")) + sorted(glob.glob("internal/tasks/archive/*.md")):
    if os.path.basename(path) == "TEMPLATE.md":
        continue
    m = TASK_STATUS_RE.search(open(path, encoding="utf-8").read())
    status = m.group(1) if m else None
    archived = os.path.dirname(path).endswith("archive")
    if archived and status != "done":
        errors.append(f"{path}: archived task shard must be `done` (found {status!r}); move it back to internal/tasks/")
    if not archived and status == "done":
        errors.append(f"{path}: `done` task shard must be moved to internal/tasks/archive/")

# ---------------------------------------------------------------------------
# 2. Links
# ---------------------------------------------------------------------------

# Pages the generator writes that have no `.md` source. They may be linked from Markdown even
# though `os.path.exists` is false before `zig build docs` has run.
GENERATED_PAGES = {
    "docs/index.html",
    "docs/api/index.html",
    "docs/reference/errors.html",
}
GENERATED_PREFIXES = ("docs/api/",)


def is_generated(resolved: str) -> bool:
    if resolved in GENERATED_PAGES:
        return True
    return any(resolved.startswith(p) for p in GENERATED_PREFIXES)


def strip_fences(text: str) -> str:
    """Drop fenced code blocks, tracking fence lines only at line starts.

    A regex over the whole file mis-pairs when a fence appears mid-prose (`` ` ```zig ` ``
    inside a table cell, for example), which used to hide real links from the checker.
    """
    out: list[str] = []
    in_fence = False
    for line in text.splitlines():
        if line.lstrip().startswith("```"):
            in_fence = not in_fence
            continue
        if not in_fence:
            out.append(line)
    return "\n".join(out)


link_pat = re.compile(r"\[[^\]]+\]\(([^)#]+)(?:#[^)]+)?\)")
md_files = ["AGENTS.md", "README.md", "README.en.md"] + glob.glob("docs/**/*.md", recursive=True) + glob.glob("internal/**/*.md", recursive=True)
md_files = sorted(f for f in md_files if os.path.isfile(f))

for md in md_files:
    base_dir = os.path.dirname(md)
    text = open(md, encoding="utf-8").read()
    stripped = strip_fences(text)
    for m in link_pat.finditer(stripped):
        target = m.group(1).strip()
        if target.startswith(("http://", "https://", "mailto:")):
            continue
        resolved = os.path.normpath(os.path.join(base_dir, target))
        if os.path.exists(resolved) or is_generated(resolved):
            continue
        errors.append(f"{md}: broken relative link -> '{target}' (resolved: '{resolved}')")

# ---------------------------------------------------------------------------
# 3. Layers: no milestone IDs / ADR numbers in public doc comments
# ---------------------------------------------------------------------------

# Only the trees that are published under `docs/api/**` (`apidoc.packages`). The docs site, the
# CLI, the packager and the build helpers are tools for this repository; their module headers are
# read by maintainers, not by library users, so a milestone ID there is a legitimate breadcrumb.
PUBLISHED_TREES = (
    "src/core/",
    "src/rpc/",
    "src/tauri/",
    "src/ssg/",
    "src/wasm/",
    "src/bridge/",
    "src/webview/",
    "src/root.zig",
)
LAYER_PAT = re.compile(r"\b(?:ADR-\d{4}|M\d-\d{2})\b")
for path in sorted(glob.glob("src/**/*.zig", recursive=True)):
    if not path.startswith(PUBLISHED_TREES):
        continue
    for lineno, line in enumerate(open(path, encoding="utf-8"), 1):
        stripped = line.lstrip()
        if not (stripped.startswith("///") or stripped.startswith("//!")):
            continue
        m = LAYER_PAT.search(line)
        if m:
            errors.append(
                f"{path}:{lineno}: internal reference '{m.group(0)}' in a doc comment "
                "(put the rationale in internal/decisions/, the usage in ///)"
            )

# The same rule for reader-facing prose. A milestone ID in `docs/guides/` is the same leak as one
# in `///`: the reader has no way to look it up and it will be wrong in six months.
# `docs/INDEX.md` is the repository map: task and ADR identifiers *are* its subject.
READER_MD = [
    "README.md",
    "docs/glossary.md",
] + sorted(glob.glob("docs/learn/**/*.md", recursive=True)) + sorted(glob.glob("docs/reference/**/*.md", recursive=True))
for md in READER_MD:
    if not os.path.isfile(md):
        continue
    for lineno, line in enumerate(open(md, encoding="utf-8"), 1):
        m = LAYER_PAT.search(line)
        if m:
            errors.append(f"{md}:{lineno}: internal reference '{m.group(0)}' in a reader-facing page")

# ---------------------------------------------------------------------------
# 4. CLI reference vs. the argument parser
# ---------------------------------------------------------------------------

args_src = open("src/cli/args.zig", encoding="utf-8").read() if os.path.isfile("src/cli/args.zig") else ""
# Flags are parsed from the implementation, minus the strings that only exist to be *rejected*:
# `expectError(error.UnknownFlag, parse(&.{ "doctor", "--fix" }))` is a negative test fixture, not
# a flag a user can pass, so documenting it would be wrong.
code_flags: set[str] = set()
for line in args_src.splitlines():
    if "expectError" in line:
        continue
    code_flags.update(re.findall(r'"(--[a-z][a-z0-9-]+)"', line))
code_flags.discard("--nope")

# Both language versions are real references: a flag renamed in the parser must disappear from
# `cli.md` AND `cli.en.md`, otherwise the English reader is taught a flag that no longer exists.
commands = set(re.findall(r'std\.mem\.eql\(u8, head(?:\[\d\])?, "([a-z]+)"\)', args_src))
for cli_ref_path in ("docs/reference/cli.md", "docs/reference/cli.en.md"):
    if not os.path.isfile(cli_ref_path):
        continue
    cli_ref = open(cli_ref_path, encoding="utf-8").read()
    doc_flags = set(re.findall(r"(?<![\w-])(--[a-z][a-z0-9-]+)", cli_ref))
    for flag in sorted(code_flags - doc_flags):
        errors.append(f"{cli_ref_path}: flag '{flag}' exists in src/cli/args.zig but is not documented")
    for flag in sorted(doc_flags - code_flags):
        errors.append(f"{cli_ref_path}: flag '{flag}' is documented but does not exist in src/cli/args.zig")

    # Subcommands: the parser matches on bare words, the reference uses `## `zts <cmd>``.
    doc_commands = set(re.findall(r"^## `zts ([a-z]+)", cli_ref, re.M))
    for cmd in sorted(doc_commands - commands - {"help", "version"}):
        errors.append(f"{cli_ref_path}: subcommand 'zts {cmd}' is documented but not parsed by src/cli/args.zig")

# ---------------------------------------------------------------------------
# 5. Package names mentioned in the docs must be real modules
# ---------------------------------------------------------------------------

# The package names a reader can type: the ten `apidoc.packages` roots plus the two build-time
# modules a generated `build.zig` imports. Only `@import("zts_…")` occurrences are checked:
# scanning every `zts_*` token would also flag the C ABI (`zts_wasm_invoke`), which is a function,
# not a package.
KNOWN_PACKAGES = {
    "zts_foundation", "zts_web", "zts_core", "zts_rpc", "zts_bridge",
    "zts_webview", "zts_tauri", "zts_wasm", "zts_ssg", "z_ts",
    "zts_build", "zts_cli",
}
import_pat = re.compile(r'@import\("(zts_[a-z][a-z0-9_]*|z_ts)"\)')
scan_files = ["README.md", "docs/glossary.md"] + sorted(glob.glob("docs/learn/**/*.md", recursive=True))
scan_files += sorted(glob.glob("docs/reference/**/*.md", recursive=True))
scan_files += sorted(glob.glob("examples/**/*.zig", recursive=True))
for md in scan_files:
    if not os.path.isfile(md):
        continue
    for m in import_pat.finditer(open(md, encoding="utf-8").read()):
        name = m.group(1)
        if name not in KNOWN_PACKAGES:
            errors.append(f"{md}: '@import(\"{name}\")' does not name a package the library ships")

# ---------------------------------------------------------------------------
# 6. Glossary anchors must be unique
# ---------------------------------------------------------------------------

glossary_path = "docs/glossary.md"
if os.path.isfile(glossary_path):
    seen: dict[str, int] = {}
    for lineno, line in enumerate(open(glossary_path, encoding="utf-8"), 1):
        m = re.match(r"^### (.+)$", line.rstrip("\n"))
        if not m:
            continue
        term = m.group(1).strip()
        if term in seen:
            errors.append(f"{glossary_path}:{lineno}: duplicate glossary term '{term}' (first at line {seen[term]})")
        seen[term] = lineno

# ---------------------------------------------------------------------------
# 7. Page structure: one H1 per page, and a reader banner on guides
# ---------------------------------------------------------------------------

# The renderer takes the first `# ` heading as the page title (sidebar label, `<title>`, search
# entry). A second H1 silently becomes a section that looks like a page, so it is rejected here.
# Fenced code is stripped first: `# comment` inside a shell block is not a heading.
READER_PAGES = sorted(glob.glob("docs/learn/**/*.md", recursive=True)) + sorted(
    glob.glob("docs/reference/**/*.md", recursive=True)
)
for md in ["README.md"] + READER_PAGES + ["docs/glossary.md", "docs/contributing/writing-docs.md"]:
    if not os.path.isfile(md):
        continue
    body = strip_fences(open(md, encoding="utf-8").read())
    h1 = [line for line in body.splitlines() if line.startswith("# ")]
    if len(h1) != 1:
        errors.append(f"{md}: expected exactly one '# ' heading, found {len(h1)}")
    # README and index pages carry their own overview banners.
    needs_banner = md.startswith(("docs/learn/", "docs/reference/"))
    if needs_banner and not md.endswith(("README.md", "index.md")):
        head = "\n".join(body.splitlines()[:12])
        # Japanese pages carry `> **対象読者**`, English ones `> **Audience**`. Both say the same
        # thing, so both satisfy the rule; a page with neither is a page nobody can triage.
        if "対象読者" not in head and "Audience" not in head:
            errors.append(f"{md}: missing the '> **対象読者**: …' / '> **Audience**: …' banner in the first 12 lines")

# ---------------------------------------------------------------------------
# 8. Translation parity between docs/learn/ja and docs/learn/en
# ---------------------------------------------------------------------------

# The language switcher rewrites the `ja`/`en` segment of the path, so a file that exists in one
# tree and not the other produces a 404 the moment the reader clicks "English". Names are the
# contract; translated *titles* inside the files are free.
LEARN_ROOT = "docs/learn"
parity_errors = 0
ja_files = {
    os.path.relpath(p, os.path.join(LEARN_ROOT, "ja"))
    for p in glob.glob(os.path.join(LEARN_ROOT, "ja", "**", "*.md"), recursive=True)
}
en_files = {
    os.path.relpath(p, os.path.join(LEARN_ROOT, "en"))
    for p in glob.glob(os.path.join(LEARN_ROOT, "en", "**", "*.md"), recursive=True)
}
for missing in sorted(ja_files - en_files):
    errors.append(f"{LEARN_ROOT}/en/{missing}: missing translation (exists in ja)")
    parity_errors += 1
for missing in sorted(en_files - ja_files):
    errors.append(f"{LEARN_ROOT}/ja/{missing}: missing translation (exists in en)")
    parity_errors += 1

# ---------------------------------------------------------------------------
# 9. `./zigw` invocations in the docs must be real
# ---------------------------------------------------------------------------

# Keep the two sets in sync with `zigw` itself: the `if [[ ... == ... ]]` branches near the top
# and the fall-through `exec "$ZIG_BIN" "$@"`.
ZIGW_SUBCOMMANDS = {
    "zig-path",   # prints the Zig this checkout uses
    "quick-test", # direct `zig test` over the module graph
    "docs-check", # renderer tests + the python gates + `zig build docs`
    "doctest",    # only the ```zig check fences
    "full-test",  # `zig build test`
    "check-os-boundary", # the OS-boundary static checks (module ownership, wiring, no-ops)
}
ZIG_SUBCOMMANDS = {
    "build", "build-exe", "build-lib", "build-obj", "test", "fmt", "version", "cc", "c++",
    "ar", "run", "fetch", "env", "ast-check", "reduce", "objcopy", "rc", "dlltool", "lib",
    "translate-c", "std", "init", "targets", "help", "zen",
}
zigw_ref = open("zigw", encoding="utf-8").read() if os.path.exists("zigw") else ""
if not zigw_ref:
    errors.append("zigw: the wrapper is missing but the docs tell readers to run it")
else:
    for name in sorted(ZIGW_SUBCOMMANDS):
        if f'== "{name}"' not in zigw_ref:
            errors.append(f"scripts/checks/check-docs.py: '{name}' is listed as a zigw subcommand but zigw does not implement it")

zigw_uses: set[str] = set()
for md in md_files:
    text = open(md, encoding="utf-8").read()
    for match in re.finditer(r"(?<![\w./-])\./zigw\s+([a-z][a-z0-9+-]*)", text):
        zigw_uses.add(match.group(1))
for verb in sorted(zigw_uses - ZIGW_SUBCOMMANDS - ZIG_SUBCOMMANDS):
    errors.append(f"docs: './zigw {verb}' is not something zigw (or the zig it forwards to) accepts")

# ---------------------------------------------------------------------------
# 10. Reader-facing docs must not name the repository's bootstrap wrapper
# ---------------------------------------------------------------------------

# `zigw` downloads Zig into /tmp and then runs `zig build` in this checkout. It is not in
# Releases, so an app author who follows a page that says `./zigw build` hits a missing file
# before they have a project. The toolchain those pages may use is `zts` plus a normal `zig`;
# what `zigw` does is still documented where repository contributors read it
# (docs/contributing/README.md), and this rule keeps the two audiences from bleeding.
READER_DOCS = ["README.md", "README.en.md", "docs/INDEX.md", "docs/learn", "docs/reference"]
reader_files = [
    md for md in md_files
    if any(md == root or md.startswith(root + "/") for root in READER_DOCS)
]
reader_files += sorted(glob.glob("examples/*/README.md")) + sorted(glob.glob("examples/*/*/README.md"))
for md in sorted(set(reader_files)):
    if not os.path.isfile(md):
        continue
    text = open(md, encoding="utf-8").read()
    if re.search(r"\bzigw\b", text):
        errors.append(
            f"{md}: mentions `zigw`; reader-facing pages must only use `zts` and `zig` "
            f"(`zigw` is a checkout bootstrap, not a distributed artifact)"
        )

# ---------------------------------------------------------------------------
# 11. Each language's index links every page a reader can reach
# ---------------------------------------------------------------------------

# The index mirrors the sidebar by hand. Coverage is the part a human forgets: adding a page and
# not adding a row leaves it discoverable only through navigation. Order is not checked here — it
# is generated from `GroupKey` in main_corpus.zig. The `(ja, en)` pairing itself lives in
# check-docs-sync.py, which is the only rule that needs all pairs at once.
def index_targets(en):
    """Paths that the given language's index must mention, relative to `docs/`."""
    out = []
    for p in sorted(glob.glob("docs/learn/en/**/*.md" if en else "docs/learn/ja/**/*.md", recursive=True)):
        out.append(os.path.relpath(p, "docs"))
    for p in ["docs/glossary.md"] + sorted(glob.glob("docs/reference/*.md")) + sorted(
        glob.glob("docs/contributing/*.md")
    ) + sorted(glob.glob("examples/*/README.md")):
        # A `.en.md` mirror is checked against the English index, the original against the
        # Japanese one. `doc-sync.*` is a generated ledger; both indexes link their own half.
        if p.endswith(".en.md") != en:
            continue
        out.append(os.path.relpath(p, "docs"))
    return out


for index, en in (("docs/INDEX.md", False), ("docs/INDEX.en.md", True)):
    text = open(index, encoding="utf-8").read() if os.path.isfile(index) else ""
    if not text:
        errors.append(f"{index}: missing (the site's footer links it on every page)")
        continue
    for rel in index_targets(en):
        if rel not in text:
            errors.append(
                f"{index}: does not link '{rel}' (add a row under the group it belongs to)"
            )

# 12. The learning path's budget and the sidebar's shape are one truth
# ---------------------------------------------------------------------------

# `learn_path.steps` drives the rail on every page and the total on the landing page. README,
# `docs/INDEX.md` and the two learning hubs quote those numbers by hand, so adding a tutorial
# without editing them leaves the site claiming a 60-minute path that now takes 95 minutes.
LEARN_PATH_ZIG = "src/docsite/learn_path.zig"
GROUP_KEY_ZIG = "src/docsite/main_corpus.zig"
if not os.path.isfile(LEARN_PATH_ZIG):
    errors.append(f"{LEARN_PATH_ZIG}: missing (the learning path has no single source of truth)")
else:
    lp = open(LEARN_PATH_ZIG, encoding="utf-8").read()
    step_minutes = [int(n) for n in re.findall(r"^\s*\.minutes = (\d+),", lp, re.M)]
    if len(step_minutes) != 5:
        errors.append(f"{LEARN_PATH_ZIG}: expected 5 steps with a `.minutes` field, found {len(step_minutes)}")
    else:
        total = sum(step_minutes)
        for path, phrase in (
            ("docs/INDEX.md", f"およそ {total} 分"),
            ("README.md", f"およそ {total} 分"),
            ("docs/INDEX.en.md", f"about {total} minutes"),
            ("README.en.md", f"about {total} minutes"),
            ("docs/learn/ja/index.md", f"{total} 分"),
            ("docs/learn/en/index.md", f"{total} minutes"),
        ):
            text = open(path, encoding="utf-8").read() if os.path.isfile(path) else ""
            if phrase not in text:
                errors.append(
                    f"{path}: does not say '{phrase}' (the total comes from {LEARN_PATH_ZIG}; rule 12)"
                )
        # Both step tables are hand-written too: compare their minute column row by row.
        for path in ("docs/INDEX.md", "docs/INDEX.en.md", "README.md", "README.en.md"):
            text = open(path, encoding="utf-8").read() if os.path.isfile(path) else ""
            rows = {
                int(num): (0 if mins == "—" else int(mins))
                for num, mins in re.findall(r"^\|\s*(\d)\s*\|[^|]*\|\s*(\d+|—)\s*\|", text, re.M)
            }
            for i, minutes in enumerate(step_minutes, 1):
                if rows.get(i) != minutes:
                    errors.append(
                        f"{path}: step {i} says {rows.get(i, 'nothing')} minutes but "
                        f"{LEARN_PATH_ZIG} says {minutes} (rule 12)"
                    )

    main = open(GROUP_KEY_ZIG, encoding="utf-8").read() if os.path.isfile(GROUP_KEY_ZIG) else ""
    if re.search(r"fn order\(lang: i18n\.Lang\)", main):
        errors.append(
            f"{GROUP_KEY_ZIG}: GroupKey.order() takes a language — the left menu must be the same list "
            f"on every page and in both languages (rule 12)"
        )
    order = re.search(r"fn order\(\) \[\]const GroupKey \{\s*return &\.\{(.*?)\};", main, re.S)
    keys = re.findall(r"\.([a-z_]+)", order.group(1)) if order else []
    if keys[:6] != ["learn", "start", "concepts", "tutorials", "patterns", "guides"]:
        errors.append(
            f"{GROUP_KEY_ZIG}: the sidebar must open with the learning hub and the five numbered steps "
            f"(got {keys[:6]}; rule 12)"
        )

# ---------------------------------------------------------------------------
# 14. The project's full name is `ziggurats`
# ---------------------------------------------------------------------------

LEGACY_NAME = "Z-Ts"
NEW_NAME = "ziggurats"


def legacy_name_is_protected(line, j):
    """A repository URL or checkout path is the only legitimate home of the old name."""
    prev = line[j - 1] if j > 0 else ""
    rest = line[j + len(LEGACY_NAME):]
    nxt = rest[0] if rest else ""
    return (
        prev in ("/", "\\")
        or rest.startswith(".git")
        or (nxt == "/" and (j == 0 or prev.isspace() or prev in "\"'`([{"))
        or line[max(0, j - 3):j] == "cd "
    )


# The reader-facing surface: Markdown, the site generator, the CLI's own help/templates, the
# build step names, CI, and the bootstrap scripts. `scripts/checks/check-docs.py` is intentionally
# not scanned (this rule has to spell the old name), and neither are test fixtures, library
# default titles or the rendered demo pages whose visible text is part of the pixel-parity gate.
NAME_SCAN = sorted(set(
    [
        p for p in glob.glob("**/*.md", recursive=True)
        if not p.startswith(("zig-out/", ".git/", "vendor/", "node_modules/"))
    ]
    + glob.glob("src/docsite/**/*.zig", recursive=True)
    + glob.glob("src/docsite/assets/*.css")
    + glob.glob("src/docsite/assets/*.js")
    + glob.glob("src/cli/*.zig")
    + ["build.zig", "zigw"]
    + glob.glob(".github/workflows/*.yml")
    + glob.glob("scripts/*.sh")
))
for path in NAME_SCAN:
    if not os.path.isfile(path):
        continue
    for lineno, line in enumerate(open(path, encoding="utf-8"), 1):
        cursor = 0
        while True:
            found = line.find(LEGACY_NAME, cursor)
            if found < 0:
                break
            if not legacy_name_is_protected(line, found):
                errors.append(
                    f"{path}:{lineno}: legacy project name '{LEGACY_NAME}' in prose — "
                    f"write '{NEW_NAME}' (rule 14)"
                )
            cursor = found + len(LEGACY_NAME)
        for variant in ("Ziggurats", "ZIGGURATS", "ZigguRats"):
            if variant in line:
                errors.append(
                    f"{path}:{lineno}: '{variant}' — the name is lowercase '{NEW_NAME}' (rule 14)"
                )

# The new name has to be visible on the two front doors and in the generated surfaces.
for path in (
    "README.md", "README.en.md", "docs/INDEX.md", "docs/INDEX.en.md",
    "src/docsite/site.zig", "src/docsite/i18n.zig", "src/docsite/main.zig",
    "src/cli/template.zig",
):
    if os.path.isfile(path) and NEW_NAME not in open(path, encoding="utf-8").read():
        errors.append(f"{path}: does not say '{NEW_NAME}' (rule 14)")

# ---------------------------------------------------------------------------
# Entry point: load the kebab-case siblings by path and report.
# ---------------------------------------------------------------------------

CHECK_DIR = os.path.dirname(os.path.abspath(__file__))


def load_sibling(stem):
    """Load `scripts/checks/<stem>.py` by path — kebab-case module names are not importable."""
    name = stem.replace("-", "_")
    path = os.path.join(CHECK_DIR, f"{stem}.py")
    spec = importlib.util.spec_from_file_location(name, path)
    if spec is None or spec.loader is None:
        raise SystemExit(f"ERR cannot load {path}")
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


def main() -> int:
    sync = load_sibling("check-docs-sync")
    if "--sync" in sys.argv:
        sync.run_sync(sync.sync_date(sys.argv))
        return 0
    sync.validate(errors)
    load_sibling("check-docs-gates").check(errors)

    if warnings:
        for w in warnings:
            print(f"warning: {w}", file=sys.stderr)

    if errors:
        print("Documentation structure check FAILED:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        return 1

    print(
        f"Documentation check OK ({len(md_files)} markdown files verified, "
        f"{len(ja_files)} reader pages in each of 2 languages)."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
