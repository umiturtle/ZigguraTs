//! `zts_foundation` — Standalone Zero-Dependency Runtime Primitives (`link_libc = false`).
//!
//! Contains pure, domain-independent data structures reusable across any Zig project
//! (engines, media/streaming tools, servers, CLI tools, and desktop frameworks)
//! with **zero dependency on WebViews, windowing VTables, or HTTP routing**:
//! - `OwnedBytes` & `OutgoingResponse`: Zero-copy static / heap / foreign-callback byte buffers.
//! - `Handle(Tag)` & `HandlePool(T, Tag)`: 53-bit ABA-safe generational slot map (`O(1)`).
//! - `RingQueue(T)`: Multi-producer `std.Io`-synchronized ring buffer with wakeup coalescing.
//! - `geometry`: Strongly typed `LogicalPx` / `PhysicalPx` / `ScaleFactor` / `Color` math.
//! - `url` & `glob`: Path/URI canonicalization & linear-time `O(N)` glob pattern matcher.
//! - `html_escape`: Single-pass HTML-safe JSON string escaper & `<head>` tag scanner.
//! - `safe_cast` & `escape`: Checked numeric casts and context-specific text writers.
//!
//! `geometry`, `handle_pool`, `owned_bytes` and `queue` are shared with sibling projects and are
//! owned by `Agora` (`agora_core`, pinned in `build.zig.zon`); this module re-exports them so
//! every `zts_foundation.*` path keeps resolving to the identical type.

const agora = @import("agora_core");

/// Format-specific validation and escaping for generated text.
pub const escape = @import("zts_escape");
/// Strongly typed logical/physical pixel, scale-factor and color math (from `agora_core`).
pub const geometry = agora.geometry;
/// Linear-time glob matching for untrusted patterns.
pub const glob = @import("glob.zig");
/// 53-bit ABA-safe generational `Handle(Tag)` / `HandlePool(T, Tag)` (from `agora_core`).
pub const handle_pool = agora.handle_pool;
/// HTML-safe JSON string escaping and HTML head scanning.
pub const html_escape = @import("html_escape.zig");
/// Zero-copy static / heap / foreign-callback byte buffers (from `agora_core`).
pub const owned_bytes = agora.owned_bytes;
/// `std.Io`-synchronized MPSC ring buffer with wakeup coalescing (from `agora_core`).
pub const queue = agora.queue;
/// Transport-independent response status and body types.
pub const response = @import("response.zig");
/// Checked numeric conversions with explicit range errors.
pub const safe_cast = @import("zts_safe_cast");
/// URL parsing and path normalization.
pub const url = @import("url.zig");
/// Platform-independent window options and state.
pub const window_extras = @import("window_extras.zig");

/// Largest integer exactly representable as a JavaScript safe integer.
pub const MAX_JS_SAFE_INT = handle_pool.MAX_JS_SAFE_INT;
/// Tagged generational handle type constructor.
pub const Handle = handle_pool.Handle;
/// Failure codes for handle operations.
pub const HandleError = handle_pool.HandleError;
/// Generational slot pool type constructor.
pub const HandlePool = handle_pool.HandlePool;

/// Byte buffer carrying its release strategy.
pub const OwnedBytes = owned_bytes.OwnedBytes;
/// Status of an IPC response.
pub const IpcStatus = response.IpcStatus;
/// Outgoing IPC response carrying its body and metadata.
pub const OutgoingResponse = response.OutgoingResponse;

/// Failure codes for ring queue operations.
pub const QueueError = queue.QueueError;
/// Concurrent ring queue type constructor.
pub const RingQueue = queue.RingQueue;

/// RGBA color value.
pub const Color = geometry.Color;
/// Failure codes for geometry conversions.
pub const GeometryError = geometry.GeometryError;
/// Point in logical coordinates.
pub const LogicalPoint = geometry.LogicalPoint;
/// Logical pixel coordinate.
pub const LogicalPx = geometry.LogicalPx;
/// Rectangle in logical coordinates.
pub const LogicalRect = geometry.LogicalRect;
/// Size in logical coordinates.
pub const LogicalSize = geometry.LogicalSize;
/// Point in physical coordinates.
pub const PhysicalPoint = geometry.PhysicalPoint;
/// Physical pixel coordinate.
pub const PhysicalPx = geometry.PhysicalPx;
/// Rectangle in physical coordinates.
pub const PhysicalRect = geometry.PhysicalRect;
/// Size in physical coordinates.
pub const PhysicalSize = geometry.PhysicalSize;
/// Factor for converting logical to physical coordinates.
pub const ScaleFactor = geometry.ScaleFactor;

/// Snapshot of optional window appearance and behavior settings.
pub const WindowExtrasSnapshot = window_extras.WindowExtrasSnapshot;
/// Options applied when creating a window.
pub const WindowCreationOptions = window_extras.WindowCreationOptions;
/// Window appearance preference.
pub const Theme = window_extras.Theme;
/// Window progress indicator state.
pub const ProgressStatus = window_extras.ProgressStatus;
/// Cursor icon selection.
pub const CursorIcon = window_extras.CursorIcon;
/// Kind of window attention request.
pub const AttentionType = window_extras.AttentionType;
/// Window visual effect.
pub const Effect = window_extras.Effect;

/// Parsed URL components.
pub const ParsedUrl = url.ParsedUrl;
/// Failure codes for URL and path operations.
pub const UrlError = url.UrlError;

test {
    _ = escape;
    _ = geometry;
    _ = glob;
    _ = handle_pool;
    _ = html_escape;
    _ = owned_bytes;
    _ = queue;
    _ = response;
    _ = safe_cast;
    _ = url;
    _ = window_extras;
}
