//! Options, error sets and the `Parsed(T)` result wrapper of the Web ⇔ Zig JSON codec.
//!
//! Re-exported unchanged through `codec.zig`; the encoder and the decoder both read these knobs.

const std = @import("std");

const scanner = @import("scanner.zig");
const types = @import("types.zig");

// ============================================================================
// Options & Error Types
// ============================================================================

/// How `zts_rpc.types.Bytes` (opaque binary) crosses the wire.
///
/// * `.base64` — a single JSON string. Compact, and what `ArrayBuffer` decoding in the generated
///   TypeScript expects.
/// * `.array` — a JSON array of numbers. Verbose, but readable in a log or a `curl` session.
pub const BytesFormat = enum {
    /// One Base64 string (compact, what the JS client expects).
    base64,
    /// An array of byte values (debuggable, larger).
    array,
};

/// What to do with an unpaired UTF-16 surrogate (`\uD800` with no low half).
///
/// `.reject` is the default because a lone surrogate cannot be re-encoded as UTF-8; `.replace_with_fffd`
/// is for parsers that must accept hostile input without failing the whole request.
pub const SurrogatePolicy = enum {
    /// Fail with `error.LoneSurrogate` (the default).
    reject,
    /// Substitute U+FFFD and keep going.
    replace_with_fffd,
};

/// What to do when a JSON object repeats a field. The default is `.@"error"`: silently picking the
/// first or the last occurrence is how request smuggling bugs get in.
pub const DuplicateFieldBehavior = enum {
    /// Keep the first occurrence.
    use_first,
    /// Keep the last occurrence.
    use_last,
    /// Reject the whole payload. Surfacing the ambiguity beats guessing: a request that sets the
    /// same key twice does not say which value it meant.
    @"error",
};

/// Knobs for the encoder. `.{}` (every default) is what the RPC router and `tsgen` assume.
///
/// * `html_safe` — escape `<`, `>` and `&` so the payload can be embedded in an inline `<script>`.
/// * `bytes_format` — see `BytesFormat`.
/// * `default_union_style` — wire shape used for `union(enum)` values that did not declare
///   `pub const json_union`.
/// * `emit_null_optional_fields` — emit `"field":null` instead of omitting the key. TypeScript
///   optional properties decode both, but `exactOptionalPropertyTypes` users usually want `false`.
pub const EncodeOptions = struct {
    /// Escape `<`, `>` and `&` so the payload can sit inside an inline `<script>`.
    html_safe: bool = false,
    /// How `Bytes` values are written.
    bytes_format: BytesFormat = .base64,
    /// Wire shape for `union(enum)` values that did not declare one.
    default_union_style: types.UnionStyle = .internal,
    /// Write `"field": null` instead of omitting optional fields.
    emit_null_optional_fields: bool = true,
};

/// Knobs for the decoder. Every value is validated *before* it reaches a field, so a malformed body
/// fails with a typed error instead of a half-populated struct.
///
/// * `allocate` — `std.json` allocation strategy for strings (`.alloc_if_needed` avoids copying when
///   the input is already owned by the caller).
/// * `surrogate_policy` — see `SurrogatePolicy`.
/// * `ignore_unknown_fields` — tolerate extra keys (forward compatibility with a newer frontend).
/// * `allow_snake_case_fallback` — accept `user_id` for a Zig field `userId`, which is what a
///   hand-written client sends.
/// * `duplicate_field_behavior` — see `DuplicateFieldBehavior`.
/// * `max_depth` — recursion limit; a deeply nested body is a denial-of-service vector.
pub const DecodeOptions = struct {
    /// Whether decoded strings are borrowed or copied.
    allocate: std.json.AllocWhen = .alloc_if_needed,
    /// What to do with lone surrogates.
    surrogate_policy: SurrogatePolicy = .reject,
    /// Accept fields the target type does not declare.
    ignore_unknown_fields: bool = false,
    /// Accept `snake_case` where the wire used `camelCase`.
    allow_snake_case_fallback: bool = false,
    /// What to do when a field repeats.
    duplicate_field_behavior: DuplicateFieldBehavior = .@"error",
    /// Wire shape assumed for `union(enum)` values.
    default_union_style: types.UnionStyle = .internal,
    /// Nesting limit; deeper documents fail instead of overflowing the stack.
    max_depth: usize = 256,
};

/// Every failure the encoder can report: a full writer, an allocation failure, a non-finite float,
/// a string that is not UTF-8, a value outside its enum, or an integer outside the 53-bit range.
pub const EncodeError = error{
    WriteFailed,
    OutOfMemory,
    NonFiniteFloat,
    InvalidUtf8,
    InvalidEnumTag,
    Overflow,
};

/// Every failure the decoder can report. `scanner.ScanError` covers syntax, the rest are semantic
/// (a number too large for the field, an unknown enum tag, a duplicate key, …).
pub const DecodeError = scanner.ScanError || error{
    Overflow,
    InvalidNumber,
    InvalidEnumTag,
    DuplicateField,
    UnknownField,
    MissingField,
    LengthMismatch,
    InvalidBase64,
    InvalidHandle,
};

/// Holds a decoded value of type `T` along with the `ArenaAllocator` owning any decoded allocations.
/// Performs **zero heap allocations** when all strings are unescaped and borrowed (`allocate = .alloc_if_needed`).
pub fn Parsed(comptime T: type) type {
    return struct {
        /// Owns every allocation made while decoding `value`.
        arena: std.heap.ArenaAllocator,
        /// The decoded value; valid until `deinit`.
        value: T,

        /// Frees `value` and everything it borrows from the arena.
        pub fn deinit(self: @This()) void {
            self.arena.deinit();
        }
    };
}
