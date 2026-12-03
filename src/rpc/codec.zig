//! Web ⇔ Zig JSON RPC Codec (`src/rpc/codec.zig`).
//!
//! Built cleanly atop `zts_core.html_escape`, `zts_core.Handle`,
//! `src/rpc/naming.zig`, `src/rpc/types.zig`, and `src/rpc/scanner.zig`.
//!
//! Enforces all Web ⇔ Zig boundary guarantees at `comptime` and runtime:
//! 1. Zero-copy UTF-8 string decoding (`allocate = .alloc_if_needed` -> 0 heap allocations on unescaped strings),
//!    strict/lossy UTF-16 lone surrogate handling, `Bytes` (`Base64` / `[u8]`), and lossless `OsPath` (WTF-8 + `rawToken`).
//! 2. `Patch(T)` 3-state semantics (`.unchanged` omitted vs `.null` vs `.value`) & strict optional defaults.
//! 3. `union(enum)` 4 wire styles (`.internal` with O(1) cursor rewind, `.adjacent`, `.external`, `.untagged`).
//! 4. `comptime` `snake_case` ⇔ `camelCase` with verbatim preservation of hyphenated keys (`aria-*`, `data-*`, `--*`).
//! 5. Strict non-finite float rejection (`NaN`, `±Infinity` -> `error.NonFiniteFloat`).
//! 6. Compile-time 53-bit integer precision guard (`@compileError` on bare `i64`/`u64`/`usize`), `SafeInt`, & `BigInt(T)`.
//! 7. HTML-safe JSON escaping via `core.html_escape`, nominal `core.Handle(Tag)` (`core.WindowId`) identity, and custom `jsonParse`/`jsonStringify` hooks.
//!
//! This file is the public surface; the implementation is split into focused siblings:
//! `codec_options.zig` (knobs, error sets, `Parsed`), `codec_check.zig` (compile-time type guard),
//! `codec_encode.zig` (encoder), `codec_decode.zig` + `codec_decode_object.zig` (decoder) and
//! `codec_free.zig` (`freeDecoded`).

const codec_options = @import("codec_options.zig");
const codec_check = @import("codec_check.zig");
const codec_encode = @import("codec_encode.zig");
const codec_decode = @import("codec_decode.zig");
const codec_free = @import("codec_free.zig");

/// `snake_case` ⇔ `camelCase` key conversion used for every struct field on the wire.
pub const naming = @import("naming.zig");
/// The zero-allocation JSON tokenizer the decoder reads from.
pub const scanner = @import("scanner.zig");
/// Boundary wrapper types (`BigInt`, `Bytes`, `OsPath`, `Patch`, `Handle`, …).
pub const types = @import("types.zig");

// ============================================================================
// Options & Error Types
// ============================================================================

/// How `zts_rpc.types.Bytes` (opaque binary) crosses the wire (`.base64` or `.array`).
pub const BytesFormat = codec_options.BytesFormat;
/// What to do with an unpaired UTF-16 surrogate (`.reject` or `.replace_with_fffd`).
pub const SurrogatePolicy = codec_options.SurrogatePolicy;
/// What to do when a JSON object repeats a field (`.@"error"` by default).
pub const DuplicateFieldBehavior = codec_options.DuplicateFieldBehavior;
/// Knobs for the encoder; `.{}` is what the RPC router and `tsgen` assume.
pub const EncodeOptions = codec_options.EncodeOptions;
/// Knobs for the decoder; every value is validated before it reaches a field.
pub const DecodeOptions = codec_options.DecodeOptions;
/// Every failure the encoder can report.
pub const EncodeError = codec_options.EncodeError;
/// Every failure the decoder can report (syntax from `scanner.ScanError`, plus semantic errors).
pub const DecodeError = codec_options.DecodeError;
/// A decoded `T` together with the arena that owns its allocations.
pub const Parsed = codec_options.Parsed;

// ============================================================================
// Compile-time Type Validation
// ============================================================================

/// Returns `null` when `T` may cross the Web/JSON boundary, or a human-readable reason why not.
pub const checkRpcType = codec_check.checkRpcType;
/// `true` when `checkRpcType(T) == null`.
pub const isValidRpcType = codec_check.isValidRpcType;
/// `@compileError`s with the explanation from `checkRpcType`.
pub const assertValidRpcType = codec_check.assertValidRpcType;

// ============================================================================
// Public Encode & Decode APIs
// ============================================================================

/// Encodes `value` as JSON into `writer`, using the default `EncodeOptions`.
pub const encode = codec_encode.encode;
/// Same as `encode`, with explicit options.
pub const encodeWithOptions = codec_encode.encodeWithOptions;
/// Encodes `value` into a freshly allocated slice owned by the caller.
pub const encodeAlloc = codec_encode.encodeAlloc;
/// `encodeAlloc` with explicit options.
pub const encodeAllocWithOptions = codec_encode.encodeAllocWithOptions;

/// Decodes `input` into `T` inside a `Parsed(T)` arena; call `parsed.deinit()`.
pub const decode = codec_decode.decode;
/// `decode` with explicit options.
pub const decodeWithOptions = codec_decode.decodeWithOptions;
/// Decodes into `T` using `allocator` directly, without an arena (free with `freeDecoded`).
pub const decodeLeaky = codec_decode.decodeLeaky;
/// `decodeLeaky` with explicit options.
pub const decodeLeakyWithOptions = codec_decode.decodeLeakyWithOptions;
/// Frees the heap allocations of a `decodeLeaky` result, skipping slices borrowed from `input`.
pub const freeDecoded = codec_free.freeDecoded;

test {
    _ = codec_options;
    _ = codec_check;
    _ = codec_encode;
    _ = codec_decode;
    _ = codec_free;
    _ = @import("codec_decode_object.zig");
    _ = @import("codec_boundary_test.zig");
    _ = @import("codec_regression_test.zig");
}
