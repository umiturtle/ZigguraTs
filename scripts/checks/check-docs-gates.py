#!/usr/bin/env python3
"""Rules 15-19 of the documentation lint: the generated surfaces stay honest.

15. Tutorial branches — `src/docsite/frameworks.json` is the single list of libraries with a
                      committed example. Each needs a Japanese and an English tutorial, the
                      `<!-- framework-picker -->` directive, and an embedded code excerpt that
                      is verbatim from the real example source. A tenth (plain-JS) branch is the
                      original counter tutorial.
16. Zig-only demos   — the nine examples, the generator, the gallery host and the published
                      output must all agree on the `.zigbar` panel. A static-only demo shows
                      `ZIG OFFLINE`; the native gallery answers `zig_probe` / `zig_inc` /
                      `zig_dec` over `ipc://` with a seal only Zig can make.
17. Native state     — the OS→`WindowRegistry` event path, the `core.Host.applyWindowExtras`
                      contract and the `createWindow` option application must exist on all four
                      backends (GTK / Cocoa / Win32 / HeadlessMock) with the SAME enum ordinals.
18. Rename-safe CI   — Check Run log publishers resolve the repository's current `full_name`
                      with a GET before PATCH, are `continue-on-error`, and mirror to the Step
                      Summary. A `context.repo` frozen by a mid-run rename turns `checks.update`
                      into HTTP 500; that diagnostic must never fail the build.
19. gitflow intake   — every gitflow branch runs the same 3-OS CI, the naming/PR-base validator
                      exists and is exercised in CI, the bilingual guide exists and is indexed,
                      and the PR template states the PR bases.

`check(errors)` appends every finding to the caller's list; the kebab-case file name means the
entry point has to load it by path (`importlib.util`) rather than `import`.
"""

from __future__ import annotations

import glob
import json
import os
import re
import subprocess
import sys

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
os.chdir(REPO_ROOT)

# ---------------------------------------------------------------------------
# 15. Framework tutorial branches must match the committed examples
# ---------------------------------------------------------------------------

FRAMEWORK_CATALOG = "src/docsite/frameworks.json"
PICKER_MARKER = "<!-- framework-picker -->"
TUTORIAL_GEN = "scripts/gen/gen-framework-tutorials.py"


def fenced_excerpt(lines, start):
    """The first fenced code block at or after `start`, or None."""
    i = start
    while i < len(lines) and not lines[i].lstrip().startswith("```"):
        i += 1
    if i >= len(lines):
        return None
    j = i + 1
    while j < len(lines) and not lines[j].lstrip().startswith("```"):
        j += 1
    return "\n".join(lines[i + 1:j]).strip("\n")


def check_rule_15(errors):
    """Returns the parsed framework catalog for rule 16."""
    catalog = []
    if not os.path.isfile(FRAMEWORK_CATALOG):
        errors.append(f"{FRAMEWORK_CATALOG}: missing — the framework picker has no catalog")
        return catalog
    try:
        catalog = json.load(open(FRAMEWORK_CATALOG, encoding="utf-8"))
    except (OSError, ValueError) as exc:
        errors.append(f"{FRAMEWORK_CATALOG}: cannot parse ({exc})")
        return catalog

    ids = [fw.get("id", "") for fw in catalog]
    if len(ids) != len(set(ids)):
        errors.append(f"{FRAMEWORK_CATALOG}: duplicate framework ids")
    if not ids:
        errors.append(f"{FRAMEWORK_CATALOG}: empty catalog — the tutorials have no branches")

    for fw in catalog:
        fid = fw.get("id", "")
        if not fid or not fid.islower() or not fid.isalnum():
            errors.append(f"{FRAMEWORK_CATALOG}: bad framework id '{fid}' (lowercase alphanumeric)")
            continue
        example_dir = os.path.join("examples", "frameworks", fid)
        if not os.path.isdir(example_dir):
            errors.append(f"{example_dir}: missing example for framework '{fid}' (rule 15)")
        source = fw.get("source", "")
        if not os.path.isfile(source):
            errors.append(f"{source}: example source for '{fid}' is missing (rule 15)")
            continue
        source_text = open(source, encoding="utf-8").read()
        if 'data-zts="count"' not in source_text:
            errors.append(f"{source}: example has no counter markup (rule 15)")

        for lang in ("ja", "en"):
            page = os.path.join("docs", "learn", lang, "tutorials", f"counter-{fid}.md")
            if not os.path.isfile(page):
                errors.append(f"{page}: missing tutorial branch for '{fid}' (rule 15)")
                continue
            text = open(page, encoding="utf-8").read()
            if PICKER_MARKER not in text:
                errors.append(f"{page}: missing '{PICKER_MARKER}' (rule 15)")
            if "frameworks.md" not in text:
                errors.append(f"{page}: does not link back to the chooser (rule 15)")
            marker = f"<!-- source: {source} -->"
            lines = text.splitlines()
            at = next((i for i, ln in enumerate(lines) if ln.strip() == marker), None)
            if at is None:
                errors.append(f"{page}: missing '{marker}' (rule 15)")
                continue
            excerpt = fenced_excerpt(lines, at + 1)
            if not excerpt or excerpt.strip() not in source_text:
                errors.append(
                    f"{page}: embedded excerpt is not verbatim from {source} "
                    f"(run python3 {TUTORIAL_GEN}; rule 15)"
                )

    # The chooser links every branch plus the plain-JS original, in both languages.
    for lang in ("ja", "en"):
        chooser = os.path.join("docs", "learn", lang, "tutorials", "frameworks.md")
        if not os.path.isfile(chooser):
            errors.append(f"{chooser}: missing chooser page (rule 15)")
            continue
        chooser_text = open(chooser, encoding="utf-8").read()
        if PICKER_MARKER not in chooser_text:
            errors.append(f"{chooser}: missing '{PICKER_MARKER}' (rule 15)")
        for link in ["counter.md"] + [f"counter-{fid}.md" for fid in ids]:
            if link not in chooser_text:
                errors.append(f"{chooser}: does not link '{link}' (rule 15)")

    # All three originals must offer the branch, so a reader never gets stuck on one library.
    for lang in ("ja", "en"):
        for stem in ("index", "counter", "todo", "ui"):
            page = os.path.join("docs", "learn", lang, "tutorials", f"{stem}.md")
            if os.path.isfile(page) and PICKER_MARKER not in open(page, encoding="utf-8").read():
                errors.append(f"{page}: missing '{PICKER_MARKER}' — this tutorial is not branchable (rule 15)")

    # The picker's progressive enhancement must exist in both shipped assets; the Markdown
    # table stays usable when it does not, but the selector would silently disappear.
    site_js = "src/docsite/assets/site.js"
    site_css = "src/docsite/assets/site.css"
    if os.path.isfile(site_js) and "data-fw-picker" not in open(site_js, encoding="utf-8").read():
        errors.append(f"{site_js}: framework picker enhancement is missing (rule 15)")
    if os.path.isfile(site_css) and ".fw-picker" not in open(site_css, encoding="utf-8").read():
        errors.append(f"{site_css}: framework picker styles are missing (rule 15)")

    # The generated pages are a pure function of the catalog + examples.
    try:
        generated = subprocess.run(
            [sys.executable, TUTORIAL_GEN, "--check"],
            capture_output=True, text=True, timeout=30,
        )
        if generated.returncode != 0:
            errors.append(
                "generated tutorial pages are stale (rule 15): " + generated.stderr.strip().replace("\n", " | ")
            )
    except (OSError, subprocess.SubprocessError) as exc:
        errors.append(f"cannot verify generated tutorial pages (rule 15): {exc}")
    return catalog


# ---------------------------------------------------------------------------
# 16. Every framework demo must prove that Zig is running
# ---------------------------------------------------------------------------
#
# Before this rule the nine builds were *visually identical* to a static HTML file: the counter
# was local JS state, so nothing on screen could tell a real WebView+Zig host from GitHub Pages.
# The `.zigbar` panel fixes that: its seal can only be produced by `zig_probe` / `zig_inc` /
# `zig_dec` inside the Zig binary. Four surfaces have to agree, or one of them silently regresses
# back to "just HTML": the generator, the 9 example sources, the 9 published builds, and the
# gallery host (bridge + ipc scheme + CI gate).

GEN_SCRIPT = "scripts/gen/gen-framework-demos.mjs"
ZIG_BRIDGE = "examples/gallery/src/web/zig-bridge.js"
GALLERY_MAIN = "examples/gallery/src/main.zig"
GALLERY_BUILD = "examples/gallery/build.zig"
GALLERY_ASSETS = "examples/gallery/src/fw_assets.zig"
SHOT_VERIFY = "scripts/ci/verify-screenshots.mjs"
CI_WORKFLOW = ".github/workflows/ci.yml"
ZIG_COMMANDS = ("zig_probe", "zig_inc", "zig_dec")
PANEL_TOKENS = ('data-zts="zig-panel"', "ZIG OFFLINE", "__ZTS_ZIG__")
# Bundlers minify attribute quoting away (`data-zts=zig-panel`), so published builds are checked
# with the attribute *name* rather than the exact source spelling.
PUBLISHED_TOKENS = ("zig-panel", "ZIG OFFLINE", "__ZTS_ZIG__")


def rule16_text(path):
    if not os.path.isfile(path):
        return None
    return open(path, encoding="utf-8").read()


def rule16_require(errors, path, token, label=None):
    text = rule16_text(path)
    if text is None:
        errors.append(f"{path}: missing ({label or 'rule 16'})")
    elif token not in text:
        errors.append(f"{path}: missing {token!r} ({label or 'rule 16'})")
    return text


def check_rule_16(errors, catalog):
    # (a) The generator owns all nine bodies: one shared panel + one shared lifecycle hook.
    gen = rule16_require(errors, GEN_SCRIPT, "ZIG_PANEL_HTML", "shared Zig panel")
    if gen:
        for token in ("ZIG_READY_JS", ".zigbar", '.zigbadge[data-online=', "writeGlobalTypes(dir)"):
            if token not in gen:
                errors.append(f"{GEN_SCRIPT}: missing {token!r} (rule 16)")

    # (b) The bridge must never contain the Zig secret or a JS reimplementation of the seal.
    bridge = rule16_require(errors, ZIG_BRIDGE, "__ZTS_ZIG__", "DOCUMENT_START bridge")
    if bridge:
        for cmd in ZIG_COMMANDS + ("ZIG ONLINE", "'zig-state'"):
            if cmd not in bridge:
                errors.append(f"{ZIG_BRIDGE}: missing {cmd!r} (rule 16)")
        for forbidden in ("zig_secret", "Sha256", "sha256"):
            if forbidden in bridge:
                errors.append(f"{ZIG_BRIDGE}: leaks {forbidden!r} — static JS could forge the seal (rule 16)")

    # (c) The gallery really registers `ipc://`, uses the unmodified Tauri bootstrap, and reports
    #     `zig_online` into the manifest.
    gallery = rule16_require(errors, GALLERY_MAIN, 'ipc_scheme_name = "ipc"', "ipc scheme")
    if gallery:
        for token in (
            "registerScheme(ipc_scheme_name", "js_bootstrap.renderScriptAlloc", "composeInitScripts",
            "zig_bridge_script", "zig_online", "zig_invoked", "__ZTS_ZIG_DONE__", "Tauri-Response", "zigSeal",
        ) + ZIG_COMMANDS:
            if token not in gallery:
                errors.append(f"{GALLERY_MAIN}: missing {token!r} (rule 16)")
    rule16_require(errors, GALLERY_BUILD, '"zts_tauri"', "unmodified js_bootstrap module import")
    rule16_require(errors, SHOT_VERIFY, "--require-zig", "CI gate for zig_online")
    ci = rule16_text(CI_WORKFLOW)
    if ci is None or ci.count("--require-zig") < 3:
        errors.append(f"{CI_WORKFLOW}: --require-zig must gate all three native OS captures (rule 16)")

    # (d) Every catalog entry: real source, published static build, embedded asset row and the TS
    #     declaration must all carry the panel / bridge markers.
    assets = rule16_text(GALLERY_ASSETS) or ""
    for fw in catalog:
        fid = fw.get("id", "")
        if not fid:
            continue
        source = fw.get("source", "")
        src_text = rule16_text(source) or ""
        for token in PANEL_TOKENS:
            if token not in src_text:
                errors.append(f"{source}: missing {token!r} in the example source (rule 16)")

        out_dir = os.path.join("examples", "gallery", "src", "web", "fw", fid)
        published = ""
        if os.path.isdir(out_dir):
            for base, _dirs, files in os.walk(out_dir):
                for name in files:
                    if not name.endswith((".html", ".js", ".mjs", ".css", ".txt", ".json")):
                        continue
                    try:
                        published += open(os.path.join(base, name), encoding="utf-8", errors="ignore").read()
                    except OSError:
                        pass
        else:
            errors.append(f"{out_dir}: missing published build (rule 16)")
        for token in PUBLISHED_TOKENS:
            if token not in published:
                errors.append(
                    f"{out_dir}: published build lost {token!r} — regenerate with {GEN_SCRIPT} (rule 16)"
                )
        if f'/fw/{fid}/index.html' not in assets:
            errors.append(f"{GALLERY_ASSETS}: missing embedded /fw/{fid}/index.html row (rule 16)")

        decl = os.path.join("examples", "frameworks", fid, "types", "zts-globals.d.ts")
        decl_text = rule16_text(decl)
        if decl_text is None or "__ZTS_ZIG__" not in decl_text:
            errors.append(f"{decl}: missing __ZTS_ZIG__ declaration (rule 16)")

        for lang in ("ja", "en"):
            branch = os.path.join("docs", "learn", lang, "tutorials", f"counter-{fid}.md")
            text = rule16_text(branch)
            if text is None or "ZIG OFFLINE" not in text or "ZIG ONLINE" not in text:
                errors.append(f"{branch}: missing the ZIG OFFLINE / ZIG ONLINE appendix (rule 16)")

    # (e) Reader docs in both languages describe the difference between static and native.
    for lang in ("ja", "en"):
        chooser = os.path.join("docs", "learn", lang, "tutorials", "frameworks.md")
        text = rule16_text(chooser) or ""
        for token in ("ZIG OFFLINE", "ZIG ONLINE") + ZIG_COMMANDS:
            if token not in text:
                errors.append(f"{chooser}: missing {token!r} (rule 16)")
    for readme in ("examples/frameworks/README.md", "examples/frameworks/README.en.md"):
        text = rule16_text(readme) or ""
        for token in ("ZIG OFFLINE", "ZIG ONLINE", "zig_probe", "zig_inc", "zig_dec", "--require-zig"):
            if token not in text:
                errors.append(f"{readme}: missing {token!r} (rule 16)")


# ---------------------------------------------------------------------------
# 17. Native window-state wiring: one contract, four backends, three OSes
# ---------------------------------------------------------------------------

R17_STATE_KINDS = (
    "minimized", "maximized", "fullscreen", "focused", "visible",
    "decorated", "resizable", "always_on_top", "moved", "resized",
)
R17_BACKENDS = {
    "src/webview/mock.zig": (
        "state_handler", "emitState", "simulateWindowStateEvent",
        "applyWindowExtras", "centerWindow", "applyWindowCreationOptions",
    ),
    "src/webview/linux.zig": (
        "state_handler", "emitState", "onGdkWindowState", "onGdkConfigure",
        "applyWindowExtras", "centerWindow", "applyWindowCreationOptions",
    ),
    "src/webview/macos.zig": (
        "state_handler", "emitState", "onWindowState",
        "applyWindowExtras", "centerWindow", "applyWindowCreationOptions",
        "zts_macos_apply_extras", "zts_macos_apply_creation_options",
    ),
    "src/webview/windows.zig": (
        "state_handler", "emitState", "emitWin32Geometry", "WM_ACTIVATE",
        "applyWindowExtras", "centerWindow", "applyWindowCreationOptions",
    ),
}
R17_HOSTS = (
    "src/core/host.zig", "src/webview_host.zig", "src/bridge_host.zig", "src/wasm/host.zig",
)
R17_E2E = "tests/e2e/tauri/src/e2e_suite.ts"


def _r17_read(path, errors):
    if not os.path.isfile(path):
        errors.append(f"{path}: missing (rule 17)")
        return None
    return open(path, encoding="utf-8").read()


def _r17_require(path, errors, *tokens):
    text = _r17_read(path, errors)
    if text is None:
        return None
    for token in tokens:
        if token not in text:
            errors.append(f"{path}: missing {token!r} (rule 17)")
    return text


def _r17_backend_files(entry):
    """The backend entry facade plus its `<os>_*.zig` siblings."""
    prefix = entry[:-len(".zig")] + "_"
    return [p for p in sorted(glob.glob("src/webview/*.zig")) if p == entry or p.startswith(prefix)]


def _r17_backend_text(entry, errors):
    return "\n".join(text for text in (_r17_read(p, errors) for p in _r17_backend_files(entry)) if text is not None)


def _r17_require_backend(entry, errors, *tokens):
    text = _r17_backend_text(entry, errors)
    for token in tokens:
        if token not in text:
            errors.append(f"{entry}: missing {token!r} (rule 17)")
    return text


def _r17_enum_names(path, name, errors):
    text = _r17_read(path, errors)
    if text is None:
        return []
    m = re.search(r"pub const " + name + r"\s*=\s*enum(?:\([^)]*\))?\s*\{([^}]*)\}", text, re.S)
    if not m:
        errors.append(f"{path}: cannot find enum {name} (rule 17)")
        return []
    return re.findall(r"^\s*([a-z_]+)\s*,", m.group(1), re.M)


def check_rule_17(errors):
    # (a) The two enums are the same names in the same order: `DesktopRuntime` converts by ordinal.
    webview_kinds = _r17_enum_names("src/webview/types.zig", "WindowStateKind", errors)
    native_kinds = _r17_enum_names("src/tauri/window_types.zig", "NativeStateKind", errors)
    if tuple(webview_kinds) != R17_STATE_KINDS:
        errors.append("src/webview/types.zig: WindowStateKind order changed (rule 17)")
    if tuple(native_kinds) != R17_STATE_KINDS:
        errors.append("src/tauri/window_types.zig: NativeStateKind order diverged from WindowStateKind (rule 17)")

    # (b) C ABI ordinals in the Cocoa shim match the Zig enum 0..9.
    shim = _r17_read("src/webview/macos_shim.m", errors)
    if shim is not None:
        for i, kind in enumerate(R17_STATE_KINDS):
            token = f"ZTS_STATE_{kind.upper()} = {i}"
            if token not in shim:
                errors.append(f"src/webview/macos_shim.m: missing {token!r} (rule 17)")
        for delegate in (
            "windowDidMiniaturize:", "windowDidDeminiaturize:", "windowDidEnterFullScreen:",
            "windowDidExitFullScreen:", "windowDidBecomeKey:", "windowDidResignKey:",
            "windowDidMove:", "windowDidResize:", "ZtsEmitState", "ZtsEmitFrame",
            "zts_macos_state_cb", "zts_macos_apply_creation_options",
        ):
            if delegate not in shim:
                errors.append(f"src/webview/macos_shim.m: missing {delegate!r} (rule 17)")

    # (c) Four backends + the GDK event structs + the runtime bridge.
    for path, tokens in R17_BACKENDS.items():
        _r17_require_backend(path, errors, *tokens)
    _r17_require(
        "src/webview/gtk_bindings.zig", errors,
        "GdkEventWindowState", "GdkEventConfigure", "GdkRectangle",
        "gtk_window_set_skip_taskbar_hint", "gdk_monitor_get_geometry",
    )
    _r17_require(
        "src/app_runtime.zig", errors, "onWindowState", "setWindowStateHandler", "applyNativeState",
    )
    # `createWindow()` now applies options on EVERY window, including C-ABI overlay embeds which have
    # no `GtkWindow`. GTK must guard toplevel-only calls. Two shapes are accepted: the historical
    # `const top = w.toplevel orelse return;` (toplevel-only early return) and the extras refactor's
    # `const widget = if (w.toplevel) |t| t else @ptrCast(w.webview);` (widget-level ops for embeds).
    linux_text = _r17_backend_text("src/webview/linux.zig", errors)
    if linux_text:
        has_old_guard = "const top = w.toplevel orelse return;" in linux_text
        has_new_guard = "const widget: *c.GtkWidget = if (w.toplevel) |t| t else @ptrCast(w.webview);" in linux_text
        if not (has_old_guard or has_new_guard):
            errors.append("src/webview/linux.zig: missing the embedded-webview guard (rule 17)")
        if "if (w.toplevel) |top| c.gtk_window_present" not in linux_text:
            errors.append(
                "src/webview/linux.zig: missing 'if (w.toplevel) |top| c.gtk_window_present' (rule 17)"
            )
    _r17_require(
        "src/webview/mod.zig", errors, "setWindowStateHandler", "applyWindowExtras",
        "centerWindow", "applyWindowCreationOptions", "cfg.maximized", "cfg.center", "cfg.focus",
    )
    _r17_require(
        "src/core/window_extras.zig", errors, "WindowExtrasSnapshot", "WindowCreationOptions",
    )

    # (d) `core.Host` + all four host implementations carry the one setter contract.
    _r17_require("src/core/host.zig", errors, "applyWindowExtras", "WindowExtrasSnapshot", "extras_log")
    for path in R17_HOSTS[1:]:
        _r17_require(path, errors, "applyWindowExtras")
    # `window.zig` is a re-export facade; the setter plumbing and the registry live in siblings.
    _r17_require("src/tauri/window_support.zig", errors, "extrasSnapshot", "t.host.applyWindowExtras")
    _r17_require("src/tauri/window_registry.zig", errors, "applyNativeState")

    # Zig 0.17 removed `Allocator.dupeZ`; the Linux/macOS backends are only compiled on their own
    # OS CI jobs, so a local Linux run would NOT catch it. Pin the allowed API here.
    for path in ("src/webview/linux.zig", "src/webview/macos.zig", "src/webview/windows.zig"):
        if ".dupeZ(" in _r17_backend_text(path, errors):
            errors.append(f"{path}: Allocator.dupeZ does not exist in Zig 0.17; use dupeSentinel(..., 0) (rule 17)")
    mock_text = _r17_read("src/webview/mock.zig", errors)
    if mock_text is not None and ".dupeZ(" in mock_text:
        errors.append("src/webview/mock.zig: Allocator.dupeZ does not exist in Zig 0.17; use dupeSentinel(..., 0) (rule 17)")

    # (e) E2E state round trips + bilingual reader docs.
    _r17_require(
        R17_E2E, errors,
        "win.minimize()", "win.unminimize()", "win.maximize()", "win.unmaximize()",
        "win.setFullscreen(true)", "win.isFullscreen()", "win.isMinimized()", "win.isMaximized()",
    )
    _r17_require("docs/learn/ja/guides/plugins.md", errors, "applyWindowExtras", "WindowStateEvent", "isMaximized()")
    _r17_require("docs/learn/en/guides/plugins.md", errors, "applyWindowExtras", "WindowStateEvent", "isMaximized()")
    # The API reference describes the UNMODIFIED upstream package, so it names the public getters
    # instead of an internal `Host` method (rule 3 keeps internal identifiers out of reader pages).
    for path in ("docs/reference/tauri-usage.md", "docs/reference/tauri-usage.en.md"):
        _r17_require(path, errors, "isMinimized()", "isMaximized()", "setFullscreen", "tauri://window-flags-changed")
    _r17_require("internal/architecture/zts-webview-backends.md", errors, "WindowStateEvent", "applyWindowExtras", "WindowCreationOptions")


# ---------------------------------------------------------------------------
# 18. Rename-safe Check Run log publishing (CI diagnostics must never fail the build)
# ---------------------------------------------------------------------------
#
# A repository rename during a run leaves `context.repo` / `GITHUB_REPOSITORY` pointing at the
# old name. `GET /repos/{old}` redirects, but `PATCH /repos/{old}/check-runs/{id}` returns
# HTTP 500 (`HttpError: fetch failed`). Rule 18 pins the guard: one helper resolves the canonical
# `full_name`, every publishing step is non-fatal, and the Pages API uses the same resolution.

R18_HELPER = "scripts/ci/publish-check-run-summary.js"
R18_TEST = "tests/integration/publish-check-run-summary.test.cjs"
R18_DOC = "internal/environment/github-actions.md"


def r18_read(path, errors):
    if not os.path.isfile(path):
        errors.append(f"{path}: missing (rule 18)")
        return None
    return open(path, encoding="utf-8").read()


def check_rule_18(errors):
    helper = r18_read(R18_HELPER, errors)
    if helper is not None:
        for token in (
            "resolveRepository", "github.rest.repos.get", "full_name",
            "core.summary.addRaw", "truncateUtf8", "MAX_SUMMARY_BYTES",
            "core?.warning?.(", "github.rest.checks.update",
        ):
            if token not in helper:
                errors.append(f"{R18_HELPER}: missing {token!r} (rule 18)")

    ci = r18_read(CI_WORKFLOW, errors)
    if ci is not None:
        if ci.count(os.path.basename(R18_HELPER)) != 5:
            errors.append(f"{CI_WORKFLOW}: every Check Run publisher must use the helper (rule 18)")
        if ci.count("'scripts', 'ci', 'publish-check-run-summary.js'") != 5:
            errors.append(f"{CI_WORKFLOW}: every Check Run publisher must reference scripts/ci/publish-check-run-summary.js (rule 18)")
        if ci.count("continue-on-error: true") != 5:
            errors.append(f"{CI_WORKFLOW}: every Check Run publisher must be continue-on-error (rule 18)")
        if "github.rest.checks.update" in ci:
            errors.append(f"{CI_WORKFLOW}: direct checks.update bypasses the rename-safe helper (rule 18)")
        if f"node --test {R18_TEST}" not in ci:
            errors.append(f"{CI_WORKFLOW}: the helper's Node tests must run in CI (rule 18)")

    pages = r18_read(".github/workflows/pages.yml", errors)
    if pages is not None:
        for token in ("canonical=\"$(gh api \"repos/${repo}\"", "repos/${repo}/pages"):
            if token not in pages:
                errors.append(f".github/workflows/pages.yml: missing {token!r} (rule 18)")

    test = r18_read(R18_TEST, errors)
    if test is not None:
        for token in ("node:test", "fullName", "updateFailures", "renamed"):
            if token not in test:
                errors.append(f"{R18_TEST}: missing {token!r} (rule 18)")

    doc = r18_read(R18_DOC, errors)
    if doc is not None:
        for token in ("publish-check-run-summary.js", "full_name", "continue-on-error"):
            if token not in doc:
                errors.append(f"{R18_DOC}: missing {token!r} (rule 18)")


# ---------------------------------------------------------------------------
# 19. gitflow intake: CI triggers, naming/PR-base validator, bilingual guide, PR template
# ---------------------------------------------------------------------------
#
# The owner creates the long-lived branches; an Arena agent branches exactly one `feature/<slug>`
# from its session ref. This rule keeps the *intake* honest: every gitflow branch gets the same
# 3-OS CI, the validator is exercised in CI, and both languages state the same PR bases.

R19_BRANCHES = ("develop", '"feature/**"', '"release/**"', '"hotfix/**"', '"arena/**"')


def check_rule_19(errors):
    ci = open(CI_WORKFLOW, encoding="utf-8").read() if os.path.isfile(CI_WORKFLOW) else ""
    for branch in R19_BRANCHES:
        if branch not in ci:
            errors.append(f"{CI_WORKFLOW}: missing push branch {branch} (rule 19)")
    for token in ("scripts/gitflow.sh --self-test", "scripts/gitflow.sh --check-pr-base"):
        if token not in ci:
            errors.append(f"{CI_WORKFLOW}: missing {token!r} (rule 19)")

    script = open("scripts/gitflow.sh", encoding="utf-8").read() if os.path.isfile("scripts/gitflow.sh") else ""
    if not script:
        errors.append("scripts/gitflow.sh: missing (rule 19)")
    else:
        for token in ("--self-test", "--check-pr-base", "feature/*", "release/*", "hotfix/*", "arena/*", "develop"):
            if token not in script:
                errors.append(f"scripts/gitflow.sh: missing {token!r} (rule 19)")
        # An agent must never move another ref from inside the validator: the owner owns the model.
        for forbidden in ("git checkout -b", "git switch -c", "git branch -m", "git push origin"):
            if forbidden in script:
                errors.append(f"scripts/gitflow.sh: must not create branches ({forbidden!r}) (rule 19)")

    for path in ("docs/contributing/gitflow.md", "docs/contributing/gitflow.en.md"):
        text = r18_read(path, errors)
        if text is None:
            continue
        for token in ("develop", "feature/", "release/", "hotfix/", "arena/", "--base develop", "vX.Y.Z"):
            if token not in text:
                errors.append(f"{path}: missing {token!r} (rule 19)")

    template_path = ".github/PULL_REQUEST_TEMPLATE.md"
    template = open(template_path, encoding="utf-8").read() if os.path.isfile(template_path) else ""
    if not template:
        errors.append(f"{template_path}: missing (rule 19)")
    elif "develop" not in template or "gitflow.sh --check" not in template:
        errors.append(f"{template_path}: must name develop and the validator (rule 19)")


def check(errors):
    """Run rules 15-19 in order, appending findings to `errors`."""
    catalog = check_rule_15(errors)
    check_rule_16(errors, catalog)
    check_rule_17(errors)
    check_rule_18(errors)
    check_rule_19(errors)


def main() -> int:
    errors: list[str] = []
    check(errors)
    for err in errors:
        print(f"  - {err}", file=sys.stderr)
    print(f"Documentation gates (rules 15-19): {len(errors)} finding(s)")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
