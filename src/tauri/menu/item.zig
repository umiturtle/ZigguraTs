//! Menu item kinds, wire options, and JSON decoding for the Tauri menu plugin.

const std = @import("std");
const Allocator = std.mem.Allocator;
const rpc = @import("zts_rpc");

/// Menu creation, resource, and native backend errors.
pub const MenuError = error{
    /// No usable native backend (headless session, unsupported platform).
    Unavailable,
    /// The platform rejected the menu (bad accelerator, unsupported operation, …).
    Failed,
    /// `rid` is unknown, already closed, or refers to a different item kind.
    BadResourceId,
    /// The operation is not valid for this item kind (e.g. `UnexpectedMenuKind` upstream).
    UnexpectedMenuKind,
    /// `get` / `remove_at` found nothing at that position or id.
    NotFound,
    /// A `Predefined` item was created without the required `item` option.
    MissingPredefinedItem,
    /// A flattened snapshot skips a nesting level (only a `.submenu` may open one).
    InvalidMenuDepth,
    /// The native toolkit cannot host a menu in the requested place (e.g. a GTK window whose
    /// child is not a `GtkBox`).
    Unsupported,
    /// The `accelerator` string could not be parsed.
    InvalidAccelerator,
    OutOfMemory,
};

// ============================================================================
// Wire types
// ============================================================================

/// `muda::ItemKind` — serde serializes the unit variants as their names.
pub const ItemKind = enum {
    /// The root handle returned by `plugin:menu|new`; never rendered on its own.
    Menu,
    /// A container: its children form a nested menu.
    Submenu,
    /// A plain clickable item (`MenuItem`) or a checkable one (`CheckMenuItem`).
    MenuItem,
    /// An OS-defined role; the backend maps it to a native action instead of an id.
    Predefined,
    /// An item whose checked state is stored by the menu (`CheckMenuItem`).
    Check,
    /// An item that draws an `Icon` (`IconMenuItem`).
    Icon,

    /// Only containers (`Menu` / `Submenu`) hold children.
    pub fn isContainer(self: ItemKind) bool {
        return self == .Menu or self == .Submenu;
    }
};

/// `muda::NativeIcon` — the platform-provided stock icons.
pub const NativeIcon = enum {
    /// A plus sign (`NSImageNameAddTemplate`).
    Add,
    /// A minus sign.
    Remove,
    /// The application icon, for an `About` item.
    About,
    /// The gear used by the Services submenu.
    Services,
    /// A vertical separator, for toolbars.
    Separator,
    /// The Copy glyph.
    Copy,
    /// The Cut glyph.
    Cut,
    /// The Paste glyph.
    Paste,
    /// The Select All glyph.
    SelectAll,
    /// The Undo arrow.
    Undo,
    /// The Redo arrow.
    Redo,
    /// The minimise (yellow) button glyph.
    Minimize,
    /// The zoom (green) button glyph.
    Maximize,
    /// The fullscreen arrows.
    Fullscreen,
    /// An eye with a slash.
    Hide,
    /// Hide-others (macOS).
    HideOthers,
    /// Show-all (macOS).
    ShowAll,
    /// The close (red) button glyph.
    CloseWindow,
    /// The power symbol.
    Quit,
    /// Bring-all-to-front (macOS).
    BringAllToFront,
};

/// `tauri::menu::AboutMetadata` (`camelCase` on the wire).
pub const AboutMetadata = struct {
    /// Application name shown as the panel's title.
    name: ?[]const u8 = null,
    /// Version string (`0.1.0`).
    version: ?[]const u8 = null,
    /// Marketing version, when it differs from `version`.
    short_version: ?[]const u8 = null,
    /// Author line, one entry per author.
    authors: ?[]const []const u8 = null,
    /// Free-form description under the title.
    comments: ?[]const u8 = null,
    /// Copyright line at the bottom.
    copyright: ?[]const u8 = null,
    /// License name.
    license: ?[]const u8 = null,
    /// Project URL.
    website: ?[]const u8 = null,
    /// Text for the `website` link.
    website_label: ?[]const u8 = null,
    /// Credits line (icons, contributors, …).
    credits: ?[]const u8 = null,
};

/// `tauri::menu::PredefinedMenuItem` payload (`serde` externally tagged).
pub const Predefined = union(enum) {
    /// A horizontal rule between groups of items.
    Separator,
    /// The OS-defined `Copy` role (selection-aware on macOS).
    Copy,
    /// The OS-defined `Cut` role.
    Cut,
    /// The OS-defined `Paste` role.
    Paste,
    /// The OS-defined `Select All` role.
    SelectAll,
    /// The OS-defined `Undo` role; the OS keeps the undo stack.
    Undo,
    /// The OS-defined `Redo` role.
    Redo,
    /// Minimise the focused window.
    Minimize,
    /// Zoom / maximise the focused window.
    Maximize,
    /// Toggle fullscreen for the focused window.
    Fullscreen,
    /// Hide the application (macOS).
    Hide,
    /// Hide every other application (macOS).
    HideOthers,
    /// Un-hide every hidden application (macOS).
    ShowAll,
    /// Close the focused window.
    CloseWindow,
    /// Quit the application.
    Quit,
    /// The `About` panel; the payload customises its contents or `null` uses the OS default.
    About: ?AboutMetadata,
    /// The macOS Services submenu.
    Services,
    /// Raise all of the application's windows (macOS).
    BringAllToFront,

    /// Human-readable fallback label used when the frontend did not pass `text`.
    pub fn defaultText(self: Predefined) []const u8 {
        return switch (self) {
            .Separator => "",
            .Copy => "Copy",
            .Cut => "Cut",
            .Paste => "Paste",
            .SelectAll => "Select All",
            .Undo => "Undo",
            .Redo => "Redo",
            .Minimize => "Minimize",
            .Maximize => "Maximize",
            .Fullscreen => "Toggle Fullscreen",
            .Hide => "Hide",
            .HideOthers => "Hide Others",
            .ShowAll => "Show All",
            .CloseWindow => "Close Window",
            .Quit => "Quit",
            .About => "About",
            .Services => "Services",
            .BringAllToFront => "Bring All to Front",
        };
    }

    /// Maps a wire name (`"quit"`, `"copy"`, …) to its role, or `null`.
    pub fn fromName(name: []const u8) ?Predefined {
        inline for (@typeInfo(Predefined).@"union".field_names) |field_name| {
            if (std.mem.eql(u8, name, field_name)) {
                if (comptime std.mem.eql(u8, field_name, "About")) return .{ .About = null };
                return @unionInit(Predefined, field_name, {});
            }
        }
        return null;
    }
};

/// `tauri::image::JsImage` — untagged: path string, raw ICO/PNG bytes, or an `plugin:image` `rid`.
pub const JsImage = union(enum) {
    /// A filesystem path (resolved through the asset protocol scope).
    path: []const u8,
    /// Encoded image bytes (PNG / JPEG / …), decoded by the backend.
    bytes: []const u8,
    /// A `plugin:resources` handle to an image already loaded in the engine.
    resource: u53,
};

/// `tauri::menu::Icon` — untagged between a stock icon name and a `JsImage`.
pub const Icon = union(enum) {
    /// A stock OS icon name.
    native: NativeIcon,
    /// A caller-provided image (path, bytes or resource).
    image: JsImage,

    /// Decodes an `ImageResource`-style JSON value into a native name or an image.
    pub fn fromValue(value: std.json.Value) ?Icon {
        switch (value) {
            .string => |s| {
                inline for (@typeInfo(NativeIcon).@"enum".field_names, 0..) |field_name, index| {
                    if (std.mem.eql(u8, s, field_name)) return .{ .native = @fromBackingInt(@intCast(index)) };
                }
                return .{ .image = .{ .path = s } };
            },
            .integer => |n| return .{ .image = .{ .resource = @intCast(@max(n, 0)) } },
            .float => |f| return .{ .image = .{ .resource = @intFromFloat(@max(f, 0)) } },
            .array => |arr| {
                // Raw ICO/PNG bytes are accepted (wire compatibility) but not decoded: menu icons
                // are rendered from `NativeIcon` only, so the payload is recorded as empty.
                _ = arr;
                return .{ .image = .{ .bytes = "" } };
            },
            else => return null,
        }
    }
};

/// An `Icon` paired with the heap buffer backing its `.image.path` or `.image.bytes`, if any.
pub const ClonedIcon = struct {
    /// Icon whose slice fields point into `buf` (or value/static data for `.native` / `.resource`).
    icon: ?Icon = null,
    /// Owned heap buffer backing `.image.path` or `.image.bytes`, or `null` when no copy was needed.
    buf: ?[]u8 = null,
};

/// Deep-copies `icon` into `allocator` so slices decoded from transient RPC arenas never dangle.
pub fn cloneIcon(allocator: Allocator, icon: ?Icon) Allocator.Error!ClonedIcon {
    const src = icon orelse return .{};
    return switch (src) {
        .native => .{ .icon = src },
        .image => |img| switch (img) {
            .resource => .{ .icon = src },
            .path => |p| if (p.len == 0)
                .{ .icon = .{ .image = .{ .path = "" } } }
            else blk: {
                const copy = try allocator.dupe(u8, p);
                break :blk .{ .icon = .{ .image = .{ .path = copy } }, .buf = copy };
            },
            .bytes => |b| if (b.len == 0)
                .{ .icon = .{ .image = .{ .bytes = "" } } }
            else blk: {
                const copy = try allocator.dupe(u8, b);
                break :blk .{ .icon = .{ .image = .{ .bytes = copy } }, .buf = copy };
            },
        },
    };
}

/// `MenuItemPayloadKind` — untagged: either `[rid, kind]` (an existing resource) or an inline
/// options object. `zts_rpc` cannot express "array **or** object", so decoding is manual.
pub const Spec = struct {
    /// Attach an existing menu/submenu resource instead of building a new item.
    resource: ?ResourceRef = null,
    /// Build a new item from options (mutually exclusive with `resource`).
    options: ?Options = null,

    /// Reference to an already-created menu or submenu.
    pub const ResourceRef = struct {
        /// Handle in the `plugin:resources` table.
        rid: u53,
        /// What the handle is (a menu or a submenu).
        kind: ItemKind,
    };

    /// Decodes one entry of the `items` array.
    pub fn decodeZtsJson(allocator: Allocator, raw: []const u8) rpc.DecodeError!Spec {
        const value = parseValue(allocator, raw) catch |err| return toDecodeError(err);
        switch (value) {
            .array => |arr| {
                if (arr.items.len != 2) return error.UnexpectedToken;
                const rid = asU53(arr.items[0]) orelse return error.UnexpectedToken;
                const kind = asItemKind(arr.items[1]) orelse return error.UnknownField;
                return .{ .resource = .{ .rid = rid, .kind = kind } };
            },
            .object => |obj| return .{ .options = try Options.fromObject(allocator, obj) },
            else => return error.UnexpectedToken,
        }
    }
};

/// `MenuItemOptions | SubmenuOptions | CheckMenuItemOptions | IconMenuItemOptions |
/// PredefinedMenuItemOptions` — the superset that `plugin:menu|new` and nested `items` accept.
pub const Options = struct {
    /// Wire id; generated when omitted.
    id: ?[]const u8 = null,
    /// Label, with GTK mnemonics (`_File`).
    text: ?[]const u8 = null,
    /// Whether the item can be activated.
    enabled: ?bool = null,
    /// Initial check state for `Check` items.
    checked: ?bool = null,
    /// Shortcut string (`"CmdOrCtrl+K"`), parsed by `Accelerator.parse`.
    accelerator: ?[]const u8 = null,
    /// `Predefined` payload (the wire key is `item`, not `predefined`).
    item: ?Predefined = null,
    /// Icon for `Icon` / `IconCheck` items.
    icon: ?Icon = null,
    /// Children of a submenu (ignored for leaf items).
    items: ?[]const Spec = null,
    /// `Channel<string>` injected by `@tauri-apps/api/menu` for nested items with an `action`.
    handler: ?u32 = null,

    /// Decodes the options object `plugin:menu|new` receives.
    pub fn decodeZtsJson(allocator: Allocator, raw: []const u8) rpc.DecodeError!Options {
        const value = parseValue(allocator, raw) catch |err| return toDecodeError(err);
        const obj = switch (value) {
            .object => |o| o,
            else => return error.UnexpectedToken,
        };
        return Options.fromObject(allocator, obj);
    }

    fn fromObject(allocator: Allocator, obj: std.json.ObjectMap) rpc.DecodeError!Options {
        var out: Options = .{};
        var it = obj.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const value = entry.value_ptr.*;
            if (std.mem.eql(u8, key, "id")) {
                out.id = asString(value) orelse return error.UnexpectedToken;
            } else if (std.mem.eql(u8, key, "text")) {
                out.text = asString(value) orelse return error.UnexpectedToken;
            } else if (std.mem.eql(u8, key, "enabled")) {
                out.enabled = asBool(value) orelse return error.UnexpectedToken;
            } else if (std.mem.eql(u8, key, "checked")) {
                out.checked = asBool(value) orelse return error.UnexpectedToken;
            } else if (std.mem.eql(u8, key, "accelerator")) {
                out.accelerator = if (value == .null) null else (asString(value) orelse return error.UnexpectedToken);
            } else if (std.mem.eql(u8, key, "item")) {
                out.item = try parsePredefined(allocator, value);
            } else if (std.mem.eql(u8, key, "icon")) {
                out.icon = if (value == .null) null else (Icon.fromValue(value) orelse return error.UnexpectedToken);
            } else if (std.mem.eql(u8, key, "items")) {
                if (value == .null) continue;
                const arr = switch (value) {
                    .array => |a| a,
                    else => return error.UnexpectedToken,
                };
                const specs = try allocator.alloc(Spec, arr.items.len);
                errdefer allocator.free(specs);
                for (arr.items, 0..) |item, i| {
                    specs[i] = switch (item) {
                        .array => |tuple| blk: {
                            if (tuple.items.len != 2) return error.UnexpectedToken;
                            break :blk .{ .resource = .{
                                .rid = asU53(tuple.items[0]) orelse return error.UnexpectedToken,
                                .kind = asItemKind(tuple.items[1]) orelse return error.UnknownField,
                            } };
                        },
                        .object => |sub| .{ .options = try Options.fromObject(allocator, sub) },
                        else => return error.UnexpectedToken,
                    };
                }
                out.items = specs;
            } else if (std.mem.eql(u8, key, "handler")) {
                out.handler = try parseChannelId(value);
            } else {
                // `action` is deleted client-side; unknown keys are ignored like serde's default.
                continue;
            }
        }
        return out;
    }

    fn parsePredefined(_: Allocator, value: std.json.Value) rpc.DecodeError!?Predefined {
        switch (value) {
            .null => return null,
            .string => |s| {
                const bare = Predefined.fromName(s) orelse return error.UnknownField;
                return bare;
            },
            .object => |obj| {
                var it = obj.iterator();
                const entry = it.next() orelse return error.UnexpectedToken;
                const tag = entry.key_ptr.*;
                if (!std.mem.eql(u8, tag, "About")) return error.UnknownField;
                // The metadata itself is not retained: ziggurats renders the About panel from
                // `AppConfig` (name / version / identifier) instead of per-item strings, which keeps
                // every node free of borrowed decoded memory.
                return Predefined{ .About = null };
            },
            else => return error.UnexpectedToken,
        }
    }

    fn parseChannelId(value: std.json.Value) rpc.DecodeError!u32 {
        const raw = asString(value) orelse return error.UnexpectedToken;
        const prefix = "__CHANNEL__:";
        if (!std.mem.startsWith(u8, raw, prefix)) return error.UnexpectedToken;
        return std.fmt.parseInt(u32, raw[prefix.len..], 10) catch error.InvalidNumber;
    }
};

/// Verbatim JSON argument (`null` collapses to `value == null`).
///
/// `plugin:menu|popup`'s `at` and `set_icon`'s `icon` are untagged shapes owned by `@tauri-apps/api`,
/// so they are decoded lazily through this hook instead of a rigid Zig struct.
pub const JsonArg = struct {
    /// Raw JSON the wire supplied, or `null` when the key was absent.
    value: ?std.json.Value = null,

    /// Decodes a raw JSON value, or `null` when the wire sent `null`.
    pub fn decodeZtsJson(allocator: Allocator, raw: []const u8) rpc.DecodeError!JsonArg {
        const value = parseValue(allocator, raw) catch |err| return toDecodeError(err);
        return .{ .value = if (value == .null) null else value };
    }
};

/// `tauri_runtime::dpi::Position` — `{"Logical": {x, y}}` or `{"Physical": {x, y}}`.
pub const Position = struct {
    /// X in pixels.
    x: f64,
    /// Y in pixels.
    y: f64,
    /// Whether `x`/`y` are logical (DPI-independent) rather than physical pixels.
    logical: bool = true,

    /// Decodes `{ Logical: [x, y] }` / `{ Physical: [x, y] }`, or `null` when malformed.
    pub fn fromJsonValue(value: std.json.Value) ?Position {
        const obj = switch (value) {
            .object => |o| o,
            else => return null,
        };
        if (obj.get("Logical")) |inner| {
            if (readPoint(inner)) |p| return .{ .x = p.x, .y = p.y, .logical = true };
        }
        if (obj.get("Physical")) |inner| {
            if (readPoint(inner)) |p| return .{ .x = p.x, .y = p.y, .logical = false };
        }
        return null;
    }

    const Point2 = struct { x: f64, y: f64 };

    fn readPoint(value: std.json.Value) ?Point2 {
        const coords = switch (value) {
            .object => |o| o,
            else => return null,
        };
        const x = asF64(coords.get("x") orelse return null) orelse return null;
        const y = asF64(coords.get("y") orelse return null) orelse return null;
        return .{ .x = x, .y = y };
    }
};

fn parseValue(allocator: Allocator, raw: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, allocator, raw, .{});
}

fn toDecodeError(err: anytype) rpc.DecodeError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.UnexpectedToken,
    };
}

fn asString(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |s| s,
        else => null,
    };
}

fn asBool(value: std.json.Value) ?bool {
    return switch (value) {
        .bool => |b| b,
        else => null,
    };
}

fn asU53(value: std.json.Value) ?u53 {
    return switch (value) {
        .integer => |n| if (n < 0) null else @intCast(n),
        .float => |f| if (f < 0) null else @intFromFloat(f),
        else => null,
    };
}

fn asF64(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |f| f,
        else => null,
    };
}

fn asItemKind(value: std.json.Value) ?ItemKind {
    const raw = asString(value) orelse return null;
    inline for (@typeInfo(ItemKind).@"enum".field_names, 0..) |field_name, index| {
        if (std.mem.eql(u8, raw, field_name)) return @fromBackingInt(@intCast(index));
    }
    return null;
}
