//! The public data types of the Markdown renderer. A leaf module so the renderer's parts (block
//! renderer, inline renderer) can share them without importing `markdown.zig` back.

const std = @import("std");
const links = @import("links.zig");
const i18n = @import("i18n.zig");

/// Knobs of [`markdown.render`]. The defaults are what the site uses for a normal page.
pub const RenderOptions = struct {
    /// `[x](../tasks/M5-01-build-tools.md)` → `…html` so the rendered site has no dead links.
    rewrite_md_links: bool = true,
    /// Add `target="_blank" rel="noopener"` to absolute `http(s)` links.
    external_blank: bool = true,
    /// Site-relative path of the page being rendered; only used by `rewrites`.
    page: []const u8 = "",
    /// Per-page overrides, e.g. turn `../../src/tauri/fs/scope.zig` into a GitHub blob URL on the
    /// published site (that file is not part of the site itself).
    rewrites: []const Rewrite = &.{},
    /// Turns code spans such as `` `Engine` `` / `` `zts dev` `` / `` `error.OutOfMemory` `` into
    /// links to the API page, the CLI reference or the error index. `null` keeps the text plain
    /// (unit tests, internal pages that should not advertise the public surface).
    linker: ?*const links.Index = null,
    /// Resolved cross-references, in reading order. The caller uses them to print a
    /// 「このページに出てくる API」box, which is how every guide gets a table of contents into the
    /// API without anyone maintaining a second list by hand.
    xrefs: ?*std.ArrayListUnmanaged(Xref) = null,
    /// Language of the chrome this renderer emits (admonition titles). The prose comes from the
    /// source file; these labels are ours, so they must follow the page's language.
    lang: i18n.Lang = .ja,
    /// Links the same name only once per page: a paragraph that says `Schema` five times keeps one
    /// destination instead of five. The API pages relax it (`repeat_xrefs`), because a declaration
    /// page is read as a reference, not as prose.
    repeat_xrefs: bool = false,
    /// When `false`, skips extracting tag-free `Document.plain` for callers that only need HTML and links.
    compute_plain: bool = true,
};

/// One resolved `` `Name` `` → `href` (site-relative) pair.
pub const Xref = struct {
    /// The code span text that was linked (`Engine`, `zts dev`).
    name: []const u8,
    /// Site-relative target the index resolved it to.
    href: []const u8,
};

/// Replaces one link on one page: `href` as written on `page` becomes `to`.
pub const Rewrite = struct {
    /// Site-relative path of the page the rule applies to.
    page: []const u8,
    /// The link exactly as the Markdown wrote it (after `.md` → `.html`).
    href: []const u8,
    /// Replacement target (usually a GitHub blob/tree URL).
    to: []const u8,
};

/// One heading of a rendered page, as reported to the table of contents.
pub const Heading = struct {
    /// 1 to 6.
    level: u8,
    /// GitHub-compatible slug, unique within the page.
    id: []const u8,
    /// Heading text with the inline markup stripped (`**`/backticks/links resolved).
    text: []const u8,
};

/// One link the renderer emitted, so the site builder can verify it.
pub const Link = struct {
    /// Target after rewriting (`.md` → `.html`, per-page rules).
    href: []const u8,
    /// Visible label with markup rendered and entities decoded.
    text: []const u8,
};

/// Result of [`markdown.render`]. Every slice lives in the caller's arena.
pub const Document = struct {
    /// Rendered HTML fragment (no `<html>`/`<body>` shell).
    html: []const u8,
    /// Every heading in document order, with unique ids.
    headings: []const Heading,
    /// Every link and autolink in document order (images excluded).
    links: []const Link,
    /// Tag-free text, used for the search index and for word counts.
    plain: []const u8,
};
