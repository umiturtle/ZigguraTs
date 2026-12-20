//! `zts_tauri.fs` — Capability-Scoped Filesystem Plugin (`@tauri-apps/plugin-fs` v2 wire compatible).
//!
//! ```zig
//! var scope = try fs.Scope.initCanonical(alloc, io, .current(), &.{
//!     .{ .path = app_data_dir },          // recursive grant
//!     .{ .path = config_file, .recursive = false }, // single-file grant
//! });
//! defer scope.deinit();
//!
//! var fs_state = fs.FsState.init(alloc, io, scope, &resources, &paths);
//! defer fs_state.deinit();
//!
//! const App = rpc.merge(.{ MySchema, rpc.Schema(.{ .fs = fs.Commands }) });
//! var router = App.bind(.{ .my_command = &my_state, .fs = &fs_state });
//! ```
//!
//! Everything is Pure Zig (`link_libc = false`) and depends only on `zts_rpc` / `zts_core`:
//! - `scope.zig` — lexical normalization → symlink resolution → component-wise containment.
//! - `commands.zig` — the `plugin:fs|*` namespace (`read_text_file`, `write_file`, `read_dir`,
//!   `stat`, `open`/`read`/`write`/`seek` streaming handles, ...).
//!
//! Unused commands are dropped by dead-code elimination, so an app that only imports
//! `fs.Commands` for `read_text_file` pays nothing for the rest.

const std = @import("std");

/// Scope implementation and path-resolution API.
pub const scope = @import("scope.zig");
/// Filesystem RPC command implementations and state.
pub const commands = @import("commands.zig");

/// Common base-directory options accepted by FS commands.
pub const BaseOptions = commands.BaseOptions;
/// `plugin:fs|*` RPC command namespace.
pub const Commands = commands.Commands;
/// Copy-source and copy-destination base-directory options.
pub const CopyOptions = commands.CopyOptions;
/// One directory-listing result.
pub const DirEntry = commands.DirEntry;
/// A file resource stored in the shared resource table.
pub const FileHandle = commands.FileHandle;
/// Filesystem metadata returned by `stat` and `lstat`.
pub const FileInfo = commands.FileInfo;
/// Errors exposed by the filesystem plugin.
pub const FsError = commands.FsError;
/// State required by the filesystem RPC commands.
pub const FsState = commands.FsState;
/// Directory-creation options.
pub const MkdirOptions = commands.MkdirOptions;
/// Sealed capability for a pinned directory descriptor.
pub const PinnedDir = scope.PinnedDir;
/// Compatibility alias for [`PinnedTarget`].
pub const PinnedEntry = scope.PinnedEntry;
/// Compatibility alias for [`PinnedTarget`].
pub const PinnedParent = scope.PinnedParent;
/// Sealed capability for an entry and its pinned parent descriptor.
pub const PinnedTarget = scope.PinnedTarget;
/// Directory-listing options.
pub const ReadDirOptions = commands.ReadDirOptions;
/// Remove options, including recursive deletion.
pub const RemoveOptions = commands.RemoveOptions;
/// Rename-source and rename-destination base-directory options.
pub const RenameOptions = commands.RenameOptions;
/// File-writing options.
pub const WriteOptions = commands.WriteOptions;
/// Path-scope resolution errors.
pub const ResolveError = scope.ResolveError;
/// Filesystem capability root set.
pub const Scope = scope.Scope;
/// One configured scope root.
pub const ScopeRoot = scope.Root;
/// Pure component-aware path containment check.
pub const allowsPath = scope.allowsPath;
/// Canonicalizes a path after resolving its symlinks.
pub const canonicalizeAlloc = scope.canonicalizeAlloc;
/// Maximum size of a single FS read or write payload.
pub const default_max_io_bytes = commands.default_max_io_bytes;
/// Maximum number of chained symlinks resolved during canonicalization.
pub const max_symlink_hops = scope.max_symlink_hops;
/// Path equality using the selected path style.
pub const pathEql = scope.pathEql;
/// Splits a normalized absolute path into root and remainder.
pub const splitRoot = scope.splitRoot;
/// Converts an OS file stat to the wire-compatible metadata structure.
pub const toFileInfo = commands.toFileInfo;

test {
    _ = @import("pinned.zig");
    _ = scope;
    _ = commands;
}
