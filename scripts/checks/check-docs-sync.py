#!/usr/bin/env python3
"""Rule 13 of the documentation lint: the bilingual sync ledger.

`scripts/doc-sync.json` records, for every bilingual pair, when the page was last rewritten,
which ziggurats / Zig version and commit were verified consistent, which checks were run, and the
sha256 of both documents and of the implementation sources. A hash mismatch means something
changed after verification. The rule also enforces a real English counterpart for every reader
page.

Two generated views (`docs/contributing/doc-sync.md` and `.en.md`) are refreshed with
`python3 scripts/checks/check-docs.py --sync`. This module is intentionally a sibling file with a
kebab-case name: the entry point loads it by path (`importlib.util`) instead of importing it.

Public surface
--------------
`run_sync(date)`       rewrite `scripts/doc-sync.json` and both ledger views.
`validate(errors)`     append rule-13 findings to the caller's list.
`reader_pairs()`       (Japanese page, English page) for every page a reader can reach.
"""

from __future__ import annotations

import datetime
import glob
import hashlib
import json
import os
import re
import subprocess
import sys

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
os.chdir(REPO_ROOT)

SYNC_JSON = "scripts/doc-sync.json"
LEDGER_JA = "docs/contributing/doc-sync.md"
LEDGER_EN = "docs/contributing/doc-sync.en.md"

SYNC_CHECKS = [
    "python3 scripts/checks/check-docs.py",
    "python3 scripts/gen/gen-framework-tutorials.py --check",
    "./zigw docs-check",
    "./zigw quick-test",
    "./zigw test --dep zts_safe_cast --dep zts_escape -Mroot=src/cli/mod.zig -Mzts_safe_cast=src/core/safe_cast.zig -Mzts_escape=src/core/escape.zig",
    "./zigw fmt --check src/ build.zig build.zig.zon",
]

# The implementation surface the documentation makes claims about. One shared hash is enough: any
# change to the CLI, the site generator, the path table or this checker means "re-verify", and a
# per-page list would be both noisier and easier to lie in.
SYNC_IMPL = [
    "build.zig",
    "build.zig.zon",
    "src/cli/args.zig",
    "src/cli/main.zig",
    "src/cli/template.zig",
    "src/docsite/main.zig",
    "src/docsite/learn_path.zig",
    "src/docsite/i18n.zig",
    "src/docsite/site.zig",
    "src/docsite/frameworks.zig",
    "src/docsite/frameworks.json",
    "src/docsite/assets/site.js",
    "src/docsite/assets/site.css",
    "scripts/checks/check-docs.py",
    "scripts/checks/check-docs-sync.py",
    "scripts/checks/check-docs-gates.py",
    "scripts/gen/gen-framework-tutorials.py",
    "scripts/gen/gen-framework-demos.mjs",
]

ISO_DATE = re.compile(r"\d{4}-\d{2}-\d{2}")
CJK = re.compile(r"[\u3040-\u30ff\u3400-\u9fff\uff00-\uffef]")
SYNC_CMD = "python3 scripts/checks/check-docs.py --sync"


def reader_pairs():
    """(Japanese page, English page) for every page a reader can reach."""
    pairs = []
    for ja in sorted(glob.glob("docs/learn/ja/**/*.md", recursive=True)):
        en = os.path.join("docs/learn/en", os.path.relpath(ja, "docs/learn/ja"))
        pairs.append((ja, en))
    # Pages that exist once use a `.en.md` mirror next to the original.
    fixed = ["README.md", "docs/INDEX.md", "docs/glossary.md"]
    fixed += sorted(p for p in glob.glob("docs/reference/*.md") if not p.endswith(".en.md"))
    fixed += sorted(p for p in glob.glob("docs/contributing/*.md") if not p.endswith(".en.md"))
    fixed += sorted(p for p in glob.glob("examples/*/README.md") if not p.endswith(".en.md"))
    for ja in fixed:
        pairs.append((ja, ja[: -len(".md")] + ".en.md"))
    return sorted(pairs)


def mirror_of(path):
    if path.startswith("docs/learn/ja/"):
        return os.path.join("docs/learn/en", os.path.relpath(path, "docs/learn/ja"))
    return path[: -len(".md")] + ".en.md"


def sha256_file(path):
    with open(path, "rb") as handle:
        return hashlib.sha256(handle.read()).hexdigest()


def sha256_files(paths):
    h = hashlib.sha256()
    for path in paths:
        h.update(path.encode("utf-8"))
        h.update(b"\0")
        with open(path, "rb") as handle:
            h.update(handle.read())
        h.update(b"\0")
    return h.hexdigest()


def zon_versions():
    zon = open("build.zig.zon", encoding="utf-8").read()
    zts = re.search(r'\.version\s*=\s*"([^"]+)"', zon)
    zig = re.search(r'\.minimum_zig_version\s*=\s*"([^"]+)"', zon)
    return (zts.group(1) if zts else ""), (zig.group(1) if zig else "")


def current_commit():
    try:
        out = subprocess.run(
            ["git", "rev-parse", "--short", "HEAD"],
            capture_output=True, text=True, timeout=5, check=True,
        )
        return out.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return "unknown"


def render_ledger(verified, pages, date):
    """Write the two human-readable views. Deliberately depends only on dates/versions/paths —
    never on the hashes — so the ledger can contain its own pages without a fixed-point loop."""
    rows = "\n".join(
        f"| `{p['ja']}` | `{p['en']}` | {p['last_rewritten']} | {verified['zts_version']} |"
        for p in pages
    )
    checks = " · ".join(f"`{c}`" for c in verified["checks"])
    impl_files = ", ".join(f"`{p}`" for p in verified["implementation"])
    ja_common = (
        f"- **確認バージョン**: `ziggurats {verified['zts_version']}` / Zig `{verified['zig_version']}`\n"
        f"- **確認日**: `{date}`\n"
        f"- **基準コミット**: `{verified['commit']}`（確認開始時点の HEAD。実装の同一性は下のハッシュで判定）\n"
        f"- **確認コマンド**: {checks}\n"
        f"- **実装ハッシュ**: `{verified['implementation_sha256']}`\n"
    )
    en_common = (
        f"- **Verified version**: `ziggurats {verified['zts_version']}` / Zig `{verified['zig_version']}`\n"
        f"- **Verified on**: `{date}`\n"
        f"- **Base commit**: `{verified['commit']}` (HEAD when verification began; the sha256 below identifies the implementation)\n"
        f"- **Verified with**: {checks}\n"
        f"- **Implementation hash**: `{verified['implementation_sha256']}`\n"
    )
    ja = (
        "# ドキュメント同期台帳\n\n"
        "> **対象読者**: ドキュメントを書き換える人・レビューする人。\n"
        f"> **このファイルは自動生成です。** 編集せず、`{SYNC_CMD}` を実行してください。\n\n"
        "「いつ最後に書き換えたか」と「どのバージョンまで実装と無矛盾を確認したか」を、\n"
        "**日英 1 組 = 1 行**で記録します。正本は [`scripts/doc-sync.json`](../../scripts/doc-sync.json) で、\n"
        "`check-docs.py` の規約 13 が次を検査します。\n\n"
        "1. すべての読者向けページに英語版があること（英語の H1 が日本語ではないこと、日本語版のコピーでないことも含む）\n"
        "2. 日英それぞれの本文 sha256 が台帳と一致すること（**書き換えたのに日付を更新していない**ことを検出）\n"
        "3. 実装ファイル群の sha256 が一致すること（**実装が変わったのに再確認していない**ことを検出）\n"
        "4. `zts_version` / `zig_version` が `build.zig.zon` と一致すること\n"
        "5. `last_rewritten` が確認日以前の ISO 日付であること\n\n"
        "## 確認したバージョン\n\n" + ja_common + "\n"
        "実装として突き合わせたファイル: " + impl_files + "\n\n"
        "## ページごとの記録\n\n"
        "| 日本語 | English | 最終書き換え | 確認バージョン |\n|---|---|---|---|\n" + rows + "\n\n"
        "## 更新のしかた\n\n"
        "```bash\n"
        "# 実装か Doc を変えたあと、再確認して台帳を更新する（日付は既定で当日）\n"
        f"{SYNC_CMD}\n"
        f"{SYNC_CMD} --date 2026-10-21   # 日付を明示するとき\n"
        "python3 scripts/checks/check-docs.py                    # 検査のみ（CI はこれ）\n"
        "```\n\n"
        "`--sync` は本文が変わったページの `last_rewritten` だけを更新し、変わっていないページの\n"
        "日付は保持します。内部資料（ADR・設計メモ・タスク票）は日本語専用なので台帳の対象外です。\n\n"
        "## 関連\n\n"
        "- [ドキュメントの書き方](writing-docs.md) — 規約 13 と 2 言語の規約\n"
        "- [リポジトリの地図](repository-map.md) — ファイル配置\n"
        "- [ドキュメント索引](../INDEX.md) — サイトの並び\n"
    )
    en = (
        "# Documentation sync ledger\n\n"
        "> **Audience**: anyone rewriting or reviewing a documentation page.\n"
        f"> **This file is generated.** Do not edit it; run `{SYNC_CMD}`.\n\n"
        "One row per **Japanese/English pair** records when the page was last rewritten and which\n"
        "version was verified consistent with the implementation. The source of truth is\n"
        "[`scripts/doc-sync.json`](../../scripts/doc-sync.json); rule 13 of `check-docs.py` checks:\n\n"
        "1. every reader page has a real English counterpart (its H1 is not Japanese, and it is not\n"
        "   a byte-for-byte copy of the Japanese page);\n"
        "2. the sha256 of both documents matches the ledger (**a rewrite without a new date** is caught);\n"
        "3. the sha256 of the implementation files matches (**an implementation change without\n"
        "   re-verification** is caught);\n"
        "4. `zts_version` / `zig_version` match `build.zig.zon`;\n"
        "5. `last_rewritten` is an ISO date no later than the verification date.\n\n"
        "## Verified against\n\n" + en_common + "\n"
        "Implementation files compared: " + impl_files + "\n\n"
        "## Per-page record\n\n"
        "| Japanese | English | Last rewritten | Verified version |\n|---|---|---|---|\n" + rows + "\n\n"
        "## How to refresh\n\n"
        "```bash\n"
        "# after changing the implementation or a doc, re-verify and refresh the ledger\n"
        f"{SYNC_CMD}\n"
        f"{SYNC_CMD} --date 2026-10-21   # explicit date\n"
        "python3 scripts/checks/check-docs.py                    # check only (what CI runs)\n"
        "```\n\n"
        "`--sync` updates `last_rewritten` only for pages whose content changed, and keeps the date of\n"
        "untouched pages. Internal documents (ADRs, design notes, task sheets) are Japanese-only and\n"
        "are deliberately outside the ledger.\n\n"
        "## Related\n\n"
        "- [Writing the docs](writing-docs.en.md) — rule 13 and the bilingual conventions\n"
        "- [Repository map](repository-map.en.md) — where files live\n"
        "- [Documentation index](../INDEX.en.md) — the site's order\n"
    )
    open(LEDGER_JA, "w", encoding="utf-8").write(ja)
    open(LEDGER_EN, "w", encoding="utf-8").write(en)


def run_sync(date):
    zts, zig = zon_versions()
    verified = {
        "date": date,
        "commit": current_commit(),
        "zts_version": zts,
        "zig_version": zig,
        "checks": SYNC_CHECKS,
        "implementation": SYNC_IMPL,
        "implementation_sha256": sha256_files(SYNC_IMPL),
    }
    old = {}
    if os.path.isfile(SYNC_JSON):
        try:
            old = json.load(open(SYNC_JSON, encoding="utf-8"))
        except (ValueError, OSError):
            old = {}
    old_pages = {(p.get("ja"), p.get("en")): p for p in old.get("pages", [])}

    pairs = reader_pairs()
    for ja, en in pairs:
        if not os.path.isfile(en):
            print(f"error: {en}: missing English counterpart — cannot verify", file=sys.stderr)
            sys.exit(1)

    new_pages = []
    for ja, en in pairs:
        jh, eh = sha256_file(ja), sha256_file(en)
        prev = old_pages.get((ja, en), {})
        changed = prev.get("ja_sha256") != jh or prev.get("en_sha256") != eh
        last = date if changed or not prev.get("last_rewritten") else prev["last_rewritten"]
        new_pages.append({"ja": ja, "en": en, "last_rewritten": last})

    # The ledger views are themselves pages in the ledger. Render them first; their content does
    # not depend on the hashes, so no fixed-point iteration is needed.
    render_ledger(verified, new_pages, date)
    for page in new_pages:
        page["ja_sha256"] = sha256_file(page["ja"])
        page["en_sha256"] = sha256_file(page["en"])

    with open(SYNC_JSON, "w", encoding="utf-8") as handle:
        json.dump(
            {"schema": 1, "verified": verified, "pages": new_pages},
            handle, indent=2, ensure_ascii=False,
        )
        handle.write("\n")
    print(
        f"Sync ledger updated: {len(new_pages)} bilingual pairs, "
        f"ziggurats {zts} / Zig {zig}, verified {date} at {verified['commit']}."
    )


def validate(errors):
    """Append every rule-13 finding to `errors` (the caller's shared list)."""
    if not os.path.isfile(SYNC_JSON):
        errors.append(f"{SYNC_JSON}: missing (run `{SYNC_CMD}`)")
        return
    try:
        ledger = json.load(open(SYNC_JSON, encoding="utf-8"))
    except ValueError as exc:
        ledger = {}
        errors.append(f"{SYNC_JSON}: invalid JSON ({exc})")
    if not ledger:
        return
    if ledger.get("schema") != 1:
        errors.append(f"{SYNC_JSON}: unsupported schema {ledger.get('schema')!r}")
    v = ledger.get("verified") or {}
    zts, zig = zon_versions()
    if v.get("zts_version") != zts:
        errors.append(f"{SYNC_JSON}: zts_version {v.get('zts_version')!r} != build.zig.zon {zts!r}")
    if v.get("zig_version") != zig:
        errors.append(f"{SYNC_JSON}: zig_version {v.get('zig_version')!r} != build.zig.zon {zig!r}")
    date = str(v.get("date", ""))
    if not ISO_DATE.fullmatch(date):
        errors.append(f"{SYNC_JSON}: verified.date '{date}' is not an ISO date")
    if not v.get("commit"):
        errors.append(f"{SYNC_JSON}: verified.commit is empty")
    if not v.get("checks"):
        errors.append(f"{SYNC_JSON}: verified.checks is empty (which commands proved consistency?)")
    impl = v.get("implementation") or []
    if not impl:
        errors.append(f"{SYNC_JSON}: verified.implementation is empty")
    else:
        for path in impl:
            if not os.path.isfile(path):
                errors.append(f"{SYNC_JSON}: implementation file '{path}' does not exist")
        if all(os.path.isfile(p) for p in impl):
            want = sha256_files(impl)
            if v.get("implementation_sha256") != want:
                errors.append(
                    f"{SYNC_JSON}: implementation changed since verification "
                    f"(sha256 {v.get('implementation_sha256', '')[:12]}… != {want[:12]}…) — "
                    f"re-check the docs and run `{SYNC_CMD}`"
                )

    pairs = reader_pairs()
    entries = {(p.get("ja"), p.get("en")): p for p in ledger.get("pages", [])}
    for ja, en in pairs:
        if not os.path.isfile(en):
            errors.append(f"{en}: missing English counterpart (rule 13; every reader page is bilingual)")
            continue
        entry = entries.get((ja, en))
        if entry is None:
            errors.append(f"{SYNC_JSON}: no row for {ja} / {en} (run --sync)")
            continue
        for key, path in (("ja_sha256", ja), ("en_sha256", en)):
            have = sha256_file(path)
            if entry.get(key) != have:
                errors.append(
                    f"{SYNC_JSON}: {path} changed after verification ({key} mismatch) — "
                    f"update last_rewritten with `{SYNC_CMD}`"
                )
        last = str(entry.get("last_rewritten", ""))
        if not ISO_DATE.fullmatch(last):
            errors.append(f"{SYNC_JSON}: {ja}: last_rewritten '{last}' is not an ISO date")
        elif ISO_DATE.fullmatch(date) and last > date:
            errors.append(f"{SYNC_JSON}: {ja}: last_rewritten {last} is after verified.date {date}")
        en_text = open(en, encoding="utf-8").read()
        h1 = next((line[2:].strip() for line in en_text.splitlines() if line.startswith("# ")), "")
        if CJK.search(h1):
            errors.append(f"{en}: the English H1 still contains Japanese text ('{h1}') — translate it")
        if open(en, "rb").read() == open(ja, "rb").read():
            errors.append(f"{en}: is a byte-for-byte copy of {ja} — translate it")
    for key in entries:
        if key not in pairs:
            errors.append(f"{SYNC_JSON}: stale row for {key[0]} / {key[1]} (run --sync)")

    for view in (LEDGER_JA, LEDGER_EN):
        if not os.path.isfile(view):
            errors.append(f"{view}: missing generated ledger view (run --sync)")
        else:
            text = open(view, encoding="utf-8").read()
            for needle in (zts, date, v.get("commit", "")):
                if needle and needle not in text:
                    errors.append(f"{view}: is out of date (missing '{needle}'; run --sync)")


def sync_date(argv):
    """The `--date` value for `--sync`, or today. Exits when the value is malformed."""
    idx = argv.index("--sync")
    date = argv[idx + 2] if "--date" in argv and idx + 2 < len(argv) else datetime.date.today().isoformat()
    if "--date" in argv and not ISO_DATE.fullmatch(date):
        print(f"error: --date must be YYYY-MM-DD, got '{date}'", file=sys.stderr)
        sys.exit(1)
    return date


def main() -> int:
    """Standalone mode: `--sync` refreshes the ledger, otherwise rule 13 alone is checked."""
    argv = sys.argv[1:]
    if "--sync" in argv:
        run_sync(sync_date(argv))
        return 0
    errors: list[str] = []
    validate(errors)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
