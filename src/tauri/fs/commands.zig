//! `plugin:fs|*` — Scoped filesystem commands (`@tauri-apps/plugin-fs` v2 compatible).
//!
//! Every command funnels through [`FsState.resolve`], which canonicalizes (symlink-resolved) the
//! untrusted path and rejects anything outside the configured capability roots
//! (see `scope.zig`). Commands never touch a raw frontend path.
//!
//! ## Wire notes
//! - Names, argument shapes, and result shapes follow `plugins-workspace/plugins/fs/src/commands.rs`
//!   (`plugin:fs|read_text_file`, `plugin:fs|write_text_file`, `plugin:fs|read_dir`, ...).
//! - Tauri returns a raw `ArrayBuffer` for binary reads/writes. `zts_rpc` is a JSON codec, so binary
//!   payloads travel as Base64 [`rpc.Bytes`]. Text commands stay strings.
//! - File handles are ordinary `zts_tauri` resources (`rid`), closed via `plugin:resources|close`.
//!   Positions are tracked in Zig (`readPositional`/`writePositional`), because Zig 0.17's
//!   `std.Io.File` intentionally exposes no `seek` syscall wrapper.

const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const rpc = @import("zts_rpc");

const path = @import("../path.zig");
const resources = @import("../resources.zig");
const scope_mod = @import("scope.zig");
const acl = @import("../acl.zig");
const asset_scope = @import("../asset_scope.zig");

/// Filesystem capability scope used by the command state.
pub const Scope = scope_mod.Scope;
/// One configured filesystem scope root.
pub const ScopeRoot = scope_mod.Root;
/// Errors returned while resolving filesystem paths.
pub const ResolveError = scope_mod.ResolveError;
/// Compatibility alias for filesystem scope-resolution errors.
pub const ScopeError = scope_mod.ResolveError;

/// Errors surfaced to the webview. Names are stable: they become `{"code":"<Name>"}` bodies.
pub const FsError = error{
    NotFound,
    AlreadyExists,
    AccessDenied,
    NotADirectory,
    IsADirectory,
    NotAFile,
    DirectoryNotEmpty,
    ReadOnlyFileSystem,
    NameTooLong,
    InvalidPath,
    SymLinkLoop,
    CannotVerify,
    OutOfScope,
    FileTooLarge,
    BadResourceId,
    NotSeekable,
    NegativeOffset,
    OutOfMemory,
    IoFailure,
    /// P1 #12 — `asset://` runtime scope errors.
    PersistFailed,
    InvalidGlob,
    AssetScopeUnavailable,
};

fn mapResolveError(err: ResolveError) FsError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.OutOfScope => error.OutOfScope,
        error.SymLinkLoop => error.SymLinkLoop,
        error.CannotVerify => error.CannotVerify,
        error.InvalidPath => error.InvalidPath,
    };
}

fn mapIoError(err: anyerror) FsError {
    return switch (err) {
        error.FileNotFound => error.NotFound,
        error.PathAlreadyExists => error.AlreadyExists,
        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
        error.NotDir => error.NotADirectory,
        error.IsDir => error.IsADirectory,
        error.DirNotEmpty => error.DirectoryNotEmpty,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.NameTooLong => error.NameTooLong,
        error.SymLinkLoop => error.SymLinkLoop,
        error.OutOfScope => error.OutOfScope,
        error.InvalidPath, error.BadPathName => error.InvalidPath,
        error.CannotVerify => error.CannotVerify,
        error.OutOfMemory => error.OutOfMemory,
        error.FileTooBig, error.FileTooLarge => error.FileTooLarge,
        error.OperationAborted, error.Canceled => error.IoFailure,
        else => error.IoFailure,
    };
}

/// Largest single `read`/`write` payload accepted from (or sent to) the webview.
pub const default_max_io_bytes: usize = 16 * 1024 * 1024;

/// Common prefix of every option struct: which `BaseDirectory` the path is relative to.
/// `null` means "already absolute", which the scope check then validates like any other path.
pub const BaseOptions = struct {
    /// `@tauri-apps/api/path` `BaseDirectory` discriminant (`1..23`).
    base_dir: ?u8 = null,
};

/// `plugin:fs|write_file` options. `create_new` refuses to overwrite an existing file; `append`
/// seeks to the end instead of truncating.
pub const WriteOptions = struct {
    /// `BaseDirectory` the path is relative to; `null` = already absolute.
    base_dir: ?u8 = null,
    /// Seek to the end instead of truncating an existing file.
    append: bool = false,
    /// Create the file when it does not exist.
    create: bool = true,
    /// Fail (`AlreadyExists`) instead of overwriting an existing file.
    create_new: bool = false,
};

/// `plugin:fs|open` flags, mirroring Rust's `OpenOptions`. A combination that cannot be satisfied
/// (`write` without `create` on a missing file) fails with the OS error, not a panic.
pub const OpenOptions = struct {
    /// `BaseDirectory` the path is relative to; `null` = already absolute.
    base_dir: ?u8 = null,
    /// Open for reading.
    read: bool = true,
    /// Open for writing.
    write: bool = false,
    /// Start writes at the end of the file.
    append: bool = false,
    /// Discard existing contents on open.
    truncate: bool = false,
    /// Create the file when it does not exist.
    create: bool = false,
    /// Fail (`AlreadyExists`) instead of reusing an existing file.
    create_new: bool = false,
};

/// `plugin:fs|read_dir` options — only the base directory, kept as a struct so future fields (paging,
/// depth) do not change the command signature.
pub const ReadDirOptions = struct {
    /// `BaseDirectory` the directory path is relative to; `null` = already absolute.
    base_dir: ?u8 = null,
};

/// `plugin:fs|mkdir` options. `recursive` creates missing parents, subject to the same scope check.
pub const MkdirOptions = struct {
    /// `BaseDirectory` the path is relative to.
    base_dir: ?u8 = null,
    /// Create missing parent directories; no error when the directory already exists.
    recursive: bool = false,
};

/// `plugin:fs|remove` options. `recursive` is required to delete a non-empty directory.
pub const RemoveOptions = struct {
    /// `BaseDirectory` the path is relative to.
    base_dir: ?u8 = null,
    /// Delete a non-empty directory and everything below it.
    recursive: bool = false,
};

/// `plugin:fs|rename` options: each side may live under a different `BaseDirectory`, and both are
/// checked independently against the scope.
pub const RenameOptions = struct {
    /// `BaseDirectory` the source path is relative to.
    old_path_base_dir: ?u8 = null,
    /// `BaseDirectory` the destination path is relative to (checked separately).
    new_path_base_dir: ?u8 = null,
};

/// `plugin:fs|copy_file` options: source and destination may use different base directories.
pub const CopyOptions = struct {
    /// `BaseDirectory` the source path is relative to.
    from_path_base_dir: ?u8 = null,
    /// `BaseDirectory` the destination path is relative to (checked separately).
    to_path_base_dir: ?u8 = null,
};

/// Mirrors `plugins-workspace/plugins/fs/src/commands.rs` `FileInfo` (camelCase on the wire).
pub const FileInfo = struct {
    /// The path is a regular file.
    is_file: bool,
    /// The path is a directory.
    is_directory: bool,
    /// The path itself is a symlink (the other flags then describe its target).
    is_symlink: bool,
    /// Size in bytes (`0` for directories on most platforms).
    size: rpc.SafeInt,
    /// Milliseconds since the Unix epoch, like JavaScript's `Date.now()`.
    mtime: ?rpc.SafeInt = null,
    /// Last access time in milliseconds since the Unix epoch.
    atime: ?rpc.SafeInt = null,
    /// `Io.File.Stat` exposes no birth time; always `null` until a backend provides one.
    birthtime: ?rpc.SafeInt = null,
    /// The file has no write permission for the current user.
    readonly: bool = false,
    /// Upstream v2 still spells this field `fileAttribues` (sic); kept verbatim for compatibility.
    file_attribues: ?u32 = null,
    /// Device id (POSIX).
    dev: ?rpc.SafeInt = null,
    /// Inode number (POSIX).
    ino: ?rpc.SafeInt = null,
    /// Permission bits (POSIX `st_mode`).
    mode: ?u32 = null,
    /// Hard-link count (POSIX).
    nlink: ?rpc.SafeInt = null,
    /// Owner user id (POSIX).
    uid: ?u32 = null,
    /// Owner group id (POSIX).
    gid: ?u32 = null,
    /// Device id for special files (POSIX).
    rdev: ?rpc.SafeInt = null,
    /// Preferred I/O block size, in bytes (POSIX).
    blksize: ?rpc.SafeInt = null,
    /// Number of 512-byte blocks allocated (POSIX).
    blocks: ?rpc.SafeInt = null,
};

/// One entry of `readDir()`, matching `@tauri-apps/api/fs`'s `DirEntry` shape.
pub const DirEntry = struct {
    /// Entry name only, without the parent path.
    name: []const u8,
    /// Whether the entry is a directory.
    is_directory: bool,
    /// Whether the entry is a regular file.
    is_file: bool,
    /// Whether the entry is a symlink; the other flags then describe its target.
    is_symlink: bool,
};

fn toMillis(ts: Io.Timestamp) rpc.SafeInt {
    const ms = ts.toMilliseconds();
    return rpc.SafeInt.init(ms) catch .{ .value = if (ms < 0) rpc.types.min_safe_int else rpc.types.max_safe_int };
}

fn safeU64(v: u64) rpc.SafeInt {
    const as_i: i64 = if (v > @as(u64, @intCast(rpc.types.max_safe_int)))
        rpc.types.max_safe_int
    else
        @intCast(v);
    return .{ .value = as_i };
}

/// Converts a `std.Io.File.Stat` into the wire shape.
pub fn toFileInfo(stat: Io.File.Stat) FileInfo {
    const permissions = stat.permissions;
    const mode_bits: ?u32 = switch (@typeInfo(Io.File.Permissions)) {
        .int => @intCast(permissions),
        else => null,
    };
    const win_attrs: ?u32 = switch (@typeInfo(Io.File.Permissions)) {
        .@"enum" => @intCast(@backingInt(permissions)),
        else => null,
    };
    return .{
        .is_file = stat.kind == .file,
        .is_directory = stat.kind == .directory,
        .is_symlink = stat.kind == .sym_link,
        .size = safeU64(stat.size),
        .mtime = toMillis(stat.mtime),
        .atime = if (stat.atime) |at| toMillis(at) else null,
        .readonly = false,
        .file_attribues = win_attrs,
        .ino = safeU64(@intCast(stat.inode)),
        .nlink = safeU64(@intCast(stat.nlink)),
        .mode = mode_bits,
    };
}

/// An open file, stored in the shared [`resources.ResourceTable`].
pub const FileHandle = struct {
    /// IO reactor used for reads, writes and the final close.
    io: Io,
    /// The open OS file. Closed by `deinit()`.
    file: Io.File,
    /// Logical cursor, advanced by `read`/`write` and repositioned by `seek`.
    pos: u64 = 0,

    /// Closes the file.
    pub fn deinit(self: *FileHandle) void {
        self.file.close(self.io);
    }
};

/// RPC state for the `plugin:fs|*` namespace.
pub const FsState = struct {
    /// Allocator that owns the scope roots and handle table.
    allocator: Allocator,
    /// IO reactor used for every filesystem call.
    io: Io,
    /// Allow-list every path is resolved through. An empty scope denies everything.
    scope: Scope,
    /// Shared `plugin:resources` table: an open file is handed to JS as a closeable resource.
    resources: *resources.ResourceTable,
    /// Resolves relative paths and `BaseDirectory` discriminants (`plugin:path|*`).
    paths: *path.PathState,
    /// Largest single read/write payload; bigger requests fail with `TooLarge`.
    max_io_bytes: usize = default_max_io_bytes,
    /// P1 #12 — shared mutable `asset://` grants. `null` = runtime updates are disabled.
    asset_scope: ?*asset_scope.AssetScope = null,

    /// Creates state that resolves through `scope` and offers open files as resources.
    pub fn init(
        allocator: Allocator,
        io: Io,
        scope: Scope,
        res: *resources.ResourceTable,
        paths: *path.PathState,
    ) FsState {
        return .{
            .allocator = allocator,
            .io = io,
            .scope = scope,
            .resources = res,
            .paths = paths,
        };
    }

    /// Attaches the shared `AssetScope` so `plugin:fs|asset_scope_*` can persist dialog grants.
    pub fn withAssetScope(self: *FsState, scope: *asset_scope.AssetScope) *FsState {
        self.asset_scope = scope;
        return self;
    }

    /// Releases the scope's roots.
    pub fn deinit(self: *FsState) void {
        self.scope.deinit();
    }

    /// Resolves `raw` (relative to `base_dir` when given) into a canonical in-scope path
    /// allocated from `scratch` (typically `rpc.Ctx.scratch`).
    pub fn resolve(
        self: *const FsState,
        scratch: Allocator,
        raw: []const u8,
        base_dir: ?u8,
    ) FsError![]const u8 {
        const anchored = if (base_dir) |dir| blk: {
            const base = self.paths.resolveBaseAlloc(scratch, dir) catch |err| return switch (err) {
                error.UnknownBaseDirectory => error.InvalidPath,
                error.OutOfMemory => error.OutOfMemory,
            };
            break :blk if (path.isAbsoluteWithStyle(self.scope.style, raw))
                raw
            else
                path.joinWithStyle(scratch, self.scope.style, &.{ base, raw }) catch |e| return mapIoError(e);
        } else raw;

        return self.scope.resolveAlloc(self.io, scratch, anchored, self.paths.cwd) catch |err| return mapResolveError(err);
    }

    const max_dir_depth: usize = 64;

    fn openPinned(self: *const FsState, canonical: []const u8) FsError!scope_mod.PinnedTarget {
        return self.scope.openPinnedParent(self.io, canonical) catch |err| return mapIoError(err);
    }

    fn openFilePinned(self: *const FsState, canonical: []const u8, opts: Io.Dir.OpenFileOptions) FsError!Io.File {
        var parent = try self.openPinned(canonical);
        defer parent.close(self.io);
        return parent.openFileNoFollow(self.io, opts) catch |err| return mapIoError(err);
    }

    fn createFilePinned(self: *const FsState, canonical: []const u8, opts: Io.Dir.CreateFileOptions) FsError!Io.File {
        var parent = try self.openPinned(canonical);
        defer parent.close(self.io);
        return parent.createFileNoFollow(self.io, opts) catch |err| return mapIoError(err);
    }

    fn insertFileHandle(self: *FsState, file: Io.File, pos: u64) FsError!u53 {
        errdefer file.close(self.io);
        return self.resources.insertOwned(FileHandle, .{ .io = self.io, .file = file, .pos = pos }) catch |err| return mapIoError(err);
    }

    fn getHandle(self: *FsState, rid: u53) FsError!*FileHandle {
        return self.resources.getPtr(FileHandle, rid) catch error.BadResourceId;
    }

    fn readAlloc(self: *FsState, allocator: Allocator, canonical: []const u8, limit: usize) FsError![]u8 {
        const file = try self.openFilePinned(canonical, .{ .mode = .read_only, .allow_directory = false });
        defer file.close(self.io);

        const stat = file.stat(self.io) catch |err| return mapIoError(err);
        if (stat.kind == .directory) return error.IsADirectory;
        if (stat.size > limit) return error.FileTooLarge;

        const buf = try allocator.alloc(u8, @intCast(stat.size));
        errdefer allocator.free(buf);
        if (buf.len == 0) return buf;

        var read: usize = 0;
        while (read < buf.len) {
            const n = file.readPositionalAll(self.io, buf[read..], read) catch |err| return mapIoError(err);
            if (n == 0) break;
            read += n;
        }
        if (read == buf.len) return buf;
        return allocator.realloc(buf, read);
    }

    fn writeAll(self: *FsState, canonical: []const u8, data: []const u8, opts: WriteOptions) FsError!void {
        if (data.len > self.max_io_bytes) return error.FileTooLarge;
        var parent = try self.openPinned(canonical);
        defer parent.close(self.io);

        var file: Io.File = undefined;
        if (opts.append and !opts.create_new) {
            file = parent.openFileNoFollow(self.io, .{ .mode = .read_write, .allow_directory = false }) catch |err| switch (err) {
                error.FileNotFound => blk: {
                    if (!opts.create) return error.NotFound;
                    break :blk parent.createFileNoFollow(self.io, .{ .read = true, .truncate = false }) catch |e| return mapIoError(e);
                },
                else => return mapIoError(err),
            };
        } else if (opts.create_new) {
            file = parent.createFileNoFollow(self.io, .{ .read = true, .truncate = false, .exclusive = true }) catch |err| return mapIoError(err);
        } else if (opts.create) {
            file = parent.createFileNoFollow(self.io, .{ .read = true, .truncate = true }) catch |err| return mapIoError(err);
        } else {
            file = parent.openFileNoFollow(self.io, .{ .mode = .read_write, .allow_directory = false }) catch |err| return mapIoError(err);
        }
        defer file.close(self.io);

        var offset: u64 = 0;
        if (opts.append) offset = file.length(self.io) catch |err| return mapIoError(err);
        file.writePositionalAll(self.io, data, offset) catch |err| return mapIoError(err);
    }

    fn dirSize(self: *FsState, canonical: []const u8, budget: *usize) FsError!u64 {
        const DirFrame = struct { dir: scope_mod.PinnedDir, it: Io.Dir.Iterator, path_len: usize };
        const all_allowed = self.scope.hasRecursiveRootCovering(canonical);
        var path_buf: std.ArrayList(u8) = .empty;
        defer path_buf.deinit(self.allocator);
        if (!all_allowed) try path_buf.appendSlice(self.allocator, canonical);

        var stack: [max_dir_depth]DirFrame = undefined;
        var sp: usize = 0;
        defer while (sp > 0) {
            sp -= 1;
            stack[sp].dir.close(self.io);
        };

        const root_dir = self.scope.openPinnedDir(self.io, canonical, true) catch |err| return mapIoError(err);
        stack[0] = .{ .dir = root_dir, .it = undefined, .path_len = canonical.len };
        sp = 1; // from here the `defer` above owns `root_dir`, so a failing `iterate` cannot leak it
        stack[0].it = root_dir.iterate() catch |err| return mapIoError(err);

        var total: u64 = 0;
        while (sp > 0) {
            const top = &stack[sp - 1];
            const entry = (top.dir.next(self.io, &top.it) catch |err| return mapIoError(err)) orelse {
                sp -= 1;
                top.dir.close(self.io);
                if (!all_allowed) path_buf.items.len = top.path_len;
                continue;
            };
            if (budget.* == 0) return error.FileTooLarge;
            budget.* -= 1;
            if (entry.kind == .sym_link) continue;

            const st = top.dir.statFileNoFollow(self.io, entry.name) catch |err| return mapIoError(err);
            if (st.kind != .file and st.kind != .directory) continue;

            var saved_len: usize = 0;
            if (!all_allowed) {
                saved_len = path_buf.items.len;
                if (path_buf.items.len > 0 and path_buf.items[path_buf.items.len - 1] != self.scope.style.sep()) {
                    try path_buf.append(self.allocator, self.scope.style.sep());
                }
                try path_buf.appendSlice(self.allocator, entry.name);
                if (!self.scope.allowsCanonical(path_buf.items)) {
                    path_buf.items.len = saved_len;
                    continue;
                }
            }
            if (st.kind == .file) {
                if (!all_allowed) path_buf.items.len = saved_len;
                total = std.math.add(u64, total, st.size) catch return error.FileTooLarge;
            } else {
                errdefer if (!all_allowed) {
                    path_buf.items.len = saved_len;
                };
                if (sp >= max_dir_depth) return error.FileTooLarge;
                const sub = top.dir.openDirNoFollow(self.io, entry.name, true) catch |err| return mapIoError(err);
                stack[sp] = .{ .dir = sub, .it = undefined, .path_len = saved_len };
                sp += 1; // the `defer` above now owns `sub`, so a failing `iterate` cannot leak it
                stack[sp - 1].it = sub.iterate() catch |err| return mapIoError(err);
            }
        }
        return total;
    }
};

/// Every path-taking `plugin:fs` command funnels through here. Besides the configured `FsScope`
/// roots, the **capability scope** that granted this specific call is checked too:
/// `{"identifier":"fs:allow-read","allow":[{"path":"$APPDATA/**"}]}` must not grant `/etc/passwd`.
fn resolveScoped(ctx: *rpc.Ctx, state: *FsState, raw: []const u8, base_dir: ?u8) FsError![]const u8 {
    const target = try state.resolve(ctx.scratch, raw, base_dir);
    if (!acl.scopeAllowsPath(ctx, target)) return error.OutOfScope;
    return target;
}

/// `plugin:fs|*` RPC command namespace (`Schema` key: `.fs`).
pub const Commands = struct {
    /// Every command in this namespace starts with this prefix.
    pub const rpc_prefix = "plugin:fs|";
    /// The state type `zts_rpc` resolves per app; identical to `FsState` here.
    pub const RpcState = FsState;

    // ---------------------------------------------------------------- P1 #12: runtime asset scope

    fn scopeOf(state: *FsState) FsError!*asset_scope.AssetScope {
        return state.asset_scope orelse error.AssetScopeUnavailable;
    }

    fn mapScopeError(err: asset_scope.AssetScopeError) FsError {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidGlob => error.InvalidGlob,
            error.PersistFailed, error.CorruptPersistFile => error.PersistFailed,
        };
    }

    /// `plugin:fs|asset_scope_add` — grants a glob after a file dialog and persists it.
    pub fn asset_scope_add(_: *rpc.Ctx, state: *FsState, args: struct { glob: []const u8 }) FsError!bool {
        const scope = try scopeOf(state);
        return scope.add(args.glob) catch |err| return mapScopeError(err);
    }

    /// `plugin:fs|asset_scope_remove`.
    pub fn asset_scope_remove(_: *rpc.Ctx, state: *FsState, args: struct { glob: []const u8 }) FsError!bool {
        const scope = try scopeOf(state);
        return scope.remove(args.glob) catch |err| return mapScopeError(err);
    }

    /// `plugin:fs|asset_scope_clear` — drops every runtime grant (initial config globs stay).
    pub fn asset_scope_clear(_: *rpc.Ctx, state: *FsState) FsError!void {
        const scope = try scopeOf(state);
        scope.clear() catch |err| return mapScopeError(err);
    }

    /// `plugin:fs|asset_scope_list` — current grants, in insertion order.
    pub fn asset_scope_list(ctx: *rpc.Ctx, state: *FsState) FsError![]const []const u8 {
        const scope = try scopeOf(state);
        return scope.list(ctx.scratch) catch |err| return mapScopeError(err);
    }

    // ---------------------------------------------------------------- metadata

    /// `plugin:fs|exists` — whether the path exists.
    pub fn exists(ctx: *rpc.Ctx, state: *FsState, args: struct { path: []const u8, options: ?BaseOptions = null }) FsError!bool {
        const target = try resolveScoped(ctx, state, args.path, (args.options orelse BaseOptions{}).base_dir);
        var parent = state.scope.openPinnedParent(state.io, target) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return false,
            else => return mapIoError(err),
        };
        defer parent.close(state.io);
        _ = parent.statFileNoFollow(state.io) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => return false,
            else => return mapIoError(err),
        };
        return true;
    }

    /// `plugin:fs|stat` — metadata, following symlinks.
    pub fn stat(ctx: *rpc.Ctx, state: *FsState, args: struct { path: []const u8, options: ?BaseOptions = null }) FsError!FileInfo {
        const target = try resolveScoped(ctx, state, args.path, (args.options orelse BaseOptions{}).base_dir);
        var parent = try state.openPinned(target);
        defer parent.close(state.io);
        const st = parent.statFileNoFollow(state.io) catch |err| return mapIoError(err);
        if (st.kind == .sym_link) return error.SymLinkLoop;
        return toFileInfo(st);
    }

    /// `plugin:fs|lstat` — metadata of the link itself.
    pub fn lstat(ctx: *rpc.Ctx, state: *FsState, args: struct { path: []const u8, options: ?BaseOptions = null }) FsError!FileInfo {
        const target = try resolveScoped(ctx, state, args.path, (args.options orelse BaseOptions{}).base_dir);
        var parent = try state.openPinned(target);
        defer parent.close(state.io);
        const st = parent.statFileNoFollow(state.io) catch |err| return mapIoError(err);
        return toFileInfo(st);
    }

    /// `plugin:fs|size` — length in bytes.
    pub fn size(ctx: *rpc.Ctx, state: *FsState, args: struct { path: []const u8, options: ?BaseOptions = null }) FsError!rpc.SafeInt {
        const target = try resolveScoped(ctx, state, args.path, (args.options orelse BaseOptions{}).base_dir);
        var parent = try state.openPinned(target);
        defer parent.close(state.io);
        const st = parent.statFileNoFollow(state.io) catch |err| return mapIoError(err);
        if (st.kind == .sym_link) return error.SymLinkLoop;
        if (st.kind != .directory) return safeU64(st.size);

        var budget: usize = 65_536;
        return safeU64(try state.dirSize(target, &budget));
    }

    // ------------------------------------------------------------ whole files

    /// `plugin:fs|read_text_file` — reads a file and returns it as a string.
    pub fn read_text_file(ctx: *rpc.Ctx, state: *FsState, args: struct { path: []const u8, options: ?BaseOptions = null }) FsError![]const u8 {
        const target = try resolveScoped(ctx, state, args.path, (args.options orelse BaseOptions{}).base_dir);
        return state.readAlloc(ctx.scratch, target, state.max_io_bytes);
    }

    /// `plugin:fs|read_file` — reads a file and returns raw bytes.
    pub fn read_file(ctx: *rpc.Ctx, state: *FsState, args: struct { path: []const u8, options: ?BaseOptions = null }) FsError!rpc.Bytes {
        const target = try resolveScoped(ctx, state, args.path, (args.options orelse BaseOptions{}).base_dir);
        return rpc.Bytes.init(try state.readAlloc(ctx.scratch, target, state.max_io_bytes));
    }

    /// `plugin:fs|write_text_file` — writes a string, creating or truncating the file.
    pub fn write_text_file(ctx: *rpc.Ctx, state: *FsState, args: struct { path: []const u8, data: []const u8, options: ?WriteOptions = null }) FsError!void {
        const opts = args.options orelse WriteOptions{};
        const target = try resolveScoped(ctx, state, args.path, opts.base_dir);
        try state.writeAll(target, args.data, opts);
    }

    /// `plugin:fs|write_file` — writes raw bytes.
    pub fn write_file(ctx: *rpc.Ctx, state: *FsState, args: struct { path: []const u8, data: rpc.Bytes, options: ?WriteOptions = null }) FsError!void {
        const opts = args.options orelse WriteOptions{};
        const target = try resolveScoped(ctx, state, args.path, opts.base_dir);
        try state.writeAll(target, args.data.slice(), opts);
    }

    // -------------------------------------------------------------- structure

    /// `plugin:fs|mkdir` — creates a directory (`recursive` by option).
    pub fn mkdir(ctx: *rpc.Ctx, state: *FsState, args: struct { path: []const u8, options: ?MkdirOptions = null }) FsError!void {
        const opts = args.options orelse MkdirOptions{};
        const target = try resolveScoped(ctx, state, args.path, opts.base_dir);
        if (opts.recursive) {
            state.scope.createDirPathPinned(state.io, target) catch |err| return mapIoError(err);
        } else {
            var parent = try state.openPinned(target);
            defer parent.close(state.io);
            if (try parent.isRoot()) return error.AlreadyExists;
            parent.createDirNoFollow(state.io) catch |err| return mapIoError(err);
        }
    }

    /// `plugin:fs|remove` — deletes a file or directory (`recursive` by option).
    pub fn remove(ctx: *rpc.Ctx, state: *FsState, args: struct { path: []const u8, options: ?RemoveOptions = null }) FsError!void {
        const opts = args.options orelse RemoveOptions{};
        const target = try resolveScoped(ctx, state, args.path, opts.base_dir);
        var pinned_target = try state.openPinned(target);
        defer pinned_target.close(state.io);
        if (try pinned_target.isRoot()) return error.AccessDenied;
        const st = pinned_target.statFileNoFollow(state.io) catch |err| return mapIoError(err);
        if (st.kind == .directory) {
            if (opts.recursive) {
                if (!state.scope.hasRecursiveRootCovering(target)) return error.OutOfScope;
                pinned_target.deleteTreeNoFollow(state.io) catch |err| return mapIoError(err);
            } else pinned_target.deleteDirNoFollow(state.io) catch |err| return mapIoError(err);
        } else {
            pinned_target.deleteFileNoFollow(state.io) catch |err| return mapIoError(err);
        }
    }

    /// `plugin:fs|rename` — moves a file or directory.
    pub fn rename(ctx: *rpc.Ctx, state: *FsState, args: struct { old_path: []const u8, new_path: []const u8, options: ?RenameOptions = null }) FsError!void {
        const opts = args.options orelse RenameOptions{};
        const from = try resolveScoped(ctx, state, args.old_path, opts.old_path_base_dir);
        const to = try resolveScoped(ctx, state, args.new_path, opts.new_path_base_dir);
        var from_target = try state.openPinned(from);
        defer from_target.close(state.io);
        var to_target = try state.openPinned(to);
        defer to_target.close(state.io);
        if ((try from_target.isRoot()) or (try to_target.isRoot())) return error.AccessDenied;
        from_target.renameTo(state.io, &to_target) catch |err| return mapIoError(err);
    }

    /// `plugin:fs|copy_file` — copies one file to another path.
    pub fn copy_file(ctx: *rpc.Ctx, state: *FsState, args: struct { from_path: []const u8, to_path: []const u8, options: ?CopyOptions = null }) FsError!void {
        const opts = args.options orelse CopyOptions{};
        const from = try resolveScoped(ctx, state, args.from_path, opts.from_path_base_dir);
        const to = try resolveScoped(ctx, state, args.to_path, opts.to_path_base_dir);

        const src = try state.openFilePinned(from, .{ .mode = .read_only, .allow_directory = false });
        defer src.close(state.io);
        const dst = try state.createFilePinned(to, .{ .truncate = true });
        defer dst.close(state.io);

        var buf: [64 * 1024]u8 = undefined;
        var offset: u64 = 0;
        while (true) {
            const n = src.readPositionalAll(state.io, &buf, offset) catch |err| return mapIoError(err);
            if (n == 0) break;
            dst.writePositionalAll(state.io, buf[0..n], offset) catch |err| return mapIoError(err);
            offset += n;
        }
    }

    /// `plugin:fs|read_dir` — lists a directory, optionally recursively.
    pub fn read_dir(ctx: *rpc.Ctx, state: *FsState, args: struct { path: []const u8, options: ?ReadDirOptions = null }) FsError![]DirEntry {
        const opts = args.options orelse ReadDirOptions{};
        const target = try resolveScoped(ctx, state, args.path, opts.base_dir);

        var dir = state.scope.openPinnedDir(state.io, target, true) catch |err| return mapIoError(err);
        defer dir.close(state.io);
        const all_allowed = state.scope.hasRecursiveRootCovering(target);

        var out: std.ArrayList(DirEntry) = .empty;
        errdefer out.deinit(ctx.scratch);

        var it = dir.iterate() catch |err| return mapIoError(err);
        while (dir.next(state.io, &it) catch |err| return mapIoError(err)) |entry| {
            // Report the link itself, never what it points at (a link may leave the scope).
            if (!all_allowed) {
                const child = path.joinWithStyle(ctx.scratch, state.scope.style, &.{ target, entry.name }) catch |e| return mapIoError(e);
                if (!state.scope.allowsCanonical(child)) continue;
            }
            try out.append(ctx.scratch, .{
                .name = try ctx.scratch.dupe(u8, entry.name),
                .is_directory = entry.kind == .directory,
                .is_file = entry.kind == .file,
                .is_symlink = entry.kind == .sym_link,
            });
        }
        return out.toOwnedSlice(ctx.scratch);
    }

    // ------------------------------------------------------- streaming handles

    /// `plugin:fs|create` — creates a file and returns its resource handle.
    pub fn create(ctx: *rpc.Ctx, state: *FsState, args: struct { path: []const u8, options: ?BaseOptions = null }) FsError!u53 {
        const target = try resolveScoped(ctx, state, args.path, (args.options orelse BaseOptions{}).base_dir);
        return state.insertFileHandle(try state.createFilePinned(target, .{ .read = true, .truncate = true }), 0);
    }

    /// `plugin:fs|open` — opens a file with the requested modes and returns its handle.
    pub fn open(ctx: *rpc.Ctx, state: *FsState, args: struct {
        path: []const u8,
        options: ?OpenOptions = null,
    }) FsError!u53 {
        const opts = args.options orelse OpenOptions{};
        const target = try resolveScoped(ctx, state, args.path, opts.base_dir);
        const mode: Io.Dir.OpenFileOptions.Mode = if (opts.write or opts.append or opts.truncate) (if (opts.read) .read_write else .write_only) else .read_only;
        var parent = try state.openPinned(target);
        defer parent.close(state.io);
        const file = (if (opts.create_new or opts.create)
            parent.createFileNoFollow(state.io, .{ .read = opts.read, .truncate = opts.truncate, .exclusive = opts.create_new })
        else
            parent.openFileNoFollow(state.io, .{ .mode = mode, .allow_directory = false })) catch |err| return mapIoError(err);
        if (opts.truncate and !opts.create and !opts.create_new) {
            errdefer file.close(state.io);
            file.setLength(state.io, 0) catch |err| return mapIoError(err);
        }
        var pos: u64 = 0;
        if (opts.append and !opts.truncate) {
            errdefer file.close(state.io);
            pos = file.length(state.io) catch |err| blk: {
                if (builtin.os.tag != .windows or err != error.AccessDenied or opts.read) return mapIoError(err);
                break :blk (parent.statFileNoFollow(state.io) catch |se| return mapIoError(se)).size;
            };
        }
        return state.insertFileHandle(file, pos);
    }

    /// `plugin:fs|read` — reads `len` bytes from the handle's cursor.
    pub fn read(ctx: *rpc.Ctx, state: *FsState, args: struct { rid: u53, len: u32 }) FsError!rpc.Bytes {
        const h = try state.getHandle(args.rid);
        const want = @min(@as(usize, args.len), state.max_io_bytes);
        if (want == 0) return rpc.Bytes.empty();

        const buf = ctx.scratch.alloc(u8, want) catch return error.OutOfMemory;
        const n = h.file.readPositionalAll(state.io, buf, h.pos) catch |err| return mapIoError(err);
        h.pos += n;
        return rpc.Bytes.init(buf[0..n]);
    }

    /// `plugin:fs|write` — writes bytes at the handle's cursor and returns how many were written.
    pub fn write(ctx: *rpc.Ctx, state: *FsState, args: struct { rid: u53, data: rpc.Bytes }) FsError!rpc.SafeInt {
        _ = ctx;
        const h = try state.getHandle(args.rid);
        const data = args.data.slice();
        if (data.len > state.max_io_bytes) return error.FileTooLarge;
        h.file.writePositionalAll(state.io, data, h.pos) catch |err| return mapIoError(err);
        h.pos += data.len;
        return safeU64(data.len);
    }

    /// `plugin:fs|seek` — repositions the cursor (`whence` 0/1/2) and returns the new offset.
    pub fn seek(ctx: *rpc.Ctx, state: *FsState, args: struct { rid: u53, offset: rpc.SafeInt, whence: u8 }) FsError!rpc.SafeInt {
        _ = ctx;
        const h = try state.getHandle(args.rid);

        const base: i128 = switch (args.whence) {
            0 => 0, // Start
            1 => @intCast(h.pos), // Current
            2 => @intCast(h.file.length(state.io) catch |err| return mapIoError(err)), // End
            else => return error.InvalidPath,
        };
        const next = base + @as(i128, args.offset.get());
        if (next < 0) return error.NegativeOffset;
        if (next > @as(i128, @intCast(std.math.maxInt(u64)))) return error.InvalidPath;
        h.pos = @intCast(next);
        return safeU64(h.pos);
    }

    /// `plugin:fs|fstat` — metadata of an open handle.
    pub fn fstat(ctx: *rpc.Ctx, state: *FsState, args: struct { rid: u53 }) FsError!FileInfo {
        _ = ctx;
        const h = try state.getHandle(args.rid);
        const st = h.file.stat(state.io) catch |err| return mapIoError(err);
        return toFileInfo(st);
    }

    /// `plugin:fs|truncate` — resizes a file by path.
    pub fn truncate(ctx: *rpc.Ctx, state: *FsState, args: struct { path: []const u8, len: rpc.SafeInt, options: ?BaseOptions = null }) FsError!void {
        const target = try resolveScoped(ctx, state, args.path, (args.options orelse BaseOptions{}).base_dir);
        if (args.len.get() < 0) return error.NegativeOffset;
        const file = try state.openFilePinned(target, .{ .mode = .read_write, .allow_directory = false });
        defer file.close(state.io);
        file.setLength(state.io, @intCast(args.len.get())) catch |err| return mapIoError(err);
    }

    /// `plugin:fs|ftruncate` — resizes an open file.
    pub fn ftruncate(ctx: *rpc.Ctx, state: *FsState, args: struct { rid: u53, len: rpc.SafeInt }) FsError!void {
        _ = ctx;
        const h = try state.getHandle(args.rid);
        if (args.len.get() < 0) return error.NegativeOffset;
        h.file.setLength(state.io, @intCast(args.len.get())) catch |err| return mapIoError(err);
    }
};

// ============================================================================
// Tests: full RPC dispatch through `plugin:fs|*`
// ============================================================================

const TestSchema = rpc.Schema(.{ .fs = Commands, .resources = resources.Commands });

const TestFixture = struct {
    tmp: testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root: []const u8 = "",
    arena: std.heap.ArenaAllocator,
    scope: Scope = undefined,
    resources: resources.ResourceTable = undefined,
    paths: path.PathState = undefined,
    state: FsState = undefined,

    fn create() !*TestFixture {
        const self = try testing.allocator.create(TestFixture);
        errdefer testing.allocator.destroy(self);
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();

        const len = try self.tmp.dir.realPath(testing.io, &self.root_buf);
        self.root = self.root_buf[0..len];
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);

        self.scope = try Scope.initCanonical(testing.allocator, testing.io, path.PathStyle.current(), &.{
            .{ .path = self.root },
        });
        self.resources = resources.ResourceTable.init(testing.allocator, testing.io);
        self.paths = .{ .cwd = self.root, .temp_dir = self.root };
        self.state = FsState.init(testing.allocator, testing.io, self.scope, &self.resources, &self.paths);
        return self;
    }

    fn destroy(self: *TestFixture) void {
        self.state.deinit();
        self.resources.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
        testing.allocator.destroy(self);
    }

    fn resetScratch(self: *TestFixture) void {
        _ = self.arena.reset(.retain_capacity);
    }

    fn invoke(self: *TestFixture, command: []const u8, payload: []const u8) !Response {
        return self.invokeWithScope(command, payload, "");
    }

    /// Same as `invoke` but with the ACL scope a real `Policy.authorizeCtx` would attach.
    fn invokeWithScope(self: *TestFixture, command: []const u8, payload: []const u8, scope_json: []const u8) !Response {
        self.resetScratch();
        var router = TestSchema.bind(.{ .fs = &self.state, .resources = &self.resources });
        var handler = router.handler();
        var ctx = rpc.Ctx.init(testing.io, self.arena.allocator());
        ctx.acl_scope_json = scope_json;
        return .{ .resp = handler.dispatch(testing.allocator, &ctx, command, payload) };
    }

    const Response = struct {
        resp: @import("zts_core").OutgoingResponse,

        fn deinit(self: *Response) void {
            self.resp.deinit();
        }
        fn body(self: *const Response) []const u8 {
            return self.resp.body.slice();
        }
        fn expectOk(self: *const Response) !void {
            try testing.expectEqual(@import("zts_core").IpcStatus.ok, self.resp.status);
        }
        fn expectOctetStream(self: *const Response, bytes: []const u8) !void {
            try testing.expectEqual(@import("zts_core").IpcStatus.ok, self.resp.status);
            try testing.expectEqualStrings("application/octet-stream", self.resp.content_type);
            try testing.expectEqualStrings(bytes, self.body());
        }
        fn expectCode(self: *const Response, code: []const u8) !void {
            try testing.expectEqual(@as(u16, 400), self.resp.http_code);
            const expected = try std.fmt.allocPrint(testing.allocator, "{{\"code\":\"{s}\"}}", .{code});
            defer testing.allocator.free(expected);
            try testing.expectEqualStrings(expected, self.body());
        }
    };

    fn execOk(self: *TestFixture, command: []const u8, payload: []const u8) !void {
        var r = try self.invoke(command, payload);
        defer r.deinit();
        try r.expectOk();
    }

    fn execBody(self: *TestFixture, command: []const u8, payload: []const u8, expected: []const u8) !void {
        var r = try self.invoke(command, payload);
        defer r.deinit();
        try r.expectOk();
        try testing.expectEqualStrings(expected, r.body());
    }

    fn execContains(self: *TestFixture, command: []const u8, payload: []const u8, needle: []const u8) !void {
        var r = try self.invoke(command, payload);
        defer r.deinit();
        try r.expectOk();
        try testing.expect(std.mem.indexOf(u8, r.body(), needle) != null);
    }

    fn execCode(self: *TestFixture, command: []const u8, payload: []const u8, code: []const u8) !void {
        var r = try self.invoke(command, payload);
        defer r.deinit();
        try r.expectCode(code);
    }

    fn makeSymlink(self: *TestFixture, target: []const u8, link_path: []const u8) !bool {
        self.tmp.dir.symLink(testing.io, target, link_path, .{}) catch |err| switch (err) {
            error.AccessDenied, error.PermissionDenied => return false,
            else => return err,
        };
        return true;
    }
};

test "plugin:fs round-trips text, binary, metadata, and directory listings" {
    var f = try TestFixture.create();
    defer f.destroy();

    try f.execBody("plugin:fs|write_text_file", "{\"path\":\"hello.txt\",\"data\":\"こんにちは world\"}", "null");
    try f.execBody("plugin:fs|read_text_file", "{\"path\":\"hello.txt\"}", "\"こんにちは world\"");
    // Binary writes travel as Base64 (`rpc.Bytes`); a top-level `Bytes` result emits raw bytes.
    try f.execOk("plugin:fs|write_file", "{\"path\":\"bin.dat\",\"data\":\"aGkA\"}");
    {
        var r = try f.invoke("plugin:fs|read_file", "{\"path\":\"bin.dat\"}");
        defer r.deinit();
        try r.expectOctetStream("hi\x00");
    }

    try f.execBody("plugin:fs|exists", "{\"path\":\"hello.txt\"}", "true");
    try f.execBody("plugin:fs|exists", "{\"path\":\"nope.txt\"}", "false");
    try f.execContains("plugin:fs|stat", "{\"path\":\"hello.txt\"}", "\"isFile\":true");
    try f.execContains("plugin:fs|stat", "{\"path\":\"hello.txt\"}", "\"size\":21");
    // Upstream's `fileAttribues` typo is preserved verbatim.
    try f.execContains("plugin:fs|stat", "{\"path\":\"hello.txt\"}", "\"fileAttribues\":");
    try f.execOk("plugin:fs|mkdir", "{\"path\":\"sub\",\"options\":{\"recursive\":true}}");
    try f.execContains("plugin:fs|read_dir", "{\"path\":\".\"}", "{\"name\":\"hello.txt\",\"isDirectory\":false,\"isFile\":true,\"isSymlink\":false}");
    try f.execContains("plugin:fs|read_dir", "{\"path\":\".\"}", "\"name\":\"sub\",\"isDirectory\":true");

    try f.execOk("plugin:fs|copy_file", "{\"fromPath\":\"hello.txt\",\"toPath\":\"copy.txt\"}");
    try f.execOk("plugin:fs|rename", "{\"oldPath\":\"copy.txt\",\"newPath\":\"moved.txt\"}");
    try f.execBody("plugin:fs|size", "{\"path\":\"moved.txt\"}", "21");
    try f.execOk("plugin:fs|remove", "{\"path\":\"sub\",\"options\":{\"recursive\":true}}");
    try f.execBody("plugin:fs|exists", "{\"path\":\"sub\"}", "false");
}

test "plugin:fs denies `..` traversal, out-of-scope absolute paths, and symlink escapes" {
    var f = try TestFixture.create();
    defer f.destroy();

    try f.execCode("plugin:fs|read_text_file", "{\"path\":\"../../../etc/passwd\"}", "OutOfScope");
    const outside = if (path.PathStyle.current() == .windows) "C:/Windows/zts-escape.txt" else "/tmp/zts-escape.txt";
    var payload_buf: [256]u8 = undefined;
    try f.execCode("plugin:fs|write_text_file", try std.fmt.bufPrint(&payload_buf, "{{\"path\":\"{s}\",\"data\":\"x\"}}", .{outside}), "OutOfScope");

    try f.tmp.dir.createDir(testing.io, "outside", .default_dir);
    {
        const file = try f.tmp.dir.createFile(testing.io, "outside/secret.txt", .{});
        defer file.close(testing.io);
        try file.writeStreamingAll(testing.io, "top secret");
    }
    if (try f.makeSymlink("../outside", "link")) {
        try f.execCode("plugin:fs|read_text_file", "{\"path\":\"link/secret.txt\"}", "OutOfScope");
        try f.execContains("plugin:fs|read_dir", "{\"path\":\".\"}", "\"name\":\"link\"");
    }
}

test "plugin:fs stream handles: open, write, seek, read, ftruncate, fstat, close" {
    const f = try TestFixture.create();
    defer f.destroy();

    var buf: [128]u8 = undefined;
    var rid: u53 = 0;
    {
        var r = try f.invoke("plugin:fs|open", "{\"path\":\"stream.txt\",\"options\":{\"read\":true,\"write\":true,\"create\":true,\"truncate\":true}}");
        defer r.deinit();
        try r.expectOk();
        rid = try std.fmt.parseInt(u53, r.body(), 10);
    }

    try f.execBody("plugin:fs|write", try std.fmt.bufPrint(&buf, "{{\"rid\":{d},\"data\":\"aGVsbG8=\"}}", .{rid}), "5");
    try f.execBody("plugin:fs|seek", try std.fmt.bufPrint(&buf, "{{\"rid\":{d},\"offset\":0,\"whence\":0}}", .{rid}), "0");
    {
        var r = try f.invoke("plugin:fs|read", try std.fmt.bufPrint(&buf, "{{\"rid\":{d},\"len\":3}}", .{rid}));
        defer r.deinit();
        try r.expectOctetStream("hel");
    }
    try f.execContains("plugin:fs|fstat", try std.fmt.bufPrint(&buf, "{{\"rid\":{d}}}", .{rid}), "\"size\":5");
    try f.execOk("plugin:fs|ftruncate", try std.fmt.bufPrint(&buf, "{{\"rid\":{d},\"len\":2}}", .{rid}));
    try f.execBody("plugin:fs|read_text_file", "{\"path\":\"stream.txt\"}", "\"he\"");
    try f.execOk("plugin:resources|close", try std.fmt.bufPrint(&buf, "{{\"rid\":{d}}}", .{rid}));
    try f.execCode("plugin:fs|read", try std.fmt.bufPrint(&buf, "{{\"rid\":{d},\"len\":1}}", .{rid}), "BadResourceId");
}
test "plugin:fs open truncates an existing file when create is false" {
    const f = try TestFixture.create();
    defer f.destroy();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "existing.txt", .data = "keep? no" });
    f.resetScratch();
    var ctx = rpc.Ctx.init(testing.io, f.arena.allocator());
    try f.resources.closeRid(try Commands.open(&ctx, &f.state, .{ .path = "existing.txt", .options = .{ .read = false, .write = true, .truncate = true } }));
    try f.execBody("plugin:fs|read_text_file", "{\"path\":\"existing.txt\"}", "\"\"");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "existing.txt", .data = "hello" });
    for ([_]struct { create: bool, data: []const u8, want: []const u8 }{ .{ .create = false, .data = "!", .want = "\"hello!\"" }, .{ .create = true, .data = "?", .want = "\"hello!?\"" } }) |c| {
        const rid = try Commands.open(&ctx, &f.state, .{ .path = "existing.txt", .options = .{ .create = c.create, .read = false, .write = true, .append = true } });
        _ = try Commands.write(&ctx, &f.state, .{ .rid = rid, .data = rpc.Bytes.init(c.data) });
        try f.resources.closeRid(rid);
        try f.execBody("plugin:fs|read_text_file", "{\"path\":\"existing.txt\"}", c.want);
    }
}
test "plugin:fs recursive remove requires a recursive root covering the directory" {
    const f = try TestFixture.create();
    defer f.destroy();
    try f.tmp.dir.createDir(testing.io, "single-grant", .default_dir);
    const target_path = try f.state.resolve(f.arena.allocator(), "single-grant", null);
    var narrow_state = FsState.init(testing.allocator, testing.io, try Scope.initCanonical(testing.allocator, testing.io, f.state.scope.style, &.{.{ .path = target_path, .recursive = false }}), &f.resources, &f.paths);
    defer narrow_state.deinit();
    var ctx = rpc.Ctx.init(testing.io, f.arena.allocator());
    try testing.expectError(error.OutOfScope, Commands.remove(&ctx, &narrow_state, .{ .path = target_path, .options = .{ .recursive = true } }));
}
test "P0-2: a capability scope is enforced end to end by plugin:fs" {
    var f = try TestFixture.create();
    defer f.destroy();

    try f.execOk("plugin:fs|write_text_file", "{\"path\":\"hello.txt\",\"data\":\"scoped\"}");
    const scope =
        \\ [{"identifier":"fs:allow-read-text-file","allow":[{"path":"**/hello.txt"}]}]
    ;
    {
        var r = try f.invokeWithScope("plugin:fs|read_text_file", "{\"path\":\"hello.txt\"}", scope);
        defer r.deinit();
        try r.expectOk();
        try testing.expectEqualStrings("\"scoped\"", r.body());
    }
    {
        var r = try f.invokeWithScope("plugin:fs|write_text_file", "{\"path\":\"other.txt\",\"data\":\"blocked\"}",
            \\ [{"identifier":"fs:allow-write-text-file","allow":[{"path":"**/allowed.txt"}]}]
        );
        defer r.deinit();
        try r.expectCode("OutOfScope");
    }
}

test "P1 #12: plugin:fs asset_scope_* commands update and persist dialog grants" {
    var scope = try asset_scope.AssetScope.init(testing.allocator, testing.io, &.{"initial/**"}, null);
    defer scope.deinit();
    var f = try TestFixture.create();
    defer f.destroy();

    {
        var r = try f.invoke("plugin:fs|asset_scope_add", "{\"glob\":\"x/**\"}");
        defer r.deinit();
        try testing.expectEqual(@as(u16, 400), r.resp.http_code);
    }
    _ = f.state.withAssetScope(&scope);
    try f.execBody("plugin:fs|asset_scope_add", "{\"glob\":\"picked/**\"}", "true");
    try testing.expect(scope.allows("picked/photo.jpg"));
    try f.execBody("plugin:fs|asset_scope_list", "{}", "[\"initial/**\",\"picked/**\"]");
    try f.execBody("plugin:fs|asset_scope_remove", "{\"glob\":\"picked/**\"}", "true");
    try testing.expect(!scope.allows("picked/photo.jpg"));
    {
        var r = try f.invoke("plugin:fs|asset_scope_add", "{\"glob\":\"\"}");
        defer r.deinit();
        try testing.expectEqual(@as(u16, 400), r.resp.http_code);
    }
}

test "plugin:fs dirSize depth cap (> 64 nested dirs) fails with FileTooLarge and zero leaks" {
    var f = try TestFixture.create();
    defer f.destroy();
    var deep: [131]u8 = undefined; // "d/d/.../d": 66 nested directories
    for (&deep, 0..) |*c, i| c.* = if (i % 2 == 0) 'd' else '/';
    try f.tmp.dir.createDirPath(testing.io, &deep);
    try f.execCode("plugin:fs|size", "{\"path\":\".\"}", "FileTooLarge");
}

test "plugin:fs read_dir fast-path vs non-recursive root, pinned ops, and symlink TOCTOU" {
    var f = try TestFixture.create();
    defer f.destroy();
    try f.execOk("plugin:fs|mkdir", "{\"path\":\"a/b/c\",\"options\":{\"recursive\":true}}");
    try f.execOk("plugin:fs|write_text_file", "{\"path\":\"a/b/c/src.txt\",\"data\":\"abcdef\"}");
    try f.execOk("plugin:fs|copy_file", "{\"fromPath\":\"a/b/c/src.txt\",\"toPath\":\"a/b/dup.txt\"}");
    try f.execOk("plugin:fs|rename", "{\"oldPath\":\"a/b/dup.txt\",\"newPath\":\"a/moved.txt\"}");
    try f.execOk("plugin:fs|truncate", "{\"path\":\"a/moved.txt\",\"len\":3}");
    try f.execBody("plugin:fs|read_text_file", "{\"path\":\"a/moved.txt\"}", "\"abc\"");
    try f.execOk("plugin:fs|remove", "{\"path\":\"a/b\",\"options\":{\"recursive\":true}}");
    try f.execOk("plugin:fs|remove", "{\"path\":\"a/moved.txt\"}");

    // Non-recursive root admits only itself, so read_dir filters out children via !all_allowed.
    const a_abs = try path.joinWithStyle(testing.allocator, path.PathStyle.current(), &.{ f.root, "a" });
    defer testing.allocator.free(a_abs);
    const nr_scope = try Scope.initCanonical(testing.allocator, testing.io, path.PathStyle.current(), &.{.{ .path = a_abs, .recursive = false }});
    var nr_state = FsState.init(testing.allocator, testing.io, nr_scope, &f.resources, &f.paths);
    defer nr_state.deinit();
    try f.tmp.dir.createDirPath(testing.io, "a/child_dir");
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "a/child.txt", .data = "secret" });
    f.resetScratch();
    var ctx = rpc.Ctx.init(testing.io, f.arena.allocator());
    try testing.expectEqual(@as(usize, 0), (try Commands.read_dir(&ctx, &nr_state, .{ .path = a_abs })).len);
    try testing.expectEqual(@as(i64, 0), (try Commands.size(&ctx, &nr_state, .{ .path = a_abs })).get());
    try testing.expectEqual(@as(i64, 6), (try Commands.size(&ctx, &f.state, .{ .path = a_abs })).get());

    if (path.PathStyle.current() == .posix) {
        try f.tmp.dir.createDirPath(testing.io, "outside");
        try f.tmp.dir.createDirPath(testing.io, "pinned");
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "pinned/leaf.txt", .data = "" });
        const target = try f.state.resolve(f.arena.allocator(), "pinned/leaf.txt", null);
        try f.tmp.dir.deleteFile(testing.io, "pinned/leaf.txt");
        if (try f.makeSymlink("../outside/secret.txt", "pinned/leaf.txt")) {
            try testing.expectError(error.SymLinkLoop, f.state.openFilePinned(target, .{}));
            try testing.expectError(error.SymLinkLoop, f.state.createFilePinned(target, .{ .truncate = true }));
            try f.tmp.dir.deleteTree(testing.io, "pinned");
            try testing.expect(try f.makeSymlink("outside", "pinned"));
            try testing.expectError(error.SymLinkLoop, f.state.openPinned(target));
        }
    }
}
