//! A top-level Win32 window: our own title bar and tab list (see `Ui`)
//! around the active tab's panes, each a session's terminal. The window
//! is the shell: it owns the HWND, the renderer, the font grids, and the
//! UI, turns window messages into an `App.Msg` each, and draws the tree
//! `App.view` builds. Heap allocated so that its address can be stored
//! in the HWND's user data.
//!
//! The window draws its own title bar. WM_NCCALCSIZE gives the caption's
//! space to the client area, keeping the other borders, and WM_NCHITTEST
//! tells Windows which parts of it move the window and which are caption
//! buttons, so dragging, snapping, and Snap Layouts still work.
const Window = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const ghostty_vt = @import("ghostty-vt");
const win32 = @import("win32/win32.zig");
const font = @import("font/font.zig");
const input = @import("input.zig");
const clipboard = @import("clipboard.zig");
const Stats = @import("Stats.zig");
const Config = @import("Config.zig");
const App = @import("App.zig");
const Session = @import("Session.zig");
const Tab = @import("Tab.zig");
const Hosts = @import("Hosts.zig");
const Shown = @import("Shown.zig");
const Daemon = @import("Daemon.zig");
const binding = @import("binding.zig");
const Placement = @import("Placement.zig");
const messages = @import("messages.zig");
const Ui = @import("ui/Ui.zig");
const Id = Ui.Id;
const build_options = @import("build_options");
const Renderer = @import("renderer/D3D11.zig");
const Painter = Renderer.Painter;
const Web = @import("Web.zig");
const TabStrip = @import("ui/widgets/TabStrip.zig");
const Recorder = @import("record/Recorder.zig");

const log = std.log.scoped(.window);

const class_name = std.unicode.utf8ToUtf16LeStringLiteral("squish");

/// The icon resource in src/squish.rc.
const icon_id = 1;

const WM_APP_CHILD_EXITED = messages.WM_APP_CHILD_EXITED;
const WM_APP_TITLE_CHANGED = messages.WM_APP_TITLE_CHANGED;
const WM_APP_CLIPBOARD_WRITE = messages.WM_APP_CLIPBOARD_WRITE;
const WM_APP_DAEMON = messages.WM_APP_DAEMON;
const WM_APP_RELINKED = messages.WM_APP_RELINKED;
const WM_APP_RECORD_DONE = messages.WM_APP_RECORD_DONE;
const WM_APP_DEBUG_LOSE_DEVICE = messages.WM_APP_DEBUG_LOSE_DEVICE;
const WM_APP_DEBUG_FAIL_OVERLAY_RESIZE = messages.WM_APP_DEBUG_FAIL_OVERLAY_RESIZE;

/// Room for the stats report, in UTF-16 units.
const max_stats_len = 160;

const stats_timer_id = 1;
/// Draws pending output while DefWindowProc's modal move/size loop runs
/// instead of ours.
const sizemove_timer_id = 2;
/// Closes browsers hidden longer than `browser.idle` (`Web.closeIdle`).
const idle_timer_id = 3;
/// The app's timers (`App.Timer`), after ours.
const blink_timer_id = 4;
const spinner_timer_id = 5;
const tip_timer_id = 6;
const repeat_timer_id = 7;
/// Tries again to make a lost GPU device (`recoverDevice`).
const device_timer_id = 8;
const find_timer_id = 9;
/// Draws again when a recording's next frame is due (`armRecord`): a
/// change drawn too soon after its last one isn't in the file yet.
const record_timer_id = 10;
const record_limit_timer_id = 11;

/// How long `recoverDevice` waits between tries: soon at first, while
/// the GPU may still be resetting, then less often.
const device_retry_ms = 250;
const device_retry_slow_ms = 1000;
const device_fast_tries = 8;
/// How long recovery holds out for a hardware device before taking a
/// software one (WARP), which it then keeps until the displays change.
const device_warp_after_ms = 5000;

alloc: Allocator,
io: std.Io,
/// Outlives the window. Built again on a reload (`reloadConfig`), in
/// place, so the app's and the sessions' pointers to it hold.
config: *Config,
/// Where the config came from, to build it again.
source: Config.Source,
hwnd: ?win32.HWND = null,
/// The last stats report, which the sidebar shows.
stats_text: [max_stats_len]u16 = undefined,
stats_len: usize = 0,
dpi: u32 = win32.USER_DEFAULT_SCREEN_DPI,

/// The window's font size, which every pane draws at but one with a
/// size of its own (`Session.font_delta`), which has a grid of that size.
grids: font.Grids,
ui: Ui,
/// The window's regions, from the last `layout`.
frame: Ui.Frame = .{},
/// Where the window was before it went fullscreen (`setFullscreen`),
/// to put it back; null while it has its frame.
windowed: ?win32.WINDOWPLACEMENT = null,

/// Set last during creation; messages sent during CreateWindowExW
/// (WM_SIZE, etc.) arrive before everything else is ready.
renderer: ?Renderer = null,
/// The renderer's device is being made again (`recoverDevice`): since
/// when (GetTickCount64), and how many tries so far.
device_lost: ?struct { at: u64, tries: u32 = 0 } = null,

/// The state and what changes it. Points at `ui` and `frame`, and back
/// here as its shell.
app: App,

/// Browser panes' browsers, which draw into the renderer's tree.
web: Web,
/// `syncKeyFocus` is moving the focus, which comes back here.
syncing_focus: bool = false,
/// The browser pane whose WebView took the keys from its page for a
/// window of its own (the find bar's). Only compared.
web_popup: ?*const Session = null,

/// Scratch for `render`: what the renderer draws for the tab shown
/// and its floats, and for the hidden tab previewed, built each frame.
frame_panes: std.ArrayList(Renderer.Pane) = .empty,
preview_panes: std.ArrayList(Renderer.Pane) = .empty,
frame_fonts: std.ArrayList(Renderer.Fonts) = .empty,
/// What the renderer draws a browser pane's box from: no grid, the
/// configured background. Never built, so never holds anything.
blank: struct {
    cells: @import("renderer/cells.zig").Cells = .{},
    images: @import("renderer/image.zig").Images = .{},
    textures: Renderer.ImageTextures = .{},
} = .{},

/// Auto-reset event squish's readers set after handing a session a
/// frame (or program status). The message loop waits on it alongside
/// messages and calls `outputArrived`. Not a posted message: those are
/// retrieved before input and timers, so a steady stream of them starves
/// the keyboard.
output_event: win32.HANDLE,

/// TrackMouseEvent is armed for the mouse leaving the client area, and
/// for leaving the caption buttons.
tracking_mouse: bool = false,
tracking_nc_mouse: bool = false,
/// The idle timer (`armIdle`) is set.
idle_armed: bool = false,
/// The recording's timer (`armRecord`) is set.
record_armed: bool = false,
/// A frame is being drawn (`render`).
rendering: bool = false,

/// The frame stats, shown in the sidebar while `stats_shown`: from the
/// start with `-Dstats`, else once the palette's command turns them on.
stats: Stats = .{},
stats_shown: bool = build_options.stats,

/// Create the window, showing the workspaces the last window did (or
/// what squish has, or a new one running `command_line`, CreateProcessW
/// syntax; empty for squish's shell). An `ssh://` URL opens that host
/// too, and is remembered in `hosts`. Local sessions opened later run
/// `local_command`. `daemon` is the connection `config` and `keymap`
/// came from, if one was made; the window owns it from here and goes
/// on with it. `actions` are init.lua's, for the command palette, and
/// `copy_keys` its copy mode keys, for the hosts' squishes.
pub fn create(alloc: Allocator, io: std.Io, config: *Config, source: Config.Source, keymap: []const binding.Entry, actions: []const Daemon.ConfigAction, workspace_defs: []const []const u16, copy_keys: []const u8, hosts: *Hosts, shown: *Shown, command_line: []const u16, local_command: []const u16, daemon: ?*Daemon) !*Window {
    // Ours until the app has it.
    var pending = daemon;
    errdefer if (pending) |conn| conn.deinit();

    const instance = win32.GetModuleHandleW(null);
    try registerClass(instance);

    const self = try alloc.create(Window);
    errdefer alloc.destroy(self);
    const output_event = win32.CreateEventW(null, win32.FALSE, win32.FALSE, null) orelse
        return win32.lastError("CreateEventW");
    errdefer _ = win32.CloseHandle(output_event);
    self.* = .{
        .alloc = alloc,
        .io = io,
        .config = config,
        .source = source,
        .output_event = output_event,
        .grids = undefined,
        .ui = undefined,
        .app = undefined,
        .web = undefined,
    };

    // WS_EX_NOREDIRECTIONBITMAP: we present through a flip-model swap
    // chain, so DWM doesn't need a GDI redirection surface for us.
    _ = win32.CreateWindowExW(
        win32.WS_EX_NOREDIRECTIONBITMAP,
        class_name,
        class_name,
        win32.WS_OVERLAPPEDWINDOW,
        win32.CW_USEDEFAULT,
        win32.CW_USEDEFAULT,
        win32.CW_USEDEFAULT,
        win32.CW_USEDEFAULT,
        null,
        null,
        instance,
        self,
    ) orelse return win32.lastError("CreateWindowExW");
    const hwnd = self.hwnd.?;
    errdefer _ = win32.DestroyWindow(hwnd);
    self.web = .init(alloc, hwnd, self.webEvents(), win32.GetDpiForWindow(hwnd));
    errdefer self.web.deinit();

    // The chrome follows the terminal's colors, and the frame Windows
    // draws (border, system menu) follows the chrome.
    const theme: Ui.Theme = .init(config.background, config.foreground);
    const dark: win32.BOOL = if (theme.light) win32.FALSE else win32.TRUE;
    _ = win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, @sizeOf(win32.BOOL));

    self.dpi = win32.GetDpiForWindow(hwnd);
    self.grids = .init(try .init(alloc, io, config.@"font-family".items, config.@"font-size", self.dpi, config.@"font-antialias"));
    errdefer self.grids.deinit();
    self.ui = try .init(self.dpi, config.@"chrome-scale", theme);
    errdefer self.ui.deinit();
    self.ui.pane_gap = config.@"pane-gap";
    self.ui.pane_radius = config.@"pane-radius";
    self.ui.fullscreen_gap = config.@"fullscreen-gap";
    self.ui.fullscreen_radius = config.@"fullscreen-radius";
    self.ui.fullscreen_margin = config.@"fullscreen-margin";
    self.ui.fullscreen_padding = config.@"fullscreen-padding";
    self.ui.fullscreen_tabs = config.@"fullscreen-tabs";
    self.ui.pane_margin = config.@"pane-margin";
    self.ui.pane_padding = config.@"pane-padding";
    self.ui.pane_inactive_opacity = config.@"pane-inactive-opacity";
    self.ui.pane_active_border = config.@"pane-active-border";
    self.ui.pane_active_border_color = activeBorderColor(config);
    self.ui.tabs = config.@"chrome-tabs";

    const size = self.clientSize();
    self.updateLayout(size);
    self.app = try App.init(.{
        .alloc = alloc,
        .config = config,
        .keymap = keymap,
        .actions = actions,
        .workspace_defs = workspace_defs,
        .copy_keys = copy_keys,
        .daemon = pending,
        .local_command = local_command,
        .hosts = hosts,
        .shown = shown,
        .ui = &self.ui,
        .frame = &self.frame,
        .shell = self.shell(),
        .hwnd = hwnd,
        .output_event = output_event,
        .stats_bytes = &self.stats.bytes,
    });
    pending = null;
    errdefer self.app.deinit();
    self.renderer = try Renderer.init(self.alloc, hwnd, size.width, size.height, config.@"font-antialias");
    errdefer {
        self.renderer.?.deinit();
        self.renderer = null;
    }
    self.web.renderer = &self.renderer.?;
    // Sessions hold GPU resources: gone before the renderer.
    errdefer self.app.destroyTabs();

    self.app.layout(self.geometry());
    try self.app.start(command_line);

    // Have the frame recomputed now that WM_NCCALCSIZE can be answered.
    _ = win32.SetWindowPos(hwnd, null, 0, 0, 0, 0, win32.SWP_FRAMECHANGED | win32.SWP_NOMOVE | win32.SWP_NOSIZE | win32.SWP_NOZORDER | win32.SWP_NOACTIVATE);

    if (self.stats_shown) self.startStats();

    _ = win32.ShowWindow(hwnd, win32.SW_SHOWDEFAULT);
    return self;
}

/// Free the window. The HWND must already be destroyed (the message
/// loop has exited).
pub fn destroy(self: *Window) void {
    if (self.renderer) |*r| {
        // Sessions hold GPU resources, and their browsers visuals.
        self.app.destroyTabs();
        self.web.deinit();
        r.deinit();
        self.ui.deinit();
        self.grids.deinit();
    }
    self.app.deinit();
    self.frame_panes.deinit(self.alloc);
    self.preview_panes.deinit(self.alloc);
    self.frame_fonts.deinit(self.alloc);
    _ = win32.CloseHandle(self.output_event);
    self.alloc.destroy(self);
}

/// The message loop's view of frame pacing: when `output_event` fires,
/// call `outputArrived`; while `needsFrame`, also wait on `frameGate` and
/// pass it to `frameGateFired` when it fires. Drawing then happens at most
/// once per display refresh, and right away when the terminal was idle.
pub fn outputArrived(self: *Window) void {
    _ = self.app.update(.output);
}

/// Not while the device is lost: there's no chain to wait on, and the
/// frame is drawn once it's made again.
pub fn needsFrame(self: *const Window) bool {
    return self.app.dirty and !self.renderer.?.lost;
}

pub fn frameGate(self: *const Window) win32.HANDLE {
    return self.renderer.?.frameGate();
}

pub fn frameGateFired(self: *Window, gate: win32.HANDLE) void {
    const r = &self.renderer.?;
    // The pace timer only moves us on to waiting for the swap chain, and
    // a chain a lost device took isn't waited on.
    if (r.lost or gate != r.frame_waitable) return;
    r.frameAcquired();
    // A synchronous render (resize, WM_PAINT) may have drawn it already;
    // the acquired frame then waits for the next change.
    if (self.app.dirty) self.render();
}

/// Change every session's font size, keeping the window's size: the grid
/// gains or loses cells instead. A pane with a size of its own keeps
/// its difference.
fn setFontSize(self: *Window, size_pt: f32) void {
    const size = std.math.clamp(size_pt, 1, 255);
    if (size == self.grids.base.size_pt) return;
    self.grids.setSize(size);
    self.layout();
}

/// Build the config again from `settings` (JSON, what init.lua reloaded
/// as) and apply it. What can't be built (a font) keeps what's in use.
fn reloadConfig(self: *Window, settings: []const u8) void {
    var arena: std.heap.ArenaAllocator = .init(self.alloc);
    defer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), settings, .{}) catch |err| {
        log.err("the reloaded settings aren't JSON: {}", .{err});
        return;
    };
    const config = Config.loadFrom(self.alloc, self.io, parsed, self.source) catch |err| {
        log.err("building the config failed: {}", .{err});
        return;
    };
    self.applyConfig(config);
}

/// The configured `pane.active_border_color`, as the chrome's colors are.
fn activeBorderColor(config: *const Config) ?Ui.Color {
    const c = config.@"pane-active-border-color" orelse return null;
    return Renderer.Painter.rgb(@as(u24, c.r) << 16 | @as(u24, c.g) << 8 | c.b);
}

/// Make `new` the config: the chrome's theme and scale, the panes' gap
/// and corners, the font (a new grid, when it changed), the renderer's
/// text, every session's colors, and the layout.
fn applyConfig(self: *Window, new: Config) void {
    var old = self.config.*;
    defer old.deinit();
    const fonts_changed = old.@"font-size" != new.@"font-size" or
        old.@"font-antialias" != new.@"font-antialias" or
        !sameStrings(old.@"font-family".items, new.@"font-family".items);
    const zoom_changed = old.@"chrome-scale" != new.@"chrome-scale";
    const antialias_changed = old.@"font-antialias" != new.@"font-antialias";
    self.config.* = new;
    const config = self.config;

    const theme: Ui.Theme = .init(config.background, config.foreground);
    self.ui.theme = theme;
    if (self.hwnd) |hwnd| {
        const dark: win32.BOOL = if (theme.light) win32.FALSE else win32.TRUE;
        _ = win32.DwmSetWindowAttribute(hwnd, win32.DWMWA_USE_IMMERSIVE_DARK_MODE, &dark, @sizeOf(win32.BOOL));
    }
    self.ui.pane_gap = config.@"pane-gap";
    self.ui.pane_radius = config.@"pane-radius";
    self.ui.fullscreen_gap = config.@"fullscreen-gap";
    self.ui.fullscreen_radius = config.@"fullscreen-radius";
    self.ui.fullscreen_margin = config.@"fullscreen-margin";
    self.ui.fullscreen_padding = config.@"fullscreen-padding";
    self.ui.fullscreen_tabs = config.@"fullscreen-tabs";
    self.ui.pane_margin = config.@"pane-margin";
    self.ui.pane_padding = config.@"pane-padding";
    self.ui.pane_inactive_opacity = config.@"pane-inactive-opacity";
    self.ui.pane_active_border = config.@"pane-active-border";
    self.ui.pane_active_border_color = activeBorderColor(config);
    self.ui.setTabs(config.@"chrome-tabs");
    if (zoom_changed) self.ui.setZoom(self.dpi, config.@"chrome-scale") catch |err| log.err("chrome scale change failed: {}", .{err});
    if (fonts_changed) {
        if (font.Grid.init(self.alloc, self.io, config.@"font-family".items, config.@"font-size", self.dpi, config.@"font-antialias")) |grid| {
            self.grids.setBase(grid);
            if (self.renderer) |*r| r.dropAtlases();
        } else |err| log.err("font change failed: {}", .{err});
    }
    if (antialias_changed) if (self.renderer) |*r| r.setTextAntialias(config.@"font-antialias");
    self.app.configChanged();
    self.layout();
}

fn sameStrings(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

/// The caption buttons, which come as non-client messages.
fn captionHit(ht: win32.WPARAM) Id {
    return switch (ht) {
        win32.HTMINBUTTON => .window(.minimize),
        win32.HTMAXBUTTON => .window(.maximize),
        win32.HTCLOSE => .window(.close),
        else => .none,
    };
}

fn captionClick(self: *Window, part: Id.Part) void {
    const hwnd = self.hwnd.?;
    switch (part) {
        .minimize => _ = win32.ShowWindow(hwnd, win32.SW_MINIMIZE),
        .maximize => _ = win32.ShowWindow(hwnd, if (win32.IsZoomed(hwnd) != 0) win32.SW_RESTORE else win32.SW_MAXIMIZE),
        .close => _ = win32.PostMessageW(hwnd, win32.WM_CLOSE, 0, 0),
        else => {},
    }
}

/// Cover the window's monitor with the client area, the frame gone, or
/// give the window its frame and its place back. The taskbar gets out
/// of the way of a window that covers its monitor.
fn setFullscreen(self: *Window, on: bool) void {
    const hwnd = self.hwnd.?;
    const style: u32 = @truncate(@as(usize, @bitCast(win32.GetWindowLongPtrW(hwnd, win32.GWL_STYLE))));
    if (on and self.windowed == null) {
        var placement: win32.WINDOWPLACEMENT = .{};
        var monitor: win32.MONITORINFO = .{};
        if (win32.GetWindowPlacement(hwnd, &placement) != 0 and
            win32.GetMonitorInfoW(win32.MonitorFromWindow(hwnd, win32.MONITOR_DEFAULTTONEAREST), &monitor) != 0)
        {
            // Set first: WM_NCCALCSIZE comes from inside these calls.
            self.windowed = placement;
            _ = win32.SetWindowLongPtrW(hwnd, win32.GWL_STYLE, @intCast(style & ~win32.WS_OVERLAPPEDWINDOW));
            const m = monitor.rcMonitor;
            _ = win32.SetWindowPos(hwnd, null, m.left, m.top, m.right - m.left, m.bottom - m.top, win32.SWP_NOZORDER | win32.SWP_FRAMECHANGED);
        } else log.warn("going fullscreen failed: the window keeps its frame", .{});
    } else if (!on) if (self.windowed) |placement| {
        self.windowed = null;
        _ = win32.SetWindowLongPtrW(hwnd, win32.GWL_STYLE, @intCast(style | win32.WS_OVERLAPPEDWINDOW));
        _ = win32.SetWindowPlacement(hwnd, &placement);
        _ = win32.SetWindowPos(hwnd, null, 0, 0, 0, 0, win32.SWP_FRAMECHANGED | win32.SWP_NOMOVE | win32.SWP_NOSIZE | win32.SWP_NOZORDER | win32.SWP_NOACTIVATE);
    };
    // The chrome went or came back, whether or not the size changed.
    self.layout();
}

/// The sizing border's thickness: what Windows puts above a maximized
/// window's client area, off screen, and the top resize edge otherwise.
fn frameThickness(hwnd: win32.HWND) i32 {
    const dpi = win32.GetDpiForWindow(hwnd);
    return win32.GetSystemMetricsForDpi(win32.SM_CYFRAME, dpi) + win32.GetSystemMetricsForDpi(win32.SM_CXPADDEDBORDER, dpi);
}

/// WM_NCHITTEST for the client area, which includes the title bar.
fn hitTestFrame(self: *Window, lparam: win32.LPARAM) win32.LRESULT {
    const hwnd = self.hwnd.?;
    var pos: win32.POINT = .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) };
    _ = win32.ScreenToClient(hwnd, &pos);
    // The top resize edge, which the caption took with it.
    const frame = frameThickness(hwnd);
    if (self.windowed == null and win32.IsZoomed(hwnd) == 0 and pos.y < frame) {
        const width: i32 = @intCast(self.clientSize().width);
        if (pos.x < 2 * frame) return win32.HTTOPLEFT;
        if (pos.x >= width - 2 * frame) return win32.HTTOPRIGHT;
        return win32.HTTOP;
    }
    const hit = self.app.hitAt(pos);
    // Fullscreen, a bar of tabs (`fullscreen.tabs`) is no caption: the
    // window stays where it is.
    if (hit.target != .window or self.windowed != null) return win32.HTCLIENT;
    return switch (hit.part) {
        .caption => win32.HTCAPTION,
        // Past the strip's tabs, the bar is the caption still. Between
        // two of them it isn't: there a double click or a right click
        // that misses a tab by a pixel would maximize the window or open
        // its system menu.
        .tab_strip => if (self.app.tabStrip()) |strip| (if (TabStrip.pastTabs(strip, @floatFromInt(pos.x))) win32.HTCAPTION else win32.HTCLIENT) else win32.HTCAPTION,
        .minimize => win32.HTMINBUTTON,
        .maximize => win32.HTMAXBUTTON,
        .close => win32.HTCLOSE,
        else => win32.HTCLIENT,
    };
}

const ClientSize = struct { width: u32, height: u32 };

fn clientSize(self: *const Window) ClientSize {
    var rect: win32.RECT = undefined;
    _ = win32.GetClientRect(self.hwnd.?, &rect);
    return .{
        .width = @intCast(rect.right - rect.left),
        .height = @intCast(rect.bottom - rect.top),
    };
}

/// The size of the terminal area, in pixels.
fn terminalSize(self: *const Window) ClientSize {
    const t = self.frame.terminal;
    return .{ .width = @intFromFloat(t.w), .height = @intFromFloat(t.h) };
}

/// The space around the grid in a pane: the configured padding, in
/// points, as pixels at the current DPI, plus the chrome's inset on every
/// side.
fn paddingPx(self: *const Window) Placement.Padding {
    const x = self.config.@"window-padding-x";
    const y = self.config.@"window-padding-y";
    const inset: u32 = @intFromFloat(self.frame.inset);
    return .{
        .left = x.top_left * self.dpi / 72 + inset,
        .right = x.bottom_right * self.dpi / 72 + inset,
        .top = y.top_left * self.dpi / 72 + inset,
        .bottom = y.bottom_right * self.dpi / 72 + inset,
    };
}

/// Where the terminal area is and what fits in it, for the app: from
/// the UI's frame, the window's font grid, and the DPI.
fn geometry(self: *const Window) App.Geometry {
    const size = self.terminalSize();
    const m = self.grids.base.metrics;
    return .{
        .terminal = .{ .width = size.width, .height = size.height },
        .pane_area = self.ui.paneArea(&self.frame),
        .gap = self.ui.paneGap(),
        .grip = self.ui.paneGrip(),
        .title_height = self.ui.paneTitleHeight(),
        .bar_height = self.ui.paneBarHeight(),
        .inset = @intFromFloat(self.frame.inset),
        .padding = self.paddingPx(),
        .cell = .{ .width = m.cell_width, .height = m.cell_height },
    };
}

fn render(self: *Window) void {
    const r = &(self.renderer orelse return);
    // Drawn once the device is made again; it's still dirty.
    if (r.lost) return;
    const outer = self.rendering;
    self.rendering = true;
    defer self.rendering = outer;
    self.renderFallible(r) catch |err| {
        log.err("render failed: {}", .{err});
        self.checkDevice();
    };
}

/// Something the renderer did failed: if it was because its device is
/// gone, make it again.
fn checkDevice(self: *Window) void {
    const r = &(self.renderer orelse return);
    if (self.device_lost != null or !r.isLost()) return;
    self.device_lost = .{ .at = win32.GetTickCount64() };
    self.recoverDevice();
}

/// Try to make the renderer's device again, and if it can't be yet,
/// try again later. Software (WARP) only after `device_warp_after_ms`,
/// which a GPU still resetting may need. Once it's made, everything
/// made on the old one is made again and the window is redrawn.
fn recoverDevice(self: *Window) void {
    const r = &(self.renderer orelse return);
    const hwnd = self.hwnd orelse return;
    const lost = if (self.device_lost) |*l| l else return;
    lost.tries += 1;
    const waited = win32.GetTickCount64() -| lost.at;
    r.recover(hwnd, waited >= device_warp_after_ms) catch |err| {
        const ms: u32 = if (lost.tries < device_fast_tries) device_retry_ms else device_retry_slow_ms;
        log.warn("making the device again failed (try {d}): {}; again in {d} ms", .{ lost.tries, err, ms });
        _ = win32.SetTimer(hwnd, device_timer_id, ms, null);
        return;
    };
    _ = win32.KillTimer(hwnd, device_timer_id);
    log.info("device recovered generation={d} tries={d} warp={}", .{ r.device_generation, lost.tries, r.warp });
    // A resize that found it lost left the chains at the old size.
    const size = self.clientSize();
    if (size.width > 0 and size.height > 0) {
        r.resize(size.width, size.height) catch |err| log.err("resize failed: {}", .{err});
        self.updateLayout(size);
        self.app.layout(self.geometry());
    }
    self.device_lost = null;
    // Sessions first: the browsers' views get again what they let go.
    self.app.deviceRecovered();
    self.web.deviceRecovered();
    // The loop draws it (app.dirty): drawing here could find the device
    // lost again and come back in.
}

/// The widget tree, as the renderer draws it over the terminal: the app's
/// tree, painted by the UI.
const Overlay = struct {
    ui: *const Ui,
    tree: *const Ui.Tree,

    pub fn paint(self: Overlay, p: *Painter, layer: Ui.Layer) void {
        self.ui.paint(p, self.tree, layer);
    }

    pub fn hasOver(self: Overlay) bool {
        return self.ui.hasOver(self.tree);
    }

    pub fn paintFloat(self: Overlay, p: *Painter, k: usize, part: anytype) void {
        self.ui.paintFloat(p, self.tree, k, part);
    }

    pub fn paintAbove(self: Overlay, p: *Painter) void {
        self.ui.paintAbove(p, self.tree);
    }

    pub fn capture(self: Overlay) ?Ui.Rect {
        return Ui.dragCapture(self.tree);
    }

    /// With the copy a drag asked for, the drag; else the preview's,
    /// the hidden tab's picture beside its row.
    pub fn paintOver(self: Overlay, p: *Painter, img: ?Painter.Image) void {
        if (Ui.dragCapture(self.tree) != null) self.ui.paintDrag(p, self.tree, img) else self.ui.paintPreview(p, self.tree, img);
    }
};

fn renderFallible(self: *Window, r: *Renderer) !void {
    r.waitForFrame();
    const app = &self.app;
    app.dirty = false;
    const stats = self.stats_shown;
    var t: i64 = if (stats) Stats.now() else 0;
    self.frame_panes.clearRetainingCapacity();
    self.preview_panes.clearRetainingCapacity();
    self.frame_fonts.clearRetainingCapacity();
    // With nothing shown, the chrome alone is drawn.
    const tab: ?*Tab = if (app.hasTabs()) app.activeTab() else null;
    // The hidden tab whose row the mouse rests on, drawn in its own area
    // for the picture beside the row.
    const preview: ?*Tab = app.previewTab();
    const preview_placed = app.previewPlaced();
    // The host field, a rename, or a dialog has the keyboard while open.
    const terminal_keys = app.keyboard() == .terminal;
    // One per grid at most, never moved: the panes point at them.
    const npanes = (if (tab != null) app.placed().panes.items.len else 0) + (if (preview_placed) |pp| pp.panes.items.len else 0);
    try self.frame_fonts.ensureTotalCapacity(self.alloc, npanes);
    if (tab) |tb| {
        // Panes without focus show a hollow cursor, as an unfocused
        // window's does.
        const focus = if (app.focused and terminal_keys) tb.focus else null;
        try self.buildPanes(&self.frame_panes, app.placed().panes.items, focus, app.blink_visible, &t);
    }
    if (preview_placed) |pp| try self.buildPanes(&self.preview_panes, pp.panes.items, null, false, &t);
    self.placeBrowsers();
    self.armIdle();
    // A recording takes this frame if its pane is shown and its time
    // between frames has passed; else the timer draws one when it has.
    var record: ?Renderer.Frame.Record = null;
    if (app.recording) |rec| if (tab != null) for (app.placed().panes.items, self.frame_panes.items) |p, drawn| {
        if (p.session.id != rec.session or rec.stopped) continue;
        const at = Recorder.now();
        if (rec.due(at)) {
            var alone = drawn;
            alone.frame = drawn.viewport.inset(-1, -1);
            record = .{ .pane = alone, .region = drawn.viewport, .sink = rec, .at = at };
        } else self.armRecord(rec.wait(at));
        break;
    };
    // Where each float's panes start: they're placed after the tab's.
    var floats: [App.max_floats]usize = undefined;
    var nfloats: usize = 0;
    if (tab != null) for (app.placed().floats.items) |f| {
        floats[nfloats] = f.panes;
        nfloats += 1;
    };
    var shadows: [2]Renderer.BoxStyle.Shadow = undefined;
    try r.draw(self.alloc, .{
        .panes = self.frame_panes.items,
        .floats = floats[0..nfloats],
        // The chrome's ground, around and between the panes.
        .background = self.ui.theme.ground,
        .box = self.paneBox(&shadows),
        .preview = if (preview) |pt| .{ .panes = self.preview_panes.items, .region = app.tabArea(pt) } else null,
        .record = record,
    }, Overlay{ .ui = &self.ui, .tree = app.view() });
    // A frame the recording had no room for is asked for again.
    if (record) |taken| if (taken.sink.retry) self.armRecord(taken.sink.wait(Recorder.now()));
    // More frames may come for what's drawn, the preview's panes too.
    for (app.placed().panes.items) |p| p.session.drawn();
    if (preview_placed) |pp| for (pp.panes.items) |p| p.session.drawn();
    if (stats) {
        _ = self.stats.lap(.draw, t);
        self.stats.frames += 1;
    }
}

/// What the renderer draws for `panes`, appended to `into`: each
/// terminal's cells, built from the frames that came since the last
/// draw, and a browser's box, blank under its stand-in. `focus` is the
/// pane that shows a solid cursor, if any.
fn buildPanes(self: *Window, into: *std.ArrayList(Renderer.Pane), panes: []const Placement.Pane, focus: ?*const Session, blink_visible: bool, t: *i64) !void {
    const stats = self.stats_shown;
    for (panes) |p| {
        const s = p.session;
        const term = s.term() orelse {
            self.blank.cells.default_bg = self.config.background;
            try into.append(self.alloc, .{
                .fonts = self.fontsOf(&self.grids.base),
                .cells = &self.blank.cells,
                .images = &self.blank.images,
                .textures = &self.blank.textures,
                .frame = p.frame,
                .viewport = .{},
                .grid_offset = .{ 0, 0 },
            });
            continue;
        };
        s.applyFrames();
        if (stats) t.* = self.stats.lap(.update, t.*);
        const grid = self.grids.get(p.size_pt);
        // A recorded pane's cursor doesn't blink: each blink would be a
        // frame, for as long as nothing else happens.
        const steady = if (self.app.recording) |rec| rec.session == s.id else false;
        try term.cells.build(self.alloc, &term.screen, grid, .{
            .focused = s == focus,
            .blink_visible = blink_visible or steady,
        }, .{
            .cursor_color = self.config.@"cursor-color",
            .cursor_text = self.config.@"cursor-text",
            .selection_background = self.config.@"selection-background",
            .selection_foreground = self.config.@"selection-foreground",
            .search_match = self.config.@"search-match",
        });
        if (stats) t.* = self.stats.lap(.build, t.*);
        try into.append(self.alloc, .{
            .fonts = self.fontsOf(grid),
            .cells = &term.cells,
            .images = &term.images,
            .textures = &term.textures,
            .frame = p.frame,
            .viewport = p.rect,
            .grid_offset = .{ @floatFromInt(p.pad.left), @floatFromInt(p.pad.top) },
        });
    }
}

/// What the renderer draws `grid`'s panes with, in `frame_fonts`, which
/// has room for it.
fn fontsOf(self: *Window, grid: *const font.Grid) *const Renderer.Fonts {
    for (self.frame_fonts.items) |*f| if (f.id == grid.id) return f;
    self.frame_fonts.appendAssumeCapacity(.of(grid));
    return &self.frame_fonts.items[self.frame_fonts.items.len - 1];
}

/// Show the shown browser panes' pages where they're placed, over their
/// boxes inside the border, dimmed as a terminal without focus is; the
/// others' are hidden. The shown tab's pages go under the floats and a
/// float's over them (the renderer's layers). A float's page another
/// float covers is hidden, since its browser draws over that float's
/// layer too: a picture of it stands in (`App.pageCovered`).
fn placeBrowsers(self: *Window) void {
    const app = &self.app;
    self.web.beginPlacing();
    defer self.web.endPlacing();
    if (!app.hasTabs()) return;
    const tab = app.activeTab();
    const several = app.placed().panes.items.len > 1;
    const border = self.ui.pageInset();
    for (app.placed().panes.items) |p| {
        if (p.session.content != .browser) continue;
        const covered = app.pageCovered(p);
        if (covered != self.web.capturing(p.session)) self.web.capture(p.session, covered);
        if (covered) continue;
        self.web.show(p.session, .{
            .bounds = Web.pageBounds(p.rect, border),
            .radius = @max(0, self.frame.corner - border),
            .opacity = if (several and p.session != tab.focus) self.ui.pane_inactive_opacity else 1,
            .layer = if (p.tab.float != null) .float else .ground,
        });
    }
}

/// Draw again in `ms`, for a recording, unless that's already set.
fn armRecord(self: *Window, ms: u32) void {
    const hwnd = self.hwnd orelse return;
    if (self.record_armed) return;
    // USER_TIMER_MINIMUM is 10 ms.
    self.record_armed = win32.SetTimer(hwnd, record_timer_id, @max(10, ms), null) != 0;
}

/// Start recording terminal pane `s`, shown, to a new file in the
/// configured directory: the picture is its viewport, as it is now.
/// Null if it can't be, which is logged.
fn startRecording(self: *Window, s: *Session, format: binding.RecordFormat) ?*Recorder {
    const hwnd = self.hwnd orelse return null;
    const r = &(self.renderer orelse return null);
    const config = self.config;
    const box = for (self.app.placed().panes.items) |p| {
        if (p.session == s) break Renderer.pixelBox(p.rect, r.width, r.height) orelse return null;
    } else return null;
    const file = Recorder.openFile(self.alloc, config.@"record-dir", format) catch return null;
    defer self.alloc.free(file.path);
    // An MP4's encoder writes the file itself, over the one that took
    // the name.
    if (format == .mp4) _ = win32.CloseHandle(file.handle);
    const bg = s.background();
    const rec = Recorder.create(.{
        .alloc = self.alloc,
        .format = format,
        .file = if (format == .mp4) null else file.handle,
        .path = file.path,
        .session = s.id,
        .width = box.right - box.left,
        .height = box.bottom - box.top,
        .background = .{ bg.b, bg.g, bg.r, 255 },
        .opts = .{
            .fps = config.@"record-fps",
            .idle_ms = config.@"record-idle" *| 1000,
            .limit_ms = config.@"record-limit" *| 1000,
            .quality = config.@"record-quality",
            .bitrate = (config.@"record-bitrate" orelse 0) * 1000,
        },
        .hwnd = hwnd,
        .now = Recorder.now(),
        .freq = Recorder.frequency(),
    }) catch |err| {
        log.warn("recording failed to start: {}", .{err});
        if (format != .mp4) _ = win32.CloseHandle(file.handle);
        _ = win32.DeleteFileW(file.path);
        return null;
    };
    log.info("recording pane {d} to {f}", .{ s.id, std.unicode.fmtUtf16Le(file.path) });
    return rec;
}

/// Stop recording into `rec`, after a last frame of its pane as it is
/// now, if it's shown: a change drawn since the last frame taken, too
/// soon after it, is in no frame yet. Not from inside a draw (the view
/// finding its pane gone), where there's no pane to take.
fn finishRecording(self: *Window, rec: *Recorder) void {
    if (!self.rendering and !rec.stopped) {
        rec.last = true;
        self.app.markDirty();
        self.render();
    }
    rec.stop(Recorder.now());
}

/// `browser.idle`, in ms.
fn idleMs(self: *const Window) u64 {
    return @as(u64, self.config.@"browser-idle") * 1000;
}

/// Wake when the next hidden browser has been hidden `browser.idle`.
fn armIdle(self: *Window) void {
    const hwnd = self.hwnd orelse return;
    // Called every frame, so the timer is only killed when it's set.
    const left = self.web.nextIdle(win32.GetTickCount64(), self.idleMs()) orelse {
        if (self.idle_armed) _ = win32.KillTimer(hwnd, idle_timer_id);
        self.idle_armed = false;
        return;
    };
    // USER_TIMER_MINIMUM is 10 ms.
    self.idle_armed = win32.SetTimer(hwnd, idle_timer_id, @intCast(@max(10, @min(left, std.math.maxInt(u31)))), null) != 0;
}

/// Keep the keyboard focus where the app says the keys go: in the
/// focused browser pane's page, or on the window. Left alone while
/// another program has it.
fn syncKeyFocus(self: *Window) void {
    if (self.syncing_focus) return;
    const hwnd = self.hwnd orelse return;
    const focus = win32.GetFocus() orelse return;
    self.syncing_focus = true;
    defer self.syncing_focus = false;
    const in_popup = self.popup(focus);
    if (!in_popup) self.web_popup = null;
    switch (self.app.keyboard()) {
        .browser => |s| {
            // Its find bar keeps the keys, until a press in the page.
            if (in_popup and self.web_popup == s) return;
            self.web.focus(s, focus == hwnd);
        },
        else => {
            self.web.dropFocusAsks();
            if (focus != hwnd and self.ours(focus)) _ = win32.SetFocus(hwnd);
        },
    }
}

/// Whether `other` is the window, one of its children (a browser's,
/// which takes the keys for a page), or a window it owns (a browser's,
/// which takes them for its find bar).
fn ours(self: *const Window, other: ?win32.HWND) bool {
    const hwnd = self.hwnd orelse return false;
    const w = other orelse return false;
    return win32.GetAncestor(w, win32.GA_ROOTOWNER) == hwnd;
}

/// Whether `other` is a window the window owns, and shown: one hidden
/// with the focus is a find bar that closed.
fn popup(self: *const Window, other: ?win32.HWND) bool {
    const hwnd = self.hwnd orelse return false;
    const w = other orelse return false;
    return w != hwnd and win32.IsChild(hwnd, w) == 0 and self.ours(w) and win32.IsWindowVisible(w) != 0;
}

/// A message went to another window of the thread, a browser's: the
/// one way to hear that its find bar closed, which leaves the focus
/// behind.
pub fn otherMessage(self: *Window) void {
    if (self.renderer != null) self.syncKeyFocus();
}

/// What browsers tell the window.
fn webEvents(self: *Window) Web.Events {
    return .{
        .ctx = self,
        .changed = webChanged,
        .focus = webFocus,
        .tab_out = webTabOut,
        .key = webKey,
        .cursor = webCursor,
        .host = webHost,
        .redraw = webRedraw,
        .new_window = webNewWindow,
        .permission = webPermission,
    };
}

fn webNewWindow(ctx: *anyopaque, s: *Session, url: []const u16) bool {
    return fromCtx(ctx).app.browserNewWindow(s, url);
}

fn webPermission(ctx: *anyopaque, s: *Session, site: []const u16, what: []const u8) bool {
    const self = fromCtx(ctx);
    const asked = self.app.askPermission(s, site, what);
    // The dialog takes the keys from the page.
    self.syncKeyFocus();
    return asked;
}

fn webHost(ctx: *anyopaque, id: u32) ?Web.Host {
    return fromCtx(ctx).app.browserHost(id);
}

fn webRedraw(ctx: *anyopaque) void {
    fromCtx(ctx).app.markDirty();
}

fn webChanged(ctx: *anyopaque, s: *Session) void {
    const self = fromCtx(ctx);
    self.app.browserChanged(s);
    self.syncKeyFocus();
}

fn webFocus(ctx: *anyopaque, s: *Session, got: bool) void {
    const self = fromCtx(ctx);
    if (got) {
        _ = self.app.update(.{ .focus = true });
    } else if (self.popup(win32.GetFocus())) {
        self.web_popup = s;
    } else if (!self.ours(win32.GetFocus())) {
        // To another program's window, not back to ours.
        _ = self.app.update(.{ .focus = false });
    }
    self.app.browserFocused(s, got);
    self.syncKeyFocus();
}

fn webTabOut(ctx: *anyopaque, s: *Session, next: bool) void {
    const self = fromCtx(ctx);
    self.app.browserTabOut(s, next);
    self.syncKeyFocus();
}

fn webKey(ctx: *anyopaque, msg: u32, wparam: win32.WPARAM, lparam: win32.LPARAM) bool {
    const self = fromCtx(ctx);
    const taken = self.app.acceleratorKey(.{ .msg = msg, .wparam = wparam, .lparam = lparam });
    self.syncKeyFocus();
    return taken;
}

/// A page's cursor changed under a still mouse: show it.
fn webCursor(ctx: *anyopaque) void {
    const self = fromCtx(ctx);
    const hwnd = self.hwnd orelse return;
    if (self.app.web_hover == null) return;
    var pos: win32.POINT = undefined;
    _ = win32.GetCursorPos(&pos);
    _ = win32.ScreenToClient(hwnd, &pos);
    _ = win32.SetCursor(cursorHandle(self.app.cursor(pos)));
}

/// How the renderer draws each pane: rounded as the chrome's corners,
/// with a hairline border and the UI's two shadows, which `shadows`
/// holds.
fn paneBox(self: *const Window, shadows: *[2]Renderer.BoxStyle.Shadow) Renderer.BoxStyle {
    const c = &self.ui;
    for (shadows, c.shadows()) |*out, s| out.* = .{ .color = s.color, .sigma = s.sigma, .offset = s.offset };
    return .{
        .radius = self.frame.corner,
        .border_width = c.stroke(),
        .border = c.theme.pane_border,
        .shadows = shadows,
    };
}

/// Start counting frames for the sidebar's stats, reported once a second.
fn startStats(self: *Window) void {
    self.stats = .init();
    _ = win32.SetTimer(self.hwnd.?, stats_timer_id, 1000, null);
}

/// Show the frame stats, or stop showing them.
fn toggleStats(self: *Window) void {
    self.stats_shown = !self.stats_shown;
    if (self.stats_shown) {
        self.startStats();
    } else {
        _ = win32.KillTimer(self.hwnd.?, stats_timer_id);
        self.stats_len = 0;
    }
    self.app.markDirty();
}

/// Take the last second's stats for the sidebar to show.
fn showStats(self: *Window) void {
    var utf8: [max_stats_len]u8 = undefined;
    const text = self.stats.report(&utf8);
    self.stats_len = std.unicode.utf8ToUtf16Le(&self.stats_text, text) catch 0;
    self.app.markDirty();
}

fn updateLayout(self: *Window, size: ClientSize) void {
    self.frame = self.ui.frame(@floatFromInt(size.width), @floatFromInt(size.height));
}

/// Fit the swap chain, the chrome, and every pane's grid to the client
/// area and redraw.
fn layout(self: *Window) void {
    const r = &(self.renderer orelse return);
    const size = self.clientSize();
    if (size.width == 0 or size.height == 0) return;

    r.resize(size.width, size.height) catch |err| {
        log.err("resize failed: {}", .{err});
        self.checkDevice();
        return;
    };
    self.updateLayout(size);
    self.app.layout(self.geometry());

    // Render synchronously so live resize doesn't show stale frames.
    self.render();
}

/// The app's way to Win32: this window.
fn shell(self: *Window) App.Shell {
    return .{ .ctx = self, .vt = &shell_vtable };
}

const shell_vtable: App.Shell.VTable = .{
    .captureMouse = shellCaptureMouse,
    .releaseMouse = shellReleaseMouse,
    .setTimer = shellSetTimer,
    .killTimer = shellKillTimer,
    .postClose = shellPostClose,
    .setTitle = shellSetTitle,
    .caption = shellCaption,
    .maximized = shellMaximized,
    .setFullscreen = shellSetFullscreen,
    .tickCount = shellTickCount,
    .keyDown = shellKeyDown,
    .mods = shellMods,
    .dragThreshold = shellDragThreshold,
    .hoverTime = shellHoverTime,
    .doubleClick = shellDoubleClick,
    .caretBlinkTime = shellCaretBlinkTime,
    .dropPendingChars = shellDropPendingChars,
    .clipboardHasText = shellClipboardHasText,
    .clipboardGet = shellClipboardGet,
    .clipboardSet = shellClipboardSet,
    .clipboardSetFile = shellClipboardSetFile,
    .startRecording = shellStartRecording,
    .finishRecording = shellFinishRecording,
    .frameInterval = shellFrameInterval,
    .fontSize = shellFontSize,
    .setFontSize = shellSetFontSize,
    .cellFor = shellCellFor,
    .keepFonts = shellKeepFonts,
    .relayout = shellRelayout,
    .reloadConfig = shellReloadConfig,
    .stats = shellStats,
    .statsShown = shellStatsShown,
    .toggleStats = shellToggleStats,
    .webMouse = shellWebMouse,
    .webGo = shellWebGo,
    .webFollow = shellWebFollow,
    .webHost = shellWebHost,
    .webRetry = shellWebRetry,
    .webCapture = shellWebCapture,
    .webAnswer = shellWebAnswer,
};

fn fromCtx(ctx: *anyopaque) *Window {
    return @ptrCast(@alignCast(ctx));
}

fn timerId(timer: App.Timer) usize {
    return switch (timer) {
        .blink => blink_timer_id,
        .spinner => spinner_timer_id,
        .tip => tip_timer_id,
        .repeat => repeat_timer_id,
        .find => find_timer_id,
        .record_limit => record_limit_timer_id,
    };
}

fn shellCaptureMouse(ctx: *anyopaque) void {
    _ = win32.SetCapture(fromCtx(ctx).hwnd.?);
}

fn shellReleaseMouse(_: *anyopaque) void {
    _ = win32.ReleaseCapture();
}

fn shellSetTimer(ctx: *anyopaque, timer: App.Timer, ms: u32) void {
    _ = win32.SetTimer(fromCtx(ctx).hwnd, timerId(timer), ms, null);
}

fn shellKillTimer(ctx: *anyopaque, timer: App.Timer) void {
    _ = win32.KillTimer(fromCtx(ctx).hwnd, timerId(timer));
}

fn shellPostClose(ctx: *anyopaque) void {
    _ = win32.PostMessageW(fromCtx(ctx).hwnd, win32.WM_CLOSE, 0, 0);
}

fn shellSetTitle(ctx: *anyopaque, title: [:0]const u16) void {
    // A browser's setup can fail after the window has gone.
    const hwnd = fromCtx(ctx).hwnd orelse return;
    _ = win32.SetWindowTextW(hwnd, title);
}

fn shellCaption(ctx: *anyopaque, part: Id.Part) void {
    fromCtx(ctx).captionClick(part);
}

fn shellMaximized(ctx: *anyopaque) bool {
    return win32.IsZoomed(fromCtx(ctx).hwnd.?) != 0;
}

fn shellSetFullscreen(ctx: *anyopaque, on: bool) void {
    fromCtx(ctx).setFullscreen(on);
}

fn shellTickCount(_: *anyopaque) u64 {
    return win32.GetTickCount64();
}

fn shellKeyDown(_: *anyopaque, vk: i32) bool {
    return win32.GetKeyState(vk) < 0;
}

fn shellMods(_: *anyopaque) input.Mods {
    return input.currentMods();
}

fn shellDragThreshold(ctx: *anyopaque) [2]i32 {
    const dpi = fromCtx(ctx).dpi;
    return .{ win32.GetSystemMetricsForDpi(win32.SM_CXDRAG, dpi), win32.GetSystemMetricsForDpi(win32.SM_CYDRAG, dpi) };
}

fn shellHoverTime(_: *anyopaque) u32 {
    var ms: u32 = 400;
    _ = win32.SystemParametersInfoW(win32.SPI_GETMOUSEHOVERTIME, 0, &ms, 0);
    return ms;
}

fn shellDoubleClick(ctx: *anyopaque) App.DoubleClick {
    const dpi = fromCtx(ctx).dpi;
    return .{
        .ms = win32.GetDoubleClickTime(),
        .size = .{ win32.GetSystemMetricsForDpi(win32.SM_CXDOUBLECLK, dpi), win32.GetSystemMetricsForDpi(win32.SM_CYDOUBLECLK, dpi) },
    };
}

fn shellCaretBlinkTime(_: *anyopaque) ?u32 {
    const ms = win32.GetCaretBlinkTime();
    return if (ms == 0 or ms == win32.INFINITE) null else ms;
}

/// Drop the text TranslateMessage posted for the key being handled.
fn shellDropPendingChars(ctx: *anyopaque) void {
    var m: win32.MSG = undefined;
    while (win32.PeekMessageW(&m, fromCtx(ctx).hwnd, win32.WM_CHAR, win32.WM_DEADCHAR, win32.PM_REMOVE) != 0) {}
}

fn shellClipboardHasText(_: *anyopaque) bool {
    return clipboard.hasText();
}

fn shellClipboardGet(ctx: *anyopaque, alloc: Allocator) anyerror!?[]u8 {
    return clipboard.get(alloc, fromCtx(ctx).hwnd);
}

fn shellClipboardSet(ctx: *anyopaque, text: []const u8) anyerror!void {
    return clipboard.set(fromCtx(ctx).hwnd.?, text);
}

fn shellClipboardSetFile(ctx: *anyopaque, path: [:0]const u16) anyerror!void {
    return clipboard.setFile(fromCtx(ctx).hwnd orelse return error.NoWindow, path);
}

fn shellStartRecording(ctx: *anyopaque, s: *Session, format: binding.RecordFormat) ?*Recorder {
    return fromCtx(ctx).startRecording(s, format);
}

fn shellFinishRecording(ctx: *anyopaque, rec: *Recorder) void {
    fromCtx(ctx).finishRecording(rec);
}

/// The least time between a pane's frames to ask squish for, in
/// microseconds: the display's refresh period.
fn shellFrameInterval(ctx: *anyopaque) u32 {
    const r = &(fromCtx(ctx).renderer orelse return 0);
    return std.math.cast(u32, @divTrunc(r.refresh_period, 10)) orelse 0;
}

fn shellFontSize(ctx: *anyopaque) f32 {
    return fromCtx(ctx).grids.base.size_pt;
}

fn shellSetFontSize(ctx: *anyopaque, size_pt: f32) void {
    fromCtx(ctx).setFontSize(size_pt);
}

fn shellCellFor(ctx: *anyopaque, size_pt: f32) Session.CellSize {
    const m = fromCtx(ctx).grids.get(size_pt).metrics;
    return .{ .width = m.cell_width, .height = m.cell_height };
}

fn shellKeepFonts(ctx: *anyopaque, sizes: []const f32) void {
    fromCtx(ctx).grids.retain(sizes);
}

fn shellRelayout(ctx: *anyopaque) void {
    fromCtx(ctx).layout();
}

fn shellReloadConfig(ctx: *anyopaque, settings: []const u8) void {
    fromCtx(ctx).reloadConfig(settings);
}

fn shellStats(ctx: *anyopaque) []const u16 {
    const self = fromCtx(ctx);
    return self.stats_text[0..self.stats_len];
}

fn shellStatsShown(ctx: *anyopaque) bool {
    return fromCtx(ctx).stats_shown;
}

fn shellToggleStats(ctx: *anyopaque) void {
    fromCtx(ctx).toggleStats();
}

fn shellWebMouse(ctx: *anyopaque, s: *Session, msg: u32, wparam: win32.WPARAM, pos: win32.POINT) void {
    const self = fromCtx(ctx);
    self.web.mouse(s, msg, wparam, pos);
    // A press in the page takes the keys back from its find bar.
    switch (msg) {
        win32.WM_LBUTTONDOWN, win32.WM_RBUTTONDOWN, win32.WM_MBUTTONDOWN => self.web_popup = null,
        else => {},
    }
}

fn shellWebGo(ctx: *anyopaque, s: *Session, nav: App.Nav) void {
    fromCtx(ctx).web.go(s, nav);
}

fn shellWebFollow(ctx: *anyopaque, s: *Session) void {
    fromCtx(ctx).web.follow(s);
}

fn shellWebHost(ctx: *anyopaque, host: u32) void {
    fromCtx(ctx).web.hostChanged(host);
}

fn shellWebRetry(ctx: *anyopaque, s: *Session) void {
    fromCtx(ctx).web.retry(s);
}

fn shellWebCapture(ctx: *anyopaque, s: *Session, on: bool) void {
    fromCtx(ctx).web.capture(s, on);
}

fn shellWebAnswer(ctx: *anyopaque, s: *Session, answer: Web.Answer) void {
    const self = fromCtx(ctx);
    self.web.answer(s, answer);
    self.syncKeyFocus();
}

fn registerClass(instance: ?win32.HINSTANCE) !void {
    const Static = struct {
        var registered = false;
    };
    if (Static.registered) return;

    const wc: win32.WNDCLASSEXW = .{
        // A second click within the system's time and distance arrives
        // as a WM_*BUTTONDBLCLK instead of a WM_*BUTTONDOWN.
        .style = win32.CS_DBLCLKS,
        .lpfnWndProc = wndProc,
        .hInstance = instance,
        // Windows picks the small icon from the same resource.
        .hIcon = win32.LoadIconW(instance, icon_id),
        .hCursor = win32.LoadCursorW(null, win32.IDC_ARROW),
        .lpszClassName = class_name,
    };
    if (win32.RegisterClassExW(&wc) == 0) return win32.lastError("RegisterClassExW");
    Static.registered = true;
}

/// The system cursor for a shape the child set with OSC 22.
fn mouseCursor(shape: ghostty_vt.MouseShape) usize {
    return switch (shape) {
        .text, .vertical_text => win32.IDC_IBEAM,
        .pointer, .alias, .copy, .grab, .grabbing => win32.IDC_HAND,
        .help, .context_menu => win32.IDC_HELP,
        .progress => win32.IDC_APPSTARTING,
        .wait => win32.IDC_WAIT,
        .cell, .crosshair => win32.IDC_CROSS,
        .move, .all_scroll => win32.IDC_SIZEALL,
        .no_drop, .not_allowed => win32.IDC_NO,
        .col_resize, .e_resize, .w_resize, .ew_resize => win32.IDC_SIZEWE,
        .row_resize, .n_resize, .s_resize, .ns_resize => win32.IDC_SIZENS,
        .ne_resize, .sw_resize, .nesw_resize => win32.IDC_SIZENESW,
        .nw_resize, .se_resize, .nwse_resize => win32.IDC_SIZENWSE,
        .default, .zoom_in, .zoom_out => win32.IDC_ARROW,
    };
}

/// The cursor for what the app wants at a point: a page's own, or the
/// system's.
fn cursorHandle(cursor: App.Cursor) ?win32.HCURSOR {
    const id: usize = switch (cursor) {
        .arrow => win32.IDC_ARROW,
        .ibeam => win32.IDC_IBEAM,
        .size_we => win32.IDC_SIZEWE,
        .size_ns => win32.IDC_SIZENS,
        .size_all => win32.IDC_SIZEALL,
        .size_nwse => win32.IDC_SIZENWSE,
        .size_nesw => win32.IDC_SIZENESW,
        .shape => |shape| mouseCursor(shape),
        .handle => |h| return h,
    };
    return win32.LoadCursorW(null, id);
}

/// A key message, as the app takes it.
fn keyMsg(msg: u32, wparam: win32.WPARAM, lparam: win32.LPARAM) App.Msg {
    return .{ .key = .{ .msg = msg, .wparam = wparam, .lparam = lparam } };
}

/// What the app's answer means for the window procedure.
fn result(hwnd: win32.HWND, msg: u32, wparam: win32.WPARAM, lparam: win32.LPARAM, r: App.Result) win32.LRESULT {
    return switch (r) {
        .handled => 0,
        .default => win32.DefWindowProcW(hwnd, msg, wparam, lparam),
    };
}

fn wndProc(hwnd: win32.HWND, msg: u32, wparam: win32.WPARAM, lparam: win32.LPARAM) callconv(.winapi) win32.LRESULT {
    const r = handle(hwnd, msg, wparam, lparam);
    // Whatever the message changed, the keys go where the app now says.
    const ptr = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
    if (ptr != 0) {
        const self: *Window = @ptrFromInt(@as(usize, @bitCast(ptr)));
        if (self.renderer != null) self.syncKeyFocus();
    }
    return r;
}

fn handle(hwnd: win32.HWND, msg: u32, wparam: win32.WPARAM, lparam: win32.LPARAM) win32.LRESULT {
    if (msg == win32.WM_NCCREATE) {
        const cs: *const win32.CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(lparam)));
        const self: *Window = @ptrCast(@alignCast(cs.lpCreateParams.?));
        self.hwnd = hwnd;
        _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, @bitCast(@intFromPtr(self)));
        return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
    }

    const ptr = win32.GetWindowLongPtrW(hwnd, win32.GWLP_USERDATA);
    if (ptr == 0) return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
    const self: *Window = @ptrFromInt(@as(usize, @bitCast(ptr)));

    // Only the frame is ours to handle until the renderer is up.
    if (self.renderer == null and msg != win32.WM_NCCALCSIZE)
        return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
    const app = &self.app;

    switch (msg) {
        // Take the caption's space for the client area, keeping the
        // other borders. A maximized window hangs its borders off
        // screen, so its client area starts below the top one. A
        // fullscreen one has no borders: all of it is the client area.
        win32.WM_NCCALCSIZE => {
            if (wparam == 0) return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
            const params: *win32.NCCALCSIZE_PARAMS = @ptrFromInt(@as(usize, @bitCast(lparam)));
            const top = params.rgrc[0].top;
            const result_ = win32.DefWindowProcW(hwnd, msg, wparam, lparam);
            if (result_ != 0) return result_;
            params.rgrc[0].top = top;
            if (self.windowed == null and win32.IsZoomed(hwnd) != 0) params.rgrc[0].top += frameThickness(hwnd);
            return 0;
        },

        win32.WM_NCHITTEST => {
            const hit = win32.DefWindowProcW(hwnd, msg, wparam, lparam);
            if (hit != win32.HTCLIENT) return hit;
            return self.hitTestFrame(lparam);
        },

        // The caption buttons are drawn and pressed by us; anything else
        // in the non-client area (moving, sizing) is Windows'.
        win32.WM_NCMOUSEMOVE => {
            if (!self.tracking_nc_mouse) {
                var tme: win32.TRACKMOUSEEVENT = .{ .dwFlags = win32.TME_LEAVE | win32.TME_NONCLIENT, .hwndTrack = hwnd };
                self.tracking_nc_mouse = win32.TrackMouseEvent(&tme) != 0;
            }
            _ = app.update(.{ .caption = .{ .hit = captionHit(wparam), .event = .hover } });
            return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
        },

        win32.WM_NCMOUSELEAVE => {
            self.tracking_nc_mouse = false;
            _ = app.update(.caption_leave);
            return 0;
        },

        win32.WM_NCLBUTTONDOWN, win32.WM_NCLBUTTONDBLCLK => {
            const hit = captionHit(wparam);
            if (hit.target == .none) return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
            _ = app.update(.{ .caption = .{ .hit = hit, .event = .down } });
            return 0;
        },

        win32.WM_NCLBUTTONUP => {
            const hit = captionHit(wparam);
            _ = app.update(.{ .caption = .{ .hit = hit, .event = .up } });
            if (hit.target == .none) return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
            return 0;
        },

        win32.WM_SIZE => {
            if (wparam != win32.SIZE_MINIMIZED) self.layout();
            return 0;
        },

        win32.WM_PAINT => {
            self.render();
            _ = win32.ValidateRect(hwnd, null);
            return 0;
        },

        // The swap chain covers the whole client area.
        win32.WM_ERASEBKGND => return 1,

        win32.WM_ENTERSIZEMOVE => {
            _ = win32.SetTimer(hwnd, sizemove_timer_id, 16, null);
            return 0;
        },

        win32.WM_EXITSIZEMOVE => {
            _ = win32.KillTimer(hwnd, sizemove_timer_id);
            // The window may now be on a display with another refresh rate.
            if (self.renderer) |*r| r.updateRefreshRate();
            return 0;
        },

        win32.WM_DISPLAYCHANGE => {
            const r = &self.renderer.?;
            r.updateRefreshRate();
            // A display that went may have taken its GPU, with nothing
            // drawing to find out; and one that came may bring a GPU
            // for a window on software.
            if (self.device_lost == null) {
                if (r.isLost()) {
                    self.checkDevice();
                } else if (r.warp) {
                    log.info("displays changed: trying for a hardware device", .{});
                    self.device_lost = .{ .at = win32.GetTickCount64() -| device_warp_after_ms };
                    self.recoverDevice();
                }
            }
            return 0;
        },

        win32.WM_TIMER => {
            switch (wparam) {
                stats_timer_id => self.showStats(),
                blink_timer_id => _ = app.update(.{ .tick = .blink }),
                spinner_timer_id => _ = app.update(.{ .tick = .spinner }),
                tip_timer_id => _ = app.update(.{ .tick = .tip }),
                repeat_timer_id => _ = app.update(.{ .tick = .repeat }),
                find_timer_id => _ = app.update(.{ .tick = .find }),
                record_limit_timer_id => _ = app.update(.{ .tick = .record_limit }),
                record_timer_id => {
                    _ = win32.KillTimer(hwnd, record_timer_id);
                    self.record_armed = false;
                    if (app.recording != null) app.markDirty();
                },
                idle_timer_id => {
                    self.web.closeIdle(win32.GetTickCount64(), self.idleMs());
                    self.armIdle();
                },
                sizemove_timer_id => {
                    if (win32.WaitForSingleObject(self.output_event, 0) == win32.WAIT_OBJECT_0) self.outputArrived();
                    if (app.dirty) self.render();
                },
                device_timer_id => self.recoverDevice(),
                else => {},
            }
            return 0;
        },

        win32.WM_SETFOCUS => {
            _ = app.update(.{ .focus = true });
            return 0;
        },

        // Focus going to a page's browser stays the window's.
        win32.WM_KILLFOCUS => {
            const to: ?win32.HWND = @ptrFromInt(wparam);
            if (!self.ours(to)) _ = app.update(.{ .focus = false });
            return 0;
        },

        WM_APP_CHILD_EXITED => {
            _ = app.update(.{ .session = .{ .id = @intCast(wparam), .what = .exited } });
            return 0;
        },

        WM_APP_DAEMON => {
            _ = app.update(.daemon_posted);
            return 0;
        },

        WM_APP_TITLE_CHANGED => {
            _ = app.update(.{ .session = .{ .id = @intCast(wparam), .what = .title } });
            return 0;
        },

        WM_APP_CLIPBOARD_WRITE => {
            _ = app.update(.{ .session = .{ .id = @intCast(wparam), .what = .clipboard } });
            return 0;
        },

        WM_APP_RELINKED => {
            _ = app.update(.{ .session = .{ .id = @intCast(wparam), .what = .relinked } });
            return 0;
        },

        WM_APP_RECORD_DONE => {
            _ = app.update(.record_done);
            return 0;
        },

        // Debug builds only: the renderer ignores them in others.
        WM_APP_DEBUG_LOSE_DEVICE => {
            self.renderer.?.loseDevice();
            self.checkDevice();
            return 0;
        },

        WM_APP_DEBUG_FAIL_OVERLAY_RESIZE => {
            self.renderer.?.failOverlayResize();
            return 0;
        },

        win32.WM_KEYDOWN, win32.WM_KEYUP, win32.WM_SYSKEYDOWN, win32.WM_SYSKEYUP => {
            return result(hwnd, msg, wparam, lparam, app.update(keyMsg(msg, wparam, lparam)));
        },

        win32.WM_CHAR, win32.WM_SYSCHAR => {
            _ = app.update(.{ .char = .{ .unit = @truncate(wparam), .sys = msg == win32.WM_SYSCHAR } });
            return 0;
        },

        win32.WM_DEADCHAR, win32.WM_SYSDEADCHAR => return 0,

        win32.WM_MOUSEMOVE,
        win32.WM_LBUTTONDOWN,
        win32.WM_LBUTTONUP,
        win32.WM_LBUTTONDBLCLK,
        win32.WM_RBUTTONDOWN,
        win32.WM_RBUTTONDBLCLK,
        win32.WM_MBUTTONDOWN,
        win32.WM_MBUTTONUP,
        win32.WM_MBUTTONDBLCLK,
        => {
            self.mouseInput(msg, wparam, lparam);
            return 0;
        },

        // A right click opens a context menu as it comes up, as
        // DefWindowProc's WM_CONTEXTMENU would.
        win32.WM_RBUTTONUP => {
            self.mouseInput(msg, wparam, lparam);
            _ = app.update(.{ .context_menu = .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) } });
            return 0;
        },

        // These alone return TRUE when handled.
        win32.WM_XBUTTONDOWN, win32.WM_XBUTTONUP, win32.WM_XBUTTONDBLCLK => {
            self.mouseInput(msg, wparam, lparam);
            return win32.TRUE;
        },

        win32.WM_MOUSELEAVE => {
            self.tracking_mouse = false;
            _ = app.update(.mouse_leave);
            return 0;
        },

        // Losing the capture mid-drag (alt+tab, a modal window) ends it.
        win32.WM_CAPTURECHANGED => {
            if (lparam != @as(isize, @bitCast(@intFromPtr(hwnd)))) _ = app.update(.capture_lost);
            return 0;
        },

        win32.WM_MOUSEWHEEL, win32.WM_MOUSEHWHEEL => {
            // Unlike other mouse messages, the position is in screen
            // coordinates.
            var pos: win32.POINT = .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) };
            _ = win32.ScreenToClient(hwnd, &pos);
            _ = app.update(.{ .wheel = .{ .msg = msg, .wparam = wparam, .pos = pos } });
            return 0;
        },

        win32.WM_SETCURSOR => {
            if (win32.loword(lparam) != win32.HTCLIENT)
                return win32.DefWindowProcW(hwnd, msg, wparam, lparam);
            var pos: win32.POINT = undefined;
            _ = win32.GetCursorPos(&pos);
            _ = win32.ScreenToClient(hwnd, &pos);
            _ = win32.SetCursor(cursorHandle(app.cursor(pos)));
            return win32.TRUE;
        },

        win32.WM_DPICHANGED => {
            const rect: *const win32.RECT = @ptrFromInt(@as(usize, @bitCast(lparam)));
            self.dpi = win32.hiword(wparam);
            self.grids.setDpi(self.dpi);
            self.web.setDpi(self.dpi);
            self.ui.setDpi(self.dpi) catch |err| log.err("chrome DPI change failed: {}", .{err});
            _ = win32.SetWindowPos(
                hwnd,
                null,
                rect.left,
                rect.top,
                rect.right - rect.left,
                rect.bottom - rect.top,
                win32.SWP_NOZORDER | win32.SWP_NOACTIVATE,
            );

            // The client size may not change (so no WM_SIZE), but the
            // cell size did.
            self.layout();
            return 0;
        },

        win32.WM_DESTROY => {
            _ = win32.SetWindowLongPtrW(hwnd, win32.GWLP_USERDATA, 0);
            self.hwnd = null;
            // Its timers went with it.
            self.idle_armed = false;
            self.record_armed = false;
            win32.PostQuitMessage(0);
            return 0;
        },

        else => return win32.DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

/// A client area mouse message: arm the leave notification, then let the
/// app have it.
fn mouseInput(self: *Window, msg: u32, wparam: win32.WPARAM, lparam: win32.LPARAM) void {
    if (msg == win32.WM_MOUSEMOVE and !self.tracking_mouse) {
        var tme: win32.TRACKMOUSEEVENT = .{ .dwFlags = win32.TME_LEAVE, .hwndTrack = self.hwnd.? };
        self.tracking_mouse = win32.TrackMouseEvent(&tme) != 0;
    }
    const pos: win32.POINT = .{ .x = win32.xLparam(lparam), .y = win32.yLparam(lparam) };
    _ = self.app.update(.{ .mouse = .{ .msg = msg, .wparam = wparam, .pos = pos } });
}
