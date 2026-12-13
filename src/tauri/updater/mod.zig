//! `plugin:updater|*` — opt-in self-update over a pluggable `Transport` and `Installer`.
//!
//! Reads the Tauri v2 static JSON manifest
//! (`{ version, notes, pub_date, platforms: { "<os>-<arch>": { url, signature } } }`), compares
//! versions with `std.SemanticVersion`, downloads the artefact, checks an optional `sha256`, and
//! verifies the Ed25519 signature (raw or minisign) before the installer ever sees a byte.
//! Every failure — bad manifest, older version, tampered bytes, wrong key — fails closed.
//!
//! Not part of `CorePluginsSchema`: merge `.updater = UpdaterCommands` only when needed.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const rpc = @import("zts_rpc");

/// Signature, checksum and SemVer helpers.
pub const verify = @import("verify.zig");
/// Real PureZig transport: `std.http.Client` over `std.Io.net` (`link_libc = false`).
pub const std_transport = @import("std_transport.zig");
/// Live `Transport` implementation backed by `std.http.Client`.
pub const StdUpdaterTransport = std_transport.StdUpdaterTransport;
/// Atomic temp-file-then-rename installer for the verified artefact.
pub const fs_installer = @import("fs_installer.zig");
/// Live `Installer` that swaps the binary on disk without a half-written window.
pub const AtomicFileInstaller = fs_installer.AtomicFileInstaller;

/// Errors a `Transport` may return.
pub const TransportError = error{
    OutOfMemory,
    /// The deadline passed.
    Timeout,
    /// The endpoint could not be reached or returned a non-success status.
    ConnectionFailed,
    /// The response exceeded the byte limit passed to `get`.
    TooLarge,
    /// The endpoint answered with a non-`2xx` HTTP status.
    HttpStatus,
    /// DNS, TCP or TLS failed (no socket-level detail is exposed to the updater).
    Network,
};

/// Error returned when an `Installer` fails to stage or swap an update.
pub const InstallError = error{
    /// The installer rejected or failed to stage/swap the artefact.
    InstallFailed,
};

/// Every error `plugin:updater` commands return.
pub const UpdaterError = verify.VerifyError || TransportError || InstallError || error{
    /// No transport or installer is installed, or no endpoint is configured.
    Unsupported,
    /// The manifest is not valid JSON or lacks required fields.
    InvalidManifest,
    /// The manifest has no entry for this target.
    TargetNotFound,
    /// `download_and_install` was called without a successful `check`.
    NoPendingUpdate,
    /// Another `download_and_install` invocation is already in flight.
    InstallInProgress,
    /// The candidate is not strictly newer than the running version.
    Downgrade,
};

/// Pluggable byte fetcher (HTTPS client, file reader, or a mock).
pub const Transport = struct {
    /// Opaque transport state.
    ctx: ?*anyopaque,
    /// Transport callbacks.
    vtable: *const VTable,

    /// Byte sink invoked sequentially for each downloaded chunk during `get_stream`.
    pub const ChunkSink = struct {
        /// Opaque sink state.
        ctx: ?*anyopaque,
        /// Consumes the next chunk of downloaded bytes.
        write: *const fn (ctx: ?*anyopaque, chunk: []const u8) UpdaterError!void,
    };

    /// Callbacks backing a `Transport`.
    pub const VTable = struct {
        /// Downloads `url` into memory owned by `allocator`, failing with `TooLarge` past `max_bytes`.
        get: *const fn (ctx: ?*anyopaque, allocator: Allocator, url: []const u8, max_bytes: usize) TransportError![]u8,
        /// Optional streaming download hook; streams chunks into `sink` without buffering the payload.
        get_stream: ?*const fn (ctx: ?*anyopaque, url: []const u8, max_bytes: usize, sink: Transport.ChunkSink) UpdaterError!void = null,
    };
};

/// Alias for `Transport.ChunkSink`.
pub const ChunkSink = Transport.ChunkSink;

/// Handle to a staged on-disk artefact stream opened via `Installer.begin_staged`.
///
/// Ownership contract:
/// - Call `write` zero or more times to append bytes to the staging file.
/// - Finish with EXACTLY ONE of `commit()` or `abort()`.
/// - `commit()` consumes the `StagedFile` and releases all resources on BOTH success and
///   failure; callers must NOT call `abort()` after invoking `commit()`.
pub const StagedFile = struct {
    /// Opaque staged-file session pointer.
    ctx: ?*anyopaque,
    /// Staging callbacks.
    vtable: *const VTable,

    /// Callbacks backing a `StagedFile`.
    pub const VTable = struct {
        /// Appends `chunk` to the staged artefact.
        write: *const fn (ctx: ?*anyopaque, chunk: []const u8) InstallError!void,
        /// Flushes, syncs, atomically swaps the staged artefact, and frees session state (even on failure).
        commit: *const fn (ctx: ?*anyopaque) InstallError!void,
        /// Discards the staged artefact and frees session state without modifying the target.
        abort: *const fn (ctx: ?*anyopaque) void,
    };

    /// Appends `chunk` to the staged artefact.
    pub fn write(self: StagedFile, chunk: []const u8) InstallError!void {
        return self.vtable.write(self.ctx, chunk);
    }

    /// Atomically swaps the staged artefact into place and frees the session (on success or failure).
    pub fn commit(self: StagedFile) InstallError!void {
        return self.vtable.commit(self.ctx);
    }

    /// Discards the staged artefact and frees the session.
    pub fn abort(self: StagedFile) void {
        self.vtable.abort(self.ctx);
    }
};

/// Receives the verified artefact (writes it to disk, swaps the binary, schedules a restart...).
pub const Installer = struct {
    /// Opaque installer state.
    ctx: ?*anyopaque,
    /// Installs `bytes` (already verified) as `version`.
    install: *const fn (ctx: ?*anyopaque, bytes: []const u8, version: []const u8) InstallError!void,
    /// Optional streaming staging hook; paired with `Transport.VTable.get_stream`, downloads stream
    /// to disk in O(1) RAM before verification completes and `commit()` swaps the target.
    begin_staged: ?*const fn (ctx: ?*anyopaque, version: []const u8) InstallError!StagedFile = null,
};

/// Construction options for `UpdaterState`.
pub const Options = struct {
    /// Version of the running app (SemVer).
    current_version: []const u8,
    /// Manifest platform key, e.g. `linux-x86_64`, `darwin-aarch64`, `windows-x86_64`.
    target: []const u8,
    /// Manifest URLs tried in order. `{{current_version}}` and `{{target}}` are substituted.
    endpoints: []const []const u8,
    /// Public key: base64 of 32 raw bytes, a minisign `.pub` file, or the base64 of one.
    pubkey: []const u8,
    /// Byte fetcher.
    transport: ?Transport = null,
    /// Artefact consumer.
    installer: ?Installer = null,
    /// Manifest size limit in bytes.
    max_manifest_bytes: usize = 1024 * 1024,
    /// Artefact size limit in bytes.
    max_download_bytes: usize = 512 * 1024 * 1024,
};

const Platform = struct { url: []const u8, signature: []const u8, sha256: ?[]const u8 = null };
const Manifest = struct {
    version: []const u8,
    notes: ?[]const u8 = null,
    pub_date: ?[]const u8 = null,
    platforms: std.json.ArrayHashMap(Platform),
};

/// Metadata of an available update, as returned by `check`.
pub const UpdateInfo = struct {
    /// Candidate version.
    version: []const u8,
    /// Running version.
    current_version: []const u8,
    /// Release notes, if any.
    notes: ?[]const u8 = null,
    /// Publication date (RFC 3339), if any.
    pub_date: ?[]const u8 = null,
    /// Target key used to select the artefact.
    target: []const u8,
    /// Artefact URL.
    download_url: []const u8,
    /// Signature string from the manifest.
    signature: []const u8,
    /// Optional hex SHA-256 of the artefact.
    sha256: ?[]const u8 = null,

    /// Deep-copies all slices of `self` into `allocator`.
    pub fn clone(self: UpdateInfo, allocator: Allocator) Allocator.Error!UpdateInfo {
        const version = try allocator.dupe(u8, self.version);
        errdefer allocator.free(version);
        const current_version = try allocator.dupe(u8, self.current_version);
        errdefer allocator.free(current_version);
        const notes = if (self.notes) |n| try allocator.dupe(u8, n) else null;
        errdefer if (notes) |n| allocator.free(n);
        const pub_date = if (self.pub_date) |d| try allocator.dupe(u8, d) else null;
        errdefer if (pub_date) |d| allocator.free(d);
        const target = try allocator.dupe(u8, self.target);
        errdefer allocator.free(target);
        const download_url = try allocator.dupe(u8, self.download_url);
        errdefer allocator.free(download_url);
        const signature = try allocator.dupe(u8, self.signature);
        errdefer allocator.free(signature);
        const sha256 = if (self.sha256) |h| try allocator.dupe(u8, h) else null;
        return .{
            .version = version,
            .current_version = current_version,
            .notes = notes,
            .pub_date = pub_date,
            .target = target,
            .download_url = download_url,
            .signature = signature,
            .sha256 = sha256,
        };
    }

    /// Frees slices previously allocated by `clone` using the same `allocator`.
    pub fn deinit(self: UpdateInfo, allocator: Allocator) void {
        allocator.free(self.version);
        allocator.free(self.current_version);
        if (self.notes) |n| allocator.free(n);
        if (self.pub_date) |d| allocator.free(d);
        allocator.free(self.target);
        allocator.free(self.download_url);
        allocator.free(self.signature);
        if (self.sha256) |h| allocator.free(h);
    }
};

/// Runtime state for `plugin:updater`.
pub const UpdaterState = struct {
    /// Allocator owning `pending`.
    allocator: Allocator,
    /// IO token used by `mu`.
    io: Io,
    /// Guards `pending`, `pending_arena`, and `pending_gen`.
    mu: Io.Mutex = .init,
    /// Configuration.
    options: Options,
    /// Update found by the last `check`; its strings live in `pending_arena`.
    pending: ?UpdateInfo = null,
    /// Monotonic generation incremented each time `pending` is replaced.
    pending_gen: u64 = 0,
    /// Whether a `downloadAndInstall` call is currently running.
    installing: bool = false,
    /// Owns the strings of `pending`.
    pending_arena: std.heap.ArenaAllocator,

    /// Creates a state with `options`.
    pub fn init(allocator: Allocator, io: Io, options: Options) UpdaterState {
        return .{ .allocator = allocator, .io = io, .options = options, .pending_arena = .init(allocator) };
    }

    /// Frees the pending update.
    pub fn deinit(self: *UpdaterState) void {
        self.pending_arena.deinit();
        self.* = undefined;
    }

    fn endpointUrl(self: *const UpdaterState, a: Allocator, raw: []const u8) Allocator.Error![]u8 {
        const v = try std.mem.replaceOwned(u8, a, raw, "{{current_version}}", self.options.current_version);
        defer a.free(v);
        return std.mem.replaceOwned(u8, a, v, "{{target}}", self.options.target);
    }

    /// Fetches the manifests in order and records the first newer update for this target.
    /// Returns a caller-owned `UpdateInfo` allocated in `allocator` (free with `UpdateInfo.deinit`),
    /// or `null` when the app is up to date (an older manifest is never offered).
    pub fn check(self: *UpdaterState, allocator: Allocator) UpdaterError!?UpdateInfo {
        const transport = self.options.transport orelse return error.Unsupported;
        _ = try verify.parsePublicKey(self.options.pubkey);
        _ = try verify.parseVersion(self.options.current_version);
        var last_err: UpdaterError = error.Unsupported;
        for (self.options.endpoints) |endpoint| {
            const url = try self.endpointUrl(self.allocator, endpoint);
            defer self.allocator.free(url);
            const bytes = transport.vtable.get(transport.ctx, self.allocator, url, self.options.max_manifest_bytes) catch |err| {
                if (err == error.OutOfMemory) return error.OutOfMemory;
                last_err = err;
                continue;
            };
            defer self.allocator.free(bytes);
            return self.adoptManifest(allocator, bytes);
        }
        return last_err;
    }

    fn adoptManifest(self: *UpdaterState, allocator: Allocator, bytes: []const u8) UpdaterError!?UpdateInfo {
        var parsed = std.json.parseFromSlice(Manifest, self.allocator, bytes, .{ .ignore_unknown_fields = true }) catch |err|
            return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidManifest;
        defer parsed.deinit();
        const m = parsed.value;
        if (!try verify.isNewer(self.options.current_version, m.version)) return null;
        const p = m.platforms.map.get(self.options.target) orelse return error.TargetNotFound;
        if (p.url.len == 0 or p.signature.len == 0) return error.InvalidManifest;

        var arena: std.heap.ArenaAllocator = .init(self.allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const info: UpdateInfo = .{
            .version = try a.dupe(u8, m.version),
            .current_version = try a.dupe(u8, self.options.current_version),
            .notes = if (m.notes) |n| try a.dupe(u8, n) else null,
            .pub_date = if (m.pub_date) |d| try a.dupe(u8, d) else null,
            .target = try a.dupe(u8, self.options.target),
            .download_url = try a.dupe(u8, p.url),
            .signature = try a.dupe(u8, p.signature),
            .sha256 = if (p.sha256) |h| try a.dupe(u8, h) else null,
        };
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        // Clone into caller allocator before swapping so OOM preserves previous pending state.
        const caller_info = try info.clone(allocator);
        self.pending_arena.deinit();
        self.pending_arena = arena;
        self.pending = info;
        self.pending_gen +%= 1;
        return caller_info;
    }

    /// Downloads, verifies (version, optional SHA-256, Ed25519) and installs the pending update.
    /// The installer never commits unless every check passed.
    pub fn downloadAndInstall(self: *UpdaterState) UpdaterError!void {
        const transport = self.options.transport orelse return error.Unsupported;
        const installer = self.options.installer orelse return error.Unsupported;

        var info_arena: std.heap.ArenaAllocator = .init(self.allocator);
        defer info_arena.deinit();
        var info: UpdateInfo = undefined;
        var gen: u64 = 0;
        {
            self.mu.lockUncancelable(self.io);
            defer self.mu.unlock(self.io);
            if (self.installing) return error.InstallInProgress;
            const pending = self.pending orelse return error.NoPendingUpdate;
            info = try pending.clone(info_arena.allocator());
            gen = self.pending_gen;
            self.installing = true;
        }
        defer {
            self.mu.lockUncancelable(self.io);
            self.installing = false;
            self.mu.unlock(self.io);
        }

        if (!try verify.isNewer(self.options.current_version, info.version)) return error.Downgrade;
        const pk = try verify.parsePublicKey(self.options.pubkey);
        var sv = try verify.StreamVerifier.init(pk, info.signature, info.sha256);

        if (transport.vtable.get_stream) |get_stream| {
            if (installer.begin_staged) |begin_staged| {
                try self.streamDownloadAndInstall(transport.ctx, get_stream, installer.ctx, begin_staged, &info, &sv);
                self.clearPendingIfGen(gen);
                return;
            }
        }

        const bytes = try transport.vtable.get(transport.ctx, self.allocator, info.download_url, self.options.max_download_bytes);
        defer self.allocator.free(bytes);
        sv.update(bytes);
        try sv.finish();
        if (installer.begin_staged) |begin_staged| {
            const staged = try begin_staged(installer.ctx, info.version);
            var settled = false;
            errdefer if (!settled) staged.abort();
            try staged.write(bytes);
            settled = true;
            try staged.commit();
        } else {
            try installer.install(installer.ctx, bytes, info.version);
        }
        self.clearPendingIfGen(gen);
    }

    fn streamDownloadAndInstall(
        self: *UpdaterState,
        transport_ctx: ?*anyopaque,
        get_stream: *const fn (ctx: ?*anyopaque, url: []const u8, max_bytes: usize, sink: ChunkSink) UpdaterError!void,
        installer_ctx: ?*anyopaque,
        begin_staged: *const fn (ctx: ?*anyopaque, version: []const u8) InstallError!StagedFile,
        info: *const UpdateInfo,
        sv: *verify.StreamVerifier,
    ) UpdaterError!void {
        const staged = try begin_staged(installer_ctx, info.version);
        var settled = false;
        errdefer if (!settled) staged.abort();

        const StreamCtx = struct {
            sv: *verify.StreamVerifier,
            staged: StagedFile,

            fn write(ctx_ptr: ?*anyopaque, chunk: []const u8) UpdaterError!void {
                const sc: *@This() = @ptrCast(@alignCast(ctx_ptr.?));
                sc.sv.update(chunk);
                try sc.staged.write(chunk);
            }
        };
        var stream_ctx: StreamCtx = .{ .sv = sv, .staged = staged };
        try get_stream(transport_ctx, info.download_url, self.options.max_download_bytes, .{
            .ctx = &stream_ctx,
            .write = StreamCtx.write,
        });
        try sv.finish();
        settled = true;
        try staged.commit();
    }

    fn clearPendingIfGen(self: *UpdaterState, gen: u64) void {
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        if (self.pending_gen == gen) {
            self.pending = null;
            _ = self.pending_arena.reset(.free_all);
        }
    }
};

/// `plugin:updater|*` command namespace.
pub const UpdaterCommands = struct {
    /// Wire prefix shared by every command in this namespace.
    pub const rpc_prefix = "plugin:updater|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = UpdaterState;

    /// Checks the endpoints; returns the update metadata or `null` when up to date.
    pub fn check(ctx: *rpc.Ctx, state: *UpdaterState) UpdaterError!?UpdateInfo {
        return state.check(ctx.scratch);
    }

    /// Downloads, verifies and installs the update found by `check`.
    pub fn download_and_install(_: *rpc.Ctx, state: *UpdaterState) UpdaterError!void {
        try state.downloadAndInstall();
    }
};

test {
    _ = verify;
    _ = std_transport;
    _ = fs_installer;
    _ = @import("tests.zig");
    _ = @import("std_live_test.zig");
}
