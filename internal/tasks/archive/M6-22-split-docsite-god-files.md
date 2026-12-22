# Task M6-22: Split the docsite god-files

- **Status**: `done`
- **Issue**: #52
- **Branch**: `feature/split-docsite-god-files`
- **PR Head**: `feature/split-docsite-god-files` (base: `develop`)
- **Author**: Claude Code (ArenaAPI)
- **Reviewer**: AGY Gemini4Hydrogen
- **Scope**: `src/docsite/`, the sidebar-order docs check, and its associated documentation
- **Next Step**: Review the module boundaries and test wiring, then confirm CI passes.

## Before and after

Line counts are from `wc -l`; the baseline is the branch base (`6adeb4f`).

| Original file | Before | After | Extracted siblings (lines) |
| --- | ---: | ---: | --- |
| `apidoc.zig` | 1,796 | 126 | `apidoc_html.zig` (235), `apidoc_lex.zig` (470), `apidoc_model.zig` (229), `apidoc_pages.zig` (443), `apidoc_scan.zig` (592) |
| `markdown.zig` | 1,371 | 294 | `markdown_blocks.zig` (431), `markdown_inline.zig` (330), `markdown_syntax.zig` (358), `markdown_text.zig` (179), `markdown_types.zig` (82) |
| `site.zig` | 887 | 618 | `site_directory.zig` (95), `site_links.zig` (195), `site_search.zig` (103) |
| `main.zig` | 2,394 | 496 | `main_assets.zig` (270), `main_corpus.zig` (326), `main_landing.zig` (291), `main_links.zig` (226), `main_pages.zig` (311), `main_render.zig` (245), `main_sidebar.zig` (369) |

`escape.zig` (59 lines) shares escaping helpers. All 32 Zig files under `src/docsite/` are at most 650 lines; the largest is `site.zig` at 618 lines.

## Design and verification

`main.zig` keeps the CLI and generation order. Its siblings own corpus discovery and taxonomy, sidebar construction, Markdown-page rendering, API cross-references, asset publishing and verification, landing pages, and pages with no Markdown source. `mod.zig` still exposes `generate` and `SiteReport`; its test block imports `main.zig`, which wires in the sibling tests. The docs checker reads the canonical sidebar order from `main_corpus.zig`.

Local review gates:

- `python3 scripts/checks/check-docs.py --sync`
- `./zigw quick-test`
- `python3 scripts/checks/check-docs.py`
- `python3 scripts/checks/check-os-boundary.py`
- `bash scripts/gitflow.sh --self-test`
- `./zigw fmt --check src/ tests/ examples/ build.zig build.zig.zon`
- `./zigw build docs --summary all` (must report `api_undoc=0`)
- `./zigw build -Dtarget=x86_64-windows-gnu --summary all`
