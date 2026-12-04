//! `M5-07` — API reference generator: Zig sources → `docs/api/**/*.html`.
//!
//! The site had a reference problem: the only way to learn `zts_rpc.Schema` was to open the
//! sources on GitHub. This module produces a `zig doc`-shaped reference from the sources
//! themselves, so the published site answers "what is the signature, what does it do, where do I
//! call it from" without leaving the page:
//!
//! ```text
//! docs/api/index.html                  every package + an A–Z index of every public declaration
//! docs/api/<package>/index.html        one package: modules, counts, documentation coverage
//! docs/api/<package>/<module>.html     one source file: `//!` text, then every declaration
//! ```
//!
//! What is extracted, per module:
//! * the `//!` header (rendered as Markdown),
//! * every top-level `pub` declaration with its `///` documentation (also rendered as Markdown,
//!   so `# Parameters` / `# Errors` sections and fenced examples look like the rest of the site),
//! * the members of a `pub const … = struct/enum/union/opaque { … }` body, one level deep,
//! * the 1-based source line, so each declaration links back to GitHub.
//!
//! This is deliberately *not* a Zig parser: it is a line scanner that tracks string/char literals
//! and brace depth, because all it needs is the shape of a declaration. Type checking is what
//! `zig build test` is for — a wrong signature here is caught by `verifyAssets`-style link checks
//! and by a human reading the page, not by re-implementing semantic analysis.

const model = @import("apidoc_model.zig");
const lex = @import("apidoc_lex.zig");
const scan = @import("apidoc_scan.zig");
const html = @import("apidoc_html.zig");
const pages = @import("apidoc_pages.zig");

// The generator is split by stage: `apidoc_model.zig` (data types and the package list),
// `apidoc_lex.zig` (line-level lexing), `apidoc_scan.zig` (files → model, coverage),
// `apidoc_html.zig` (signature colouring, doc Markdown) and `apidoc_pages.zig` (the pages). This
// file is the public surface the site generator uses; every name below keeps its old spelling.

/// Error set of the pure helpers (allocation + `WriteFailed`).
pub const Error = model.Error;
/// What a scanned declaration is (`fn`, `const`, type, field, …).
pub const Kind = model.Kind;
/// Short label printed in front of a signature.
pub const kindGlyph = model.kindGlyph;
/// One public declaration or member.
pub const Decl = model.Decl;
/// Who a module is for: the reader (`.user`) or the implementation (`.internal`).
pub const Audience = model.Audience;
/// Classifies a source path into an [`Audience`].
pub const audienceOf = model.audienceOf;
/// One scanned source file.
pub const Module = model.Module;
/// One package of the public surface, as declared in `build.zig`.
pub const PackageSpec = model.PackageSpec;
/// A package and every file reachable from its root.
pub const Package = model.Package;
/// One generated API reference page.
pub const Page = model.Page;
/// The public surface: one root file per package, mirroring `build.zig`.
pub const packages = model.packages;
/// GitHub prefix of every "open the source" link.
pub const repo_blob_base = model.repo_blob_base;
/// Splits source text into lines without their `\r`.
pub const splitLines = lex.splitLines;
/// Net paren/bracket change of a line, ignoring strings, chars and comments.
pub const parenDelta = lex.parenDelta;
/// Net brace change of a line, ignoring strings, chars and comments.
pub const braceDelta = lex.braceDelta;
/// Kind and name of a declaration header.
pub const DeclStart = lex.DeclStart;
/// Recognises a `pub …` declaration header.
pub const declStart = lex.declStart;
/// Recognises a struct field or an enum case.
pub const fieldStart = lex.fieldStart;
/// Collects a declaration header up to its body and collapses it onto one line.
pub const signatureOf = lex.signatureOf;
/// One-line signature of a field (trailing comma and comment dropped).
pub const fieldSignature = lex.fieldSignature;
/// Collapses whitespace runs to single spaces.
pub const collapseWhitespace = lex.collapseWhitespace;
/// Path of a module inside its package, without `.zig` (`fs/mod`).
pub const moduleSlug = scan.moduleSlug;
/// Parses one source file into a [`Module`].
pub const scanModule = scan.scanModule;
/// Every relative `@import("….zig")` of a file.
pub const importsOf = scan.importsOf;
/// Joins a directory and a relative path, resolving `.` and `..`.
pub const joinPath = scan.joinPath;
/// Everything [`collectPackage`] can fail with besides `OutOfMemory`.
pub const collect_error = scan.collect_error;
/// Walks a package's import graph and scans every file.
pub const collectPackage = scan.collectPackage;
/// True when a declaration re-exports an internal module.
pub const reexportsInternal = scan.reexportsInternal;
/// True for a re-export (`pub const X = y.X;`), whose documentation lives elsewhere.
pub const isAlias = scan.isAlias;
/// Documentation-comment coverage of a package.
pub const Coverage = scan.Coverage;
/// Computes the [`Coverage`] of one package.
pub const coverageOf = scan.coverageOf;
/// Integer percentage, `100` for an empty whole.
pub const percent = scan.percent;
/// Writes a signature with keywords, types and numbers coloured.
pub const writeSignature = html.writeSignature;
/// Escapes a one-line blurb, rendering `` `x` `` as `<code>x</code>`.
pub const writeInlineCode = html.writeInlineCode;
/// Site-relative path of a module page.
pub const moduleHref = pages.moduleHref;
/// Site-relative path of a package index page.
pub const packageHref = pages.packageHref;
/// Builds every API page: the A–Z index, one per package and one per module.
pub const buildPages = pages.buildPages;
/// Text the site search indexes for a module page.
pub const searchText = pages.searchText;
/// Declarations plus members of a module.
pub const declCount = pages.declCount;
/// First paragraph of a Markdown blob (a one-line summary).
pub const firstParagraph = html.firstParagraph;
/// `../` prefix that leads from a site-relative path back to the root.
pub const relativePrefix = html.relativePrefix;

test {
    _ = model;
    _ = lex;
    _ = scan;
    _ = html;
    _ = pages;
}
