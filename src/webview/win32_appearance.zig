//! Win32 cursor, icon, taskbar, and DWM appearance bindings for the Windows backend.

const std = @import("std");
const win32 = @import("win32.zig");
const CC = win32.CC;
const HWND = win32.HWND;
const UINT = win32.UINT;
const WPARAM = win32.WPARAM;
const DWORD = win32.DWORD;
const HINSTANCE = win32.HINSTANCE;
const HCURSOR = win32.HCURSOR;
const HBRUSH = win32.HBRUSH;
const HDC = win32.HDC;
const RECT = win32.RECT;
const HICON = win32.HICON;
const BOOL = win32.BOOL;
const W = win32.W;
const TRUE = win32.TRUE;
const HANDLE = win32.HANDLE;
const POINT = win32.POINT;
const HResult = win32.HResult;

// Window messages, cursor identities, and appearance flags
/// Sets or clears a window's small or large icon.
pub const WM_SETICON = 0x0080;

/// `WM_SETICON` slots: the small (title-bar / task-switcher) and big (Alt-Tab) icon.
pub const ICON_SMALL: WPARAM = 0;
/// `WM_SETICON` slot for the large icon.
pub const ICON_BIG: WPARAM = 1;

/// Default arrow cursor resource.
pub const IDC_ARROW: usize = 32512;
/// Cursor identities for `LoadCursorW` (`winuser.h` `IDC_*`). `CROSS` is `IDC_CROSS` (32515),
/// while `IDC_SIZENWSE`/`IDC_SIZENESW` cover the diagonal resize arrows tao maps.
pub const IDC_IBEAM: usize = 32513;
/// Busy cursor resource.
pub const IDC_WAIT: usize = 32514;
/// Crosshair cursor resource.
pub const IDC_CROSS: usize = 32515;
/// Northwest-southeast resize cursor.
pub const IDC_SIZENWSE: usize = 32642;
/// Northeast-southwest resize cursor.
pub const IDC_SIZENESW: usize = 32643;
/// Horizontal resize cursor.
pub const IDC_SIZEWE: usize = 32644;
/// Vertical resize cursor.
pub const IDC_SIZENS: usize = 32645;
/// Four-way move cursor.
pub const IDC_SIZEALL: usize = 32646;
/// Prohibited-action cursor.
pub const IDC_NO: usize = 32648;
/// Link-selection hand cursor.
pub const IDC_HAND: usize = 32649;
/// Arrow with a background-busy indicator.
pub const IDC_APPSTARTING: usize = 32650;
/// Help-selection cursor.
pub const IDC_HELP: usize = 32651;
/// System color index for window backgrounds.
pub const COLOR_WINDOW = 5;

/// Small icon width in pixels.
pub const SM_CXSMICON = 49;
/// Small icon height in pixels.
pub const SM_CYSMICON = 50;

/// `FlashWindowEx` flags (`winuser.h`).
pub const FLASHW_STOP: u32 = 0x0000;
/// Flashes the title bar.
pub const FLASHW_CAPTION: u32 = 0x0001;
/// Flashes the taskbar button.
pub const FLASHW_TRAY: u32 = 0x0002;
/// Flashes both the caption and the taskbar button.
pub const FLASHW_ALL: u32 = FLASHW_CAPTION | FLASHW_TRAY;
/// Keeps flashing until explicitly stopped.
pub const FLASHW_TIMER: u32 = 0x0004;
/// Keeps flashing until the window enters the foreground.
pub const FLASHW_TIMERNOFG: u32 = 0x000C;

/// `ITaskbarList3` progress states (`shobjidl_core.h` `TBPFLAG`).
pub const TBPF_NOPROGRESS: i32 = 0x0;
/// Displays an indeterminate taskbar progress animation.
pub const TBPF_INDETERMINATE: i32 = 0x1;
/// Displays ordinary taskbar progress.
pub const TBPF_NORMAL: i32 = 0x2;
/// Displays taskbar progress in its error state.
pub const TBPF_ERROR: i32 = 0x4;
/// Displays taskbar progress in its paused state.
pub const TBPF_PAUSED: i32 = 0x8;

/// `CLSCTX_SERVER` — in-process, local and remote servers (used by `CoCreateInstance`).
pub const CLSCTX_SERVER: DWORD = 0x15;

/// Applies a uniform alpha value to a layered window.
pub const LWA_ALPHA = 0x0000_0002;

/// Dark title-bar attribute on older Windows 10 builds.
pub const DWMWA_USE_IMMERSIVE_DARK_MODE_OLD = 19;
/// DWM attribute for the dark title-bar appearance.
pub const DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
/// DWM attribute selecting how the frame corners are drawn.
pub const DWMWA_WINDOW_CORNER_PREFERENCE = 33;
/// `DWMWA_SYSTEMBACKDROP_TYPE` (Windows 11 22H2+). Older builds reject the attribute, which the
/// backend treats exactly like the dark-mode attribute: silently ignored.
pub const DWMWA_SYSTEMBACKDROP_TYPE = 38;
/// Requests rounded window corners.
pub const DWMWCP_ROUND = 2;

/// `DWM_SYSTEMBACKDROP_TYPE` values.
pub const DWMSBT_AUTO = 0;
/// Disables the DWM backdrop.
pub const DWMSBT_NONE = 1;
/// Uses the main-window backdrop (mica).
pub const DWMSBT_MAINWINDOW = 2;
/// Uses the transient-window backdrop (acrylic).
pub const DWMSBT_TRANSIENTWINDOW = 3;
/// Uses the tabbed-window backdrop.
pub const DWMSBT_TABBEDWINDOW = 4;

/// `ACCENT_STATE` for the undocumented-but-stable `SetWindowCompositionAttribute` accent policy.
pub const ACCENT_DISABLED: u32 = 0;
/// Enables blur behind the window through the accent policy.
pub const ACCENT_ENABLE_BLURBEHIND: u32 = 3;
/// `WINDOWCOMPOSITIONATTRIB::WCA_ACCENT_POLICY`.
pub const WCA_ACCENT_POLICY: u32 = 19;

// Native structs and COM interfaces
/// `FLASHWINFO` — parameter block for `FlashWindowEx`.
pub const FLASHWINFO = extern struct {
    cbSize: u32 = @sizeOf(FLASHWINFO),
    hwnd: ?HWND = null,
    dwFlags: u32 = 0,
    uCount: u32 = 0,
    dwTimeout: u32 = 0,
};

/// `MARGINS` — parameter block for `DwmExtendFrameIntoClientArea`.
pub const MARGINS = extern struct {
    cxLeftWidth: i32 = 0,
    cxRightWidth: i32 = 0,
    cyTopHeight: i32 = 0,
    cyBottomHeight: i32 = 0,
};

/// `ACCENT_POLICY` — payload of `WCA_ACCENT_POLICY`. The API is undocumented but its layout has
/// been stable since Windows 10; `SetWindowCompositionAttribute` is resolved dynamically so a
/// missing export simply means "no blur" on that build.
pub const ACCENT_POLICY = extern struct {
    AccentState: u32 = ACCENT_DISABLED,
    AccentFlags: u32 = 0,
    GradientColor: u32 = 0,
    AnimationId: u32 = 0,
};

/// `WINDOWCOMPOSITIONATTRIBDATA`.
pub const WINDOWCOMPOSITIONATTRIBDATA = extern struct {
    Attrib: u32 = WCA_ACCENT_POLICY,
    pvData: ?*anyopaque = null,
    cbData: usize = 0,
};

/// Signature of the dynamically loaded composition entry point.
pub const SetWindowCompositionAttributeFn =
    *const fn (HWND, *WINDOWCOMPOSITIONATTRIBDATA) callconv(CC) BOOL;

/// `GUID` / `CLSID` / `IID` (`guiddef.h`). Same 128-bit layout as `com.Guid`; the COM constants
/// below are spelled out as literals so no SDK header or import library is required.
pub const GUID = extern struct {
    d1: u32,
    d2: u16,
    d3: u16,
    d4: [8]u8,
};

/// COM class identifier for the shell taskbar object.
pub const CLSID_TaskbarList = GUID{
    .d1 = 0x56FDF344,
    .d2 = 0xFD6D,
    .d3 = 0x11D0,
    .d4 = .{ 0x95, 0x8A, 0x00, 0x60, 0x97, 0xC9, 0xA0, 0x90 },
};

/// Interface identifier for taskbar progress and overlay operations.
pub const IID_ITaskbarList3 = GUID{
    .d1 = 0xEA1AFB91,
    .d2 = 0x9E28,
    .d3 = 0x4B86,
    .d4 = .{ 0x90, 0xE9, 0x9E, 0x9F, 0x8A, 0x5E, 0xEF, 0xAF },
};

/// `ITaskbarList3` (`shobjidl_core.h`), 21 vtable slots. Only the progress / overlay methods are
/// typed; the rest keep the slot offsets ABI-exact.
pub const ITaskbarList3 = extern struct {
    vtable: *const VTable,

    /// ABI-ordered `ITaskbarList3` methods, including inherited slots.
    pub const VTable = extern struct {
        QueryInterface: *const fn (*ITaskbarList3, *const GUID, *?*anyopaque) callconv(CC) HResult,
        AddRef: *const fn (*ITaskbarList3) callconv(CC) u32,
        Release: *const fn (*ITaskbarList3) callconv(CC) u32,
        HrInit: *const fn (*ITaskbarList3) callconv(CC) HResult,
        AddTab: *const fn (*ITaskbarList3, HWND) callconv(CC) HResult,
        DeleteTab: *const fn (*ITaskbarList3, HWND) callconv(CC) HResult,
        ActivateTab: *const fn (*ITaskbarList3, HWND) callconv(CC) HResult,
        SetActiveAlt: *const fn (*ITaskbarList3, HWND) callconv(CC) HResult,
        MarkFullscreenWindow: *const fn (*ITaskbarList3, HWND, BOOL) callconv(CC) HResult,
        SetProgressValue: *const fn (*ITaskbarList3, HWND, u64, u64) callconv(CC) HResult,
        SetProgressState: *const fn (*ITaskbarList3, HWND, i32) callconv(CC) HResult,
        RegisterTab: *const fn (*ITaskbarList3, HWND, HWND) callconv(CC) HResult,
        UnregisterTab: *const fn (*ITaskbarList3, HWND) callconv(CC) HResult,
        SetTabOrder: *const fn (*ITaskbarList3, HWND, HWND) callconv(CC) HResult,
        SetTabActive: *const fn (*ITaskbarList3, HWND, HWND, DWORD) callconv(CC) HResult,
        ThumbBarAddButtons: *const fn (*ITaskbarList3, HWND, UINT, ?*anyopaque) callconv(CC) HResult,
        ThumbBarUpdateButtons: *const fn (*ITaskbarList3, HWND, UINT, ?*anyopaque) callconv(CC) HResult,
        ThumbBarSetImageList: *const fn (*ITaskbarList3, HWND, ?*anyopaque) callconv(CC) HResult,
        SetOverlayIcon: *const fn (*ITaskbarList3, HWND, ?HICON, ?W) callconv(CC) HResult,
        SetThumbnailTooltip: *const fn (*ITaskbarList3, HWND, ?W) callconv(CC) HResult,
        SetThumbnailClip: *const fn (*ITaskbarList3, HWND, ?*RECT) callconv(CC) HResult,
    };
};

// GDI objects used to synthesise the numeric taskbar overlay icon.
/// GDI bitmap handle.
pub const HBITMAP = *anyopaque;
/// GDI font handle.
pub const HFONT = *anyopaque;

/// One blue-green-red palette entry and its reserved byte.
pub const RGBQUAD = extern struct {
    rgbBlue: u8 = 0,
    rgbGreen: u8 = 0,
    rgbRed: u8 = 0,
    rgbReserved: u8 = 0,
};

/// Basic DIB dimensions, format, and compression.
pub const BITMAPINFOHEADER = extern struct {
    biSize: u32 = @sizeOf(BITMAPINFOHEADER),
    biWidth: i32 = 0,
    biHeight: i32 = 0,
    biPlanes: u16 = 1,
    biBitCount: u16 = 0,
    biCompression: u32 = 0,
    biSizeImage: u32 = 0,
    biXPelsPerMeter: i32 = 0,
    biYPelsPerMeter: i32 = 0,
    biClrUsed: u32 = 0,
    biClrImportant: u32 = 0,
};

/// DIB header with the first color-table entry.
pub const BITMAPINFO = extern struct {
    bmiHeader: BITMAPINFOHEADER = .{},
    bmiColors: [1]RGBQUAD = .{.{}},
};

/// Uncompressed RGB DIB format.
pub const BI_RGB: u32 = 0;
/// `biCompression` value that makes `CreateDIBSection` honour explicit channel masks —
/// required so `CreateIconIndirect` keeps the 32-bpp alpha channel of an RGBA window icon.
pub const BI_BITFIELDS: u32 = 3;
/// Interprets the DIB color table as literal RGB values.
pub const DIB_RGB_COLORS: UINT = 0;

/// A color-space endpoint in CIE XYZ fixed-point coordinates.
pub const CIEXYZ = extern struct {
    ciexyzX: i32 = 0,
    ciexyzY: i32 = 0,
    ciexyzZ: i32 = 0,
};

/// Endpoints for the red, green, and blue channels.
pub const CIEXYZTRIPLE = extern struct {
    ciexyzRed: CIEXYZ = .{},
    ciexyzGreen: CIEXYZ = .{},
    ciexyzBlue: CIEXYZ = .{},
};

/// `BITMAPV5HEADER` (wingdi.h). `BITMAPINFOHEADER` has no channel-mask fields, so a 32-bpp
/// `BI_BITFIELDS` DIB (window icons) must describe itself with this longer header;
/// `CreateDIBSection` dispatches on the leading `bV5Size` the same way `CreateBitmap` does.
pub const BITMAPV5HEADER = extern struct {
    bV5Size: u32 = @sizeOf(BITMAPV5HEADER),
    bV5Width: i32 = 0,
    bV5Height: i32 = 0,
    bV5Planes: u16 = 1,
    bV5BitCount: u16 = 0,
    bV5Compression: u32 = 0,
    bV5SizeImage: u32 = 0,
    bV5XPelsPerMeter: i32 = 0,
    bV5YPelsPerMeter: i32 = 0,
    bV5ClrUsed: u32 = 0,
    bV5ClrImportant: u32 = 0,
    bV5RedMask: u32 = 0,
    bV5GreenMask: u32 = 0,
    bV5BlueMask: u32 = 0,
    bV5AlphaMask: u32 = 0,
    bV5CSType: u32 = 0,
    bV5Endpoints: CIEXYZTRIPLE = .{},
    bV5GammaRed: u32 = 0,
    bV5GammaGreen: u32 = 0,
    bV5GammaBlue: u32 = 0,
    bV5Intent: u32 = 0,
    bV5ProfileData: u32 = 0,
    bV5ProfileSize: u32 = 0,
    bV5Reserved: u32 = 0,
};

/// `LCS_sRGB` — `'sRGB'` little-endian; `BITMAPV5HEADER.bV5CSType` value for sRGB pixel data.
pub const LCS_sRGB: u32 = 0x7352_4742;
/// Bold font weight.
pub const FW_BOLD: i32 = 700;
/// Selects the system-default font character set.
pub const DEFAULT_CHARSET: DWORD = 1;
/// Requests ClearType text rendering.
pub const CLEARTYPE_QUALITY: DWORD = 5;
/// Lets the font mapper pick a pitch.
pub const DEFAULT_PITCH: DWORD = 0;
/// Paints text without filling its background.
pub const TRANSPARENT: i32 = 1;
/// Centers text horizontally in the draw rectangle.
pub const DT_CENTER: UINT = 0x0000_0001;
/// Centers a single line vertically in the draw rectangle.
pub const DT_VCENTER: UINT = 0x0000_0004;
/// Draws text on one line without wrapping.
pub const DT_SINGLELINE: UINT = 0x0000_0020;

/// Source bitmaps and optional hotspot for a cursor or icon.
pub const ICONINFO = extern struct {
    fIcon: BOOL = TRUE,
    xHotspot: DWORD = 0,
    yHotspot: DWORD = 0,
    hbmMask: ?HBITMAP = null,
    hbmColor: ?HBITMAP = null,
};

// DLL entry points
/// Retrieves a shared cursor resource.
pub extern "user32" fn LoadCursorW(instance: ?HINSTANCE, name: usize) callconv(CC) ?HCURSOR;
/// Updates the cursor image and returns the previous handle.
pub extern "user32" fn SetCursor(cursor: ?HCURSOR) callconv(CC) ?HCURSOR;

/// Borrows an HWND's device context (or the screen context for null).
pub extern "user32" fn GetDC(hwnd: ?HWND) callconv(CC) ?HDC;
/// Returns a borrowed device context.
pub extern "user32" fn ReleaseDC(hwnd: ?HWND, dc: HDC) callconv(CC) i32;

/// Updates the alpha or color key for a layered HWND.
pub extern "user32" fn SetLayeredWindowAttributes(hwnd: HWND, key: u32, alpha: u8, flags: DWORD) callconv(CC) BOOL;
/// Converts a client-relative point to screen coordinates.
pub extern "user32" fn ClientToScreen(hwnd: HWND, point: *POINT) callconv(CC) BOOL;
/// Moves the cursor to a screen coordinate.
pub extern "user32" fn SetCursorPos(x: i32, y: i32) callconv(CC) BOOL;
/// Confines the cursor to a screen rectangle; null removes confinement.
pub extern "user32" fn ClipCursor(rect: ?*const RECT) callconv(CC) BOOL;
/// Increments or decrements the cursor's display count.
pub extern "user32" fn ShowCursor(show: BOOL) callconv(CC) i32;
/// Returns the active window attached to the calling thread.
pub extern "user32" fn GetActiveWindow() callconv(CC) ?HWND;
/// Reports whether the window is minimized.
pub extern "user32" fn IsIconic(hwnd: HWND) callconv(CC) BOOL;
/// Flashes a window's caption or taskbar button without activating it.
pub extern "user32" fn FlashWindowEx(info: *const FLASHWINFO) callconv(CC) BOOL;
/// Paints a rectangle with the supplied brush.
pub extern "user32" fn FillRect(dc: HDC, rect: *const RECT, brush: HBRUSH) callconv(CC) i32;
/// Draws UTF-16 text inside a rectangle.
pub extern "user32" fn DrawTextW(dc: HDC, text: [*]const u16, count: i32, rect: *RECT, format: UINT) callconv(CC) i32;
/// Copies source bitmaps to create an icon or cursor.
pub extern "user32" fn CreateIconIndirect(info: *const ICONINFO) callconv(CC) ?HICON;
/// Releases an owned icon.
pub extern "user32" fn DestroyIcon(icon: HICON) callconv(CC) BOOL;

// ---------------------------------------------------------------------------
// gdi32.dll (numeric taskbar overlay icon)
// ---------------------------------------------------------------------------

/// Creates a memory drawing context compatible with `dc`.
pub extern "gdi32" fn CreateCompatibleDC(dc: ?HDC) callconv(CC) ?HDC;
/// `info` accepts a `BITMAPINFO` *or* a `BITMAPV5HEADER`: GDI inspects the leading `biSize` and
/// treats the buffer as the matching header version.
pub extern "gdi32" fn CreateDIBSection(
    dc: ?HDC,
    info: *const anyopaque,
    usage: UINT,
    bits: *?*anyopaque,
    section: ?HANDLE,
    offset: DWORD,
) callconv(CC) ?HBITMAP;
/// Selects a GDI object into a device context and returns the old one.
pub extern "gdi32" fn SelectObject(dc: HDC, obj: *anyopaque) callconv(CC) *anyopaque;
/// Releases a GDI object, such as a bitmap or font.
pub extern "gdi32" fn DeleteObject(obj: *anyopaque) callconv(CC) BOOL;
/// Releases a created device context.
pub extern "gdi32" fn DeleteDC(dc: HDC) callconv(CC) BOOL;
/// Creates a bitmap from optional caller-supplied pixels.
pub extern "gdi32" fn CreateBitmap(
    width: i32,
    height: i32,
    planes: UINT,
    bits_per_pixel: UINT,
    bits: ?*const anyopaque,
) callconv(CC) ?HBITMAP;
/// Creates a logical font with a UTF-16 face name.
pub extern "gdi32" fn CreateFontW(
    height: i32,
    width: i32,
    escapement: i32,
    orientation: i32,
    weight: i32,
    italic: DWORD,
    underline: DWORD,
    strike_out: DWORD,
    charset: DWORD,
    out_precision: DWORD,
    clip_precision: DWORD,
    quality: DWORD,
    pitch_and_family: DWORD,
    face_name: W,
) callconv(CC) ?HFONT;
/// Selects transparent or opaque background drawing.
pub extern "gdi32" fn SetBkMode(dc: HDC, mode: i32) callconv(CC) i32;
/// Sets the text foreground color in a device context.
pub extern "gdi32" fn SetTextColor(dc: HDC, color: u32) callconv(CC) u32;

/// `RGB(r, g, b)` — the byte order `COLORREF` / GDI expects.
pub inline fn rgb(r: u8, g: u8, b: u8) u32 {
    return @as(u32, r) | (@as(u32, g) << 8) | (@as(u32, b) << 16);
}

// ---------------------------------------------------------------------------
// ole32.dll / shlwapi.dll / dwmapi.dll
// ---------------------------------------------------------------------------

/// Creates a COM object and requests a specific interface.
pub extern "ole32" fn CoCreateInstance(
    clsid: *const GUID,
    outer: ?*anyopaque,
    cls_context: DWORD,
    iid: *const GUID,
    out: *?*anyopaque,
) callconv(CC) HResult;

/// Updates a DWM window property.
pub extern "dwmapi" fn DwmSetWindowAttribute(
    hwnd: HWND,
    attribute: u32,
    value: *const anyopaque,
    size: u32,
) callconv(CC) i32;

/// `DwmExtendFrameIntoClientArea` — extending by one pixel is the standard way to give a
/// borderless (`WS_POPUP`) window the DWM frame shadow; all-zero margins disable the extension.
pub extern "dwmapi" fn DwmExtendFrameIntoClientArea(hwnd: HWND, margins: *const MARGINS) callconv(CC) i32;

comptime {
    // IUnknown(3) + ITaskbarList(5) + ITaskbarList2(1) + ITaskbarList3(12).
    std.debug.assert(@sizeOf(ITaskbarList3.VTable) == 21 * @sizeOf(*anyopaque));
    std.debug.assert(@sizeOf(GUID) == 16);
    std.debug.assert(@sizeOf(FLASHWINFO) == 32);
    std.debug.assert(@sizeOf(ACCENT_POLICY) == 16);
    // BOOL + two DWORDs + two pointers, 8-byte aligned on x64/arm64.
    std.debug.assert(@sizeOf(ICONINFO) == 32);
    // 40-byte BITMAPINFOHEADER + masks/CSType/endpoints/gamma/intent/profile/reserved.
    std.debug.assert(@sizeOf(BITMAPV5HEADER) == 124);
    std.debug.assert(@sizeOf(CIEXYZTRIPLE) == 36);
}
