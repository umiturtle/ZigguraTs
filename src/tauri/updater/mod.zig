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

/// Every error `plugin:updater` commands return.
pub const UpdaterError = verify.VerifyError || TransportError || error{
    /// No transport or installer is installed, or no endpoint is configured.
    Unsupported,
    /// The manifest is not valid JSON or lacks required fields.
    InvalidManifest,
    /// The manifest has no entry for this target.
    TargetNotFound,
    /// `download_and_install` was called without a successful `check`.
    NoPendingUpdate,
    /// The candidate is not strictly newer than the running version.
    Downgrade,
    /// The installer rejected the artefact.
    InstallFailed,
};

/// Pluggable byte fetcher (HTTPS client, file reader, or a mock).
pub const Transport = struct {
    /// Opaque transport state.
    ctx: ?*anyopaque,
    /// Transport callbacks.
    vtable: *const VTable,

    /// Callbacks backing a `Transport`.
    pub const VTable = struct {
        /// Downloads `url` into memory owned by `allocator`, failing with `TooLarge` past `max_bytes`.
        get: *const fn (ctx: ?*anyopaque, allocator: Allocator, url: []const u8, max_bytes: usize) TransportError![]u8,
    };
};

/// Receives the verified artefact (writes it to disk, swaps the binary, schedules a restart...).
pub const Installer = struct {
    /// Opaque installer state.
    ctx: ?*anyopaque,
    /// Installs `bytes` (already verified) as `version`.
    install: *const fn (ctx: ?*anyopaque, bytes: []const u8, version: []const u8) error{InstallFailed}!void,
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
};

/// Runtime state for `plugin:updater`.
pub const UpdaterState = struct {
    /// Allocator owning `pending`.
    allocator: Allocator,
    /// IO token used by `mu`.
    io: Io,
    /// Guards `pending`.
    mu: Io.Mutex = .init,
    /// Configuration.
    options: Options,
    /// Update found by the last `check`; its strings live in `pending_arena`.
    pending: ?UpdateInfo = null,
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
    /// Returns `null` when the app is up to date (an older manifest is never offered).
    pub fn check(self: *UpdaterState) UpdaterError!?UpdateInfo {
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
            return self.adoptManifest(bytes);
        }
        return last_err;
    }

    fn adoptManifest(self: *UpdaterState, bytes: []const u8) UpdaterError!?UpdateInfo {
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
        self.pending_arena.deinit();
        self.pending_arena = arena;
        self.pending = info;
        return info;
    }

    /// Downloads, verifies (version, optional SHA-256, Ed25519) and installs the pending update.
    /// The installer is never called unless every check passed.
    pub fn downloadAndInstall(self: *UpdaterState) UpdaterError!void {
        const transport = self.options.transport orelse return error.Unsupported;
        const installer = self.options.installer orelse return error.Unsupported;
        const info = self.pending orelse return error.NoPendingUpdate;
        if (!try verify.isNewer(self.options.current_version, info.version)) return error.Downgrade;
        const pk = try verify.parsePublicKey(self.options.pubkey);
        const bytes = try transport.vtable.get(transport.ctx, self.allocator, info.download_url, self.options.max_download_bytes);
        defer self.allocator.free(bytes);
        if (info.sha256) |hex| try verify.verifySha256(bytes, hex);
        try verify.verifySignature(pk, bytes, info.signature);
        try installer.install(installer.ctx, bytes, info.version);
        self.mu.lockUncancelable(self.io);
        defer self.mu.unlock(self.io);
        self.pending = null;
        _ = self.pending_arena.reset(.free_all);
    }
};

/// `plugin:updater|*` command namespace.
pub const UpdaterCommands = struct {
    /// Wire prefix shared by every command in this namespace.
    pub const rpc_prefix = "plugin:updater|";
    /// State type `zts_rpc` resolves for this namespace.
    pub const RpcState = UpdaterState;

    /// Checks the endpoints; returns the update metadata or `null` when up to date.
    pub fn check(_: *rpc.Ctx, state: *UpdaterState) UpdaterError!?UpdateInfo {
        return state.check();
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
