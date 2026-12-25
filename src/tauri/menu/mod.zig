//! `@tauri-apps/api/menu` v2 wire-compatible Menu plugin (`plugin:menu|*`, `link_libc = false`).
//!
//! The JS surface (`Menu`, `Submenu`, `MenuItem`, `CheckMenuItem`, `IconMenuItem`,
//! `PredefinedMenuItem`) talks to Rust through a **resource graph**: every node is registered in the
//! app `ResourceTable`, mutations (`append` / `insert` / `remove` / `set_text` …) address it by
//! `rid`, and activations are pushed back over a `Channel<string>` carrying the node's `MenuId`.
//!
//! ziggurats keeps that exact wire shape but stores the tree itself, so the whole plugin — including the
//! flattening step every backend consumes — is deterministic Pure Zig:
//!
//! ```text
//! Menu (root)                 Node { kind = .Menu, children = … }
//!  ├─ File      (Submenu)      ├─ Node { kind = .Submenu, children = … }
//!  │   └─ Quit   (Predefined)   │    └─ Node { kind = .Predefined, predefined = .Quit }
//!  └─ Edit…                     └─ …
//!        │  flatten (pre-order, depth)
//!        ▼
//!   Backend.applyAppMenu(Snapshot)   ← Mock records it (tested on every OS),
//!                                       GTK / AppKit / Win32 render it natively
//! ```
//!
//! Design notes:
//! - `MenuId` matches `muda::MenuId`: user-supplied ids are used verbatim, otherwise a per-state
//!   counter renders `"1"`, `"2"`, … (`muda::util::next_id`).
//! - `rid`s live in the shared `plugin:resources` table, so `await menu.close()` works unchanged and
//!   a closed node detaches itself from its parent (no dangling children).

const accelerator = @import("accelerator.zig");
const item = @import("item.zig");
const backend = @import("backend.zig");
const state = @import("state.zig");

/// OS-independent conversion of a flattened snapshot for the native backends.
pub const snapshot_wire = @import("snapshot_wire.zig");

/// Parsed keyboard shortcut for a menu item.
pub const Accelerator = accelerator.Accelerator;
/// Keyboard modifier flags in an accelerator.
pub const Mods = accelerator.Mods;

/// Menu creation, resource, and native backend errors.
pub const MenuError = item.MenuError;
/// `muda::ItemKind` — serde serializes the unit variants as their names.
pub const ItemKind = item.ItemKind;
/// `muda::NativeIcon` — the platform-provided stock icons.
pub const NativeIcon = item.NativeIcon;
/// `tauri::menu::AboutMetadata` (`camelCase` on the wire).
pub const AboutMetadata = item.AboutMetadata;
/// `tauri::menu::PredefinedMenuItem` payload (`serde` externally tagged).
pub const Predefined = item.Predefined;
/// `tauri::image::JsImage` — untagged: path string, raw ICO/PNG bytes, or an `plugin:image` `rid`.
pub const JsImage = item.JsImage;
/// `tauri::menu::Icon` — untagged between a stock icon name and a `JsImage`.
pub const Icon = item.Icon;
/// An `Icon` paired with the heap buffer backing its `.image.path` or `.image.bytes`, if any.
pub const ClonedIcon = item.ClonedIcon;
/// Deep-copies `icon` into `allocator` so slices decoded from transient RPC arenas never dangle.
pub const cloneIcon = item.cloneIcon;
/// `MenuItemPayloadKind` — untagged: either `[rid, kind]` (an existing resource) or an inline
/// options object. `zts_rpc` cannot express "array **or** object", so decoding is manual.
pub const Spec = item.Spec;
/// `MenuItemOptions | SubmenuOptions | CheckMenuItemOptions | IconMenuItemOptions |
/// PredefinedMenuItemOptions` — the superset that `plugin:menu|new` and nested `items` accept.
pub const Options = item.Options;
/// Verbatim JSON argument (`null` collapses to `value == null`).
///
/// `plugin:menu|popup`'s `at` and `set_icon`'s `icon` are untagged shapes owned by `@tauri-apps/api`,
/// so they are decoded lazily through this hook instead of a rigid Zig struct.
pub const JsonArg = item.JsonArg;
/// `tauri_runtime::dpi::Position` — `{"Logical": {x, y}}` or `{"Physical": {x, y}}`.
pub const Position = item.Position;

/// What a backend has to draw for one flattened entry: a submenu, a leaf item, or a separator.
/// Deciding this once (instead of at every backend) is what keeps Cocoa, Win32 and GTK menus
/// structurally identical.
pub const EntryKind = backend.EntryKind;
/// One flattened menu entry — the *only* shape a backend ever sees. Strings are borrowed from the
/// `Node` tree, and `depth` encodes nesting because every native menu API wants a flat list plus an
/// indent level.
pub const Entry = backend.Entry;
/// A complete menu at one instant, flattened. Built fresh on every `apply*` call rather than mutated
/// in place, so a backend never observes a half-updated menu.
pub const Snapshot = backend.Snapshot;
/// Receiver for menu-item activations. A native backend renders items once and then calls
/// `call(ctx, MenuId)` on every click; the core forwards that `MenuId` into the item's
/// `Channel<string>` (upstream `MenuChannels`). `Mock` stores it so the whole click → IPC path is
/// exercisable without a toolkit.
pub const Activator = backend.Activator;
/// A native menu backend: an Objective-C / Win32 / GTK implementation plus the function table that
/// `MenuState` drives. The `Mock` backend records snapshots so all three OSes run the same assertions.
pub const Backend = backend.Backend;
/// Fallback backend: every operation reports `error.Unavailable` (headless / unsupported OS).
/// Keeps `plugin:menu` importable without any native toolkit, so DCE still removes it entirely.
pub const StubBackend = backend.StubBackend;
/// Recording backend used by the tests (and by `HeadlessMock` runs): it stores the last snapshot per
/// window instead of drawing anything, so assertions can be written once against the native shape.
pub const Mock = backend.Mock;

/// Flattens a tree in pre-order. Entries borrow the nodes' strings, so the snapshot is only valid
/// while the nodes live (every backend consumes it synchronously).
pub const flatten = state.flatten;
/// A menu tree node, stored inside the shared `plugin:resources` table so the JS side addresses it by
/// handle (`rid`). Only menus mutate this; backends see `Snapshot`s instead.
pub const Node = state.Node;
/// Observer notified after a menu tree mutation so trays refresh only matching menus.
pub const TrayObserver = state.TrayObserver;
/// `plugin:menu` state: the owned `Node` trees, the handle table that connects them to
/// `plugin:resources`, and the active `Backend`. Every public command starts here.
pub const MenuState = state.MenuState;

/// `plugin:menu|*` command namespace (`Schema` key: `.menu`).
pub const Commands = @import("commands.zig").Commands;

test {
    _ = accelerator;
    _ = snapshot_wire;
    _ = @import("menu_test.zig");
}
