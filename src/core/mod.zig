//! `zts_core` — Desktop Framework Core & Re-Exports of Standalone Packages (`link_libc = false`).
//!
//! Aggregates:
//! - `foundation` (`zts_foundation`): Pure domain-independent data structures (`OwnedBytes`, `HandlePool`, `RingQueue`, `geometry`, `glob`).
//! - `web` (`zts_web`): Embedded asset server, HTTP `206` Range seeking, MIME, URL normalization & CSP.
//! - `host`: Platform-independent Desktop Window/WebView `Host` VTable & `RecordingHost` spy.

/// Standalone runtime primitives.
pub const foundation = @import("zts_foundation");
/// Standalone asset serving and HTTP helpers.
pub const web = @import("zts_web");
/// Platform-independent desktop host interface.
pub const host = @import("host.zig");

/// Embedded asset serving.
pub const assets = web.assets;
/// Content Security Policy helpers.
pub const csp = web.csp;
/// Format-specific validation and escaping for generated text.
pub const escape = foundation.escape;
/// Logical and physical coordinate types.
pub const geometry = foundation.geometry;
/// Linear-time glob matching.
pub const glob = foundation.glob;
/// Tagged generational handles and pools.
pub const handle_pool = foundation.handle_pool;
/// HTML-safe JSON string escaping and HTML head scanning.
pub const html_escape = foundation.html_escape;
/// HTTP byte range parsing and evaluation.
pub const http_range = web.http_range;
/// File extension to media type lookup.
pub const mime = web.mime;
/// Byte buffers with explicit ownership.
pub const owned_bytes = foundation.owned_bytes;
/// Concurrent ring queues.
pub const queue = foundation.queue;
/// Transport-independent response status and body types.
pub const response = foundation.response;
/// Checked numeric conversions with explicit range errors.
pub const safe_cast = foundation.safe_cast;
/// URL parsing and path normalization.
pub const url = foundation.url;

/// Largest integer exactly representable as a JavaScript safe integer.
pub const MAX_JS_SAFE_INT = foundation.MAX_JS_SAFE_INT;
/// Tagged generational handle type constructor.
pub const Handle = foundation.Handle;
/// Failure codes for handle operations.
pub const HandleError = foundation.HandleError;
/// Generational slot pool type constructor.
pub const HandlePool = foundation.HandlePool;

/// Byte buffer carrying its release strategy.
pub const OwnedBytes = foundation.OwnedBytes;

/// Failure codes for ring queue operations.
pub const QueueError = foundation.QueueError;
/// Concurrent ring queue type constructor.
pub const RingQueue = foundation.RingQueue;

/// RGBA color value.
pub const Color = foundation.Color;
/// Failure codes for geometry conversions.
pub const GeometryError = foundation.GeometryError;
/// Point in logical coordinates.
pub const LogicalPoint = foundation.LogicalPoint;
/// Logical pixel coordinate.
pub const LogicalPx = foundation.LogicalPx;
/// Rectangle in logical coordinates.
pub const LogicalRect = foundation.LogicalRect;
/// Size in logical coordinates.
pub const LogicalSize = foundation.LogicalSize;
/// Point in physical coordinates.
pub const PhysicalPoint = foundation.PhysicalPoint;
/// Physical pixel coordinate.
pub const PhysicalPx = foundation.PhysicalPx;
/// Rectangle in physical coordinates.
pub const PhysicalRect = foundation.PhysicalRect;
/// Size in physical coordinates.
pub const PhysicalSize = foundation.PhysicalSize;
/// Factor for converting logical to physical coordinates.
pub const ScaleFactor = foundation.ScaleFactor;

/// Caller metadata for a host IPC request.
pub const CallContext = host.CallContext;
/// Platform-independent interface for desktop operations.
pub const Host = host.Host;
/// Failure codes for host operations.
pub const HostError = host.HostError;
/// Status of an IPC response.
pub const IpcStatus = foundation.IpcStatus;
/// Outgoing IPC response carrying its body and metadata.
pub const OutgoingResponse = foundation.OutgoingResponse;
/// Test host that records desktop operations.
pub const RecordingHost = host.RecordingHost;
/// Identifier for a pending host request.
pub const RequestId = host.RequestId;
/// Blocking or polling mode for advancing the host event loop.
pub const StepMode = host.StepMode;
/// Identifier for a host window.
pub const WindowId = host.WindowId;
/// Specification for creating a host window.
pub const WindowSpec = host.WindowSpec;
/// Window appearance preference.
pub const WindowTheme = host.WindowTheme;
/// Snapshot of optional window appearance and behavior settings.
pub const WindowExtrasSnapshot = host.WindowExtrasSnapshot;
/// Options applied when creating a window.
pub const WindowCreationOptions = foundation.WindowCreationOptions;

/// Response for a resolved asset request.
pub const AssetResponse = web.AssetResponse;
/// Status of asset resolution.
pub const AssetStatus = web.AssetStatus;
/// Table of assets used to serve web content.
pub const Assets = web.Assets;
/// Callback for loading an asset outside the embedded table.
pub const FallbackLoader = web.FallbackLoader;
/// Options controlling asset resolution.
pub const ResolveOptions = web.ResolveOptions;
/// One embedded asset entry.
pub const StaticAsset = web.StaticAsset;

/// Parsed HTTP byte range.
pub const ByteRange = web.ByteRange;
/// Result of evaluating a byte range against an asset length.
pub const RangeEval = web.RangeEval;
/// Parsed URL components.
pub const ParsedUrl = foundation.ParsedUrl;
/// Failure codes for URL and path operations.
pub const UrlError = foundation.UrlError;

test {
    _ = escape;
    _ = host;
    _ = safe_cast;
}
