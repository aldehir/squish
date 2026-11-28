//! The window's state and what changes it, apart from Win32 and Direct3D:
//! the tabs and their sessions, squish's workspaces and hosts as it last
//! described them, which pane has the keys and what else might (`Mode`),
//! and the mouse's drags. The window turns its messages into a `Msg` and
//! hands each to `update`; what the UI draws is `view`, a tree of widgets
//! built each frame. Whatever still has to reach Win32 (the mouse capture,
//! timers, the clipboard, the window text) goes through `Shell`, which
//! the window implements, so this runs without one in tests.
const App = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const ghostty_vt = @import("ghostty-vt");
const win32 = @import("win32/win32.zig");
const input = @import("input.zig");
const binding = @import("binding.zig");
const Config = @import("Config.zig");
const Session = @import("Session.zig");
const Web = @import("Web.zig");
const Tab = @import("Tab.zig");
const Daemon = @import("Daemon.zig");
const Hosts = @import("Hosts.zig");
const Shown = @import("Shown.zig");
const Login = @import("Login.zig");
const messages = @import("messages.zig");
const Placement = @import("Placement.zig");
const Ui = @import("ui/Ui.zig");
const view_ = @import("view.zig");

pub const Id = Ui.Id;
const Rect = Ui.Rect;
const TextField = Ui.TextField;
const Dialog = Ui.Dialog;
const Menu = Ui.Menu;
const Palette = Ui.Palette;
const PaletteView = @import("ui/widgets/PaletteView.zig");
const TreeList = @import("ui/widgets/TreeList.zig");
const TabStrip = @import("ui/widgets/TabStrip.zig");
const PaneStrip = @import("ui/widgets/PaneStrip.zig");
const Modal = @import("ui/widgets/Modal.zig");
const TextFieldView = @import("ui/widgets/TextFieldView.zig");
const Painter = @import("renderer/Painter.zig");
const Recorder = @import("record/Recorder.zig");
const Tree = Ui.Tree;

const log = std.log.scoped(.app);

const L = std.unicode.utf8ToUtf16LeStringLiteral;
const app_name = L("squish");

const spinner_ms = 100;
/// How long after a tooltip hides the next shows without waiting.
const tip_warm_ms = 1000;

/// A press just off a divider still takes hold of it (`gripNear`): the
/// mouse rested on its grip this long, left it no longer ago than the
/// grace, and is within the slop of where it was.
const grip_dwell_ms = 100;
const grip_grace_ms = 150;
const grip_slop = 24;

/// How long after a resize output from a background session isn't
/// activity: ConPTY redraws on every resize.
const resize_quiet_ms = 500;

/// The most lines the notice under the title bar shows; the rest are
/// counted.
const max_notice_lines = 4;

alloc: Allocator,
/// Outlives the app.
config: *const Config,
/// The key bindings in force: the defaults, with init.lua's over them,
/// which follow the daemon's `config.changed`.
keymap: binding.Keymap,
/// init.lua's actions, which the command palette lists. Owned; they
/// follow the daemon's `config.changed` too.
actions: []Daemon.ConfigAction = &.{},
/// The names of init.lua's workspace definitions
/// (squish.workspace.define), which the palette opens. Owned; they
/// follow `config.changed` too.
workspace_defs: []const []const u16 = &.{},
/// init.lua's copy mode bindings as client.copy_keys takes them, which
/// every host's squish gets for this window's panes there. Owned; they
/// follow `config.changed` too.
copy_keys: []const u8 = "",
/// What local sessions run, in CreateProcessW syntax; empty for the
/// daemon's shell. Outlives the app.
local_command: []const u16,
/// The SSH hosts the sidebar lists. Outlives the app.
hosts: *Hosts,
/// The workspaces the last window showed, for this one to show, and
/// this one's for the next. Outlives the app.
shown: *Shown,
/// The window's UI, whose mouse state (hover, pressed, tooltip) the app
/// drives, and whose frame (the window's regions) the tree is built for.
/// The window owns both and keeps the frame current.
ui: *Ui,
frame: *const Ui.Frame,
shell: Shell,
/// What sessions' readers wake the window with, and where daemon
/// connections post: both the window's handle (`Options.hwnd`).
wake: Session.Wake,
notify: Daemon.Notify,
/// Where the terminal area is and what fits in it, from the window's
/// last `layout`.
geometry: Geometry = .{},

/// Grouped as the sidebar shows them: each shown workspace's tabs in
/// the workspaces' order, then each host's together. Empty while no
/// workspace is shown (the terminal area says so); the window closes
/// when nothing is left to show.
tabs: std.ArrayList(*Tab) = .empty,
/// The tab shown, while there are any. Its focused pane gets input.
active: usize = 0,
next_session_id: u32 = 1,
/// The next `Tab.key`.
next_tab_key: u32 = 1,
/// The tree `view` last built, which the mouse is hit-tested against
/// while it still shows what's there (`tree_stale`), and the arena it's
/// built in, emptied for each.
tree: ?Tree = null,
arena: std.heap.ArenaAllocator,
/// How many trees `view` has built, for tests.
views: u32 = 0,
/// Where the active tab's panes are. Derived: read it through `placed`,
/// which places them anew once it's stale, which every change to what's
/// drawn (`markDirty`) and every tab freed (`destroyTab`) makes it. So
/// it never holds a session that's gone, and nothing that changes the
/// tabs has to place them after.
placement: Placement = .{},
placement_stale: bool = true,
/// Counts the focus's moves, for `Session.focused`.
focus_moves: u64 = 0,
/// The hovered hidden tab's panes, placed in its area, while
/// `previewTab` is one (`preview_placed_for`). Read through
/// `previewPlaced`; cleared with `placement`.
preview_placement: Placement = .{},
preview_placed_for: ?*Tab = null,

/// Something changed since the last frame. UI thread only. Set through
/// `markDirty`, with the two below.
dirty: bool = false,
/// The last tree no longer shows what's there: `currentTree` builds it
/// again before the mouse is tested against it.
tree_stale: bool = true,

/// The window has keyboard focus.
focused: bool = false,

/// The on phase of the cursor blink.
blink_visible: bool = true,

/// What takes the keyboard from the terminal, if anything.
mode: Mode = .terminal,

/// The recording under way (`toggle_recording`), from its start until
/// its thread has closed the file (`recordDone`): one at a time. The
/// window's renderer feeds it.
recording: ?*Recorder = null,
/// The pane shown alone at a preset's size (`stage_pane`), if one is.
stage: ?Stage = null,
/// A recording asked for of a pane just staged, which starts once its
/// screen has the stage's grid (`startWanted`): the daemon's frames at
/// the new size are still to come, and the file's first frame shouldn't
/// be the old screen in the new box.
record_wanted: ?struct { session: u32, format: ?binding.RecordFormat } = null,
/// A font size went out of use where its grid couldn't be let go
/// (`unstage`): `update` sweeps them.
fonts_stale: bool = false,

/// What's wrong with the config, in the strip under the title bar until
/// it's dismissed or a reload has nothing wrong: the first line of each
/// of the daemon's errors (init.lua failing to load) and of the
/// window's (`Config.errors`), LF-separated, `max_notice_lines` at
/// most. Empty for none. Owned.
notice: []u16 = &.{},

/// The connection to squish: local sessions are panes of the workspaces
/// it holds, those shown here. Null if it couldn't be reached.
daemon: ?*Daemon = null,
/// A connection the window opened for its config before the app
/// existed, for `start` to go on with; owned until then.
pending_daemon: ?*Daemon = null,
/// The workspaces every connection lists, the local daemon's and each
/// host's, each daemon's in its order. The shown ones are attached on
/// their connection, their tabs in `tabs`; the rest are a row each in
/// the sidebar.
workspaces: std.ArrayList(Workspace) = .empty,
/// The next `Workspace.key`.
next_workspace_key: u32 = 1,
/// A workspace just asked for here (shown from the sidebar, or made):
/// its active tab is shown when its tabs come. `activate_new` is the
/// connection of one whose id isn't known yet.
activate_ws: ?u32 = null,
activate_new: ?*Daemon = null,
/// The connection a blank browser pane was just asked of (Open browser):
/// when it arrives focused, its URL bar takes the keys, so a site can be
/// typed at once.
browser_asked: ?*Daemon = null,
/// Connections to squish on SSH hosts, bridged through the local daemon,
/// one per host it has connected: each lists its host's workspaces as
/// `daemon` lists the local ones, and attaches the ones shown here.
remotes: std.ArrayList(Remote) = .empty,
/// The hosts the local daemon knows, by its id for each, as it last
/// reported them (`hostsChanged`). Matched to the remembered list by
/// destination. Entries stay while the app lives: logins borrow their
/// labels.
host_states: std.ArrayList(HostEntry) = .empty,

/// Until when the next tooltip shows at once. See `tip_warm_ms`.
tip_warm_until: u64 = 0,

/// The spinner's timer is running, and its step.
spinning: bool = false,
spinner_step: u32 = 0,

/// The virtual key of the last key binding run, so its release isn't
/// sent to the child either.
bound_key: ?u32 = null,

/// A mouse button went down over the terminal, which then gets the mouse
/// until every button is up.
mouse_in_terminal: bool = false,
/// The browser pane whose page the mouse was last sent to, by session
/// id, to tell it when the mouse leaves.
web_hover: ?u32 = null,
/// A divider or corner being dragged, which has the mouse until the
/// button's up.
drag: ?Drag = null,
/// The divider's or corner's grip the mouse was last on (`gripNear`).
grip_last: ?GripLast = null,
/// A drag was dropped with the button still down (`cancelDrag`): what's
/// left of the press goes nowhere.
press_dropped: bool = false,
/// A pane pressed on its title strip, which drags it once the mouse moves
/// far enough, until the button's up.
pane_drag: ?PaneDrag = null,
/// A float's header (moving it) or edge (resizing it) being dragged,
/// which has the mouse until the button's up.
float_drag: ?FloatDrag = null,
/// The sidebar's edge being dragged, which has the mouse until the
/// button's up.
sidebar_drag: ?SidebarDrag = null,
/// The file picker's search, while the palette is in its file step.
find: ?Find = null,
/// The palette's scrollbar thumb being dragged, likewise; and the
/// sidebar's.
palette_scroll: ?ThumbDrag = null,
sidebar_scroll: ?ThumbDrag = null,
/// A text field pressed in, selecting as the mouse moves, likewise.
field_drag: ?FieldDrag = null,
/// The last press in a text field, to count a third click: Windows
/// reports a second (WM_LBUTTONDBLCLK), not a third.
field_click: FieldClick = .{},
/// The tab a middle click went down on, to close it on release.
middle_pressed: ?Id.Target = null,
/// What a bound wheel turned short of a notch, vertically and across,
/// and the modifiers it turned with (`wheelBinding`).
wheel_rest: [2]i32 = .{ 0, 0 },
wheel_mods: input.Mods.Keys = .{},

/// Output from background sessions before this tick count isn't
/// activity. See `resize_quiet_ms`.
quiet_until: u64 = 0,

/// What takes the keyboard from the focused pane's terminal: one of
/// these at a time, or none. The active session's login dialog takes it
/// too, but lives on the session (`keyboard`).
pub const Mode = union(enum) {
    terminal,
    /// The host being typed after "Connect" was clicked.
    connect: TextField,
    /// A workspace's name being edited in its row.
    rename: Rename,
    /// A browser pane's URL bar being typed in.
    url: UrlEdit,
    /// A pane's name being typed in its title strip.
    name: NameEdit,
    /// A pane's search card being typed in.
    search: SearchEdit,
    /// Asking before killing a workspace, or whether a page may have a
    /// permission, over the terminal area.
    confirm: Confirm,
    /// A context menu, over everything, until it's chosen from or
    /// dismissed.
    menu: Menu,
    /// The command palette, over everything, until an entry is chosen
    /// or it's dismissed.
    palette: Palette,
};

/// A workspace's name being edited.
pub const Rename = struct {
    /// The workspace's key.
    ws: u32,
    field: TextField,
};

/// The file step's live state: one `pane.find` round trip at a time,
/// the reply shown, and what the next call asks.
const Find = struct {
    /// The pane searched, and its connection (the host's for a remote
    /// pane), so a focus change doesn't move the search.
    pane: Daemon.PaneRef,
    conn: *Daemon,
    /// Sequence of the last call sent and of the reply shown; a reply
    /// older than the one shown is dropped.
    sent: u32 = 0,
    shown: u32 = 0,
    /// A call is in flight: the next change waits for its reply, which
    /// is the only flow control (one round trip at a time, however
    /// slow the host).
    in_flight: bool = false,
    /// The query the last call asked, to send another when it changes.
    sent_query: [Palette.max_query]u16 = undefined,
    sent_len: usize = 0,
    /// The root or the refresh changed since the last call; `poll` asks
    /// again regardless, the scan being still under way.
    dirty: bool = true,
    poll: bool = false,
    refresh: bool = false,
    /// The directory searched under the pane's, relative; "" for the
    /// pane's own.
    root: std.ArrayList(u8) = .empty,
    /// The last reply, owned; the palette's entries copy from it.
    reply: ?Daemon.FindReply = null,

    fn deinit(self: *Find, alloc: Allocator) void {
        self.root.deinit(alloc);
        if (self.reply) |*r| r.deinit();
    }
};

/// How soon the picker asks again while the daemon's scan is running.
const find_poll_ms = 60;

/// A scrollbar's thumb being dragged.
const ThumbDrag = struct {
    /// How far into the thumb the mouse took hold, in pixels.
    grab: f32,
};

/// A text field pressed in, while the button's down.
const FieldDrag = struct {
    /// What had the keyboard: the drag ends if that changes.
    owner: std.meta.Tag(Keyboard),
    field: *TextField,
    /// By words from `origin`, the word double-clicked; else from the
    /// caret's place at the press.
    words: bool,
    origin: TextField.Range,
    /// The press gave the field the keyboard: let go there, it selects
    /// everything, as a URL bar does.
    fresh: bool,
    moved: bool = false,
};

const FieldClick = struct {
    at: u64 = 0,
    pos: win32.POINT = .{ .x = 0, .y = 0 },
    count: u8 = 0,
};

/// The field with the keyboard, where it has its text, and whether its
/// text is a password's.
const Editing = struct {
    owner: std.meta.Tag(Keyboard),
    field: *TextField,
    inner: Rect,
    mask: bool = false,
};

/// A browser pane's URL bar being typed in.
pub const UrlEdit = struct {
    /// The pane's session's id.
    pane: u32,
    field: TextField,
};

/// A pane's name being typed in its title strip, in place of its title.
pub const NameEdit = struct {
    /// The pane's session's id.
    pane: u32,
    field: TextField,
};

/// A search's needle being typed, for a pane (Session.search).
pub const SearchEdit = struct {
    /// The pane's session's id.
    pane: u32,
    field: TextField,
    /// Copy mode's prompt for a needle (its / or ?, or start_search in
    /// copy mode): typing searches nothing, and Enter searches this way
    /// once, as tmux's prompt does. Null for the pane's own search.
    prompt: ?Session.SearchDirection = null,
};

/// Asking whether to kill a workspace, or to let a browser pane's page
/// have a permission. The dialog's strings point into the buffers, so it
/// stays where it is.
pub const Confirm = struct {
    about: union(enum) {
        /// The workspace's key.
        kill: u32,
        /// The pane's session's id.
        permission: u32,
        /// Replacing a daemon with a newer build: the host's id, or
        /// null for the local one.
        upgrade: ?u32,
        /// Restarting the local daemon as the build it is.
        restart,
    },
    dialog: Dialog,
    title: [TextField.max_len + 32]u16 = undefined,
    text: [96]u16 = undefined,
};

/// What has the keyboard: the focused pane's terminal (or nothing, with
/// no tabs), or the field or dialog that took it. The one answer to that
/// question, for keys, text, the caret, and the cursor's blink.
pub const Keyboard = union(enum) {
    terminal,
    connect: *TextField,
    rename: *TextField,
    /// A browser pane's URL bar.
    url: *TextField,
    /// A pane's name, in its title strip.
    name: *TextField,
    /// A pane's search card.
    search: *TextField,
    confirm: *Dialog,
    menu: *Menu,
    palette: *Palette,
    login: *Login,
    /// The focused pane's page, whose browser takes the keys itself: the
    /// window gets only what its bindings take (`acceleratorKey`).
    browser: *Session,

    /// The text field typed into, if one has the keyboard.
    pub fn field(self: Keyboard) ?*TextField {
        return switch (self) {
            .connect, .rename, .url, .name, .search => |f| f,
            .palette => |p| &p.query,
            .login => |l| l.dialog.focused(),
            .terminal, .confirm, .menu, .browser => null,
        };
    }
};

const Drag = struct {
    tab: *Tab,
    /// The dividers moving: one, or a corner's. As `Tab.place` made them
    /// when the button went down; the tree they point into doesn't
    /// change while dragging (see `cancelDrag`).
    parts: [3]?Part,
    /// The mouse then.
    origin: win32.POINT,

    const Part = struct {
        divider: Tab.Divider,
        /// The children's shares when the button went down.
        from: [2]u16,
    };

    /// A divider's sizing arrows, or a corner's.
    fn cursor(self: Drag) Cursor {
        if (self.parts[1] != null) return .size_all;
        return dividerCursor(self.parts[0].?.divider);
    }
};

const GripLast = struct {
    hit: Id,
    /// Where the mouse was last seen on it, since when, and when it was
    /// first seen off it.
    pos: win32.POINT,
    since: u64,
    left: ?u64 = null,
};

const PaneDrag = struct {
    tab: *Tab,
    source: *Session,
    /// Where the button went down.
    start: win32.POINT,
    /// The mouse, once it's moved past the system's drag distance.
    at: ?win32.POINT = null,
    drop: ?Drop = null,
};

/// Where a dragged pane would land, and its highlight: in `tab`, its
/// own or another shown (a float over it, the tab under its float, or
/// another float).
const Drop = struct {
    tab: *Tab,
    place: Tab.Place,
    rect: Rect,
};

/// A float being moved or resized. Its rect changes here as the mouse
/// moves, and squish hears the last on release.
const FloatDrag = struct {
    tab: *Tab,
    /// The edges that follow the mouse: all four to move it.
    edges: Edges,
    /// The mouse then, and the float's rect.
    origin: win32.POINT,
    from: Daemon.FloatRect,

    const Edges = struct { left: bool = false, top: bool = false, right: bool = false, bottom: bool = false };

    const all: Edges = .{ .left = true, .top = true, .right = true, .bottom = true };

    fn cursor(e: Edges) Cursor {
        if (e.left and e.right) return .size_all;
        if ((e.left and e.top) or (e.right and e.bottom)) return .size_nwse;
        if ((e.right and e.top) or (e.left and e.bottom)) return .size_nesw;
        if (e.left or e.right) return .size_we;
        return .size_ns;
    }
};

/// At most this many floats over a tab are shown.
pub const max_floats = 32;

const SidebarDrag = struct {
    /// The sidebar's width (DIPs) and the mouse's x when the button went
    /// down.
    from: f32,
    origin: i32,
};

/// The least the terminal area keeps, in DIPs, when the sidebar's edge
/// is dragged toward it.
const min_terminal_width = 200;

/// A host's squish, bridged through the local daemon from when it has the
/// host connected until the bridge is lost and nothing shows its panes.
/// While a user waits for a pane there, a session stands in for the
/// host's panes until they come (`standIn`).
const Remote = struct {
    conn: *Daemon,
    /// The daemon's id for the host.
    host: u32,
};

/// A workspace as its daemon, the local one or a host's, last described
/// it.
pub const Workspace = struct {
    /// The window's number for it, never reused: what the chrome names
    /// it by (`Id.Target.workspace`). Daemons' ids repeat across
    /// connections.
    key: u32,
    /// The connection that lists it.
    conn: *Daemon,
    /// Its daemon's id for it.
    id: u32,
    /// Owned.
    name: []u16,
    /// Tabs the daemon has in it, shown here or not.
    tabs: usize,
    /// Connections viewing it, this one included.
    viewers: usize,
    /// Attached on `conn`: its tabs are in `tabs`, or about to be.
    shown: bool,
    /// The tab the daemon shows as active while it's shown, as its
    /// structure last said or we last told it (`syncFocus`).
    active_tab: Daemon.TabRef = .none,
};

/// A host as the local daemon knows it.
const HostEntry = struct {
    id: u32,
    /// As the sidebar remembers it. Owned.
    dest: []const u16,
    state: Daemon.HostStatus,
    /// A status line while connecting, or why it ended. Owned.
    text: []const u16,
    /// Its daemon's SOCKS proxy while it's connected, which its browser
    /// panes browse through; empty without one. Owned.
    proxy: []const u16 = &.{},
    /// The id of the build the daemon installed there, while connected;
    /// a host daemon of another build can be upgraded. Owned.
    build: []const u8 = &.{},
    /// This window asked the daemon to connect it, so its prompts come
    /// here.
    ours: bool = false,
};

/// A pane staged: shown alone in its tab's area, centered, at a grid and
/// font size of its own, while its tab's other panes wait unseen. Only
/// this window's: squish hears of it as a resize.
pub const Stage = struct {
    session: u32,
    name: binding.Name,
    cols: u16,
    rows: u16,
    /// Null is the window's.
    font_size: ?f32,
    /// `toggle_recording` staged it, and unstages it when it stops.
    for_recording: bool = false,
};

/// What the window tells the app happened. Mouse and key messages carry
/// their Win32 message and parameters as they came, since the sessions
/// take them that way; positions are client coordinates.
pub const Msg = union(enum) {
    /// The mouse moved, or a button went down or up, in the client area.
    mouse: Mouse,
    /// A wheel turned, at a client position.
    wheel: Mouse,
    /// The mouse left the client area.
    mouse_leave,
    /// Something else took the mouse capture.
    capture_lost,
    /// The mouse over, pressing, or releasing a caption button (the
    /// non-client messages); `hit` is `.none` elsewhere in the frame.
    caption: struct { hit: Id, event: enum { hover, down, up } },
    /// The mouse left the frame.
    caption_leave,
    /// A widget was activated: a click went down and up on it.
    click: Id,
    /// A key went down or up: WM_(SYS)KEYDOWN or WM_(SYS)KEYUP.
    key: Key,
    /// A UTF-16 unit of text, from WM_CHAR, or WM_SYSCHAR if `sys`.
    char: struct { unit: u16, sys: bool },
    /// The window got or lost the keyboard.
    focus: bool,
    /// One of the app's timers fired.
    tick: Timer,
    /// A session's reader handed it a frame or a status.
    output,
    /// A daemon connection posted: panes arrived, or hosts and
    /// workspaces changed.
    daemon_posted,
    /// A session's reader posted about session `id`.
    session: struct { id: u32, what: enum { exited, title, clipboard, relinked } },
    /// A right click came up at a client position: what's there may
    /// open its context menu.
    context_menu: win32.POINT,
    /// The recording's thread is done with its file.
    record_done,

    pub const Mouse = struct { msg: u32, wparam: win32.WPARAM, pos: win32.POINT };
    pub const Key = struct { msg: u32, wparam: win32.WPARAM, lparam: win32.LPARAM };
};

/// The timers the app runs through the shell.
pub const Timer = enum {
    /// Blinks the cursor while the window has focus.
    blink,
    /// Steps a login dialog's spinner while it waits, and the sidebar's
    /// while a program works.
    spinner,
    /// Shows a tooltip once the mouse rests on a button.
    tip,
    /// Ends a repeatable key binding's repeat (`repeat_ms` after its
    /// last press).
    repeat,
    /// Asks the file picker's daemon again while its scan runs.
    find,
    /// Stops a recording that has run for `record.limit`.
    record_limit,
};

/// How long a repeatable binding's prefix stays pressed after it runs,
/// tmux's repeat-time.
pub const repeat_ms = 500;

/// What the window does with a message after `update`: nothing more, or
/// what Windows would have (DefWindowProc), for alt+F4.
pub const Result = enum { handled, default };

/// What the mouse cursor should be at a point.
pub const Cursor = union(enum) {
    arrow,
    ibeam,
    size_we,
    size_ns,
    size_all,
    /// A float's corners: top left to bottom right, and the other way.
    size_nwse,
    size_nesw,
    /// A pane's, as its program set it (OSC 22).
    shape: ghostty_vt.MouseShape,
    /// A browser pane's, as its page set it.
    handle: win32.HCURSOR,
};

pub const DoubleClick = struct {
    ms: u32,
    /// The box, centered on the first click, the next lands in.
    size: [2]i32,
};

/// What the app asks of the window: every Win32 call it still needs.
/// The window implements it; tests fake it.
pub const Shell = struct {
    ctx: *anyopaque,
    vt: *const VTable,

    pub const VTable = struct {
        captureMouse: *const fn (*anyopaque) void,
        releaseMouse: *const fn (*anyopaque) void,
        setTimer: *const fn (*anyopaque, Timer, u32) void,
        killTimer: *const fn (*anyopaque, Timer) void,
        /// Close the window, once the message is handled.
        postClose: *const fn (*anyopaque) void,
        /// The window text, which the taskbar shows.
        setTitle: *const fn (*anyopaque, [:0]const u16) void,
        /// A caption button was clicked: minimize, maximize, close.
        caption: *const fn (*anyopaque, Id.Part) void,
        maximized: *const fn (*anyopaque) bool,
        /// Cover the window's monitor, with no frame, or put the window
        /// back where it was; and lay it out again.
        setFullscreen: *const fn (*anyopaque, bool) void,
        /// Milliseconds since the system started.
        tickCount: *const fn (*anyopaque) u64,
        /// Whether a virtual key is down.
        keyDown: *const fn (*anyopaque, i32) bool,
        /// The modifiers held now.
        mods: *const fn (*anyopaque) input.Mods,
        /// How far the mouse moves with a button down before it's a drag.
        dragThreshold: *const fn (*anyopaque) [2]i32,
        /// How long the mouse rests before a tooltip, in milliseconds.
        hoverTime: *const fn (*anyopaque) u32,
        /// How soon, and how near, a click follows another to count
        /// with it.
        doubleClick: *const fn (*anyopaque) DoubleClick,
        /// The caret's blink period, or null when blinking is off.
        caretBlinkTime: *const fn (*anyopaque) ?u32,
        /// Drop the WM_CHAR messages posted for the key being handled.
        dropPendingChars: *const fn (*anyopaque) void,
        clipboardHasText: *const fn (*anyopaque) bool,
        clipboardGet: *const fn (*anyopaque, Allocator) anyerror!?[]u8,
        clipboardSet: *const fn (*anyopaque, []const u8) anyerror!void,
        /// Put a file on the clipboard, by its path: as a file and as
        /// the path's text.
        clipboardSetFile: *const fn (*anyopaque, [:0]const u16) anyerror!void,
        /// Start recording a terminal pane that's shown, to a new file:
        /// the app knows neither the renderer nor the filesystem. Null
        /// if it can't be.
        startRecording: *const fn (*anyopaque, *Session, binding.RecordFormat) ?*Recorder,
        /// Stop a recording (`Recorder.stop`), after a last frame of its
        /// pane as it is now, if it's shown.
        finishRecording: *const fn (*anyopaque, *Recorder) void,
        /// The least time between a pane's frames to ask squish for, in
        /// microseconds.
        frameInterval: *const fn (*anyopaque) u32,
        /// The font size in points, and changing it, which lays the
        /// window out again.
        fontSize: *const fn (*anyopaque) f32,
        setFontSize: *const fn (*anyopaque, f32) void,
        /// The cell a pane drawn at `size_pt` gets: the window's grid at
        /// that size, made if needed.
        cellFor: *const fn (*anyopaque, f32) Session.CellSize,
        /// Panes are drawn at these sizes (and the window's), and no
        /// others: the grids for the rest can go.
        keepFonts: *const fn (*anyopaque, []const f32) void,
        /// Lay the window out again: the UI's frame changed.
        relayout: *const fn (*anyopaque) void,
        /// Build the config again from the settings init.lua reloaded
        /// as (JSON) and apply it: the chrome, the font, every session's
        /// colors. `config` describes the new one after.
        reloadConfig: *const fn (*anyopaque, []const u8) void,
        /// The frame stats the sidebar shows, while they're shown.
        stats: *const fn (*anyopaque) []const u16,
        /// Whether they're shown, and showing them or not.
        statsShown: *const fn (*anyopaque) bool,
        toggleStats: *const fn (*anyopaque) void,
        /// A mouse message (or WM_MOUSELEAVE) for a browser pane's page,
        /// at a client position.
        webMouse: *const fn (*anyopaque, *Session, u32, win32.WPARAM, win32.POINT) void,
        /// A browser pane's history buttons.
        webGo: *const fn (*anyopaque, *Session, Nav) void,
        /// A browser pane's url changed in squish: its browser goes
        /// there, unless it's there.
        webFollow: *const fn (*anyopaque, *Session) void,
        /// A host's state or proxy changed (`browserHost`): its browser
        /// panes' browser may have to go.
        webHost: *const fn (*anyopaque, u32) void,
        /// A click on a browser pane's stand-in: its browser gets
        /// another go.
        webRetry: *const fn (*anyopaque, *Session) void,
        /// A browser pane is dragged (true), or no longer: a picture of
        /// its page is wanted for the dragged pane's (`Browser.preview`).
        webCapture: *const fn (*anyopaque, *Session, bool) void,
        /// The answer to a browser pane's page asking for a permission.
        webAnswer: *const fn (*anyopaque, *Session, Web.Answer) void,
    };

    fn captureMouse(self: Shell) void {
        self.vt.captureMouse(self.ctx);
    }
    fn releaseMouse(self: Shell) void {
        self.vt.releaseMouse(self.ctx);
    }
    fn setTimer(self: Shell, timer: Timer, ms: u32) void {
        self.vt.setTimer(self.ctx, timer, ms);
    }
    fn killTimer(self: Shell, timer: Timer) void {
        self.vt.killTimer(self.ctx, timer);
    }
    fn postClose(self: Shell) void {
        self.vt.postClose(self.ctx);
    }
    fn setTitle(self: Shell, title: [:0]const u16) void {
        self.vt.setTitle(self.ctx, title);
    }
    fn caption(self: Shell, part: Id.Part) void {
        self.vt.caption(self.ctx, part);
    }
    pub fn maximized(self: Shell) bool {
        return self.vt.maximized(self.ctx);
    }
    fn setFullscreen(self: Shell, on: bool) void {
        self.vt.setFullscreen(self.ctx, on);
    }
    fn tickCount(self: Shell) u64 {
        return self.vt.tickCount(self.ctx);
    }
    fn keyDown(self: Shell, vk: i32) bool {
        return self.vt.keyDown(self.ctx, vk);
    }
    fn mods(self: Shell) input.Mods {
        return self.vt.mods(self.ctx);
    }
    fn dragThreshold(self: Shell) [2]i32 {
        return self.vt.dragThreshold(self.ctx);
    }
    fn hoverTime(self: Shell) u32 {
        return self.vt.hoverTime(self.ctx);
    }
    fn doubleClick(self: Shell) DoubleClick {
        return self.vt.doubleClick(self.ctx);
    }
    fn caretBlinkTime(self: Shell) ?u32 {
        return self.vt.caretBlinkTime(self.ctx);
    }
    fn dropPendingChars(self: Shell) void {
        self.vt.dropPendingChars(self.ctx);
    }
    fn clipboardHasText(self: Shell) bool {
        return self.vt.clipboardHasText(self.ctx);
    }
    fn clipboardGet(self: Shell, alloc: Allocator) anyerror!?[]u8 {
        return self.vt.clipboardGet(self.ctx, alloc);
    }
    fn clipboardSet(self: Shell, text: []const u8) anyerror!void {
        return self.vt.clipboardSet(self.ctx, text);
    }
    fn clipboardSetFile(self: Shell, path: [:0]const u16) anyerror!void {
        return self.vt.clipboardSetFile(self.ctx, path);
    }
    fn startRecording(self: Shell, s: *Session, format: binding.RecordFormat) ?*Recorder {
        return self.vt.startRecording(self.ctx, s, format);
    }
    fn finishRecording(self: Shell, r: *Recorder) void {
        self.vt.finishRecording(self.ctx, r);
    }
    fn frameInterval(self: Shell) u32 {
        return self.vt.frameInterval(self.ctx);
    }
    fn fontSize(self: Shell) f32 {
        return self.vt.fontSize(self.ctx);
    }
    fn setFontSize(self: Shell, size_pt: f32) void {
        self.vt.setFontSize(self.ctx, size_pt);
    }
    fn cellFor(self: Shell, size_pt: f32) Session.CellSize {
        return self.vt.cellFor(self.ctx, size_pt);
    }
    fn keepFonts(self: Shell, sizes: []const f32) void {
        self.vt.keepFonts(self.ctx, sizes);
    }
    fn relayout(self: Shell) void {
        self.vt.relayout(self.ctx);
    }
    fn reloadConfig(self: Shell, settings: []const u8) void {
        self.vt.reloadConfig(self.ctx, settings);
    }
    pub fn stats(self: Shell) []const u16 {
        return self.vt.stats(self.ctx);
    }
    pub fn statsShown(self: Shell) bool {
        return self.vt.statsShown(self.ctx);
    }
    pub fn toggleStats(self: Shell) void {
        self.vt.toggleStats(self.ctx);
    }
    fn webMouse(self: Shell, s: *Session, msg: u32, wparam: win32.WPARAM, pos: win32.POINT) void {
        self.vt.webMouse(self.ctx, s, msg, wparam, pos);
    }
    fn webGo(self: Shell, s: *Session, nav: Nav) void {
        self.vt.webGo(self.ctx, s, nav);
    }
    fn webFollow(self: Shell, s: *Session) void {
        self.vt.webFollow(self.ctx, s);
    }
    fn webHost(self: Shell, host: u32) void {
        self.vt.webHost(self.ctx, host);
    }
    fn webRetry(self: Shell, s: *Session) void {
        self.vt.webRetry(self.ctx, s);
    }
    fn webCapture(self: Shell, s: *Session, on: bool) void {
        self.vt.webCapture(self.ctx, s, on);
    }
    fn webAnswer(self: Shell, s: *Session, answer: Web.Answer) void {
        self.vt.webAnswer(self.ctx, s, answer);
    }
};

/// Where a browser pane's history buttons send it.
pub const Nav = enum { back, forward, reload, stop };

/// Where the terminal area is and what fits in it, which the window
/// works out from the UI's frame, its font grid, and DPI.
pub const Geometry = struct {
    /// The terminal area, in pixels.
    terminal: struct { width: u32 = 0, height: u32 = 0 } = .{},
    /// The part of it a tab's panes tile, the gap between them, and how
    /// wide the mouse takes hold of a divider (`Ui.paneGrip`).
    pane_area: Rect = .{},
    gap: f32 = 0,
    grip: f32 = 0,
    /// A pane's title strip, above its terminal, and a browser pane's
    /// address row under that.
    title_height: f32 = 0,
    bar_height: f32 = 0,
    /// Space inside the terminal area, before the grid, at its left and
    /// top, which border the chrome. Already in `padding`.
    inset: u32 = 0,
    /// The space around the grid in a pane: the configured padding at the
    /// current DPI, plus the chrome's inset on every side.
    padding: Placement.Padding = .{},
    cell: Session.CellSize = .{ .width = 1, .height = 1 },
};

const GridSize = struct { cols: u16, rows: u16 };

pub const Options = struct {
    alloc: Allocator,
    config: *const Config,
    /// init.lua's bindings, from the daemon's config.
    keymap: []const binding.Entry = &.{},
    /// init.lua's actions, from the same; copied.
    actions: []const Daemon.ConfigAction = &.{},
    /// The names of init.lua's workspace definitions, from the same;
    /// copied.
    workspace_defs: []const []const u16 = &.{},
    /// init.lua's copy mode keys, from the same; copied.
    copy_keys: []const u8 = "",
    /// The connection the config came from, if one was made: the app
    /// owns it from here, and `start` goes on with it.
    daemon: ?*Daemon = null,
    local_command: []const u16,
    hosts: *Hosts,
    shown: *Shown,
    ui: *Ui,
    frame: *const Ui.Frame,
    shell: Shell,
    /// The window, which other threads post to (`messages`), and the
    /// event sessions' readers set when output comes.
    hwnd: win32.HWND,
    output_event: win32.HANDLE,
    /// Counts the bytes sessions receive, for the frame stats.
    stats_bytes: ?*std.atomic.Value(u64) = null,
};

pub fn init(opts: Options) !App {
    var keymap: binding.Keymap = try .init(opts.alloc);
    errdefer keymap.deinit();
    try keymap.apply(opts.keymap);
    const actions = try dupeActions(opts.alloc, opts.actions);
    errdefer Daemon.freeActions(opts.alloc, actions);
    const workspace_defs = try dupeNames(opts.alloc, opts.workspace_defs);
    errdefer Daemon.freeWorkspaceDefs(opts.alloc, workspace_defs);
    const copy_keys = try opts.alloc.dupe(u8, opts.copy_keys);
    errdefer opts.alloc.free(copy_keys);
    return .{
        .alloc = opts.alloc,
        .config = opts.config,
        .workspace_defs = workspace_defs,
        .keymap = keymap,
        .actions = actions,
        .copy_keys = copy_keys,
        .pending_daemon = opts.daemon,
        .local_command = opts.local_command,
        .hosts = opts.hosts,
        .shown = opts.shown,
        .ui = opts.ui,
        .frame = opts.frame,
        .shell = opts.shell,
        .wake = .{
            .hwnd = opts.hwnd,
            .output_event = opts.output_event,
            .bytes = opts.stats_bytes,
            .clipboard_write = .init(opts.config.@"clipboard-write"),
        },
        .notify = .{ .hwnd = opts.hwnd, .msg = messages.WM_APP_DAEMON },
        .arena = .init(opts.alloc),
    };
}

/// Connect to squish (or go on with the connection the window opened for
/// its config, `Options.daemon`) and show the workspaces the last window
/// did (or what squish has, or a new one running `command_line`,
/// CreateProcessW syntax; empty for squish's shell). An `ssh://` URL
/// opens that host too, and is remembered in `hosts`. After `layout`,
/// so the panes get their sizes.
pub fn start(self: *App, command_line: []const u16) !void {
    // Hosts are reached through the local daemon too, so a host URL still
    // shows the local workspaces, and opens the host beside them.
    const ssh_scheme = std.unicode.utf8ToUtf16LeStringLiteral("ssh://");
    const on_host = std.mem.startsWith(u16, command_line, ssh_scheme);
    const opened = self.pending_daemon;
    self.pending_daemon = null;
    try self.connectDaemon(if (on_host) self.local_command else command_line, opened);
    errdefer self.destroyTabs();
    if (self.daemon) |conn| conn.hostList();
    if (on_host) try self.openOnHost(try self.hosts.add(command_line));
    self.showTitle();
}

/// Free everything. The tabs may already be gone (`destroyTabs`), which
/// the window does while its renderer is still up.
pub fn deinit(self: *App) void {
    self.destroyTabs();
    // Waits for its thread to close the file: the one wait on it.
    if (self.recording) |r| r.deinit();
    switch (self.mode) {
        .palette => |*p| p.deinit(),
        else => {},
    }
    if (self.find) |*f| f.deinit(self.alloc);
    Daemon.freeActions(self.alloc, self.actions);
    Daemon.freeWorkspaceDefs(self.alloc, self.workspace_defs);
    self.alloc.free(self.copy_keys);
    self.alloc.free(self.notice);
    // Hanging up detaches the workspaces; squish keeps them for the next
    // window.
    if (self.daemon) |conn| conn.deinit();
    if (self.pending_daemon) |conn| conn.deinit();
    for (self.workspaces.items) |w| self.alloc.free(w.name);
    self.workspaces.deinit(self.alloc);
    for (self.remotes.items) |r| r.conn.deinit();
    self.remotes.deinit(self.alloc);
    for (self.host_states.items) |e| {
        self.alloc.free(e.dest);
        self.alloc.free(e.text);
        self.alloc.free(e.proxy);
        self.alloc.free(e.build);
    }
    self.host_states.deinit(self.alloc);
    self.arena.deinit();
    self.placement.deinit(self.alloc);
    self.preview_placement.deinit(self.alloc);
    self.keymap.deinit();
    self.* = undefined;
}

/// Free every tab and its sessions, which hold GPU resources: before the
/// renderer goes.
pub fn destroyTabs(self: *App) void {
    while (self.tabs.pop()) |t| self.destroyTab(t);
    self.tabs.clearAndFree(self.alloc);
    self.active = 0;
}

/// Free a tab and its sessions, which only lets go of daemon panes. Its
/// floats, if it's listed no longer, show as tabs of their own until
/// squish says otherwise.
fn destroyTab(self: *App, t: *Tab) void {
    // Its panes may be placed.
    self.placement_stale = true;
    for (self.tabs.items) |o| if (o.float) |f| if (f.host == t) {
        o.float = null;
    };
    var it = t.iterator();
    while (it.next()) |s| s.destroy();
    t.destroy(self.alloc);
}

/// Something changed that the next frame shows: the tree and the
/// placement are built again before they're read.
pub fn markDirty(self: *App) void {
    self.dirty = true;
    self.tree_stale = true;
    self.placement_stale = true;
}

/// Act on what the window said happened.
pub fn update(self: *App, msg: Msg) Result {
    if (self.fonts_stale) {
        self.fonts_stale = false;
        self.sweepFonts();
    }
    switch (msg) {
        .mouse => |m| self.mouseInput(m),
        .wheel => |m| self.wheelInput(m),
        .mouse_leave => {
            _ = self.setHover(.none);
            if (!self.mouse_in_terminal) self.leaveWeb();
        },
        .capture_lost => self.captureLost(),
        .caption => |c| switch (c.event) {
            .hover => _ = self.setHover(c.hit),
            .down => self.setPressed(c.hit),
            .up => {
                const pressed = self.ui.pressed;
                self.setPressed(.none);
                if (c.hit.target != .none and pressed.eql(c.hit)) self.shell.caption(c.hit.part);
            },
        },
        .caption_leave => {
            if (isCaptionButton(self.ui.hover)) _ = self.setHover(.none);
            if (isCaptionButton(self.ui.pressed)) self.setPressed(.none);
        },
        .click => |hit| self.widgetClick(hit),
        .key => |k| return self.keyInput(k),
        .char => |c| self.charInput(c.unit, c.sys),
        .focus => |focused| self.setFocus(focused),
        .tick => |timer| switch (timer) {
            .blink => self.blinkTick(),
            .spinner => {
                self.spinner_step +%= 1;
                self.markDirty();
            },
            .tip => {
                self.shell.killTimer(.tip);
                if (self.ui.showTip(self.currentTree())) self.markDirty();
            },
            .repeat => {
                self.shell.killTimer(.repeat);
                // Another key may have ended the repeat and started a
                // sequence since, which stays.
                if (self.keymap.isRepeating()) self.keymap.cancel();
            },
            .find => {
                self.shell.killTimer(.find);
                self.pollFind();
            },
            .record_limit => self.stopRecording(),
        },
        .output => self.outputArrived(),
        .daemon_posted => self.daemonPosted(),
        .session => |s| self.sessionEvent(s.id, s.what),
        .context_menu => |pos| self.contextMenu(pos),
        .record_done => self.recordDone(),
    }
    return .handled;
}

/// Whether `hit` is one of the caption buttons.
fn isCaptionButton(hit: Id) bool {
    return hit.target == .window and switch (hit.part) {
        .minimize, .maximize, .close => true,
        else => false,
    };
}

/// A session's reader posted about session `id`.
fn sessionEvent(self: *App, id: u32, what: @FieldType(@FieldType(Msg, "session"), "what")) void {
    const found = self.findSession(id) orelse return;
    const s = found.s;
    switch (what) {
        .exited => {
            // A daemon pane lost to us while it runs stays to say why.
            if (s.daemonLoss()) |loss| {
                if (!s.ended) s.showEnded(loss.text());
                self.markDirty();
                return;
            }
            self.closePane(found.tab, s);
        },
        .title => {
            if (s.titleUpdate()) self.shell.webFollow(s);
            if (s == self.activeSession()) self.showTitle();
            self.markDirty();
        },
        .clipboard => s.clipboardWriteFlush(),
        .relinked => s.relinked(),
    }
}

/// Losing the capture mid-drag (alt+tab, a modal window) ends it.
fn captureLost(self: *App) void {
    if (self.drag != null) self.endDrag();
    if (self.float_drag != null) self.endFloatDrag();
    if (self.sidebar_drag != null) self.endSidebarDrag();
    if (self.palette_scroll != null) self.endPaletteScroll();
    if (self.sidebar_scroll != null) self.endSidebarScroll();
    self.endFieldDrag();
    // A pane drag that lost the mouse lands nowhere.
    self.cancelDrag();
    if (self.mouse_in_terminal) {
        self.mouse_in_terminal = false;
        if (self.focusedSession()) |s| s.cancelSelection();
    }
    self.setPressed(.none);
}

/// The tab shown. Only while there are tabs (`hasTabs`).
pub fn activeTab(self: *const App) *Tab {
    return self.tabs.items[self.active];
}

/// The active tab's focused pane, which gets input. Only while there
/// are tabs.
pub fn activeSession(self: *const App) *Session {
    return self.activeTab().focus;
}

/// Whether anything is shown in the terminal area. Without tabs, the
/// chrome alone takes input.
pub fn hasTabs(self: *const App) bool {
    return self.tabs.items.len > 0;
}

/// The active tab's focused pane, if there is one. Safe while `active`
/// points past the tabs, which it can between a change to them and the
/// fix-up after (a capture released there comes straight back here).
pub fn focusedSession(self: *const App) ?*Session {
    return if (self.active < self.tabs.items.len) self.activeSession() else null;
}

const Found = struct { tab: usize, s: *Session };

/// The session `id` names, and its tab.
fn findSession(self: *const App, id: u32) ?Found {
    for (self.tabs.items, 0..) |t, i| {
        if (t.findSession(id)) |s| return .{ .tab = i, .s = s };
    }
    return null;
}

/// The session showing `conn`'s pane `id`.
fn daemonSession(self: *const App, conn: *Daemon, id: Daemon.PaneRef) ?*Session {
    for (self.tabs.items) |t| {
        if (t.conn != conn) continue;
        if (t.findPane(id)) |s| return s;
    }
    return null;
}

fn tabIndex(self: *const App, t: *const Tab) ?usize {
    return std.mem.indexOfScalar(*Tab, self.tabs.items, @constCast(t));
}

/// The tab shown under the active one: the tab it floats over, else
/// itself. Only while there are tabs.
pub fn shownHost(self: *const App) *Tab {
    const t = self.activeTab();
    return if (t.float) |f| f.host else t;
}

/// Whether tab `t`'s panes are on screen: it's the tab shown, or a float
/// over that one that isn't down to a chip.
pub fn isShown(self: *const App, t: *const Tab) bool {
    if (self.active >= self.tabs.items.len) return false;
    const host = self.shownHost();
    if (t == host) return true;
    const f = t.float orelse return false;
    return f.host == host and !f.minimized;
}

/// The floats over `host`, bottom to top, in `buf`.
pub fn floatsOver(self: *const App, host: *const Tab, buf: *[max_floats]*Tab) []*Tab {
    var n: usize = 0;
    for (self.tabs.items) |t| {
        const f = t.float orelse continue;
        if (f.host != host or n == buf.len) continue;
        buf[n] = t;
        n += 1;
    }
    std.sort.insertion(*Tab, buf[0..n], {}, struct {
        fn lower(_: void, a: *Tab, b: *Tab) bool {
            return a.float.?.z < b.float.?.z;
        }
    }.lower);
    return buf[0..n];
}

/// Put float `t` on top of its host's others, restored, as squish does
/// when the focus goes to it: this window doesn't hear its own change.
fn raiseFloat(self: *App, t: *Tab) void {
    const f = if (t.float) |*f| f else return;
    var top: u32 = 0;
    for (self.tabs.items) |o| if (o != t) if (o.float) |of| if (of.host == f.host) {
        top = @max(top, of.z);
    };
    f.minimized = false;
    if (f.z <= top) f.z = top + 1;
    self.placement_stale = true;
}

/// Where float `f` is in the pane area: its rect's share of it, on whole
/// pixels.
fn floatFrame(self: *const App, f: Tab.Floating) Rect {
    const a = self.geometry.pane_area;
    const whole: f32 = 10000;
    const x0 = @round(a.w * @as(f32, @floatFromInt(f.rect.x)) / whole);
    const y0 = @round(a.h * @as(f32, @floatFromInt(f.rect.y)) / whole);
    const x1 = @round(a.w * @as(f32, @floatFromInt(@as(u32, f.rect.x) + f.rect.w)) / whole);
    const y1 = @round(a.h * @as(f32, @floatFromInt(@as(u32, f.rect.y) + f.rect.h)) / whole);
    return .{ .x = a.x + x0, .y = a.y + y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
}

/// The area tab `t`'s panes tile: the pane area, or a float's box under
/// its header, a gap in from its header, sides, and bottom: the gap
/// between its panes.
pub fn tabArea(self: *const App, t: *const Tab) Rect {
    const f = t.float orelse return self.geometry.pane_area;
    const box = self.floatFrame(f);
    const g = &self.geometry;
    const pad = g.gap;
    const top = @min(box.h, g.title_height + pad);
    return .{ .x = box.x + pad, .y = box.y + top, .w = @max(0, box.w - 2 * pad), .h = @max(0, box.h - top - pad) };
}

/// The tab whose divider (or corner) `i` of the placement is: the shown
/// one's come first, then each float's.
fn layerOf(self: *App, comptime field: []const u8, i: usize) *Tab {
    const p = self.placed();
    var t = self.shownHost();
    for (p.floats.items) |f| {
        if (i >= @field(f, field)) t = f.tab;
    }
    return t;
}

/// The place of the tab `target` names, if it's listed: a tab's row, or
/// a float's box or sidebar row.
fn tabIndexOf(self: *const App, target: Id.Target) ?usize {
    const key = switch (target) {
        .tab, .float => |k| k,
        else => return null,
    };
    for (self.tabs.items, 0..) |t, i| {
        if (t.key == key) return i;
    }
    return null;
}

/// The workspace `target` names, if it's listed.
fn workspaceOf(self: *App, target: Id.Target) ?*Workspace {
    return switch (target) {
        .workspace => |key| self.workspaceEntry(key),
        else => null,
    };
}

/// The session `target` names, and its tab.
fn sessionOf(self: *const App, target: Id.Target) ?Found {
    return switch (target) {
        .pane => |id| self.findSession(id),
        else => null,
    };
}

/// A `Tab.key` no tab has had.
fn nextTabKey(self: *App) u32 {
    if (self.next_tab_key == 0) self.next_tab_key = 1;
    const key = self.next_tab_key;
    self.next_tab_key +%= 1;
    return key;
}

/// What a new session shows.
const Target = union(enum) {
    /// A pane of a workspace squish holds for us.
    daemon: struct { conn: *Daemon, arrival: *const Daemon.Arrival },
    /// Nothing yet, on a host (its destination as the sidebar remembers
    /// it): standing in for its squish's panes until they come.
    waiting: []const u16,
    /// Why nothing can run, titled `title`.
    failed: struct { title: []const u16, why: []const u8 },
};

/// Connect to squish (or go on with `opened`) and show the workspaces the
/// last window did (else what squish has, else a new one running
/// `command`), making a tab of each of their tabs. If that fails, a tab
/// says why.
fn connectDaemon(self: *App, command: []const u16, opened: ?*Daemon) !void {
    const conn = if (opened) |c| begin: {
        c.begin(self.notify, self.shell.frameInterval(), self.daemonArea(), self.daemonSize(), command, self.shown.wanted(null)) catch |err| {
            log.err("attaching to squish failed: {}", .{err});
            c.deinit();
            return self.spawnFailed("couldn't attach to squish", err);
        };
        break :begin c;
    } else Daemon.connect(self.alloc, self.notify, self.shell.frameInterval(), self.daemonArea(), self.daemonSize(), command, self.shown.wanted(null)) catch |err| {
        log.err("connecting to squish failed: {}", .{err});
        return self.spawnFailed("couldn't start squish", err);
    };
    self.daemon = conn;
    self.workspacesChanged(conn);
    self.daemonChanged(conn);
    conn.start() catch |err| {
        log.err("starting squish's reader failed: {}", .{err});
        self.destroyTabs();
        self.dropWorkspacesOf(conn);
        conn.deinit();
        self.daemon = null;
        return self.spawnFailed("couldn't read from squish", err);
    };
    if (self.tabs.items.len == 0) return self.spawnFailed("squish showed nothing", error.NoPanes);
}

/// A local tab saying why nothing could run in it: `what`, failing with
/// `err`.
fn spawnFailed(self: *App, what: []const u8, err: anyerror) !void {
    var buf: [256]u8 = undefined;
    const why = std.fmt.bufPrint(&buf, "{s}: {t}", .{ what, err }) catch what;
    try self.spawnSession(.{ .failed = .{ .title = app_name, .why = why } });
}

/// Take up what `conn` sent: make sessions of the panes that arrived,
/// and lay out tabs as their workspaces have them, focused as squish
/// says: a pane we asked for (a new tab or split) is shown and focused;
/// a script's is added without taking focus.
fn daemonChanged(self: *App, conn: *Daemon) void {
    var taken = conn.take();
    defer taken.deinit(self.alloc);

    var arrived: std.AutoHashMapUnmanaged(Daemon.PaneRef, *Session) = .empty;
    defer arrived.deinit(self.alloc);
    for (taken.arrivals) |*a| {
        const s = self.createSession(.{ .daemon = .{ .conn = conn, .arrival = a } }, self.gridSize()) catch |err| {
            log.err("showing daemon pane {f} failed: {}", .{ a.pane, err });
            conn.release(a.pane);
            continue;
        };
        arrived.put(self.alloc, a.pane, s) catch {
            s.destroy();
            continue;
        };
    }
    for (taken.structures) |st| {
        const was_shown = if (self.workspaceIn(conn, st.id)) |w| w.shown else false;
        self.workspaceShown(conn, st);
        // One the user just showed or made is what they want to see.
        const key = if (self.workspaceIn(conn, st.id)) |w| w.key else 0;
        const wanted = (self.activate_ws != null and self.activate_ws.? == key) or (!was_shown and self.activate_new == conn);
        self.applyStructure(conn, st, &arrived) catch |err| log.err("laying out squish's tabs failed: {}", .{err});
        if (!wanted) continue;
        self.activate_ws = null;
        self.activate_new = null;
        for (self.tabs.items, 0..) |t, k| {
            if (t.conn == conn and t.ws == st.id and (t.id.eql(st.active_tab) or st.active_tab.isNone())) {
                self.activate(k);
                break;
            }
        }
    }
    // The blank browser pane Open browser asked for came, and is focused
    // as asked-for panes are: its URL bar is for typing in. Whatever
    // came instead (the split was refused) ends the asking.
    if (self.browser_asked == conn and taken.arrivals.len > 0) {
        self.browser_asked = null;
        if (self.hasTabs()) {
            const t = self.activeTab();
            if (t.conn == conn and t.focus.content == .browser) if (t.focus.daemonPane()) |p| for (taken.arrivals) |a| {
                if (a.pane.eql(p)) self.startUrl(t.focus);
            };
        }
    }
    // Panes no tab holds (which squish doesn't send) aren't shown.
    var left = arrived.valueIterator();
    while (left.next()) |s| s.*.destroy();

    self.closeIfNothingLeft();
    self.markDirty();
}

/// Nothing is shown, and nothing is left to show: close the window. A
/// hidden workspace with tabs keeps it open, empty, to show one from
/// the sidebar.
fn closeIfNothingLeft(self: *App) void {
    if (self.hasTabs()) return;
    for (self.workspaces.items) |w| if (w.tabs > 0 or w.shown) return;
    self.shell.postClose();
}

/// Take up what `conn`'s daemon said about its workspaces: keep the
/// list as it has it, and let go of the tabs of one it took away.
fn workspacesChanged(self: *App, conn: *Daemon) void {
    const events = conn.takeWorkspaces();
    defer {
        for (events) |*e| e.deinit(self.alloc);
        self.alloc.free(events);
    }
    for (events) |e| switch (e) {
        .list => |list| for (list) |w| self.workspaceInfo(conn, w),
        .created, .changed => |w| self.workspaceInfo(conn, w),
        .viewers => |v| if (self.workspaceIn(conn, v.id)) |w| {
            w.viewers = v.count;
        },
        .destroyed => |id| self.workspaceGone(conn, id),
        .attach_failed => |id| if (self.workspaceIn(conn, id)) |w| {
            w.shown = false;
            self.rememberShown();
        },
    };
    _ = self.ui.setHover(.none);
    self.markDirty();
}

/// Record what `conn`'s daemon said of its workspace `w`, adding it to
/// the list if it's new. Whether it's shown here is `workspaceShown`'s
/// to say: one attached at connect has a structure, which says so.
fn workspaceInfo(self: *App, conn: *Daemon, w: Daemon.WorkspaceInfo) void {
    const entry = self.workspaceIn(conn, w.id) orelse entry: {
        const name = self.alloc.dupe(u16, w.name) catch return;
        self.workspaces.append(self.alloc, .{ .key = self.nextWorkspaceKey(), .conn = conn, .id = w.id, .name = name, .tabs = 0, .viewers = 0, .shown = false }) catch {
            self.alloc.free(name);
            return;
        };
        break :entry &self.workspaces.items[self.workspaces.items.len - 1];
    };
    if (!std.mem.eql(u16, entry.name, w.name)) {
        const name = self.alloc.dupe(u16, w.name) catch return;
        self.alloc.free(entry.name);
        entry.name = name;
    }
    entry.tabs = w.tabs;
    if (w.viewers) |n| entry.viewers = n;
}

/// A structure came from `conn` for workspace `st`: it's shown here,
/// named and sized as the structure says.
fn workspaceShown(self: *App, conn: *Daemon, st: *const Daemon.Structure) void {
    self.workspaceInfo(conn, .{ .id = st.id, .name = st.name, .tabs = st.tabs.len, .active_tab = st.active_tab, .viewers = null });
    const entry = self.workspaceIn(conn, st.id) orelse return;
    if (!entry.shown) {
        entry.shown = true;
        self.rememberShown();
    }
}

/// `conn`'s workspace `id` is gone: so are its tabs here, and its row.
fn workspaceGone(self: *App, conn: *Daemon, id: u32) void {
    self.cancelDrag();
    var i: usize = 0;
    while (i < self.tabs.items.len) {
        const t = self.tabs.items[i];
        if (t.conn == conn and t.ws == id) self.dropTab(i) else i += 1;
    }
    if (self.workspaceIn(conn, id)) |w| self.forgetWorkspace(w.key);
    self.rememberShown();
    self.closeIfNothingLeft();
}

/// Take workspace `key` out of the list, closing whatever was about it.
fn forgetWorkspace(self: *App, key: u32) void {
    switch (self.mode) {
        .rename => |r| if (r.ws == key) self.cancelRename(),
        .confirm => |c| if (std.meta.eql(c.about, .{ .kill = key })) self.closeConfirm(),
        .menu => |m| if (std.meta.eql(m.target, Id.Target{ .workspace = key })) self.closeMenu(),
        // The palette lists what's there as it's drawn.
        .terminal, .connect, .url, .name, .search, .palette => {},
    }
    if (self.activate_ws == key) self.activate_ws = null;
    for (self.workspaces.items, 0..) |w, k| {
        if (w.key != key) continue;
        self.alloc.free(w.name);
        _ = self.workspaces.orderedRemove(k);
        break;
    }
    _ = self.ui.setHover(.none);
    self.markDirty();
}

/// Connection `conn` is lost: its workspaces can't be shown or hidden
/// any more, so their rows go. Its tabs stay, saying so (a host's until
/// a new connection there replaces them), and what was shown stays
/// remembered for the next connection to the same daemon.
fn dropWorkspacesOf(self: *App, conn: *const Daemon) void {
    var i: usize = 0;
    while (i < self.workspaces.items.len) {
        const w = self.workspaces.items[i];
        if (w.conn == conn) self.forgetWorkspace(w.key) else i += 1;
    }
    if (self.activate_new == conn) self.activate_new = null;
    if (self.browser_asked == conn) self.browser_asked = null;
}

/// The listed workspace `key` names.
fn workspaceEntry(self: *const App, key: u32) ?*Workspace {
    for (self.workspaces.items) |*w| {
        if (w.key == key) return w;
    }
    return null;
}

/// `conn`'s workspace `id`, if it's listed.
fn workspaceIn(self: *const App, conn: *const Daemon, id: u32) ?*Workspace {
    for (self.workspaces.items) |*w| {
        if (w.conn == conn and w.id == id) return w;
    }
    return null;
}

fn nextWorkspaceKey(self: *App) u32 {
    if (self.next_workspace_key == 0) self.next_workspace_key = 1;
    const key = self.next_workspace_key;
    self.next_workspace_key +%= 1;
    return key;
}

/// Remember which workspaces are shown on each daemon, for the next
/// window. A lost connection's set stays as it was, for the next
/// connection to that daemon.
fn rememberShown(self: *App) void {
    if (self.daemon) |conn| if (!conn.isLost()) self.rememberShownOn(conn, null);
    for (self.remotes.items) |r| {
        if (r.conn.attachState() != .attached or r.conn.isLost()) continue;
        self.rememberShownOn(r.conn, r.conn.hostDest().?);
    }
}

/// Remember the workspaces shown on `conn`, the daemon on host `dest` or
/// the local one for null.
fn rememberShownOn(self: *App, conn: *const Daemon, dest: ?[]const u16) void {
    var ids: [64]u32 = undefined;
    var n: usize = 0;
    for (self.workspaces.items) |w| {
        if (w.conn != conn or !w.shown or n == ids.len) continue;
        ids[n] = w.id;
        n += 1;
    }
    self.shown.set(dest, conn.pid, ids[0..n]);
}

/// Show workspace `key`: attach it, so its tabs come (`daemon_posted`).
fn showWorkspace(self: *App, key: u32) void {
    const entry = self.workspaceEntry(key) orelse return;
    const conn = entry.conn;
    if (entry.shown or conn.isLost()) return;
    conn.attach(entry.id, self.daemonArea()) catch |err| return log.err("showing workspace {d} failed: {}", .{ entry.id, err });
    entry.shown = true;
    self.activate_ws = key;
    self.rememberShown();
    self.markDirty();
}

/// Show shown workspace `ws`'s active tab, as squish last said (a float,
/// raised, if that's what it is), else its first docked one. Nothing for
/// a workspace with no tabs here yet.
fn activateWorkspace(self: *App, ws: *const Workspace) void {
    var first: ?usize = null;
    for (self.tabs.items, 0..) |t, i| {
        if (t.conn != ws.conn or t.ws != ws.id) continue;
        if (t.id.eql(ws.active_tab)) return self.activate(i);
        if (first == null and t.float == null) first = i;
    }
    if (first) |i| self.activate(i);
}

/// A workspace's row was clicked. With the tabs in the sidebar the row
/// folds its tabs away by hiding the workspace, and shows it again; with
/// them on top the row picks the workspace whose tabs the strip lists
/// (hiding it is in its menu).
fn workspaceClicked(self: *App, ws: *const Workspace) void {
    if (!ws.shown) return self.showWorkspace(ws.key);
    switch (self.ui.tabs) {
        .top => self.activateWorkspace(ws),
        .sidebar => self.hideWorkspace(ws.key),
    }
}

/// Hide workspace `key`: let go of its tabs, which its squish keeps
/// running.
fn hideWorkspace(self: *App, key: u32) void {
    const entry = self.workspaceEntry(key) orelse return;
    const conn = entry.conn;
    if (!entry.shown) return;
    self.cancelDrag();
    var i: usize = 0;
    while (i < self.tabs.items.len) {
        const t = self.tabs.items[i];
        if (t.conn == conn and t.ws == entry.id) self.dropTab(i) else i += 1;
    }
    conn.detach(entry.id);
    entry.shown = false;
    // Shown again, its structure says.
    entry.active_tab = .none;
    self.rememberShown();
    _ = self.ui.setHover(.none);
    self.closeIfNothingLeft();
    self.markDirty();
}

/// Make a workspace on `conn` with a tab running its shell, shown here.
fn newWorkspace(self: *App, conn: *Daemon) void {
    conn.newWorkspace(&.{}, self.daemonCommand(conn)) catch |err| return log.err("new workspace failed: {}", .{err});
    self.activate_new = conn;
}

/// Ask before killing workspace `key`, unless it has nothing running.
fn askKillWorkspace(self: *App, key: u32) void {
    const entry = self.workspaceEntry(key) orelse return;
    if (entry.tabs == 0) return entry.conn.killWorkspace(entry.id);
    self.cancelConnect();
    self.cancelRename();
    self.closeConfirm();
    self.closePalette();
    self.mode = .{ .confirm = .{ .about = .{ .kill = key }, .dialog = undefined } };
    const c = &self.mode.confirm;
    const prefix = std.unicode.utf8ToUtf16LeStringLiteral("Kill workspace \u{201c}");
    const suffix = std.unicode.utf8ToUtf16LeStringLiteral("\u{201d}?");
    const name = entry.name[0..@min(entry.name.len, c.title.len - prefix.len - suffix.len)];
    @memcpy(c.title[0..prefix.len], prefix);
    @memcpy(c.title[prefix.len..][0..name.len], name);
    @memcpy(c.title[prefix.len + name.len ..][0..suffix.len], suffix);
    var utf8: [96]u8 = undefined;
    const text = std.fmt.bufPrint(&utf8, "Its {d} tab{s} and everything running in them will end.", .{ entry.tabs, if (entry.tabs == 1) "" else "s" }) catch "Everything running in it will end.";
    const text_len = std.unicode.utf8ToUtf16Le(&c.text, text) catch 0;
    c.dialog = .{
        .icon = .warning,
        .danger = true,
        .title = c.title[0 .. prefix.len + name.len + suffix.len],
        .text = c.text[0..text_len],
    };
    c.dialog.addButton(.{ .label = std.unicode.utf8ToUtf16LeStringLiteral("Cancel"), .action = .cancel, .style = .primary });
    c.dialog.addButton(.{ .label = std.unicode.utf8ToUtf16LeStringLiteral("Kill"), .action = .accept, .style = .danger });
    c.dialog.focus = .{ .button = 0 };
    _ = self.ui.setHover(.none);
    self.resetBlink();
    self.markDirty();
}

/// Whether a newer build than the daemon's is waiting: the local
/// daemon runs an older build than the squish.exe beside us, or host
/// `host`'s daemon another build than the one the local daemon
/// installed there. The sidebar shows an upgrade button then.
pub fn upgradeWaiting(self: *App, host: ?usize) bool {
    const conn = self.daemon orelse return false;
    if (conn.isLost()) return false;
    const h = host orelse return conn.olderBuild();
    if (conn.upgrade_never) return false;
    const e = self.hostEntry(self.hosts.items.items[h]) orelse return false;
    if (e.state != .connected or e.build.len == 0) return false;
    const r = self.remoteOn(e.dest) orelse return false;
    if (r.conn.attachState() != .attached) return false;
    const theirs = r.conn.buildId();
    return theirs.len > 0 and !std.mem.eql(u8, theirs, e.build);
}

/// Ask before replacing the daemon (host `host`'s, or the local one)
/// with the newer build: the programs in its panes end; the layout and
/// shells come back.
fn askUpgrade(self: *App, host: ?u32) void {
    self.cancelConnect();
    self.cancelRename();
    self.closeConfirm();
    self.closePalette();
    self.closeMenu();
    self.mode = .{ .confirm = .{ .about = .{ .upgrade = host }, .dialog = undefined } };
    const c = &self.mode.confirm;
    const where: []const u16 = if (host) |id| (if (self.hostEntryById(id)) |e| Hosts.label(e.dest) else L("the host")) else L("this machine");
    const prefix = L("Upgrade squish on ");
    const suffix = L("?");
    const name = where[0..@min(where.len, c.title.len - prefix.len - suffix.len)];
    @memcpy(c.title[0..prefix.len], prefix);
    @memcpy(c.title[prefix.len..][0..name.len], name);
    @memcpy(c.title[prefix.len + name.len ..][0..suffix.len], suffix);
    const text = L("Its panes come back where they were, but the programs running in them end.");
    @memcpy(c.text[0..text.len], text);
    c.dialog = .{
        .icon = .warning,
        .danger = true,
        .title = c.title[0 .. prefix.len + name.len + suffix.len],
        .text = c.text[0..text.len],
    };
    c.dialog.addButton(.{ .label = L("Cancel"), .action = .cancel, .style = .primary });
    c.dialog.addButton(.{ .label = L("Upgrade"), .action = .accept, .style = .danger });
    c.dialog.focus = .{ .button = 0 };
    _ = self.ui.setHover(.none);
    self.resetBlink();
    self.markDirty();
}

/// Ask before restarting the local daemon: as an upgrade, the programs
/// in its panes end; the layout and shells come back.
fn askRestart(self: *App) void {
    self.cancelConnect();
    self.cancelRename();
    self.closeConfirm();
    self.closePalette();
    self.closeMenu();
    self.mode = .{ .confirm = .{ .about = .restart, .dialog = undefined } };
    const c = &self.mode.confirm;
    const title = L("Restart squish?");
    @memcpy(c.title[0..title.len], title);
    const text = L("Its panes come back where they were, but the programs running in them end.");
    @memcpy(c.text[0..text.len], text);
    c.dialog = .{
        .icon = .warning,
        .danger = true,
        .title = c.title[0..title.len],
        .text = c.text[0..text.len],
    };
    c.dialog.addButton(.{ .label = L("Cancel"), .action = .cancel, .style = .primary });
    c.dialog.addButton(.{ .label = L("Restart"), .action = .accept, .style = .danger });
    c.dialog.focus = .{ .button = 0 };
    _ = self.ui.setHover(.none);
    self.resetBlink();
    self.markDirty();
}

/// Replace the daemon (host `host`'s, or the local one) with the newer
/// build, or restart the local one, as the dialog agreed.
fn upgradeNow(self: *App, host: ?u32) void {
    const conn = self.daemon orelse return;
    if (conn.isLost()) return;
    if (host) |id| {
        conn.hostUpgrade(id) catch |err| log.err("upgrading squish on host {d} failed: {}", .{ id, err });
    } else {
        conn.relaunch() catch |err| log.err("replacing squish failed: {}", .{err});
    }
}

/// Browser pane `s`'s page at `site` asks to `what`: ask the user, unless
/// a dialog is up already. Returns false if not asked.
pub fn askPermission(self: *App, s: *Session, site: []const u16, what: []const u8) bool {
    if (self.mode == .confirm or s.login != null) return false;
    self.cancelConnect();
    self.cancelRename();
    self.cancelUrl();
    self.cancelSearch(false);
    self.closeMenu();
    self.closePalette();
    self.mode = .{ .confirm = .{ .about = .{ .permission = s.id }, .dialog = undefined } };
    const c = &self.mode.confirm;
    var title: std.ArrayList(u16) = .initBuffer(&c.title);
    title.appendSliceBounded(site[0..@min(site.len, c.title.len / 2)]) catch {};
    title.appendSliceBounded(L(" wants to ")) catch {};
    for (what) |ch| title.appendBounded(ch) catch break;
    var text: std.ArrayList(u16) = .initBuffer(&c.text);
    const page = s.title();
    if (page.len > 0) {
        text.appendSliceBounded(L("Asked by \u{201c}")) catch {};
        text.appendSliceBounded(page[0..@min(page.len, c.text.len - 16)]) catch {};
        text.appendSliceBounded(L("\u{201d}.")) catch {};
    }
    c.dialog = .{ .icon = .warning, .title = title.items, .text = text.items };
    c.dialog.addButton(.{ .label = L("Deny"), .action = .cancel });
    c.dialog.addButton(.{ .label = L("Allow"), .action = .accept, .style = .primary });
    c.dialog.focus = .{ .button = 0 };
    _ = self.ui.setHover(.none);
    self.resetBlink();
    self.markDirty();
    return true;
}

/// Act on the kill or permission dialog's button.
fn confirmAction(self: *App, action: Dialog.Action) void {
    const about = switch (self.mode) {
        .confirm => |c| c.about,
        else => return,
    };
    switch (about) {
        .kill => |ws| if (action == .accept) if (self.workspaceEntry(ws)) |w| w.conn.killWorkspace(w.id),
        .upgrade => |host| if (action == .accept) self.upgradeNow(host),
        .restart => if (action == .accept) self.upgradeNow(null),
        .permission => |id| {
            // Closed first, which would deny.
            self.mode = .terminal;
            if (self.findSession(id)) |f| self.shell.webAnswer(f.s, if (action == .accept) .allow else .deny);
            _ = self.ui.setHover(.none);
            self.markDirty();
            return;
        },
    }
    self.closeConfirm();
}

/// Close the kill or permission dialog; a permission it asked about is
/// denied.
fn closeConfirm(self: *App) void {
    const c = switch (self.mode) {
        .confirm => |c| c,
        else => return,
    };
    self.mode = .terminal;
    switch (c.about) {
        .kill, .upgrade, .restart => {},
        .permission => |id| if (self.findSession(id)) |f| self.shell.webAnswer(f.s, .dismiss),
    }
    _ = self.ui.setHover(.none);
    self.markDirty();
}

/// Whether the permission dialog's question is still open: its pane's
/// page may have gone, or its browser, which answered it.
fn confirmStillAsks(self: *App) bool {
    const c = switch (self.mode) {
        .confirm => |c| c,
        else => return true,
    };
    const id = switch (c.about) {
        .kill, .upgrade, .restart => return true,
        .permission => |id| id,
    };
    const f = self.findSession(id) orelse return false;
    const b = f.s.browser() orelse return false;
    return b.asking;
}

/// Edit workspace `key`'s name in its row.
fn startRename(self: *App, key: u32) void {
    const entry = self.workspaceEntry(key) orelse return;
    self.cancelConnect();
    self.closeConfirm();
    self.closePalette();
    self.mode = .{ .rename = .{ .ws = key, .field = .{} } };
    const field = &self.mode.rename.field;
    field.insert(entry.name);
    field.press(.select_all, false, false);
    _ = self.ui.setHover(.none);
    self.resetBlink();
    self.markDirty();
}

fn cancelRename(self: *App) void {
    if (self.mode != .rename) return;
    self.mode = .terminal;
    self.markDirty();
}

/// Send the name in the field and close it. The name comes back from
/// squish.
fn submitRename(self: *App) void {
    const r = switch (self.mode) {
        .rename => |*r| r,
        else => return,
    };
    const name = std.mem.trim(u16, r.field.text(), &.{ ' ', '\t' });
    if (name.len > 0) if (self.workspaceEntry(r.ws)) |w| {
        w.conn.renameWorkspace(w.id, name) catch |err| log.err("renaming workspace {d} failed: {}", .{ w.id, err });
    };
    self.cancelRename();
}

/// A key down while a workspace's name is being edited. Returns false
/// for keys it doesn't take.
fn renameKey(self: *App, field: *TextField, vk: u32) bool {
    switch (vk) {
        win32.VK_RETURN => self.submitRename(),
        win32.VK_ESCAPE => self.cancelRename(),
        else => if (!self.editKey(field, vk, true)) return false,
    }
    self.keyHandled();
    return true;
}

/// A key down for the kill dialog. Returns false for keys it doesn't
/// take.
fn confirmKey(self: *App, d: *Dialog, vk: u32) bool {
    switch (vk) {
        win32.VK_RETURN => if (d.enterAction()) |action| self.confirmAction(action),
        win32.VK_SPACE => if (d.focusedButton()) |b| self.confirmAction(b.action) else return false,
        // Dismissed: a page asking isn't answered for good.
        win32.VK_ESCAPE => self.closeConfirm(),
        win32.VK_TAB => if (self.shell.keyDown(win32.VK_CONTROL)) return false else d.cycleFocus(!self.shell.keyDown(win32.VK_SHIFT)),
        else => return false,
    }
    self.keyHandled();
    return true;
}

/// Open `target`'s context menu at `anchor`, with the entries for what
/// it is now. Takes the keyboard from a field or dialog.
fn openMenu(self: *App, target: Id.Target, anchor: Menu.Anchor) void {
    var m: Menu = .{ .target = target, .anchor = anchor, .keys = self.keymap.bindings.items };
    switch (target) {
        // Local's header makes a workspace, or a tab with no daemon to
        // list workspaces, as its button does.
        .local => if (self.sectionCount(0) == 0)
            m.add(.{ .label = L("New tab"), .icon = .plus, .action = .{ .part = .new_tab } })
        else
            m.add(.{ .label = L("New workspace"), .icon = .plus, .action = .{ .part = .new_tab } }),
        .workspace => |key| {
            const w = self.workspaceEntry(key) orelse return;
            m.add(.{ .label = L("New tab"), .icon = .plus, .action = .{ .part = .new_tab } });
            m.separator();
            if (w.shown)
                m.add(.{ .label = L("Hide"), .icon = .eye_off, .action = .{ .part = .hide } })
            else
                m.add(.{ .label = L("Show"), .icon = .eye, .action = .{ .part = .show } });
            m.add(.{ .label = L("Rename"), .icon = .pencil, .action = .{ .part = .rename } });
            m.separator();
            m.add(.{ .label = L("Kill"), .icon = .trash, .action = .{ .part = .kill }, .danger = true });
        },
        // A host's header makes a workspace there, as its button does,
        // once the host is connected.
        .host => |h| {
            if (h >= self.hosts.items.items.len) return;
            const live = self.hostLive(h);
            m.add(.{ .label = if (live) L("New workspace") else L("Connect"), .icon = if (live) .plus else .plug, .action = .{ .part = .new_tab } });
            m.separator();
            if (live) m.add(.{ .label = L("Disconnect"), .icon = .unplug, .action = .{ .part = .disconnect } });
            m.add(.{ .label = L("Forget host"), .icon = .x, .action = .{ .part = .forget }, .disabled = self.hostInUse(h) });
        },
        .tab => {
            const i = self.tabIndexOf(target) orelse return;
            if (self.canFloatOver(self.tabs.items[i])) {
                m.add(.{ .label = L("Float over current tab"), .icon = .app_window, .action = .{ .part = .float } });
                m.separator();
            }
            m.add(.{ .label = L("Close tab"), .icon = .x, .action = .{ .part = .close }, .danger = true });
        },
        // A float's header, or its row in the sidebar while minimized.
        .float => {
            const i = self.tabIndexOf(target) orelse return;
            const f = self.tabs.items[i].float orelse return;
            if (f.minimized)
                m.add(.{ .label = L("Restore"), .icon = .maximize_2, .action = .{ .part = .chip } })
            else
                m.add(.{ .label = L("Minimize"), .icon = .minimize_2, .action = .{ .part = .minimize } });
            m.add(.{ .label = L("Dock tab"), .icon = .square_arrow_down_left, .action = .{ .part = .dock } });
            m.separator();
            m.add(.{ .label = L("Close tab"), .icon = .x, .action = .{ .part = .close }, .danger = true });
        },
        .pane => {
            const found = self.sessionOf(target) orelse return;
            const s = found.s;
            const t = self.tabs.items[found.tab];
            // Only squish's panes split and zoom.
            const in_squish = s.daemonPane() != null;
            m.add(.{ .label = L("Copy"), .icon = .copy, .action = .{ .binding = .copy_to_clipboard }, .disabled = !s.hasSelection() });
            m.add(.{ .label = L("Paste"), .icon = .clipboard, .action = .{ .binding = .paste_from_clipboard }, .disabled = !self.shell.clipboardHasText() });
            m.separator();
            m.add(.{ .label = L("Split right"), .icon = .columns_2, .action = .{ .binding = .{ .new_split = .right } }, .disabled = !in_squish });
            m.add(.{ .label = L("Split down"), .icon = .rows_2, .action = .{ .binding = .{ .new_split = .down } }, .disabled = !in_squish });
            if (t.count() > 1) {
                const zoomed = t.zoom == s;
                m.add(.{ .label = if (zoomed) L("Unzoom") else L("Zoom"), .icon = if (zoomed) .minimize_2 else .maximize_2, .action = .{ .binding = .toggle_split_zoom } });
            }
            m.separator();
            m.add(.{ .label = L("Open browser"), .icon = .globe, .action = .{ .part = .open_browser }, .disabled = !in_squish });
            if (self.recording != null)
                m.add(.{ .label = L("Stop recording"), .icon = .square, .action = .{ .binding = .{ .toggle_recording = .{} } } })
            else
                m.add(.{ .label = L("Record"), .icon = .circle, .action = .{ .binding = .{ .toggle_recording = .{} } }, .disabled = s.content != .terminal });
            if (t.float != null) {
                m.add(.{ .label = L("Dock tab"), .icon = .square_arrow_down_left, .action = .{ .part = .dock } });
            } else if (in_squish and self.canFloatPane(t)) {
                m.add(.{ .label = L("Float"), .icon = .app_window, .action = .{ .part = .float } });
            }
            m.separator();
            m.add(.{ .label = L("Close pane"), .icon = .x, .action = .{ .binding = .close_surface }, .danger = true });
        },
        else => return,
    }
    self.cancelConnect();
    self.cancelRename();
    self.closeConfirm();
    self.closePalette();
    self.mode = .{ .menu = m };
    self.hideTip();
    _ = self.ui.setHover(.none);
    self.setPressed(.none);
    self.markDirty();
}

fn closeMenu(self: *App) void {
    if (self.mode != .menu) return;
    self.mode = .terminal;
    _ = self.ui.setHover(.none);
    self.setPressed(.none);
    self.markDirty();
}

/// Whether the open menu is still about something that's listed. What
/// it was about can go while it's open: a tab closed by another window,
/// a workspace killed.
fn menuTargetExists(self: *App) bool {
    const target = switch (self.mode) {
        .menu => |m| m.target,
        else => return true,
    };
    return switch (target) {
        .local => true,
        .host => |h| h < self.hosts.items.items.len,
        .workspace => |key| self.workspaceEntry(key) != null,
        .tab, .float => self.tabIndexOf(target) != null,
        .pane => self.sessionOf(target) != null,
        else => false,
    };
}

/// A right click came up at `pos`: open the menu of the row or pane
/// there, in place of any open. A field being edited keeps its click,
/// and a browser's page keeps it too: its browser got the click
/// (`paneMouse`) and shows its own menu, so squish's would be a second.
/// The pane's chrome still opens squish's.
fn contextMenu(self: *App, pos: win32.POINT) void {
    self.closeMenu();
    const hit = self.hitAt(pos);
    if (hit.part == .field) return;
    if (hit.part == .terminal) if (self.shownPane(hit.target)) |s| if (s.browser()) |b| if (b.live()) return;
    switch (hit.target) {
        .local, .host, .workspace, .tab, .pane, .float => {},
        else => return,
    }
    self.openMenu(hit.target, .{ .point = .{ .x = @floatFromInt(pos.x), .y = @floatFromInt(pos.y) } });
}

/// Open the focused pane's menu under its title strip, for the Menu key.
fn menuForFocused(self: *App) void {
    const s = self.focusedSession() orelse return;
    const p = self.placed().find(s) orelse return;
    const strip: Rect = .{ .x = p.frame.x, .y = p.frame.y, .w = p.frame.w, .h = self.geometry.title_height };
    self.openMenu(.{ .pane = s.id }, .{ .below = strip });
}

/// Act on the open menu's entry `i`: close the menu, then do what the
/// entry says, as a click on the control would, or the key.
fn chooseItem(self: *App, i: usize) void {
    const m = switch (self.mode) {
        .menu => |m| m,
        else => return,
    };
    const e = m.entry(i) orelse return;
    if (e.disabled) return;
    self.closeMenu();
    switch (e.action) {
        .part => |part| self.widgetClick(.{ .target = m.target, .part = part }),
        .binding => |action| {
            // Bindings act on the focused pane: a pane's menu makes it so.
            if (m.target == .pane) self.showPane(m.target);
            _ = self.runAction(action);
        },
    }
}

/// A key down for a context menu. Returns false for keys it doesn't
/// take.
fn menuKey(self: *App, m: *Menu, vk: u32) bool {
    switch (vk) {
        win32.VK_DOWN => m.moveFocus(true),
        win32.VK_UP => m.moveFocus(false),
        win32.VK_HOME => m.focusEnd(true),
        win32.VK_END => m.focusEnd(false),
        win32.VK_RETURN, win32.VK_SPACE => if (m.focus) |i| self.chooseItem(i) else return false,
        win32.VK_ESCAPE => self.closeMenu(),
        else => return false,
    }
    self.keyHandled();
    return true;
}

/// The sidebar's sections, each a header with its workspaces' rows and
/// then its tabs in no workspace: Local is 0, and remembered host `h` is
/// 1 + h. The section `conn`'s workspaces are listed in, if their host
/// is remembered (one isn't forgotten while a connection to it lives).
pub fn sectionOf(self: *const App, conn: *const Daemon) ?usize {
    const dest = conn.hostDest() orelse return 0;
    return 1 + (self.hosts.indexOf(dest) orelse return null);
}

/// The section tab `t` is listed in, by where its focused pane runs.
fn sectionOfTab(self: *const App, t: *const Tab) usize {
    const dest = t.focus.hostDest() orelse return 0;
    return 1 + (self.hosts.indexOf(dest) orelse return 0);
}

/// How many workspaces section `s` lists.
pub fn sectionCount(self: *const App, s: usize) usize {
    var n: usize = 0;
    for (self.workspaces.items) |w| {
        if (self.sectionOf(w.conn) == s) n += 1;
    }
    return n;
}

/// The sidebar's groups, which order the tabs: each section's
/// workspaces in the list's order, then its tabs in no workspace. The
/// first group of section `s`.
fn sectionBase(self: *const App, s: usize) usize {
    var g: usize = 0;
    for (0..s) |k| g += self.sectionCount(k) + 1;
    return g;
}

/// The group of section `s`'s tabs in no workspace: after its
/// workspaces'.
pub fn noneGroup(self: *const App, s: usize) usize {
    return self.sectionBase(s) + self.sectionCount(s);
}

/// The sidebar group of workspace `key`, if it's listed.
pub fn workspaceGroup(self: *const App, key: u32) ?usize {
    const target = self.workspaceEntry(key) orelse return null;
    const s = self.sectionOf(target.conn) orelse return null;
    var i: usize = 0;
    for (self.workspaces.items) |w| {
        if (w.key == key) return self.sectionBase(s) + i;
        if (self.sectionOf(w.conn) == s) i += 1;
    }
    return null;
}

/// Lay out `conn`'s tabs of workspace `st.id` as `st` has them, in its
/// order: replace the trees of tabs we have, add tabs we don't, and drop
/// tabs and panes it no longer has. Its focus is squish's, shared with
/// every window on the workspace: each tab's focused and zoomed pane,
/// and the tab shown, which is followed when one of the workspace's tabs
/// is the one shown here. Sessions placed from `arrived` are taken out
/// of it.
fn applyStructure(self: *App, conn: *Daemon, st: *const Daemon.Structure, arrived: *std.AutoHashMapUnmanaged(Daemon.PaneRef, *Session)) !void {
    const alloc = self.alloc;
    self.cancelDrag();
    const was_active: ?*Tab = if (self.tabs.items.len > 0) self.activeTab() else null;
    const was_focus: ?*Session = if (was_active) |t| t.focus else null;
    const shown_ws = if (was_active) |t| t.conn == conn and t.ws == st.id else false;
    // Its focus is squish's unless a focus call of ours was out when it
    // was read, or went out since: squish doesn't tell us our own.
    const focus_known = st.focus_known and st.focus_seq == conn.focus_sent;

    const Lookup = struct {
        app: *App,
        conn: *Daemon,
        arrived: *std.AutoHashMapUnmanaged(Daemon.PaneRef, *Session),
        pub fn session(l: @This(), id: Daemon.PaneRef) ?*Session {
            return l.arrived.get(id) orelse l.app.daemonSession(l.conn, id);
        }
    };
    const lookup: Lookup = .{ .app = self, .conn = conn, .arrived = arrived };
    const roots = try alloc.alloc(?Tab.Node, st.tabs.len);
    defer alloc.free(roots);
    @memset(roots, null);
    defer for (roots) |r| if (r) |n| Tab.freeNode(alloc, n);
    var used: std.AutoHashMapUnmanaged(*Session, void) = .empty;
    defer used.deinit(alloc);
    for (st.tabs, roots) |lt, *root| {
        root.* = try Tab.fromLayout(alloc, lt.root, lookup);
        const node = root.* orelse continue;
        var walk: Tab = .{ .id = .none, .root = node, .focus = Tab.first(node) };
        var it = walk.iterator();
        while (it.next()) |s| try used.put(alloc, s, {});
    }
    try self.tabs.ensureUnusedCapacity(alloc, st.tabs.len);

    // Panes of ours squish no longer has, freed once no tree holds them.
    var dropped: std.ArrayList(*Session) = .empty;
    defer dropped.deinit(alloc);
    for (self.tabs.items) |t| {
        if (t.conn != conn or t.ws != st.id) continue;
        var it = t.iterator();
        while (it.next()) |s| if (!used.contains(s)) try dropped.append(alloc, s);
    }

    // The workspace's tabs as squish orders them: ours with their new
    // trees, and new ones. Each takes squish's focus, unless a focus call
    // of ours is still out, which it may predate.
    var ordered: std.ArrayList(*Tab) = .empty;
    defer ordered.deinit(alloc);
    try ordered.ensureTotalCapacity(alloc, st.tabs.len);
    for (st.tabs, roots) |lt, *root| {
        const node = root.* orelse continue;
        const t = for (self.tabs.items) |t| {
            if (t.conn != conn or t.ws != st.id or !t.id.eql(lt.id)) continue;
            t.setRoot(alloc, node);
            break t;
        } else try Tab.create(alloc, self.nextTabKey(), conn, st.id, lt.id, node, Tab.first(node));
        root.* = null;
        ordered.appendAssumeCapacity(t);
        if (focus_known) {
            if (t.findPane(lt.focus)) |s| t.focus = s;
            t.zoom = if (!lt.zoomed.isNone()) t.findPane(lt.zoomed) else null;
            t.sent_focus = focusOf(t);
            // The panes that had the focus, the latest marked last.
            var k = lt.recent.len;
            while (k > 0) {
                k -= 1;
                if (t.findPane(lt.recent[k])) |s| s.focused = self.focusMoved();
            }
        }
    }
    // They go where the workspace's tabs were, else at the end of their
    // group; the tabs squish no longer has go.
    var at: ?usize = null;
    var i: usize = 0;
    while (i < self.tabs.items.len) {
        const t = self.tabs.items[i];
        if (t.conn != conn or t.ws != st.id) {
            i += 1;
            continue;
        }
        if (at == null) at = i;
        _ = self.tabs.orderedRemove(i);
        if (std.mem.indexOfScalar(*Tab, ordered.items, t) == null) t.destroy(alloc);
    }
    if (ordered.items.len > 0) {
        const from = at orelse self.groupEnd(self.groupOf(ordered.items[0]));
        for (ordered.items, 0..) |t, k| self.tabs.insertAssumeCapacity(from + k, t);
    }
    // Floats find their hosts among the workspace's tabs, one level deep.
    for (st.tabs) |lt| {
        const t = for (ordered.items) |o| {
            if (o.id.eql(lt.id)) break o;
        } else continue;
        t.float = null;
        const f = lt.float orelse continue;
        const host = for (ordered.items) |o| {
            if (o.id.eql(f.over)) break o;
        } else continue;
        if (host != t) t.float = .{ .host = host, .rect = f.rect, .minimized = f.minimized, .z = f.z };
    }
    for (ordered.items) |t| if (t.float) |f| if (f.host.float != null) {
        t.float = null;
    };

    if (was_focus) |f| if (std.mem.indexOfScalar(*Session, dropped.items, f) != null) {
        // First: releasing the capture comes back as `capture_lost`.
        const had_mouse = self.mouse_in_terminal;
        self.mouse_in_terminal = false;
        if (had_mouse) self.shell.releaseMouse();
    };
    // Some may be placed.
    self.placement_stale = true;
    for (dropped.items) |s| s.destroy();
    var kept = used.keyIterator();
    while (kept.next()) |s| if (s.*.daemonPane()) |id| {
        _ = arrived.remove(id);
    };

    _ = self.ui.setHover(.none);
    self.middle_pressed = null;
    for (self.tabs.items) |t| self.layoutTab(t);
    if (focus_known) self.setActiveTabIn(conn, st.id, st.active_tab);
    if (self.tabs.items.len == 0) {
        self.active = 0;
        self.showTitle();
        self.updateSpinner();
        return;
    }

    // Where the active tab was, if it's still here; else the one in its
    // place. squish's active tab is followed while this workspace's tabs
    // are what's shown: a tab of another workspace or daemon stays.
    const still: ?usize = if (was_active) |t| self.tabIndex(t) else null;
    var active = still orelse @min(self.active, self.tabs.items.len - 1);
    if (focus_known) {
        if (still == null or shown_ws) for (self.tabs.items, 0..) |t, k| {
            if (t.conn == conn and t.ws == st.id and t.id.eql(st.active_tab)) active = k;
        };
    }
    self.active = active;
    const now_focus = self.activeTab().focus;
    if (now_focus == was_focus) return;
    // The pane that lost the focus hears, if it's still here.
    if (was_focus) |f| if (self.focused and still != null and was_active.?.contains(f)) f.reportFocus(false);
    self.activated();
}

/// A tab's focus as `workspace.focus` takes it.
fn focusOf(t: *const Tab) Daemon.Focus {
    return .{
        .tab = t.id,
        .pane = t.focus.daemonPane() orelse .none,
        .zoomed = if (t.zoom) |z| z.daemonPane() orelse .none else .none,
    };
}

/// Tell the active tab's daemon where the focus is, if that's news to
/// it: the tab shown, its focused pane, and its zoom. Every other window
/// on the workspace follows. After anything that moves them.
fn syncFocus(self: *App) void {
    if (self.tabs.items.len == 0) return;
    const t = self.activeTab();
    const conn = t.conn orelse return;
    const f = focusOf(t);
    if (f.pane.isNone()) return;
    if (self.activeTabIn(conn, t.ws).eql(t.id) and t.sent_focus != null and std.meta.eql(t.sent_focus.?, f)) return;
    t.sent_focus = f;
    self.setActiveTabIn(conn, t.ws, t.id);
    conn.focus(f) catch |err| log.warn("telling squish the focus failed: {}", .{err});
}

/// The grid a daemon pane gets: the terminal area, as for any session.
fn daemonSize(self: *const App) Daemon.Size {
    const grid = self.gridSize();
    const cell = self.geometry.cell;
    return .{ .cols = grid.cols, .rows = grid.rows, .cell_width = cell.width, .cell_height = cell.height };
}

/// The pixels a tab's panes share, inside the padding, and the cell size
/// of panes that haven't said their own.
fn daemonArea(self: *const App) Daemon.Area {
    const size = self.geometry.terminal;
    const pad = self.geometry.padding;
    const cell = self.geometry.cell;
    return .{
        .width = size.width -| pad.left -| pad.right,
        .height = size.height -| pad.top -| pad.bottom,
        .cell_width = cell.width,
        .cell_height = cell.height,
    };
}

/// The number of whole cells that fit in the terminal area.
fn gridSize(self: *const App) GridSize {
    const size = self.geometry.terminal;
    const cell = self.geometry.cell;
    const pad = self.geometry.padding;
    return .{
        .cols = @intCast(std.math.clamp((size.width -| pad.left -| pad.right) / cell.width, 1, std.math.maxInt(u16))),
        .rows = @intCast(std.math.clamp((size.height -| pad.top -| pad.bottom) / cell.height, 1, std.math.maxInt(u16))),
    };
}

/// Start a session on `target` in a tab of its own, at the end of its
/// group, and show it.
fn spawnSession(self: *App, target: Target) !void {
    try self.tabs.ensureUnusedCapacity(self.alloc, 1);
    const s = try self.createSession(target, self.gridSize());
    const t = Tab.create(self.alloc, self.nextTabKey(), null, 0, .none, .{ .pane = s }, s) catch |err| {
        s.kill();
        s.destroy();
        return err;
    };
    const at = self.groupEnd(self.groupOf(t));
    self.tabs.insertAssumeCapacity(at, t);
    self.layoutTab(t);
    if (self.tabs.items.len == 1) {
        // Shown as `activated` would show it, with no focus to take from
        // another pane.
        self.showTitle();
        self.markDirty();
        return;
    }
    // The rows from `at` on moved down.
    if (at <= self.active) self.active += 1;
    _ = self.ui.setHover(.none);
    self.middle_pressed = null;
    self.activate(at);
}

/// Start a session on `target` with a grid of `size`.
fn createSession(self: *App, target: Target, size: GridSize) !*Session {
    const launch: Session.Launch = switch (target) {
        .daemon => |sl| .{ .daemon = .{ .conn = sl.conn, .arrival = sl.arrival } },
        .waiting => |dest| .{ .waiting = .{ .dest = dest, .title = Hosts.label(dest) } },
        .failed => |f| .{ .failed = .{ .title = f.title, .why = f.why } },
    };
    return Session.create(self.alloc, self.wake, self.sessionEnv(), self.nextSessionId(), launch, size.cols, size.rows);
}

/// What a session asks the app on the UI thread.
fn sessionEnv(self: *App) Session.Env {
    return .{ .config = self.config, .ctx = self, .on_input = sessionInput };
}

fn sessionInput(ctx: *anyopaque) void {
    const self: *App = @ptrCast(@alignCast(ctx));
    self.resetBlink();
}

/// A new session id. Channel ids are session ids, and the helper takes 0
/// to mean the connection.
fn nextSessionId(self: *App) u32 {
    if (self.next_session_id == 0) self.next_session_id = 1;
    const id = self.next_session_id;
    self.next_session_id +%= 1;
    return id;
}

/// Where `t` is listed, as the sidebar orders tabs: its workspace's
/// place, or its section's tabs in no workspace (there while squish
/// couldn't be reached or no longer lists it, or standing in for a
/// host's panes). Tabs are kept in this order.
pub fn groupOf(self: *const App, t: *const Tab) usize {
    if (t.conn) |conn| if (self.workspaceIn(conn, t.ws)) |w| if (self.workspaceGroup(w.key)) |g| return g;
    return self.noneGroup(self.sectionOfTab(t));
}

/// Where a tab in group `g` goes: after the group's last.
fn groupEnd(self: *const App, g: usize) usize {
    var i: usize = 0;
    while (i < self.tabs.items.len and self.groupOf(self.tabs.items[i]) <= g) i += 1;
    return i;
}

/// What the daemon knows of the host at `dest`, if anything.
fn hostEntry(self: *App, dest: []const u16) ?*HostEntry {
    for (self.host_states.items) |*e| {
        if (std.mem.eql(u16, e.dest, dest)) return e;
    }
    return null;
}

fn hostEntryById(self: *App, id: u32) ?*HostEntry {
    for (self.host_states.items) |*e| {
        if (e.id == id) return e;
    }
    return null;
}

/// Host `id` as a browser on it needs it, while it's connected.
pub fn browserHost(self: *App, id: u32) ?Web.Host {
    const e = self.hostEntryById(id) orelse return null;
    if (e.state != .connected) return null;
    return .{ .dest = e.dest, .proxy = e.proxy };
}

/// The daemon holds a connection to remembered host `h`, or is making
/// one.
pub fn hostLive(self: *App, h: usize) bool {
    const e = self.hostEntry(self.hosts.items.items[h]) orelse return false;
    return e.state == .connected or e.state == .connecting;
}

/// The session standing in for host `dest`'s panes, while one does.
fn standIn(self: *const App, dest: []const u16) ?Found {
    for (self.tabs.items, 0..) |t, i| {
        var it = t.iterator();
        while (it.next()) |s| {
            if (s.ended or s.daemonPane() != null) continue;
            const d = s.hostDest() orelse continue;
            if (std.mem.eql(u16, d, dest)) return .{ .tab = i, .s = s };
        }
    }
    return null;
}

/// A tab where the active tab is: its workspace, or the host its
/// stand-in waits on. With nothing shown, or an active tab in neither,
/// the first shown workspace's, else a new local workspace.
fn newSession(self: *App) void {
    if (self.hasTabs()) {
        const t = self.activeTab();
        if (t.conn) |conn| if (self.workspaceIn(conn, t.ws)) |w| return self.newTabInWorkspace(w.key);
        if (t.focus.hostDest()) |dest| if (self.hosts.indexOf(dest)) |h| {
            return self.openOnHost(h) catch |err| log.err("new session failed: {}", .{err});
        };
    }
    for (self.workspaces.items) |w| {
        if (w.shown) return self.newTabInWorkspace(w.key);
    }
    if (self.localDaemon()) |conn| self.newWorkspace(conn);
}

/// The local daemon, for a new tab or workspace: a tab says why not if
/// it can't be had.
fn localDaemon(self: *App) ?*Daemon {
    const conn = self.daemon orelse {
        self.connectDaemon(self.local_command, null) catch |err| log.err("new session failed: {}", .{err});
        return null;
    };
    if (conn.isLost()) {
        // Its tabs say how; squish comes back with the next window.
        self.spawnFailed("lost squish", error.Disconnected) catch |err| log.err("new session failed: {}", .{err});
        return null;
    }
    return conn;
}

/// A tab in workspace `key` running its daemon's shell, shown first if
/// it's hidden. The tab comes when its pane does (`daemon_posted`).
fn newTabInWorkspace(self: *App, key: u32) void {
    const w = self.workspaceEntry(key) orelse return;
    const conn = w.conn;
    if (conn.isLost()) return;
    if (!w.shown) self.showWorkspace(key);
    conn.tabNew(w.id, self.daemonCommand(conn), self.daemonSize()) catch |err| log.err("new tab in squish failed: {}", .{err});
}

/// Open remembered host `h`: a workspace on its squish, through the
/// connection that lists them, once the daemon has the host connected
/// and the connection has attached. While either is under way, show the
/// session standing in, where logging in asks what it needs; the host's
/// panes replace it once they come (`remoteChanged`). Otherwise ask the
/// daemon to connect the host, with a stand-in for the login. A host the
/// daemon can't connect, or squish can't run on, gets the reason there;
/// ssh.exe in a local tab still reaches it.
fn openOnHost(self: *App, h: usize) !void {
    const dest = self.hosts.items.items[h];
    if (self.remoteOn(dest)) |r| switch (r.conn.attachState()) {
        .attached => return self.newWorkspace(r.conn),
        // Still attaching: show where.
        .connecting => {
            if (self.standIn(dest)) |found| self.activate(found.tab);
            return;
        },
        .failed => {},
    };
    const daemon = self.daemon orelse {
        try self.spawnSession(.{ .waiting = dest });
        self.activeSession().showEnded("no local squish to connect through");
        return;
    };
    if (self.standIn(dest)) |found| {
        // Logging in, or waiting for the daemon: show where.
        self.activate(found.tab);
        return;
    }
    if (self.hostEntry(dest)) |e| switch (e.state) {
        .connected => return self.bridgeHost(e, true),
        .connecting => {
            // Another window is logging in; wait for it.
            try self.spawnSession(.{ .waiting = dest });
            return;
        },
        else => {},
    };
    try self.spawnSession(.{ .waiting = dest });
    const s = self.activeSession();
    _ = daemon.hostConnect(dest) catch |err| {
        log.err("connecting to {f} failed: {}", .{ std.unicode.fmtUtf16Le(dest), err });
        s.showEnded(@errorName(err));
        return;
    };
    // The entry comes with the daemon's first state; until then the
    // stand-in waits.
    if (self.hostEntry(dest)) |e| e.ours = true;
    s.login = Login.create(self.alloc, Hosts.label(dest)) catch null;
    self.updateSpinner();
}

/// Our daemon on host `dest` that's attached, or attaching, and not lost.
fn remoteOn(self: *App, dest: []const u16) ?*Remote {
    for (self.remotes.items) |*r| {
        if (!std.mem.eql(u16, r.conn.hostDest().?, dest)) continue;
        if (r.conn.attachState() == .failed or r.conn.isLost()) continue;
        return r;
    }
    return null;
}

/// Bridge to the squish on host `e`, which the daemon has connected, to
/// list its workspaces and show the ones the last window did there. With
/// `make`, a user is waiting for a pane there: a session stands in for
/// the host's panes (one already, if logging in made it) until they come,
/// and its squish makes a workspace if it has none to show.
fn bridgeHost(self: *App, e: *HostEntry, make: bool) !void {
    try self.remotes.ensureUnusedCapacity(self.alloc, 1);
    if (make and self.standIn(e.dest) == null) try self.spawnSession(.{ .waiting = e.dest });
    const stand_in: ?*Session = if (self.standIn(e.dest)) |found| found.s else null;
    if (stand_in) |s| if (s.login != null) self.closeLogin(s);
    var want = self.shown.wanted(e.dest);
    want.make = make;
    const remote = Daemon.connectRemote(self.alloc, self.notify, self.shell.frameInterval(), e.id, e.dest, Session.sshTerm(self.config), self.copy_keys, self.daemonArea(), self.daemonSize(), want) catch |err| {
        log.err("bridging to squish on {f} failed: {}", .{ std.unicode.fmtUtf16Le(e.dest), err });
        if (stand_in) |s| s.showEnded(@errorName(err));
        return;
    };
    self.remotes.appendAssumeCapacity(.{ .conn = remote, .host = e.id });
}

/// Take up what squish connections posted: panes that arrived, what each
/// daemon said about its workspaces (and the local one about hosts),
/// workspaces to show here, how attaching to hosts' went, and
/// connections lost.
fn daemonPosted(self: *App) void {
    if (self.daemon) |conn| {
        if (conn.takeConfig()) |reloaded| {
            var r = reloaded;
            defer r.deinit(self.alloc);
            self.configReloaded(&r);
        }
        self.workspacesChanged(conn);
        self.daemonChanged(conn);
        self.hostsChanged(conn);
        self.findsChanged(conn);
        self.openWorkspaces(conn);
        self.performClientActions(conn);
        if (conn.isLost()) self.dropWorkspacesOf(conn);
    }
    var i: usize = 0;
    while (i < self.remotes.items.len) {
        const conn = self.remotes.items[i].conn;
        switch (conn.attachState()) {
            .connecting => {},
            .attached => {
                self.workspacesChanged(conn);
                self.remoteChanged(&self.remotes.items[i]);
                self.findsChanged(conn);
                self.openWorkspaces(conn);
                self.performClientActions(conn);
                if (conn.isLost()) self.dropWorkspacesOf(conn);
            },
            .failed => {
                self.remoteFailed(i);
                continue;
            },
        }
        i += 1;
    }
    self.pruneRemotes();
    // A lost connection's rows may have been all there was to show.
    self.closeIfNothingLeft();
}

/// Take up the config init.lua reloaded as: the keys at once, and the
/// settings through the window, which builds the config again and
/// applies it; then the notice says what's wrong with it, if anything.
fn configReloaded(self: *App, reloaded: *Daemon.ConfigUpdate) void {
    // An open menu names keys from the bindings being replaced, and the
    // palette lists the actions.
    self.closeMenu();
    self.closePalette();
    self.keymap.apply(reloaded.keymap) catch |err| log.err("applying the keymap failed: {}", .{err});
    Daemon.freeActions(self.alloc, self.actions);
    self.actions = reloaded.actions;
    reloaded.actions = &.{};
    Daemon.freeWorkspaceDefs(self.alloc, self.workspace_defs);
    self.workspace_defs = reloaded.workspaces;
    reloaded.workspaces = &.{};
    self.shell.reloadConfig(reloaded.settings);
    // The hosts' panes take the window's copy mode keys, live.
    self.alloc.free(self.copy_keys);
    self.copy_keys = reloaded.copy_keys;
    reloaded.copy_keys = &.{};
    for (self.remotes.items) |r| r.conn.setCopyKeys(self.copy_keys) catch |err| log.warn("sending copy mode keys to a host failed: {}", .{err});
    self.setNotice(reloaded.errors) catch |err| log.err("showing the config's errors failed: {}", .{err});
    self.markDirty();
}

/// The config was built again (`Shell.reloadConfig`): what was copied
/// from it is taken again, and every session is told.
pub fn configChanged(self: *App) void {
    self.wake.clipboard_write.store(self.config.@"clipboard-write", .release);
    for (self.tabs.items) |t| {
        var it = t.iterator();
        while (it.next()) |s| s.configChanged();
    }
    self.markDirty();
}

/// The renderer made its device again: every session lets go of what
/// it had on the old one.
pub fn deviceRecovered(self: *App) void {
    for (self.tabs.items) |t| {
        var it = t.iterator();
        while (it.next()) |s| s.deviceRecovered();
    }
    self.markDirty();
}

/// Show what's wrong with the config under the title bar: `daemon_errors`
/// (why init.lua didn't load), then what the window's settings got
/// wrong (`Config.errors`); nothing, for none.
pub fn setNotice(self: *App, daemon_errors: []const []const u8) !void {
    var text: std.ArrayList(u16) = .empty;
    errdefer text.deinit(self.alloc);
    var lines: u8 = 0;
    var more: usize = 0;
    for ([_][]const []const u8{ daemon_errors, self.config.errors.items }) |list| {
        for (list) |e| {
            if (lines == max_notice_lines) {
                more += 1;
                continue;
            }
            if (lines > 0) try text.append(self.alloc, '\n');
            // A Lua error's first line says where; its trace is for the log.
            const line = e[0 .. std.mem.indexOfScalar(u8, e, '\n') orelse e.len];
            try appendUtf16(&text, self.alloc, line);
            lines += 1;
        }
    }
    if (more > 0) {
        var buf: [96]u8 = undefined;
        try text.append(self.alloc, '\n');
        try appendUtf16(&text, self.alloc, std.fmt.bufPrint(&buf, "\u{2026} and {d} more", .{more}) catch unreachable);
        lines += 1;
    }
    self.alloc.free(self.notice);
    self.notice = try text.toOwnedSlice(self.alloc);
    if (self.ui.notice_lines != lines) {
        self.ui.notice_lines = lines;
        _ = self.ui.setHover(.none);
        self.shell.relayout();
    }
    self.markDirty();
}

fn appendUtf16(text: *std.ArrayList(u16), alloc: Allocator, s: []const u8) !void {
    const utf16 = std.unicode.utf8ToUtf16LeAlloc(alloc, s) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    defer alloc.free(utf16);
    try text.appendSlice(alloc, utf16);
}

/// Close the notice; the next reload with something wrong shows it again.
fn dismissNotice(self: *App) void {
    self.alloc.free(self.notice);
    self.notice = &.{};
    self.ui.notice_lines = 0;
    _ = self.ui.setHover(.none);
    self.shell.relayout();
    self.markDirty();
}

/// Show the workspaces `conn` was told to open here: a script run from
/// one of this window's panes made them.
fn openWorkspaces(self: *App, conn: *Daemon) void {
    const ids = conn.takeOpens();
    defer self.alloc.free(ids);
    for (ids) |id| if (self.workspaceIn(conn, id)) |w| self.showWorkspace(w.key);
}

/// Perform the window actions scripts on `conn` asked for
/// (squish.client.queue): each as if its key were pressed, on this
/// window's focus. A name that isn't a window action's is logged;
/// init.lua's own actions are for squish.invoke.
fn performClientActions(self: *App, conn: *Daemon) void {
    const actions = conn.takeClientActions();
    defer {
        for (actions) |*a| a.deinit(self.alloc);
        self.alloc.free(actions);
    }
    for (actions) |a| {
        var arena: std.heap.ArenaAllocator = .init(self.alloc);
        defer arena.deinit();
        var args: ?std.json.Value = null;
        if (a.args.len > 0) {
            args = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), a.args, .{}) catch null;
        }
        const action = binding.fromName(a.name, args) orelse {
            log.warn("client.action \"{s}\" is no window action", .{a.name});
            continue;
        };
        if (!self.runAction(action)) log.info("client.action {s} couldn't run", .{a.name});
    }
}

/// Take up what host's squish `r` sent. Once its panes have come, they
/// replace the session that stood in for them, if one did, and the tabs
/// of connections we lost on the host, which showed the same panes as
/// they were.
fn remoteChanged(self: *App, r: *Remote) void {
    self.daemonChanged(r.conn);
    // A lost connection's tabs are what a new one replaces, not what
    // replaces a stand-in.
    if (r.conn.isLost()) return;
    const dest = r.conn.hostDest().?;
    // In tabs of their own by now.
    const first = for (self.tabs.items) |t| {
        if (t.conn == r.conn) break t;
    } else return;
    var show = false;
    if (self.standIn(dest)) |found| {
        show = found.tab == self.active;
        self.dropTab(found.tab);
    }
    var i: usize = 0;
    while (i < self.tabs.items.len) {
        const old = self.tabs.items[i].conn;
        if (old == null or old == r.conn or old.?.hostDest() == null or !old.?.isLost() or
            !std.mem.eql(u16, old.?.hostDest().?, dest))
        {
            i += 1;
            continue;
        }
        show = show or i == self.active;
        self.dropTab(i);
    }
    if (show) self.activate(self.tabIndex(first).?);
}

/// Host's squish `remotes[i]` couldn't attach: let it go. Its stand-in
/// says why, if a user was waiting; else only the log does, and the next
/// try from the host's header gets a stand-in.
fn remoteFailed(self: *App, i: usize) void {
    const r = self.remotes.orderedRemove(i);
    self.dropWorkspacesOf(r.conn);
    // After the stand-in is done with the failure's text.
    defer r.conn.deinit();
    const found = self.standIn(r.conn.hostDest().?) orelse return;
    self.markDirty();
    found.s.showEnded(r.conn.failure.text());
}

/// Let go of hosts' connections that are lost and show nothing any
/// more: no tab of theirs is left, and no stand-in waits on the host. A
/// live one stays to list the host's workspaces.
fn pruneRemotes(self: *App) void {
    var i: usize = 0;
    while (i < self.remotes.items.len) {
        const r = &self.remotes.items[i];
        const shown = self.standIn(r.conn.hostDest().?) != null or for (self.tabs.items) |t| {
            if (t.conn == r.conn) break true;
        } else false;
        if (shown or !r.conn.isLost()) {
            i += 1;
            continue;
        }
        const gone = self.remotes.orderedRemove(i);
        // Its rows may still be listed: the loss may not have been
        // posted yet.
        self.dropWorkspacesOf(gone.conn);
        gone.conn.deinit();
    }
}

/// The tab the daemon shows as active in workspace `ws` of `conn`, as
/// its structure last said or we last told it. None if nothing has said.
fn activeTabIn(self: *App, conn: *const Daemon, ws: u32) Daemon.TabRef {
    return if (self.workspaceIn(conn, ws)) |w| w.active_tab else .none;
}

/// Note the tab shown as active in workspace `ws` of `conn`.
fn setActiveTabIn(self: *App, conn: *const Daemon, ws: u32, tab: Daemon.TabRef) void {
    if (self.workspaceIn(conn, ws)) |w| w.active_tab = tab;
}

/// Take up what the daemon said about hosts: keep each host's state,
/// show its prompts and status in the session standing in for it, and
/// bridge to it once it's connected.
fn hostsChanged(self: *App, conn: *Daemon) void {
    const events = conn.takeHosts();
    defer {
        for (events) |*e| e.deinit(self.alloc);
        self.alloc.free(events);
    }
    for (events) |*e| switch (e.*) {
        .hosts => |hosts| for (hosts) |h| self.hostState(h),
        .state => |h| self.hostState(h),
        .prompt => |p| {
            const login = login: {
                const entry = self.hostEntryById(p.host) orelse break :login null;
                const found = self.standIn(entry.dest) orelse break :login null;
                if (found.s == self.activeSession()) self.resetBlink();
                break :login self.loginFor(found.s, entry);
            } orelse {
                // Nothing to show it in: give up on logging in.
                conn.hostAnswer(p.host, .cancel, &.{}) catch {};
                continue;
            };
            login.ask(p.prompt);
            // The login owns it now.
            e.* = .{ .hosts = &.{} };
        },
    };
    self.updateSpinner();
    self.markDirty();
}

/// Record host `h`'s state, and act on it for the session standing in
/// for the host, if one does.
fn hostState(self: *App, h: Daemon.HostInfo) void {
    const e = self.hostEntryById(h.host) orelse e: {
        const dest = self.alloc.dupe(u16, h.dest) catch return;
        // A stand-in already logging in asked for this host.
        const ours = if (self.standIn(dest)) |found| found.s.login != null else false;
        self.host_states.append(self.alloc, .{ .id = h.host, .dest = dest, .state = h.state, .text = &.{}, .ours = ours }) catch {
            self.alloc.free(dest);
            return;
        };
        break :e &self.host_states.items[self.host_states.items.len - 1];
    };
    const text = self.alloc.dupe(u16, h.text) catch return;
    self.alloc.free(e.text);
    e.text = text;
    e.state = h.state;
    if (!std.mem.eql(u16, e.proxy, h.proxy)) if (self.alloc.dupe(u16, h.proxy)) |proxy| {
        self.alloc.free(e.proxy);
        e.proxy = proxy;
    } else |_| {};
    if (!std.mem.eql(u8, e.build, h.build)) if (self.alloc.dupe(u8, h.build)) |build| {
        self.alloc.free(e.build);
        e.build = build;
    } else |_| {};
    self.markDirty();
    self.shell.webHost(h.host);

    const connecting = h.state == .connecting;
    // A host the daemon is connecting (from a console, or another window)
    // gets a section here, which its connection's workspaces list under.
    if (connecting or h.state == .connected) _ = self.hosts.add(e.dest) catch {};
    defer if (!connecting and h.state != .connected) {
        e.ours = false;
    };
    // A stand-in is a user waiting for a pane on the host.
    const stand_in: ?*Session = if (self.standIn(e.dest)) |found| found.s else null;
    switch (h.state) {
        .connecting => {
            // The stand-in that asked gets the prompts; any other just
            // follows along.
            const login = self.loginFor(stand_in orelse return, e) orelse return;
            if (e.text.len > 0) login.info(e.text);
        },
        // Every window lists a connected host's workspaces; one with a
        // user waiting shows a pane there too.
        .connected => {
            if (self.remoteOn(e.dest) != null) return;
            self.bridgeHost(e, stand_in != null) catch |err| {
                log.err("bridging to {f} failed: {}", .{ std.unicode.fmtUtf16Le(e.dest), err });
                if (stand_in) |s| s.showEnded(@errorName(err));
            };
        },
        .failed, .lost, .gone, _ => {
            const s = stand_in orelse return;
            var buf: [512]u8 = undefined;
            const why = std.unicode.utf16LeToUtf8(&buf, e.text) catch 0;
            if (s.login) |login| login.fail(buf[0..why]);
            s.showEnded(if (why > 0) buf[0..why] else "connection failed");
        },
    }
}

/// The login dialog of the session standing in for host `e`, made if it
/// has none.
fn loginFor(self: *App, s: *Session, e: *const HostEntry) ?*Login {
    if (s.login) |l| return l;
    s.login = Login.create(self.alloc, Hosts.label(e.dest)) catch return null;
    return s.login;
}

/// A stand-in is closing: if the daemon is logging in to its host for
/// us, give up on that.
fn standInClosing(self: *App, s: *Session) void {
    if (s.daemonPane() != null or s.ended) return;
    const dest = s.hostDest() orelse return;
    const e = self.hostEntry(dest) orelse return;
    const daemon = self.daemon orelse return;
    if (e.state == .connecting and e.ours) daemon.hostDisconnect(e.id);
}

/// What a new pane in `conn` runs: the local command, or for a host's,
/// its shell.
fn daemonCommand(self: *const App, conn: *const Daemon) []const u16 {
    return if (conn.host() == null) self.local_command else &.{};
}

/// Split the active tab's pane `s`, starting a shell on side `dir` of
/// it. The new pane comes from squish (`daemon_posted`).
fn splitPane(self: *App, s: *Session, dir: Daemon.Direction) void {
    const pane = s.daemonPane() orelse return;
    const t = self.tabs.items[(self.findSession(s.id) orelse return).tab];
    const conn = t.conn orelse return;
    if (t.zoom != null) {
        t.zoom = null;
        self.layoutTab(t);
        self.syncFocus();
    }
    conn.split(pane, dir, self.daemonCommand(conn)) catch |err| log.err("split failed: {}", .{err});
    self.markDirty();
}

/// Open browser on pane `s`: a blank browser pane split off its right,
/// whose URL bar takes the keys when it comes (`browser_asked`). It can
/// be moved from there.
fn openBrowser(self: *App, s: *Session) void {
    const pane = s.daemonPane() orelse return;
    const t = self.tabs.items[(self.findSession(s.id) orelse return).tab];
    const conn = t.conn orelse return;
    self.unzoom(t);
    conn.splitBrowser(pane, .right, L("about:blank")) catch |err| {
        log.err("opening a browser beside pane {d} failed: {}", .{ s.id, err });
        return;
    };
    self.browser_asked = conn;
    self.markDirty();
}

/// A double click on the title strip of pane `s`, off its title: toggle
/// its zoom when the tab has several squish panes, the cases its title
/// shows a zoom button.
fn zoomFromTitle(self: *App, s: *Session) void {
    const t = self.tabs.items[(self.findSession(s.id) orelse return).tab];
    if (t.conn == null or s.daemonPane() == null) return;
    if (t.count() > 1 or t.zoom != null) self.toggleZoom(s);
}

/// Zoom the active tab's pane `s` to fill the tab, or unzoom it.
fn toggleZoom(self: *App, s: *Session) void {
    self.focusPane(s);
    const t = self.activeTab();
    if (!t.contains(s)) return;
    t.zoom = if (t.zoom == s) null else s;
    _ = self.ui.setHover(.none);
    self.layoutTab(t);
    self.syncFocus();
    self.markDirty();
}

/// Show every pane of tab `t` again, if one is zoomed.
fn unzoom(self: *App, t: *Tab) void {
    if (t.zoom == null) return;
    t.zoom = null;
    _ = self.ui.setHover(.none);
    self.layoutTab(t);
    if (t == self.activeTab()) self.syncFocus();
    self.markDirty();
}

/// Focus the pane `to` picks in the active tab, from the focused one.
fn gotoPane(self: *App, to: binding.GotoSplit) void {
    const t = self.activeTab();
    if (t.count() < 2) return;
    // The panes' places, to look between, are the unzoomed ones.
    self.unzoom(t);
    const next = switch (to) {
        .previous => t.following(t.focus, false),
        .next => t.following(t.focus, true),
        inline else => |side| self.placed().neighbor(t.focus, @field(Daemon.Direction, @tagName(side))) orelse return,
    };
    self.focusPane(next);
    self.markDirty();
}

/// Move the divider beside the focused pane `cells` cells toward `side`,
/// as dragging it would, and send squish the tree.
fn resizePane(self: *App, side: Daemon.Direction, cells: u16) void {
    const t = self.activeTab();
    self.unzoom(t);
    const placed_ = self.placed();
    const d = t.dividerFor(placed_.dividers.items, t.focus, side) orelse return;
    // The focused pane's cells, at its font size.
    const m = if (placed_.find(t.focus)) |p| p.cell else self.geometry.cell;
    const cell: f32 = @floatFromInt(if (d.axis() == .row) m.width else m.height);
    const px = cell * @as(f32, @floatFromInt(cells));
    const before = d.shares();
    d.drag(before, if (side == .right or side == .down) px else -px, self.paneMin(d.axis()));
    if (std.meta.eql(before, d.shares())) return;
    self.layoutTab(t);
    self.sendLayout(t);
    self.markDirty();
}

/// Give the active tab's panes the same sizes, and send squish the tree.
fn equalizePanes(self: *App) void {
    const t = self.activeTab();
    if (t.count() < 2) return;
    t.equalize();
    self.layoutTab(t);
    self.sendLayout(t);
    self.markDirty();
}

/// Start dragging divider `i` of the active tab, if squish has its tree.
fn startDrag(self: *App, i: usize, pos: win32.POINT) void {
    const dividers = self.placed().dividers.items;
    if (i >= dividers.len) return;
    self.startDragging(self.layerOf("dividers", i), .{ dragPart(dividers[i]), null, null }, pos);
}

/// Start dragging corner `i` of the active tab: the divider through it
/// and the one or two ending there.
fn startCornerDrag(self: *App, i: usize, pos: win32.POINT) void {
    const p = self.placed();
    if (i >= p.corners.items.len) return;
    const c = p.corners.items[i];
    const dividers = p.dividers.items;
    self.startDragging(self.layerOf("corners", i), .{
        dragPart(dividers[c.through]),
        dragPart(dividers[c.ends[0].?]),
        if (c.ends[1]) |e| dragPart(dividers[e]) else null,
    }, pos);
}

fn dragPart(d: Tab.Divider) Drag.Part {
    return .{ .divider = d, .from = d.shares() };
}

fn startDragging(self: *App, t: *Tab, parts: [3]?Drag.Part, pos: win32.POINT) void {
    if (t.conn == null) return;
    self.hideTip();
    self.drag = .{ .tab = t, .parts = parts, .origin = pos };
    self.shell.captureMouse();
}

/// How far the mouse has moved across divider `d`'s axis from `origin`.
fn across(d: Tab.Divider, origin: win32.POINT, pos: win32.POINT) f32 {
    return @floatFromInt(if (d.axis() == .row) pos.x - origin.x else pos.y - origin.y);
}

/// The least a pane takes along `axis` when a divider moves: room for a
/// few cells.
fn paneMin(self: *const App, axis: Tab.Axis) f32 {
    const m = self.geometry.cell;
    const pad = self.geometry.padding;
    return @floatFromInt(if (axis == .row) pad.left + pad.right + 4 * m.width else pad.top + pad.bottom + 2 * m.height);
}

/// Move the dragged dividers to the mouse, resizing the panes either
/// side of each as it goes. A corner's are on both axes, each dividing
/// its own split's span, so they move independently.
fn dragTo(self: *App, d: Drag, pos: win32.POINT) void {
    var moved = false;
    for (d.parts) |p_| {
        const p = p_ orelse break;
        const before = p.divider.shares();
        p.divider.drag(p.from, across(p.divider, d.origin, pos), self.paneMin(p.divider.axis()));
        if (!std.meta.eql(before, p.divider.shares())) moved = true;
    }
    if (!moved) return;
    self.layoutTab(d.tab);
    self.markDirty();
}

/// Let go of the dragged dividers and send squish the tree they left.
fn endDrag(self: *App) void {
    const d = self.drag orelse return;
    // First: releasing the capture comes back as `capture_lost`.
    self.drag = null;
    self.shell.releaseMouse();
    for (d.parts) |p_| {
        const p = p_ orelse return;
        if (!std.meta.eql(p.from, p.divider.shares())) break;
    } else return;
    self.sendLayout(d.tab);
}

/// Send squish tab `t`'s tree, changed here.
fn sendLayout(self: *App, t: *const Tab) void {
    const conn = t.conn orelse return;
    var arena: std.heap.ArenaAllocator = .init(self.alloc);
    defer arena.deinit();
    const root = (t.toLayout(arena.allocator()) catch return) orelse return;
    conn.layout(t.id, root) catch |err| log.err("sending the layout failed: {}", .{err});
}

/// The edges of the float `target` names that the mouse at `pos` is
/// beyond, in the band around its box that resizes it.
fn floatEdges(self: *App, target: Id.Target, pos: win32.POINT) ?FloatDrag.Edges {
    const i = self.tabIndexOf(target) orelse return null;
    const t = self.tabs.items[i];
    const f = for (self.placed().floats.items) |f| {
        if (f.tab == t) break f;
    } else return null;
    const x: f32 = @floatFromInt(pos.x);
    const y: f32 = @floatFromInt(pos.y);
    const r = f.frame;
    const e: FloatDrag.Edges = .{ .left = x < r.x, .top = y < r.y, .right = x >= r.right(), .bottom = y >= r.bottom() };
    if (!e.left and !e.top and !e.right and !e.bottom) return null;
    return e;
}

/// The button went down on float `t`'s header (moving it) or edge
/// (resizing it): give it the keys, on top, and follow the mouse.
fn startFloatDrag(self: *App, t: *Tab, edges: FloatDrag.Edges, pos: win32.POINT) void {
    const f = t.float orelse return;
    if (t.conn == null) return;
    if (self.tabIndex(t)) |i| self.activate(i);
    self.hideTip();
    self.float_drag = .{ .tab = t, .edges = edges, .origin = pos, .from = f.rect };
    self.shell.captureMouse();
}

/// Move or resize the dragged float with the mouse, kept in the pane
/// area and at least `Daemon.min_float` each way; resizing fits its
/// panes as it goes.
fn floatDragTo(self: *App, d: FloatDrag, pos: win32.POINT) void {
    const f = if (d.tab.float) |*f| f else return;
    const a = self.geometry.pane_area;
    if (a.w < 1 or a.h < 1) return;
    const whole: i32 = 10000;
    const min: i32 = Daemon.min_float;
    const dx: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(pos.x - d.origin.x)) * 10000 / a.w));
    const dy: i32 = @intFromFloat(@round(@as(f32, @floatFromInt(pos.y - d.origin.y)) * 10000 / a.h));
    var x0: i32 = d.from.x;
    var y0: i32 = d.from.y;
    var x1: i32 = x0 + d.from.w;
    var y1: i32 = y0 + d.from.h;
    if (d.edges.left and d.edges.right) {
        const mx = std.math.clamp(dx, -x0, whole - x1);
        x0 += mx;
        x1 += mx;
    } else if (d.edges.left) {
        x0 = std.math.clamp(x0 + dx, 0, x1 - min);
    } else if (d.edges.right) {
        x1 = std.math.clamp(x1 + dx, x0 + min, whole);
    }
    if (d.edges.top and d.edges.bottom) {
        const my = std.math.clamp(dy, -y0, whole - y1);
        y0 += my;
        y1 += my;
    } else if (d.edges.top) {
        y0 = std.math.clamp(y0 + dy, 0, y1 - min);
    } else if (d.edges.bottom) {
        y1 = std.math.clamp(y1 + dy, y0 + min, whole);
    }
    const rect: Daemon.FloatRect = .{ .x = @intCast(x0), .y = @intCast(y0), .w = @intCast(x1 - x0), .h = @intCast(y1 - y0) };
    if (std.meta.eql(rect, f.rect)) return;
    const resized = rect.w != f.rect.w or rect.h != f.rect.h;
    f.rect = rect;
    if (resized) self.layoutTab(d.tab);
    self.markDirty();
}

/// Let go of the dragged float and tell squish where it is.
fn endFloatDrag(self: *App) void {
    const d = self.float_drag orelse return;
    // First: releasing the capture comes back as `capture_lost`.
    self.float_drag = null;
    self.shell.releaseMouse();
    const f = d.tab.float orelse return;
    if (std.meta.eql(f.rect, d.from)) return;
    const conn = d.tab.conn orelse return;
    conn.floatRect(d.tab.id, f.rect) catch |err| log.warn("moving tab {f} failed: {}", .{ d.tab.id, err });
}

/// Start dragging the sidebar's edge from the mouse at `pos`.
fn startSidebarDrag(self: *App, pos: win32.POINT) void {
    self.hideTip();
    self.sidebar_drag = .{ .from = self.ui.sidebar_width, .origin = pos.x };
    self.shell.captureMouse();
}

/// Move the sidebar's edge to the mouse, within the sidebar's range and
/// leaving the terminal area its least, laying the window out again as
/// it goes.
fn sidebarDragTo(self: *App, d: SidebarDrag, pos: win32.POINT) void {
    const dx = @as(f32, @floatFromInt(pos.x - d.origin)) / self.ui.scale;
    const room = self.frame.window.w / self.ui.scale - min_terminal_width;
    const most = @max(Ui.min_sidebar_width, @min(Ui.max_sidebar_width, room));
    const w = std.math.clamp(d.from + dx, Ui.min_sidebar_width, most);
    if (w == self.ui.sidebar_width) return;
    self.ui.sidebar_width = w;
    self.shell.relayout();
}

fn endSidebarDrag(self: *App) void {
    // First: releasing the capture comes back as `capture_lost`.
    self.sidebar_drag = null;
    self.shell.releaseMouse();
}

/// Drop a drag (of a divider or a pane) whose tree is about to change, as
/// it stands: squish's tree, or the pane closing, decides the layout now.
fn cancelDrag(self: *App) void {
    if (self.drag == null and self.pane_drag == null and self.float_drag == null) return;
    self.drag = null;
    self.float_drag = null;
    if (self.pane_drag) |d| {
        self.markDirty();
        self.shell.webCapture(d.source, false);
    }
    self.pane_drag = null;
    self.press_dropped = true;
    self.shell.releaseMouse();
}

/// Note whether the mouse, at `pos` over `hit`, is on a divider's or
/// corner's grip, or has just left one.
fn trackGrip(self: *App, hit: Id, pos: win32.POINT) void {
    const now = self.shell.tickCount();
    if (hit.target == .divider or hit.target == .corner) {
        const since = if (self.grip_last) |g| (if (g.left == null and g.hit.eql(hit)) g.since else now) else now;
        self.grip_last = .{ .hit = hit, .pos = pos, .since = since };
        return;
    }
    const g = if (self.grip_last) |*g| g else return;
    const left = g.left orelse {
        g.left = now;
        return;
    };
    if (now -| left > grip_grace_ms) self.grip_last = null;
}

/// The divider or corner a press at `pos`, off its grip, still takes
/// hold of: the one the mouse rested on a moment ago, a little way back.
/// A press made with the mouse already moving lands past the grip.
fn gripNear(self: *App, pos: win32.POINT) ?Id {
    const g = self.grip_last orelse return null;
    const left = g.left orelse return null;
    self.grip_last = null;
    if (left -| g.since < grip_dwell_ms) return null;
    if (self.shell.tickCount() -| left > grip_grace_ms) return null;
    const slop: i32 = @intFromFloat(self.ui.px(grip_slop));
    if (@abs(pos.x - g.pos.x) > slop or @abs(pos.y - g.pos.y) > slop) return null;
    return g.hit;
}

/// The button went down on pane `s`'s title strip: focus it, and drag it
/// if the mouse moves on with the button down.
fn startPaneDrag(self: *App, s: *Session, pos: win32.POINT) void {
    self.focusPane(s);
    self.hideTip();
    self.pane_drag = .{ .tab = self.activeTab(), .source = s, .start = pos };
    self.shell.captureMouse();
}

/// Follow the mouse with the dragged pane: once it's gone past the
/// system's drag distance, find where the pane would land. Only a tab of
/// several daemon panes rearranges; others just took focus.
fn paneDragTo(self: *App, d: *PaneDrag, pos: win32.POINT) void {
    // A pane alone in a docked tab stays: its tab would close behind it.
    // Alone in a float, it can go into another tab, the float closing.
    if (d.tab.conn == null or (d.tab.float == null and d.tab.count() < 2)) return;
    if (d.at == null) {
        const dx, const dy = self.shell.dragThreshold();
        if (@abs(pos.x - d.start.x) <= dx and @abs(pos.y - d.start.y) <= dy) return;
        // The panes each fill the tab while one is zoomed: show them all.
        if (d.tab.zoom != null) {
            d.tab.zoom = null;
            self.layoutTab(d.tab);
            self.syncFocus();
        }
        // A browser's page is in a visual of its own, not the frame the
        // picture is copied from: its browser draws one.
        self.shell.webCapture(d.source, true);
    }
    d.at = pos;
    d.drop = self.dropAt(d, pos);
    self.markDirty();
}

/// Let go of the dragged pane, moving it where it was dropped.
fn endPaneDrag(self: *App) void {
    const d = self.pane_drag orelse return;
    // First: releasing the capture comes back as `capture_lost`.
    self.pane_drag = null;
    self.shell.releaseMouse();
    self.shell.webCapture(d.source, false);
    self.markDirty();
    const drop = d.drop orelse return;
    if (drop.tab != d.tab) {
        // Into another tab: squish moves it, and the structure that
        // follows shows it there under a new id.
        const pane = d.source.daemonPane() orelse return;
        const conn = d.tab.conn orelse return;
        const r = switch (drop.place) {
            .edge => |side| conn.movePaneToTab(pane, drop.tab.id, side),
            .beside => |b| conn.movePaneBeside(pane, b.target.daemonPane() orelse return, b.side),
            .swap => return,
        };
        r catch |err| log.warn("moving pane {d} to tab {f} failed: {}", .{ d.source.id, drop.tab.id, err });
        return;
    }
    d.tab.move(self.alloc, d.source, drop.place) catch |err| return log.err("moving the pane failed: {}", .{err});
    self.layoutTab(d.tab);
    self.sendLayout(d.tab);
    self.syncFocus();
}

/// Where the dragged pane would land at `pos`: in the tab under the
/// mouse (the topmost float whose box holds it, else the tab shown),
/// along a side of it near its edge, else in the pane under the mouse,
/// beside it on the side the mouse is toward, or in its place from its
/// middle. Into another tab the pane is only put beside one: a swap
/// across tabs would move two panes. A pane alone in its tab stays:
/// its tab would close behind it.
fn dropAt(self: *App, d: *const PaneDrag, pos: win32.POINT) ?Drop {
    const x: f32 = @floatFromInt(pos.x);
    const y: f32 = @floatFromInt(pos.y);
    const placed_ = self.placed();
    const tab = if (placed_.floatAt(x, y)) |f| f.tab else self.shownHost();
    if (tab != d.tab and ((d.tab.float == null and d.tab.count() < 2) or d.source.daemonPane() == null or tab.conn != d.tab.conn)) return null;
    const area = self.tabArea(tab);
    if (!area.contains(x, y)) return null;
    const band = self.ui.px(24);
    const edge: ?Daemon.Direction = if (x < area.x + band)
        .left
    else if (x >= area.right() - band)
        .right
    else if (y < area.y + band)
        .up
    else if (y >= area.bottom() - band)
        .down
    else
        null;
    if (edge) |side| return .{
        .tab = tab,
        .place = .{ .edge = side },
        .rect = half(area, side).inset(self.ui.px(4), self.ui.px(4)),
    };

    // Between a float's panes the pane found is one under the float.
    const under = placed_.at(x, y) orelse return null;
    const target = under.session;
    if (target == d.source or under.tab != tab) return null;
    if (tab != d.tab and target.daemonPane() == null) return null;
    const f = under.frame;
    const inset = self.ui.px(6);
    // The middle 40% each way swaps; else the side the mouse is toward,
    // as diagonals from the corners divide it.
    const nx = (x - (f.x + f.w / 2)) / f.w;
    const ny = (y - (f.y + f.h / 2)) / f.h;
    if (tab == d.tab and @abs(nx) < 0.2 and @abs(ny) < 0.2) return .{
        .tab = tab,
        .place = .{ .swap = target },
        .rect = f.inset(inset, inset),
    };
    const side: Daemon.Direction = if (@abs(nx) > @abs(ny))
        (if (nx < 0) .left else .right)
    else
        (if (ny < 0) .up else .down);
    return .{
        .tab = tab,
        .place = .{ .beside = .{ .target = target, .side = side } },
        .rect = half(f, side).inset(inset, inset),
    };
}

/// The half of `r` on `side`.
fn half(r: Rect, side: Daemon.Direction) Rect {
    return switch (side) {
        .left => .{ .x = r.x, .y = r.y, .w = @round(r.w / 2), .h = r.h },
        .right => .{ .x = r.x + @round(r.w / 2), .y = r.y, .w = r.w - @round(r.w / 2), .h = r.h },
        .up => .{ .x = r.x, .y = r.y, .w = r.w, .h = @round(r.h / 2) },
        .down => .{ .x = r.x, .y = r.y + @round(r.h / 2), .w = r.w, .h = r.h - @round(r.h / 2) },
    };
}

/// The pane on screen that `target` names: the tab shown's, or a float's
/// over it.
fn shownPane(self: *const App, target: Id.Target) ?*Session {
    const found = self.sessionOf(target) orelse return null;
    const t = self.tabs.items[found.tab];
    if (!self.isShown(t) or !t.shows(found.s)) return null;
    return found.s;
}

/// Show the tab of the pane `target` names and give the pane the keys.
fn showPane(self: *App, target: Id.Target) void {
    const found = self.sessionOf(target) orelse return;
    self.activate(found.tab);
    self.focusPane(found.s);
}

/// An agent's row was pressed: show its pane, a minimized float's once
/// the float is back.
fn showAgent(self: *App, target: Id.Target) void {
    const found = self.sessionOf(target) orelse return;
    const t = self.tabs.items[found.tab];
    if (t.float) |f| if (f.minimized) self.restoreFloat(t);
    self.showPane(target);
}

/// Give pane `s` the keys: the active tab's, or one of a tab on screen
/// with it (a float, or the tab under it), which becomes the active tab.
fn focusPane(self: *App, s: *Session) void {
    const t = self.activeTab();
    if (t.focus == s) return;
    if (t.contains(s)) {
        self.deactivate();
        t.focus = s;
        self.activated();
        return;
    }
    const i = for (self.tabs.items, 0..) |o, i| {
        if (self.isShown(o) and o.contains(s)) break i;
    } else return;
    self.deactivate();
    self.active = i;
    const o = self.tabs.items[i];
    o.focus = s;
    self.raiseFloat(o);
    self.activated();
}

/// Whether remembered host `h` is in use: a tab is on it, or a
/// connection to its squish lists its workspaces.
pub fn hostInUse(self: *const App, h: usize) bool {
    const dest = self.hosts.items.items[h];
    for (self.tabs.items) |t| if (t.focus.hostDest()) |d| {
        if (std.mem.eql(u16, d, dest)) return true;
    };
    for (self.remotes.items) |r| {
        if (std.mem.eql(u16, r.conn.hostDest().?, dest)) return true;
    }
    return false;
}

/// Drop remembered host `h` from the sidebar, if nothing uses it.
fn forgetHost(self: *App, h: usize) void {
    if (h >= self.hosts.items.items.len or self.hostInUse(h)) return;
    self.hosts.remove(h);
    _ = self.ui.setHover(.none);
    self.markDirty();
}

/// Hang up on remembered host `h`: the daemon ends its connection, and
/// with it every window's bridge there, whose tabs stay saying so.
fn disconnectHost(self: *App, h: usize) void {
    if (h >= self.hosts.items.items.len) return;
    const daemon = self.daemon orelse return;
    const e = self.hostEntry(self.hosts.items.items[h]) orelse return;
    daemon.hostDisconnect(e.id);
}

/// Close pane `s` of tab `ti`, killing what runs in it. Closing a tab's
/// last pane closes the tab.
fn closePane(self: *App, ti: usize, s: *Session) void {
    self.cancelDrag();
    const t = self.tabs.items[ti];
    if (t.count() <= 1) return self.closeTab(ti);
    const focused = ti == self.active and s == t.focus;
    if (focused) self.deactivate();
    _ = t.remove(self.alloc, s);
    self.layoutTab(t);
    self.standInClosing(s);
    s.kill();
    // It may be placed.
    self.placement_stale = true;
    s.destroy();
    _ = self.ui.setHover(.none);
    if (focused) self.activated();
    self.pruneRemotes();
    self.markDirty();
}

/// Close tab `i`, killing what runs in its panes. Closing the last one
/// closes the window, unless a workspace in the sidebar has more.
fn closeTab(self: *App, i: usize) void {
    self.cancelDrag();
    var it = self.tabs.items[i].iterator();
    while (it.next()) |s| {
        self.standInClosing(s);
        s.kill();
    }
    self.dropTab(i);
    self.pruneRemotes();
    self.closeIfNothingLeft();
}

/// Take tab `i` out and free it with its sessions, which lets go of
/// squish's panes without ending them.
fn dropTab(self: *App, i: usize) void {
    const was_active = i == self.active;
    if (was_active) self.deactivate();
    const gone = self.tabs.orderedRemove(i);
    // A float's keys go back to the tab it was over.
    const host: ?*Tab = if (gone.float) |f| f.host else null;
    self.destroyTab(gone);
    // Rows moved under the mouse.
    _ = self.ui.setHover(.none);
    self.middle_pressed = null;
    if (self.tabs.items.len == 0) {
        self.active = 0;
        self.showTitle();
        self.updateSpinner();
    } else if (i < self.active) {
        self.active -= 1;
    } else if (was_active) {
        self.active = (if (host) |h| self.tabIndex(h) else null) orelse @min(i, self.tabs.items.len - 1);
        self.activated();
    }
    self.markDirty();
}

/// Show tab `i` and give its focused pane input.
fn activate(self: *App, i: usize) void {
    if (i == self.active or i >= self.tabs.items.len) return;
    self.deactivate();
    self.active = i;
    self.raiseFloat(self.tabs.items[i]);
    self.activated();
}

/// Let go of the focused pane before switching away from it.
fn deactivate(self: *App) void {
    const s = self.focusedSession() orelse return;
    // First: releasing the capture comes back as `capture_lost`.
    const had_mouse = self.mouse_in_terminal;
    self.mouse_in_terminal = false;
    if (had_mouse) self.shell.releaseMouse();
    // Its URL bar goes with its focus, and a name being typed, and a
    // search card folds to its pill (the search stays).
    self.cancelUrl();
    self.cancelName();
    self.cancelSearch(false);
    s.cancelSelection();
    if (self.focused) s.reportFocus(false);
}

/// Take up the pane that just got focus, in the tab now shown.
fn activated(self: *App) void {
    const s = self.activeSession();
    var it = self.activeTab().iterator();
    while (it.next()) |p| {
        p.activity = false;
        p.unseen.store(false, .release);
    }
    s.focused = self.focusMoved();
    if (self.focused) s.reportFocus(true);
    self.resetBlink();
    self.updateSpinner();
    self.showTitle();
    self.syncFocus();
    self.markDirty();
}

/// The next mark for a pane taking the focus (`Session.focused`).
fn focusMoved(self: *App) u64 {
    self.focus_moves += 1;
    return self.focus_moves;
}

/// Show the next or previous tab, wrapping around: from the tab shown
/// (under a float with the keys), through tabs that don't float.
fn cycle(self: *App, forward: bool) void {
    const n = self.tabs.items.len;
    if (n == 0) return;
    var i = self.tabIndex(self.shownHost()) orelse self.active;
    for (0..n) |_| {
        i = if (forward) (i + 1) % n else (i + n - 1) % n;
        if (self.tabs.items[i].float == null) return self.activate(i);
    }
}

/// Show the tab at place `index`, from 1, among those of the shown tab's
/// group that don't float, as the title bar's strip lists them; the last
/// of them if there are fewer, or for null.
fn gotoTab(self: *App, index: ?u16) void {
    if (self.tabs.items.len == 0) return;
    const group = self.groupOf(self.shownHost());
    var found: ?usize = null;
    var n: u16 = 0;
    for (self.tabs.items, 0..) |t, i| {
        if (t.float != null or self.groupOf(t) != group) continue;
        found = i;
        n += 1;
        if (n == index) break;
    }
    if (found) |i| self.activate(i);
}

/// A session's reader handed it a frame or a status: the active tab's
/// panes draw (and the previewed tab's), and the others' rows show
/// activity.
fn outputArrived(self: *App) void {
    const quiet = self.shell.tickCount() < self.quiet_until;
    var status_changed = false;
    const preview = self.previewTab();
    for (self.tabs.items) |t| {
        const shown = self.isShown(t) or t == preview;
        var it = t.iterator();
        while (it.next()) |s| {
            if (s.status_changed.swap(false, .acq_rel)) status_changed = true;
            // Copy mode's / or ?, on a pane in view: its prompt opens.
            const prompt = s.search_prompt.swap(0, .acq_rel);
            if (prompt != 0 and shown and t.shows(s)) self.startPrompt(s, if (prompt == 2) .up else .down);
            if (!s.unseen.swap(false, .acq_rel)) continue;
            if (shown) {
                if (!t.shows(s)) continue;
                self.markDirty();
            } else if (!s.activity and !quiet) {
                s.activity = true;
                self.markDirty();
            }
        }
    }
    if (status_changed) {
        self.markDirty();
        self.updateSpinner();
    }
}

/// Run the key binding a key press triggers (`keymap`), or take the key
/// into the sequence it starts or goes on with. Returns true if the key
/// is consumed, which also holds for the release of a key that ran a
/// binding or was part of a sequence.
fn keyBinding(self: *App, k: Msg.Key) bool {
    return self.runBinding(k, true);
}

/// `keyBinding` for a key on its way to a browser pane's page, which
/// gets it unless this returns true. Its text was never ours to drop.
pub fn acceleratorKey(self: *App, k: Msg.Key) bool {
    if (k.msg == win32.WM_KEYDOWN or k.msg == win32.WM_SYSKEYDOWN) self.hideTip();
    return self.runBinding(k, false);
}

fn runBinding(self: *App, k: Msg.Key, drop_chars: bool) bool {
    const vk: u32 = @truncate(k.wparam);
    if (k.msg == win32.WM_KEYUP or k.msg == win32.WM_SYSKEYUP) {
        if (self.bound_key != vk) return false;
        self.bound_key = null;
        return true;
    }

    // A modifier on its own is no key of a sequence: ctrl+b then c is
    // pressed as ctrl, b, c. Escape ends one.
    if (input.isModifier(k.wparam, k.lparam)) return false;
    if (vk == win32.VK_ESCAPE and self.keymap.pending().len > 0) {
        self.keymap.cancel();
    } else switch (self.keymap.press(vk, self.shell.mods())) {
        .none => return false,
        .pending, .cancelled => {},
        .binding => |b| if (!self.runAction(b.action) and b.performable) return false,
    }
    // Each repeat restarts the clock; a stale timer finds nothing to end.
    if (self.keymap.isRepeating()) self.shell.setTimer(.repeat, repeat_ms);

    // Drop the text TranslateMessage posted for the key (ctrl+shift+c
    // gives 0x03).
    if (drop_chars) self.shell.dropPendingChars();
    self.bound_key = vk;
    return true;
}

/// Browser pane `s`'s page opens a window at `url`: a browser pane split
/// off its right shows it. Returns false if the pane can't be split (it
/// isn't squish's, or it ended).
pub fn browserNewWindow(self: *App, s: *Session, url: []const u16) bool {
    if (s.ended) return false;
    const pane = s.daemonPane() orelse return false;
    const f = self.findSession(s.id) orelse return false;
    const t = self.tabs.items[f.tab];
    const conn = t.conn orelse return false;
    self.unzoom(t);
    conn.splitBrowser(pane, .right, url) catch |err| {
        log.err("opening {f} beside pane {d} failed: {}", .{ std.unicode.fmtUtf16Le(url), s.id, err });
        return false;
    };
    self.markDirty();
    return true;
}

/// Browser pane `s`'s page, title, history, or browser changed.
pub fn browserChanged(self: *App, s: *Session) void {
    self.markDirty();
    if (self.hasTabs() and s == self.activeSession()) self.showTitle();
}

/// Browser pane `s`'s page took the keyboard itself (`got`), or lost it:
/// a page that takes it gets the pane focus too, if it's shown.
pub fn browserFocused(self: *App, s: *Session, got: bool) void {
    if (!got or !self.hasTabs() or !self.activeTab().shows(s)) return;
    if (self.activeTab().focus != s) self.focusPane(s);
}

/// Tab (`next`) or shift+tab out of browser pane `s`'s page: to the next
/// pane, or back to its URL bar, which a lone pane's tab goes to too.
pub fn browserTabOut(self: *App, s: *Session, next: bool) void {
    if (!self.hasTabs() or self.activeTab().focus != s) return;
    if (next and self.activeTab().count() > 1) return self.gotoPane(.next);
    self.startUrl(s);
}

/// Returns false if the action couldn't run: copy with no selection,
/// paste with no text on the clipboard, a pane action in a tab squish
/// doesn't run, or with nothing shown. init.lua's actions always run,
/// in the daemon, for the focused pane if it's the local daemon's.
fn runAction(self: *App, action: binding.Action) bool {
    switch (action) {
        .lua, .invoke => {
            self.invokeInDaemon(action);
            return true;
        },
        .toggle_command_palette => return self.togglePalette(),
        .pick_file => return self.pickFile(),
        .toggle_fullscreen => {
            self.ui.toggleFullscreen();
            self.shell.setFullscreen(self.ui.fullscreen);
            return true;
        },
        .toggle_recording => |rec| return self.toggleRecording(rec),
        .stage_pane => |name| return self.toggleStage(name.slice()),
        else => {},
    }
    const s = self.focusedSession() orelse switch (action) {
        .new_tab => {
            self.newSession();
            return true;
        },
        .increase_font_size => |pt| {
            self.shell.setFontSize(self.shell.fontSize() + pt);
            return true;
        },
        .decrease_font_size => |pt| {
            self.shell.setFontSize(self.shell.fontSize() - pt);
            return true;
        },
        .reset_font_size => {
            self.shell.setFontSize(self.config.@"font-size");
            return true;
        },
        else => return false,
    };
    switch (action) {
        .new_split, .goto_split, .resize_split, .equalize_splits, .toggle_split_zoom, .float_pane, .float_tab, .dock_float, .toggle_floats, .focus_float => if (self.activeTab().conn == null) return false,
        else => {},
    }
    switch (action) {
        // A page copies and pastes for itself.
        .copy_to_clipboard => return s.copySelection(),
        .start_search => {
            if (s.content != .terminal) return false;
            self.startSearch(s);
        },
        .navigate_search => |to| {
            if (s.content != .terminal or s.searchInfo() == null) return false;
            s.searchStep(switch (to) {
                .next => .next,
                .previous => .previous,
            });
        },
        .end_search => {
            if (s.content != .terminal) return false;
            if (self.mode == .search and self.mode.search.pane == s.id) self.cancelSearch(true) else s.endSearch();
            self.markDirty();
        },
        .copy_mode => return s.toggleCopyMode(),
        .paste_from_clipboard => {
            if (s.content == .browser or !self.shell.clipboardHasText()) return false;
            s.paste();
        },
        .new_tab => self.newSession(),
        .close_surface => self.closePane(self.active, s),
        .next_tab => self.cycle(true),
        .previous_tab => self.cycle(false),
        .goto_tab => |index| self.gotoTab(index),
        .last_tab => self.gotoTab(null),
        .increase_font_size => |pt| self.shell.setFontSize(self.shell.fontSize() + pt),
        .decrease_font_size => |pt| self.shell.setFontSize(self.shell.fontSize() - pt),
        .reset_font_size => self.shell.setFontSize(self.config.@"font-size"),
        .increase_pane_font_size, .decrease_pane_font_size, .reset_pane_font_size => return self.runActionOn(action, s),
        .new_split => |dir| self.splitPane(s, switch (dir) {
            inline else => |d| @field(Daemon.Direction, @tagName(d)),
        }),
        .goto_split => |to| self.gotoPane(to),
        .resize_split => |r| self.resizePane(switch (r.direction) {
            inline else => |d| @field(Daemon.Direction, @tagName(d)),
        }, r.amount),
        .equalize_splits => self.equalizePanes(),
        .toggle_split_zoom => if (self.activeTab().count() > 1 or self.activeTab().zoom != null) self.toggleZoom(s),
        .float_pane => self.floatPane(s),
        .float_tab => self.openPaletteAt(.float_tab),
        .dock_float => if (self.activeTab().float != null) self.dockFloat(self.activeTab()) else return false,
        .toggle_floats => self.toggleFloats(),
        .focus_float => self.focusFloat(),
        .lua, .invoke, .toggle_command_palette, .pick_file, .toggle_fullscreen, .toggle_recording, .stage_pane => unreachable,
    }
    return true;
}

/// Start recording the focused pane, or stop the recording under way
/// (or still to start), whichever pane it's of. With a preset the pane
/// is staged at it first, and the recording starts when its screen has
/// that size. False if there's nothing to do: no terminal pane has the
/// focus, the preset can't be staged, or the file couldn't be made.
fn toggleRecording(self: *App, rec: binding.Recording) bool {
    if (self.recording != null) {
        self.stopRecording();
        return true;
    }
    if (self.record_wanted != null) {
        self.record_wanted = null;
        self.unstageRecorded();
        return true;
    }
    const s = self.focusedSession() orelse return false;
    const preset = rec.preset.slice();
    if (preset.len > 0) {
        const there = if (self.stage) |st| st.session == s.id and std.mem.eql(u8, st.name.slice(), preset) else false;
        if (!there) {
            if (!self.stagePane(s, preset)) return false;
            self.stage.?.for_recording = true;
        }
        if (!s.settled()) {
            self.record_wanted = .{ .session = s.id, .format = rec.format };
            return true;
        }
    }
    if (self.recordPane(s, rec.format)) return true;
    self.unstageRecorded();
    return false;
}

/// Start the recording that waited for its staged pane's screen
/// (`record_wanted`), if it has come.
fn startWanted(self: *App) void {
    const w = self.record_wanted orelse return;
    const found = self.findSession(w.session) orelse {
        self.record_wanted = null;
        return;
    };
    if (!found.s.settled()) return;
    self.record_wanted = null;
    if (!self.recordPane(found.s, w.format)) self.unstageRecorded();
}

/// Put back the pane `toggle_recording` staged; one staged before it
/// stays.
fn unstageRecorded(self: *App) void {
    if (self.stage) |st| if (st.for_recording) self.unstage();
}

/// `stage_pane`: stage the focused pane at preset `name`, or with no
/// name, or the one a pane is staged at, put that pane back.
fn toggleStage(self: *App, name: []const u8) bool {
    if (self.stage) |st| if (name.len == 0 or std.mem.eql(u8, st.name.slice(), name)) {
        self.unstage();
        return true;
    };
    if (name.len == 0) return false;
    return self.stagePane(self.focusedSession() orelse return false, name);
}

/// Show terminal pane `s` alone in its tab's area at preset `name`'s
/// size. False, and logged, if there's no such preset or it doesn't fit
/// the area as the window is.
fn stagePane(self: *App, s: *Session, name: []const u8) bool {
    if (s.content != .terminal) return false;
    const preset = self.config.recordPreset(name) orelse {
        log.warn("no record preset \"{s}\"", .{name});
        return false;
    };
    const t = self.tabs.items[(self.findSession(s.id) orelse return false).tab];
    const stage: Stage = .{ .session = s.id, .name = .of(name), .cols = preset.cols, .rows = preset.rows, .font_size = preset.font_size };
    const size = self.stageSize(stage);
    const area = self.tabArea(t);
    if (size[0] > area.w or size[1] > area.h) {
        log.warn("record preset \"{s}\" needs {d} x {d} px, and the panes have {d} x {d}", .{ name, size[0], size[1], area.w, area.h });
        return false;
    }
    self.unstage();
    self.stage = stage;
    self.layoutTab(t);
    self.markDirty();
    return true;
}

/// Put the staged pane back among its tab's. The view does this while
/// a frame is being drawn, whose panes are built on the stage's font
/// grid: the grid goes at the next update (`fonts_stale`), not here.
fn unstage(self: *App) void {
    const st = self.stage orelse return;
    self.stage = null;
    if (self.findSession(st.session)) |found| self.fitTab(self.tabs.items[found.tab]);
    self.fonts_stale = true;
    self.markDirty();
}

/// The pixels a pane staged as `st` takes, its title strip included:
/// its grid at its font size, and the padding every pane has.
fn stageSize(self: *const App, st: Stage) [2]f32 {
    const g = &self.geometry;
    const m = self.shell.cellFor(self.stageFont(st));
    const w = @as(u32, st.cols) * m.width + g.padding.left + g.padding.right;
    const h = @as(u32, st.rows) * m.height + (g.padding.top -| g.inset) + g.padding.bottom;
    return .{ @floatFromInt(w), g.title_height + @as(f32, @floatFromInt(h)) };
}

fn stageFont(self: *const App, st: Stage) f32 {
    return std.math.clamp(st.font_size orelse self.shell.fontSize(), 1, 255);
}

/// Where a pane staged as `st` goes in tab `t`'s area: in its middle,
/// on whole pixels, and no larger than it (a window made smaller since
/// cuts the grid short).
fn stageFrame(self: *const App, t: *const Tab, st: Stage) Rect {
    const a = self.tabArea(t);
    const size = self.stageSize(st);
    const w = @min(size[0], a.w);
    const h = @min(size[1], a.h);
    return .{ .x = a.x + @round((a.w - w) / 2), .y = a.y + @round((a.h - h) / 2), .w = w, .h = h };
}

/// The staged pane, if tab `t` holds it.
fn stagedIn(self: *const App, t: *Tab) ?*Session {
    const st = self.stage orelse return null;
    var it = t.iterator();
    while (it.next()) |s| if (s.id == st.session) return s;
    return null;
}

/// Record pane `s`, with nothing being recorded. False for a browser,
/// whose page the window doesn't draw.
fn recordPane(self: *App, s: *Session, format: ?binding.RecordFormat) bool {
    if (s.content != .terminal) return false;
    const r = self.shell.startRecording(s, format orelse self.config.@"record-format") orelse return false;
    self.recording = r;
    // Longer than a timer can wait is never.
    if (r.opts.limit_ms > 0 and r.opts.limit_ms <= std.math.maxInt(i32)) self.shell.setTimer(.record_limit, r.opts.limit_ms);
    // Its cursor stops blinking, and its strip says so.
    self.markDirty();
    return true;
}

/// End the recording: no more frames go to it, and its thread closes
/// the file (`recordDone` then). Nothing if none is running.
pub fn stopRecording(self: *App) void {
    const r = self.recording orelse return;
    self.shell.killTimer(.record_limit);
    // Its last frame is a draw, which builds the view, which comes here
    // for a pane that's gone.
    if (r.stopped or r.last) return;
    self.shell.finishRecording(r);
    // Its last frame is taken: the pane goes back among the others.
    self.unstageRecorded();
    self.markDirty();
}

/// The recording's thread is done: a file that was written goes on the
/// clipboard, as a file and as its path, and the recording goes.
fn recordDone(self: *App) void {
    const r = self.recording orelse return;
    const state = r.result() orelse return;
    self.shell.killTimer(.record_limit);
    if (state == .done) self.shell.clipboardSetFile(r.path) catch |err| log.warn("putting the recording on the clipboard failed: {}", .{err});
    self.recording = null;
    r.deinit();
    // One that failed by itself was never stopped.
    self.unstageRecorded();
    self.markDirty();
}

/// What pane `s`'s strip says of the recording, if it's the one
/// recorded: that it's being recorded, or its file written.
pub fn recordingBadge(self: *const App, s: *const Session) ?[]const u16 {
    const r = self.recording orelse return null;
    if (r.session != s.id) return null;
    return if (r.stopped) L("SAVE") else L("REC");
}

/// Whether pane `s` is the one staged.
pub fn isStaged(self: *const App, s: *const Session) bool {
    return if (self.stage) |st| st.session == s.id else false;
}

/// Whether pane menus offer to float a pane of tab `t`: a squish tab of
/// several panes, or of one that isn't the tab shown (a lone pane can't
/// float over its own tab).
fn canFloatPane(self: *const App, t: *const Tab) bool {
    if (t.conn == null) return false;
    return t.count() > 1 or (t.float == null and t != self.shownHost());
}

/// Whether tab `t` can float over the tab shown: another tab of its
/// workspace that floats over nothing.
fn canFloatOver(self: *const App, t: *const Tab) bool {
    if (!self.hasTabs() or t.conn == null or t.float != null) return false;
    const host = self.shownHost();
    return t != host and t.conn == host.conn and t.ws == host.ws;
}

/// Float pane `s` over its tab: squish moves it into a new tab, which
/// comes back focused under a new id.
fn floatPane(self: *App, s: *Session) void {
    const pane = s.daemonPane() orelse return;
    const t = self.tabs.items[(self.findSession(s.id) orelse return).tab];
    if (!self.canFloatPane(t)) return;
    t.conn.?.floatPane(pane) catch |err| log.warn("floating pane {d} failed: {}", .{ s.id, err });
}

/// Float tab `t` over the tab shown, with the keys. Shown so at once:
/// squish's structure says the same.
fn floatTabOver(self: *App, t: *Tab) void {
    if (!self.canFloatOver(t)) return;
    const host = self.shownHost();
    t.conn.?.floatTab(t.id, host.id) catch |err| return log.warn("floating tab {f} failed: {}", .{ t.id, err });
    // Its own floats go over the new host.
    for (self.tabs.items) |o| if (o.float) |*f| if (f.host == t) {
        f.host = host;
    };
    t.float = .{ .host = host, .rect = Daemon.default_float };
    self.layoutTab(t);
    if (self.tabIndex(t)) |i| self.activate(i);
    _ = self.ui.setHover(.none);
    self.markDirty();
}

/// Make floating tab `t` an ordinary tab again.
fn dockFloat(self: *App, t: *Tab) void {
    const conn = t.conn orelse return;
    if (t.float == null) return;
    conn.dockTab(t.id) catch |err| return log.warn("docking tab {f} failed: {}", .{ t.id, err });
    t.float = null;
    self.layoutTab(t);
    _ = self.ui.setHover(.none);
    self.markDirty();
}

/// Take floating tab `t` down to a chip; the keys go to the tab under it.
fn minimizeFloat(self: *App, t: *Tab) void {
    const conn = t.conn orelse return;
    const f = if (t.float) |*f| f else return;
    if (f.minimized) return;
    f.minimized = true;
    conn.floatMinimized(t.id, true) catch |err| log.warn("minimizing tab {f} failed: {}", .{ t.id, err });
    if (self.activeTab() == t) if (self.tabIndex(f.host)) |i| self.activate(i);
    _ = self.ui.setHover(.none);
    self.markDirty();
}

/// Show floating tab `t` again, on top, with the keys.
fn restoreFloat(self: *App, t: *Tab) void {
    const conn = t.conn orelse return;
    const f = t.float orelse return;
    if (f.minimized) conn.floatMinimized(t.id, false) catch |err| log.warn("restoring tab {f} failed: {}", .{ t.id, err });
    const i = self.tabIndex(t) orelse return;
    if (i == self.active) self.raiseFloat(t) else self.activate(i);
    _ = self.ui.setHover(.none);
    self.markDirty();
}

/// Every float over the tab shown down to a chip, the keys going to that
/// tab; or, with none shown, every one back.
fn toggleFloats(self: *App) void {
    if (!self.hasTabs()) return;
    const host = self.shownHost();
    var buf: [max_floats]*Tab = undefined;
    const floats = self.floatsOver(host, &buf);
    const any_shown = for (floats) |t| {
        if (!t.float.?.minimized) break true;
    } else false;
    for (floats) |t| {
        if (t.float.?.minimized == any_shown) continue;
        t.float.?.minimized = any_shown;
        t.conn.?.floatMinimized(t.id, any_shown) catch |err| log.warn("minimizing tab {f} failed: {}", .{ t.id, err });
    }
    if (any_shown and self.activeTab() != host) if (self.tabIndex(host)) |i| self.activate(i);
    _ = self.ui.setHover(.none);
    self.markDirty();
}

/// Move the keys between the tab shown and its top float (restored, if
/// all are chips).
fn focusFloat(self: *App) void {
    if (!self.hasTabs()) return;
    const host = self.shownHost();
    if (self.activeTab() != host) return self.activate(self.tabIndex(host) orelse return);
    var buf: [max_floats]*Tab = undefined;
    const floats = self.floatsOver(host, &buf);
    if (floats.len == 0) return;
    var top = floats[floats.len - 1];
    for (floats) |t| if (!t.float.?.minimized) {
        top = t;
    };
    self.restoreFloat(top);
}

/// `runAction`, with pane `s` as the one a pane's font size actions
/// act on: the pane under the pointer, for a wheel binding.
fn runActionOn(self: *App, action: binding.Action, s: *Session) bool {
    return switch (action) {
        .increase_pane_font_size => |pt| self.setPaneFont(s, s.font_delta + pt),
        .decrease_pane_font_size => |pt| self.setPaneFont(s, s.font_delta - pt),
        .reset_pane_font_size => self.setPaneFont(s, 0),
        else => self.runAction(action),
    };
}

/// Draw terminal pane `s` `delta` points off the window's font size,
/// and fit its tab again. False for a browser, which zooms its page.
fn setPaneFont(self: *App, s: *Session, delta: f32) bool {
    if (s.content != .terminal) return false;
    s.font_delta = std.math.clamp(delta, -255, 255);
    const f = self.findSession(s.id) orelse return true;
    self.layoutTab(self.tabs.items[f.tab]);
    self.markDirty();
    return true;
}

/// Ask a daemon to run one of init.lua's actions or functions for the
/// focused pane. An action goes by name to the daemon the pane is on, so
/// a host's own init.lua runs it for a host's pane; a function is the
/// local init.lua's, which runs it with no pane for a host's (the pane
/// isn't known there).
fn invokeInDaemon(self: *App, action: binding.Action) void {
    var conn = self.daemon orelse return;
    var pane: Daemon.PaneRef = .none;
    if (self.hasTabs()) {
        const t = self.activeTab();
        const own = t.conn orelse conn;
        if (own == conn or action == .invoke) if (self.focusedSession()) |s| if (s.daemonPane()) |p| {
            conn = own;
            pane = p;
        };
    }
    if (conn.isLost()) return;
    switch (action) {
        .lua => |id| conn.invoke(id, pane) catch |err| log.err("running binding {d} failed: {}", .{ id, err }),
        .invoke => |inv| conn.invokeAction(inv.name, inv.args, pane) catch |err| log.err("running action {s} failed: {}", .{ inv.name, err }),
        else => unreachable,
    }
}

/// Track keyboard focus: the cursor blinks only while focused and is a
/// hollow block otherwise, and the active session's child hears about it.
fn setFocus(self: *App, focused: bool) void {
    if (self.focused == focused) return;
    self.focused = focused;
    self.markDirty();
    if (!focused) self.hideTip();
    // Menus go with the focus, as Windows' do, and a key sequence under
    // way.
    if (!focused) self.closeMenu();
    if (!focused) self.closePalette();
    // A search card folds to its pill; the search stays.
    if (!focused) self.cancelSearch(false);
    if (!focused) self.keymap.cancel();
    if (focused) {
        self.resetBlink();
    } else {
        self.shell.killTimer(.blink);
    }
    if (self.focusedSession()) |s| s.reportFocus(focused);
}

/// Start the blink over in its on phase. Blinking follows the system's
/// caret blink rate, and is off when the user turned caret blinking off.
fn resetBlink(self: *App) void {
    if (!self.blink_visible) {
        self.blink_visible = true;
        self.markDirty();
    }
    if (!self.focused) return;
    if (self.shell.caretBlinkTime()) |ms| {
        // Setting an existing timer restarts it.
        self.shell.setTimer(.blink, ms);
    } else {
        self.shell.killTimer(.blink);
    }
}

fn blinkTick(self: *App) void {
    self.blink_visible = !self.blink_visible;
    // Only redraw if the last frame's cursor blinks. One that starts
    // blinking later picks up the phase from here.
    if (self.focusedSession()) |s| {
        // A recorded pane's cursor is drawn steady.
        if (s.cursorBlinks() and self.recordingBadge(s) == null) self.markDirty();
    }
    switch (self.keyboard()) {
        .connect, .rename, .url, .name, .search, .palette => self.markDirty(),
        .terminal, .confirm, .menu, .login, .browser => {},
    }
}

/// Show the host field in place of "Connect".
fn startConnect(self: *App) void {
    if (self.mode == .connect) return;
    self.closeConfirm();
    self.closePalette();
    // Destinations go on the helper's command line unquoted.
    self.mode = .{ .connect = .{ .reject = std.unicode.utf8ToUtf16LeStringLiteral(" \t\"") } };
    self.resetBlink();
    self.markDirty();
}

fn cancelConnect(self: *App) void {
    if (self.mode != .connect) return;
    self.mode = .terminal;
    self.markDirty();
}

/// Connect to the host in the field, and close the field.
fn submitConnect(self: *App, field: *TextField) void {
    self.connectTo(field.text());
    self.cancelConnect();
}

/// Connect to `host`, `ssh://` being implied, and remember it.
fn connectTo(self: *App, host: []const u16) void {
    const scheme = std.unicode.utf8ToUtf16LeStringLiteral("ssh://");
    var buf: [scheme.len + TextField.max_len]u16 = undefined;
    const dest = if (std.mem.startsWith(u16, host, scheme)) host else dest: {
        @memcpy(buf[0..scheme.len], scheme);
        @memcpy(buf[scheme.len..][0..host.len], host);
        break :dest buf[0 .. scheme.len + host.len];
    };
    if (dest.len > scheme.len) connect: {
        const h = self.hosts.add(dest) catch |err| break :connect log.err("connect failed: {}", .{err});
        self.openOnHost(h) catch |err| log.err("connect failed: {}", .{err});
    }
}

/// Open the command palette over everything, in place of whatever else
/// had the keys.
/// Open the palette at `step`, or move it there.
fn openPaletteAt(self: *App, step: Palette.Step) void {
    self.openPalette();
    if (self.mode == .palette) self.mode.palette.setStep(step);
    self.markDirty();
}

pub fn openPalette(self: *App) void {
    if (self.mode == .palette) return;
    self.closeMenu();
    self.cancelConnect();
    self.cancelRename();
    self.cancelUrl();
    self.cancelSearch(false);
    self.closeConfirm();
    self.mode = .{ .palette = .init(self.alloc) };
    self.hideTip();
    _ = self.ui.setHover(.none);
    self.resetBlink();
    self.markDirty();
}

/// Open the palette, or close it if it's open. Returns false while a
/// dialog has the keys, which keeps them.
fn togglePalette(self: *App) bool {
    if (self.mode == .palette) {
        self.closePalette();
        return true;
    }
    if (self.activeDialog() != null) return false;
    self.openPalette();
    return true;
}

pub fn closePalette(self: *App) void {
    switch (self.mode) {
        .palette => |*p| p.deinit(),
        else => return,
    }
    if (self.find) |*f| {
        f.deinit(self.alloc);
        self.find = null;
        self.shell.killTimer(.find);
    }
    if (self.palette_scroll != null) self.endPaletteScroll();
    self.mode = .terminal;
    _ = self.ui.setHover(.none);
    self.setPressed(.none);
    self.markDirty();
}

/// A key down for the command palette. Returns false for keys it
/// doesn't take, which go on to the bindings. The arrows move, as do
/// ctrl+n/p and ctrl+j/k (fzf's). In the file step, Tab enters the
/// directory focused, Backspace on an empty query leaves one, and
/// ctrl+r scans again.
fn paletteKey(self: *App, p: *Palette, vk: u32) bool {
    const ctrl = self.shell.keyDown(win32.VK_CONTROL);
    const shift = self.shell.keyDown(win32.VK_SHIFT);
    switch (vk) {
        win32.VK_DOWN => p.move(1),
        win32.VK_UP => p.move(-1),
        // With ctrl alone: ctrl+shift+p is the palette's own binding.
        'N', 'J' => if (ctrl and !shift) p.move(1) else if (!self.editKey(&p.query, vk, true)) return false,
        'P', 'K' => if (ctrl and !shift) p.move(-1) else if (!self.editKey(&p.query, vk, true)) return false,
        win32.VK_NEXT => p.page(PaletteView.visibleRows(self.ui, self.frame, p), true),
        win32.VK_PRIOR => p.page(PaletteView.visibleRows(self.ui, self.frame, p), false),
        // Home and End move the caret; with ctrl, the focus to the ends.
        win32.VK_HOME, win32.VK_END => if (ctrl) p.focusEnd(vk == win32.VK_HOME) else if (!self.editKey(&p.query, vk, true)) return false,
        win32.VK_RETURN => {
            self.choosePalette(p.focus);
            self.keyHandled();
            return true;
        },
        // In the host step, back to the commands; the file step opened
        // on its own, so it closes.
        win32.VK_ESCAPE => {
            if (p.step != .commands and p.step != .file) p.setStep(.commands) else self.closePalette();
            self.keyHandled();
            return true;
        },
        win32.VK_TAB => if (p.step == .file) self.descendFind(p) else return false,
        win32.VK_BACK => if (p.step == .file and p.query.len == 0) self.ascendFind(p) else if (!self.editKey(&p.query, vk, true)) return false,
        'R' => if (p.step == .file and ctrl) self.refreshFind() else if (!self.editKey(&p.query, vk, true)) return false,
        else => if (!self.editKey(&p.query, vk, true)) return false,
    }
    self.paletteScrolled();
    self.keyHandled();
    return true;
}

/// The mouse went down on the palette's scrollbar: on the thumb, it
/// drags; off it, the list pages toward the mouse.
fn startPaletteScroll(self: *App, pos: win32.POINT) void {
    const p = switch (self.mode) {
        .palette => |*p| p,
        else => return,
    };
    const l = PaletteView.layoutIn(self.ui, self.frame, p);
    const bar = l.bar orelse return;
    const y: f32 = @floatFromInt(pos.y);
    if (y >= bar.thumb.y and y < bar.thumb.bottom()) {
        self.hideTip();
        self.palette_scroll = .{ .grab = y - bar.thumb.y };
        self.setPressed(.window(.scrollbar));
        self.shell.captureMouse();
        return;
    }
    const rows: isize = @intCast(@max(l.row_count, 1));
    p.scrollBy(if (y < bar.thumb.y) -rows else rows, l.row_count);
    self.markDirty();
}

/// Move the list with the thumb to the mouse.
fn paletteScrollTo(self: *App, d: ThumbDrag, pos: win32.POINT) void {
    const p = switch (self.mode) {
        .palette => |*p| p,
        else => return,
    };
    const l = PaletteView.layoutIn(self.ui, self.frame, p);
    const bar = l.bar orelse return;
    const row = Ui.Scrollbar.startAt(bar, l.metrics, @as(f32, @floatFromInt(pos.y)) - d.grab);
    if (row == p.scroll) return;
    p.scroll = row;
    self.markDirty();
}

fn endPaletteScroll(self: *App) void {
    // First: releasing the capture comes back as `capture_lost`.
    self.palette_scroll = null;
    self.setPressed(.none);
    self.shell.releaseMouse();
}

/// The title bar's strip of tabs in the current tree, laid out, while
/// the tabs are on top.
pub fn tabStrip(self: *App) ?*const Ui.Node {
    return Ui.find(self.currentTree(), .window(.tab_strip));
}

/// The sidebar's tree of rows in the current tree, laid out.
fn sidebarList(self: *App) ?*const Ui.Node {
    return Ui.find(self.currentTree(), .window(.sidebar));
}

/// Scroll the sidebar's rows `pixels` down, as far as they go.
fn scrollSidebarBy(self: *App, pixels: f32) void {
    const list = self.sidebarList() orelse return;
    const scroll = TreeList.scrolledBy(list, pixels);
    if (scroll == self.ui.sidebar_scroll) return;
    self.ui.sidebar_scroll = scroll;
    self.markDirty();
}

/// The mouse went down on the sidebar's scrollbar: on the thumb, it
/// drags; off it, the rows page toward the mouse.
fn startSidebarScroll(self: *App, pos: win32.POINT) void {
    const list = self.sidebarList() orelse return;
    const bar = TreeList.bar(self.ui, list) orelse return;
    const y: f32 = @floatFromInt(pos.y);
    if (y >= bar.thumb.y and y < bar.thumb.bottom()) {
        self.hideTip();
        self.sidebar_scroll = .{ .grab = y - bar.thumb.y };
        self.setPressed(.window(.sidebar_scrollbar));
        self.shell.captureMouse();
        return;
    }
    self.scrollSidebarBy(if (y < bar.thumb.y) -list.rect.h else list.rect.h);
}

/// Move the rows with the thumb to the mouse.
fn sidebarScrollTo(self: *App, d: ThumbDrag, pos: win32.POINT) void {
    const list = self.sidebarList() orelse return;
    const bar = TreeList.bar(self.ui, list) orelse return;
    const m = TreeList.metrics(list) orelse return;
    const scroll: f32 = @floatFromInt(Ui.Scrollbar.startAt(bar, m, @as(f32, @floatFromInt(pos.y)) - d.grab));
    if (scroll == self.ui.sidebar_scroll) return;
    self.ui.sidebar_scroll = scroll;
    self.markDirty();
}

fn endSidebarScroll(self: *App) void {
    // First: releasing the capture comes back as `capture_lost`.
    self.sidebar_scroll = null;
    self.setPressed(.none);
    self.shell.releaseMouse();
}

/// The field with the keyboard, and where `tree` has its text.
fn editingIn(self: *App, tree: *const Tree) ?Editing {
    const kb = self.keyboard();
    const owner = std.meta.activeTag(kb);
    switch (kb) {
        .connect => |f| {
            const n = Ui.find(tree, .window(.connect)) orelse return null;
            if (n.kind != .text_field) return null;
            return .{ .owner = owner, .field = f, .inner = TextFieldView.textRect(self.ui, n) };
        },
        .rename => |f| {
            // The row and its field share the id.
            const row = Ui.find(tree, .{ .target = .{ .workspace = self.mode.rename.ws }, .part = .field }) orelse return null;
            const n = if (row.kind == .text_field) row else for (Ui.children(row)) |*c| {
                if (c.kind == .text_field) break c;
            } else return null;
            return .{ .owner = owner, .field = f, .inner = TextFieldView.textRect(self.ui, n) };
        },
        .name => |f| {
            const n = Ui.find(tree, .{ .target = .{ .pane = self.mode.name.pane }, .part = .terminal }) orelse return null;
            const inner = PaneStrip.nameText(self.ui, n) orelse return null;
            return .{ .owner = owner, .field = f, .inner = inner };
        },
        .url, .search => |f| {
            const pane = if (kb == .url) self.mode.url.pane else self.mode.search.pane;
            const n = Ui.find(tree, .{ .target = .{ .pane = pane }, .part = .terminal }) orelse return null;
            const inner = PaneStrip.fieldText(self.ui, n, kb == .url) orelse return null;
            return .{ .owner = owner, .field = f, .inner = inner };
        },
        .palette => |p| return .{ .owner = owner, .field = &p.query, .inner = PaletteView.layoutIn(self.ui, self.frame, p).field },
        .confirm, .login => {
            const d = self.activeDialog() orelse return null;
            const i = switch (d.focus) {
                .field => |i| i,
                else => return null,
            };
            const n = Ui.find(tree, .window(.scrim)) orelse return null;
            if (n.kind != .dialog) return null;
            const inner = Modal.fieldText(self.ui, n, i) orelse return null;
            return .{ .owner = owner, .field = &d.fields[i].edit, .inner = inner, .mask = !d.fields[i].echo };
        },
        else => return null,
    }
}

/// A press on a text field: it takes the keyboard if it hadn't, and
/// the click puts the caret there, shift extends the selection to it, a
/// double click selects the word, and a third everything. The mouse then
/// selects as it moves, till the button's up (`fieldDragTo`). False
/// when `hit` isn't a field.
fn fieldPress(self: *App, hit: Id, m: Msg.Mouse) bool {
    const x: f32 = @floatFromInt(m.pos.x);
    // Where in the url a press opening a URL bar is, by the url at rest
    // (`PaneStrip.shownUrl`), and how wide the part it hides is.
    var rest: ?struct { at: usize, hidden: f32 } = null;
    const fresh = switch (hit.part) {
        .field => switch (hit.target) {
            .pane => fresh: {
                const s = self.shownPane(hit.target) orelse return false;
                if (self.mode == .url and self.mode.url.pane == s.id) break :fresh false;
                const url = s.pageUrl() orelse return false;
                const n = Ui.find(self.currentTree(), hit.with(.terminal)) orelse return false;
                const inner = PaneStrip.fieldText(self.ui, n, true) orelse return false;
                const shown = PaneStrip.shownUrl(url);
                const hidden = url[0 .. url.len - shown.len];
                const font = self.ui.fonts.get(.body);
                rest = .{ .at = hidden.len + self.ui.fonts.hitTest(shown, font, x - inner.x), .hidden = self.ui.fonts.measure(hidden, font) };
                self.startUrl(s);
                if (self.mode != .url) return false;
                break :fresh true;
            },
            .dialog => |i| fresh: {
                const d = self.activeDialog() orelse return false;
                d.focus = .{ .field = i };
                break :fresh false;
            },
            .workspace => |ws| if (self.mode == .rename and self.mode.rename.ws == ws) false else return false,
            .window => if (self.mode == .palette) false else return false,
            else => return false,
        },
        .search => fresh: {
            const s = self.shownPane(hit.target) orelse return false;
            if (self.mode == .search and self.mode.search.pane == s.id) break :fresh false;
            self.startSearch(s);
            if (self.mode != .search) return false;
            break :fresh true;
        },
        .name => if (self.mode == .name and hit.on(.{ .pane = self.mode.name.pane })) false else return false,
        .connect => if (self.mode == .connect) false else return false,
        else => return false,
    };
    self.hideTip();
    const e = self.editingIn(self.currentTree()) orelse return true;
    const f = e.field;
    // The url's hidden start scrolled out of view, so the text stays
    // put under the mouse where the bar has room for that.
    if (rest) |r| {
        f.scroll = r.hidden;
        f.hold = r.hidden;
    }
    const at = if (rest) |r| r.at else self.ui.editIndex(e.inner, f, e.mask, x);
    var drag: FieldDrag = .{ .owner = e.owner, .field = f, .words = false, .origin = .{ .start = at, .end = at }, .fresh = fresh };
    const clicks = self.countClick(m);
    switch (clicks) {
        1 => f.place(at, !fresh and m.wparam & win32.MK_SHIFT != 0),
        // A password has no words to show.
        2 => if (e.mask) f.press(.select_all, false, false) else {
            const w = f.wordAt(at);
            f.anchor = w.start;
            f.caret = w.end;
            drag.words = true;
            drag.origin = w;
        },
        else => f.press(.select_all, false, false),
    }
    // With everything selected, there's nothing to drag to.
    if (clicks < 3 and !(clicks == 2 and e.mask)) {
        self.field_drag = drag;
        self.shell.captureMouse();
    }
    self.resetBlink();
    self.markDirty();
    return true;
}

/// How many clicks a press in a field makes: two on a double click,
/// three on a press soon after one and near it.
fn countClick(self: *App, m: Msg.Mouse) u8 {
    const now = self.shell.tickCount();
    const dc = self.shell.doubleClick();
    const last = self.field_click;
    const near = @abs(m.pos.x - last.pos.x) * 2 <= dc.size[0] and @abs(m.pos.y - last.pos.y) * 2 <= dc.size[1];
    const count: u8 = if (m.msg == win32.WM_LBUTTONDBLCLK) 2 else if (last.count == 2 and near and now -% last.at <= dc.ms) 3 else 1;
    self.field_click = .{ .at = now, .pos = m.pos, .count = count };
    return count;
}

/// Select in the field pressed in to the mouse at `pos`: from the press,
/// or by words from the word double-clicked.
fn fieldDragTo(self: *App, d: *FieldDrag, pos: win32.POINT) void {
    const e = self.editingIn(self.currentTree()) orelse return self.endFieldDrag();
    if (e.owner != d.owner or e.field != d.field) return self.endFieldDrag();
    const at = self.ui.editIndex(e.inner, e.field, e.mask, @floatFromInt(pos.x));
    if (d.words) {
        e.field.selectWords(d.origin, at);
    } else {
        e.field.place(at, true);
    }
    if (at != d.origin.start) d.moved = true;
    self.resetBlink();
    self.markDirty();
}

/// The button's up: a click that opened its field without selecting
/// selects everything, from the start, so a long url shows its start.
fn endFieldDrag(self: *App) void {
    const d = self.field_drag orelse return;
    // First: releasing the capture comes back as `capture_lost`.
    self.field_drag = null;
    self.shell.releaseMouse();
    if (!d.fresh or d.moved) return;
    const kb = self.keyboard();
    if (std.meta.activeTag(kb) != d.owner) return;
    d.field.anchor = d.field.len;
    d.field.caret = 0;
    d.field.hold = 0;
    self.markDirty();
}

/// Scroll the palette's list so the focus is among the rows drawn. How
/// many fit depends on where the list starts (the captions), so it
/// settles in a few goes.
fn paletteScrolled(self: *App) void {
    const p = switch (self.mode) {
        .palette => |*p| p,
        else => return,
    };
    for (0..4) |_| {
        const before = p.scroll;
        p.keepVisible(PaletteView.visibleRows(self.ui, self.frame, p));
        if (p.scroll == before) break;
    }
}

/// Act on the palette's result `i`: close the palette, then do what
/// the entry says. "Connect to host…" keeps it open for its next step.
fn choosePalette(self: *App, i: usize) void {
    const p = switch (self.mode) {
        .palette => |*p| p,
        else => return,
    };
    const e = p.entryOf(i) orelse return;
    switch (e.action) {
        // "Float tab…" goes on to its step, which lists the tabs.
        .binding => |b| if (b == .float_tab) {
            p.setStep(.float_tab);
            self.resetBlink();
            self.markDirty();
            return;
        },
        .connect => {
            p.setStep(.host);
            // Destinations go on the helper's command line unquoted.
            p.query.reject = L(" \t\"");
            self.resetBlink();
            self.markDirty();
            return;
        },
        .typed_host => {
            var buf: [TextField.max_len]u16 = undefined;
            const text = p.query.text();
            @memcpy(buf[0..text.len], text);
            self.closePalette();
            self.connectTo(buf[0..text.len]);
            return;
        },
        // The name lives in the palette: run it before closing.
        .invoke => |name| {
            self.invokeInDaemon(.{ .invoke = .{ .name = name } });
            self.closePalette();
            return;
        },
        // The path lives in the palette too: copy it out, then type it
        // into the pane the picker was opened on.
        .insert => |text| {
            var buf: [TextField.max_len]u8 = undefined;
            const len = @min(text.len, buf.len);
            @memcpy(buf[0..len], text[0..len]);
            const target = if (self.find) |f| self.daemonSession(f.conn, f.pane) else null;
            self.closePalette();
            if (target) |s| s.typeText(buf[0..len]);
            return;
        },
        else => {},
    }
    const action = e.action;
    self.closePalette();
    switch (action) {
        .float_tab => |key| if (self.tabIndexOf(.{ .tab = key })) |t| self.floatTabOver(self.tabs.items[t]),
        .workspace => |key| if (self.workspaceEntry(key)) |w| {
            if (w.shown) self.activateWorkspace(w) else self.showWorkspace(key);
        },
        .upgrade => |h| self.askUpgrade(if (h == std.math.maxInt(u32)) null else h),
        .restart => self.askRestart(),
        .open_workspace => |def| if (self.daemon) |conn| if (!conn.isLost() and def < self.workspace_defs.len) {
            conn.openDefined(self.workspace_defs[def]) catch |err| log.err("opening workspace {f} failed: {}", .{ std.unicode.fmtUtf16Le(self.workspace_defs[def]), err });
            self.activate_new = conn;
        },
        .binding => |b| _ = self.runAction(b),
        .part => |id| self.widgetClick(id),
        .host => |h| self.openOnHost(h) catch |err| log.err("connect failed: {}", .{err}),
        .toggle_stats => self.shell.toggleStats(),
        .reload_config => if (self.daemon) |conn| conn.reloadConfig() catch |err| log.err("reloading the config failed: {}", .{err}),
        .connect, .typed_host, .invoke, .insert => unreachable,
    }
}

/// Fill the palette with what it's over now: in the commands step every
/// workspace, the window's commands, and init.lua's
/// actions; in the host step the hosts. As the tree is built, so the
/// list follows what's there.
fn rebuildPalette(self: *App) Allocator.Error!void {
    const p = &self.mode.palette;
    p.beginRebuild();
    switch (p.step) {
        .commands => try self.paletteCommands(p),
        .host => try self.paletteHosts(p),
        .float_tab => try self.paletteFloatTabs(p),
        .file => try self.paletteFiles(p),
    }
    try p.endRebuild();
}

/// The file step: the paths the daemon last sent, marked as it ranked
/// them, and what it said of the search; then the next call, if the
/// query has changed since the last.
fn paletteFiles(self: *App, p: *Palette) Allocator.Error!void {
    const f = if (self.find) |*f| f else return;
    defer self.syncFind();
    const reply = if (f.reply) |*r| r else return;
    if (reply.failed) return p.setFile(.{ .reason = .gone });
    const v = reply.value;
    // The chip follows the root asked for, ahead of its reply.
    var root: [Palette.max_text]u16 = undefined;
    var root_len = utf16Into(&root, f.root.items);
    if (root_len > 0 and root_len < root.len) {
        root[root_len] = '/';
        root_len += 1;
    }
    try p.setFile(.{
        .root = root[0..root_len],
        .reason = if (v.reason.len == 0) null else if (std.mem.eql(u8, v.reason, "no-pwd")) .no_pwd else if (std.mem.eql(u8, v.reason, "other-host")) .other_host else .gone,
        .total = v.total,
        .matched = v.matched,
        .scanning = v.scanning,
        .truncated = v.truncated,
        .tool = if (std.mem.eql(u8, v.tool, "walk")) .walk else .fd,
    });
    var buf: [Palette.max_text]u16 = undefined;
    for (v.items) |item| {
        var hits: Palette.Hits = .empty;
        for (item.pos orelse &.{}) |i| if (i < Palette.max_text) hits.set(i);
        try p.add(.{
            .label = buf[0..utf16Into(&buf, item.path)],
            .icon = if (item.dir) .folder else .file,
            .section = .file,
            .action = .{ .insert = item.insert },
            .marked = hits,
            .dir = item.dir,
        });
    }
}

/// `utf8` as UTF-16 in `buf`, as much as fits whole: the units written.
fn utf16Into(buf: []u16, utf8: []const u8) usize {
    var end = @min(utf8.len, buf.len);
    // Not in the middle of a sequence: its units could outnumber the room.
    while (end > 0 and end < utf8.len and utf8[end] & 0xC0 == 0x80) end -= 1;
    return std.unicode.utf8ToUtf16Le(buf, utf8[0..end]) catch 0;
}

/// Open the file picker (ctrl+shift+i): the palette's file step over the
/// focused pane's shell's directory, at its cursor. False without a
/// terminal pane of squish's focused.
fn pickFile(self: *App) bool {
    const s = self.focusedSession() orelse return false;
    if (s.content != .terminal) return false;
    const pane = s.daemonPane() orelse return false;
    const conn = s.daemonConn() orelse return false;
    self.openPalette();
    if (self.mode != .palette) return false;
    const p = &self.mode.palette;
    p.setStep(.file);
    p.anchor = self.cursorAnchor(s);
    if (self.find) |*f| f.deinit(self.alloc);
    self.find = .{ .pane = pane, .conn = conn };
    self.syncFind();
    self.resetBlink();
    self.markDirty();
    return true;
}

/// Where the file step's box goes: at `s`'s cursor, if it's on screen,
/// from the pane's place and the cursor's cell.
fn cursorAnchor(self: *App, s: *Session) ?Palette.Anchor {
    const t = s.term() orelse return null;
    const v = t.screen.cursor.viewport orelse return null;
    for (self.placed().panes.items) |p| {
        if (p.session != s) continue;
        const cw: f32 = @floatFromInt(p.cell.width);
        const ch: f32 = @floatFromInt(p.cell.height);
        return .{
            .pane = p.rect,
            .cell = .{
                .x = p.rect.x + @as(f32, @floatFromInt(p.pad.left)) + cw * @as(f32, @floatFromInt(v.x)),
                .y = p.rect.y + @as(f32, @floatFromInt(p.pad.top)) + ch * @as(f32, @floatFromInt(v.y)),
                .w = cw,
                .h = ch,
            },
        };
    }
    return null;
}

/// Send the file step's next call, if none is in flight and something
/// changed: the query, the root, a refresh asked, or the scan still
/// going at the last reply.
fn syncFind(self: *App) void {
    const f = if (self.find) |*f| f else return;
    if (self.mode != .palette or self.mode.palette.step != .file or f.in_flight) return;
    const query = self.mode.palette.queryText();
    const same = std.mem.eql(u16, query, f.sent_query[0..f.sent_len]);
    if (same and !f.dirty and !f.poll) return;
    if (f.conn.isLost()) return;
    var buf: [Palette.max_query * 3]u8 = undefined;
    const n = std.unicode.utf16LeToUtf8(&buf, query) catch 0;
    f.sent +%= 1;
    f.conn.paneFind(f.pane, f.sent, .{ .query = buf[0..n], .root = f.root.items, .refresh = f.refresh }) catch |err| {
        log.warn("pane.find failed: {}", .{err});
        return;
    };
    @memcpy(f.sent_query[0..query.len], query);
    f.sent_len = query.len;
    f.in_flight = true;
    f.dirty = false;
    f.poll = false;
    f.refresh = false;
}

/// Take up `conn`'s pane.find replies: the latest for the picker's
/// search replaces what's shown; then, with the scan still going, ask
/// again shortly, and send any change that waited.
fn findsChanged(self: *App, conn: *Daemon) void {
    const replies = conn.takeFinds();
    defer self.alloc.free(replies);
    var shown = false;
    for (replies) |*r| {
        const f = if (self.find) |*f| f else {
            r.deinit();
            continue;
        };
        if (f.conn != conn or r.seq < f.shown or r.seq > f.sent) {
            r.deinit();
            continue;
        }
        if (r.seq == f.sent) f.in_flight = false;
        if (f.reply) |*old| old.deinit();
        f.reply = r.*;
        f.shown = r.seq;
        shown = true;
    }
    if (!shown) return;
    const f = &self.find.?;
    if (f.reply.?.value.scanning and !f.in_flight) self.shell.setTimer(.find, find_poll_ms);
    self.syncFind();
    self.markDirty();
}

/// The poll timer fired: ask again, for what the scan found since.
fn pollFind(self: *App) void {
    const f = if (self.find) |*f| f else return;
    f.poll = true;
    self.syncFind();
}

/// Tab in the file step: the directory focused becomes the root, and
/// the query starts over. Nothing on a file.
fn descendFind(self: *App, p: *Palette) void {
    const f = if (self.find) |*f| f else return;
    const e = p.focused() orelse return;
    if (!e.dir) return;
    var utf8: [Palette.max_text * 3]u8 = undefined;
    const n = std.unicode.utf16LeToUtf8(&utf8, e.label) catch return;
    if (f.root.items.len > 0) f.root.append(self.alloc, '/') catch return;
    f.root.appendSlice(self.alloc, utf8[0..n]) catch return;
    p.query = .{};
    f.dirty = true;
    self.syncFind();
}

/// Backspace on an empty query in the file step: up one directory, not
/// above the pane's.
fn ascendFind(self: *App, p: *Palette) void {
    const f = if (self.find) |*f| f else return;
    if (f.root.items.len == 0) return;
    if (std.mem.lastIndexOfScalar(u8, f.root.items, '/')) |i| f.root.shrinkRetainingCapacity(i) else f.root.clearRetainingCapacity();
    p.query = .{};
    f.dirty = true;
    self.syncFind();
}

/// ctrl+r in the file step: the daemon scans the directory again.
fn refreshFind(self: *App) void {
    const f = if (self.find) |*f| f else return;
    f.refresh = true;
    f.dirty = true;
    self.syncFind();
}

fn paletteCommands(self: *App, p: *Palette) Allocator.Error!void {
    // The labels' UTF-16, made at compile time.
    @setEvalBranchQuota(3000);
    var buf: [Palette.max_text]u16 = undefined;
    // The workspace of the tab shown, if it's in one.
    const current: ?*const Workspace = if (self.hasTabs()) cur: {
        const t = self.shownHost();
        break :cur if (t.conn) |conn| self.workspaceIn(conn, t.ws) else null;
    } else null;
    for (self.workspaces.items) |*w| {
        try p.add(.{
            .label = w.name,
            .detail = if (w.conn.hostDest()) |d| Hosts.label(d) else L("local"),
            .right = if (!w.shown) L("hidden") else if (w == current) L("current") else &.{},
            .icon = .layers,
            .section = .workspace,
            .action = .{ .workspace = w.key },
        });
    }

    const Command = struct { label: []const u16, icon: ?Painter.Lucide, action: binding.Action };
    const zoomed = self.hasTabs() and self.activeTab().zoom != null;
    const floats_shown = self.hasTabs() and self.placed().floats.items.len > 0;
    const fullscreen = self.ui.fullscreen;
    const recording = self.recording != null or self.record_wanted != null;
    const commands = [_]Command{
        .{ .label = L("New tab"), .icon = .plus, .action = .new_tab },
        .{ .label = L("Close pane"), .icon = .x, .action = .close_surface },
        .{ .label = L("Split right"), .icon = .columns_2, .action = .{ .new_split = .right } },
        .{ .label = L("Split down"), .icon = .rows_2, .action = .{ .new_split = .down } },
        .{ .label = if (zoomed) L("Unzoom pane") else L("Zoom pane"), .icon = if (zoomed) .minimize_2 else .maximize_2, .action = .toggle_split_zoom },
        .{ .label = L("Equalize splits"), .icon = .columns_2, .action = .equalize_splits },
        .{ .label = if (fullscreen) L("Exit fullscreen") else L("Enter fullscreen"), .icon = if (fullscreen) .minimize_2 else .maximize_2, .action = .toggle_fullscreen },
        .{ .label = L("Search"), .icon = .search, .action = .start_search },
        .{ .label = L("Copy mode"), .icon = .copy, .action = .copy_mode },
        .{ .label = if (recording) L("Stop recording") else L("Record pane (GIF)"), .icon = if (recording) .square else .circle, .action = .{ .toggle_recording = .{ .format = if (recording) null else .gif } } },
        .{ .label = L("Pick a file…"), .icon = .file, .action = .pick_file },
        .{ .label = L("Next tab"), .icon = .arrow_right, .action = .next_tab },
        .{ .label = L("Previous tab"), .icon = .arrow_left, .action = .previous_tab },
        .{ .label = L("Float pane"), .icon = .app_window, .action = .float_pane },
        .{ .label = L("Float tab…"), .icon = .app_window, .action = .float_tab },
        .{ .label = L("Dock float"), .icon = .square_arrow_down_left, .action = .dock_float },
        .{ .label = if (floats_shown) L("Minimize floats") else L("Restore floats"), .icon = .minus, .action = .toggle_floats },
        .{ .label = L("Focus float"), .icon = .app_window, .action = .focus_float },
        .{ .label = L("Increase font size"), .icon = null, .action = .{ .increase_font_size = 1 } },
        .{ .label = L("Decrease font size"), .icon = null, .action = .{ .decrease_font_size = 1 } },
        .{ .label = L("Reset font size"), .icon = .rotate_cw, .action = .reset_font_size },
        .{ .label = L("Increase pane font size"), .icon = null, .action = .{ .increase_pane_font_size = 1 } },
        .{ .label = L("Decrease pane font size"), .icon = null, .action = .{ .decrease_pane_font_size = 1 } },
        .{ .label = L("Reset pane font size"), .icon = .rotate_cw, .action = .reset_pane_font_size },
    };
    for (commands) |c| {
        const key = self.keymap.label(c.action);
        try p.add(.{ .label = c.label, .right = key.slice(), .icon = c.icon, .section = .command, .action = .{ .binding = c.action } });
    }
    if (!recording) {
        const mp4: binding.Action = .{ .toggle_recording = .{ .format = .mp4 } };
        try p.add(.{ .label = L("Record pane (MP4)"), .right = self.keymap.label(mp4).slice(), .icon = .circle, .section = .command, .action = .{ .binding = mp4 } });
    }
    // A preset each to record at and to stage at, and the way back.
    if (self.stage != null) try p.add(.{ .label = L("Unstage pane"), .icon = .minimize_2, .section = .command, .action = .{ .binding = .{ .stage_pane = .{} } } });
    for (self.config.@"record-presets".items) |preset| {
        const name: binding.Name = .of(preset.name);
        var size: [32]u8 = undefined;
        const detail = std.fmt.bufPrint(&size, "{d} x {d}", .{ preset.cols, preset.rows }) catch "";
        var detail16: [32]u16 = undefined;
        const dn = std.unicode.utf8ToUtf16Le(&detail16, detail) catch 0;
        for ([_]struct { []const u16, binding.Action, Painter.Lucide }{
            .{ L("Record pane at "), .{ .toggle_recording = .{ .preset = name } }, .circle },
            .{ L("Stage pane at "), .{ .stage_pane = name }, .maximize_2 },
        }) |entry| {
            if (recording and entry[1] == .toggle_recording) continue;
            var n = appendUnits(&buf, 0, entry[0]);
            n += std.unicode.utf8ToUtf16Le(buf[n..], name.slice()) catch 0;
            try p.add(.{ .label = buf[0..n], .detail = detail16[0..dn], .right = self.keymap.label(entry[1]).slice(), .icon = entry[2], .section = .command, .action = .{ .binding = entry[1] } });
        }
    }
    if (self.daemon) |conn| if (!conn.isLost()) {
        try p.add(.{ .label = L("New workspace"), .icon = .layers, .section = .command, .action = .{ .part = .{ .target = .local, .part = .new_tab } } });
    };
    for (self.hosts.items.items, 0..) |dest, h| {
        if (!self.hostLive(h)) continue;
        var n = appendUnits(&buf, 0, L("New workspace on "));
        n = appendUnits(&buf, n, Hosts.label(dest));
        try p.add(.{ .label = buf[0..n], .icon = .layers, .section = .command, .action = .{ .part = .{ .target = .{ .host = @intCast(h) }, .part = .new_tab } } });
    }
    if (self.focusedSession()) |s| if (s.daemonPane() != null) {
        try p.add(.{ .label = L("Open browser"), .icon = .globe, .section = .command, .action = .{ .part = .{ .target = .{ .pane = s.id }, .part = .open_browser } } });
    };
    try p.add(.{ .label = L("Connect to host…"), .icon = .plug, .section = .command, .action = .connect });
    try p.add(.{
        .label = if (self.ui.sidebar_shown) L("Hide sidebar") else L("Show sidebar"),
        .icon = .panel_left,
        .section = .command,
        .action = .{ .part = Id.window(.toggle_sidebar) },
    });
    try p.add(.{
        .label = if (self.shell.statsShown()) L("Hide frame stats") else L("Show frame stats"),
        .icon = .activity,
        .section = .command,
        .action = .toggle_stats,
    });
    if (self.upgradeWaiting(null)) {
        try p.add(.{ .label = L("Upgrade squish"), .detail = L("a newer build is waiting"), .icon = .circle_arrow_up, .section = .command, .action = .{ .upgrade = std.math.maxInt(u32) } });
    }
    for (self.hosts.items.items, 0..) |dest, h| {
        if (!self.upgradeWaiting(h)) continue;
        const e = self.hostEntry(dest) orelse continue;
        var n = appendUnits(&buf, 0, L("Upgrade squish on "));
        n = appendUnits(&buf, n, Hosts.label(dest));
        try p.add(.{ .label = buf[0..n], .detail = L("a newer build is waiting"), .icon = .circle_arrow_up, .section = .command, .action = .{ .upgrade = e.id } });
    }
    if (self.daemon) |conn| if (!conn.isLost()) {
        try p.add(.{ .label = L("Reload config"), .icon = .rotate_cw, .section = .command, .action = .reload_config });
        try p.add(.{ .label = L("Restart squish"), .detail = L("panes come back, their programs end"), .icon = .rotate_cw, .section = .command, .action = .restart });
        // init.lua's workspaces not open on the local daemon.
        for (self.workspace_defs, 0..) |name, i| {
            const open = for (self.workspaces.items) |w| {
                if (w.conn == conn and std.mem.eql(u16, w.name, name)) break true;
            } else false;
            if (open) continue;
            var n = appendUnits(&buf, 0, L("Open workspace: "));
            n = appendUnits(&buf, n, name);
            try p.add(.{ .label = buf[0..n], .detail = L("init.lua"), .icon = .layers, .section = .command, .action = .{ .open_workspace = @intCast(i) } });
        }
    };
    for (self.actions) |a| {
        const key = self.keymap.label(.{ .invoke = .{ .name = a.name } });
        try p.add(.{ .label = a.title, .detail = L("init.lua"), .right = key.slice(), .icon = .code, .section = .command, .action = .{ .invoke = a.name } });
    }
}

/// The tabs that can float over the one shown.
fn paletteFloatTabs(self: *App, p: *Palette) Allocator.Error!void {
    var buf: [Palette.max_text]u16 = undefined;
    for (self.tabs.items) |t| {
        if (!self.canFloatOver(t)) continue;
        try p.add(.{ .label = t.focus.title(), .detail = self.paletteTabDetail(&buf, t), .icon = .panels_top_left, .section = .tab, .action = .{ .float_tab = t.key } });
    }
}

/// The hosts: what's typed, if anything, then the remembered ones.
fn paletteHosts(self: *App, p: *Palette) Allocator.Error!void {
    var buf: [Palette.max_text]u16 = undefined;
    const typed = p.queryText();
    if (typed.len > 0) {
        var n = appendUnits(&buf, 0, L("Connect to "));
        n = appendUnits(&buf, n, typed);
        try p.add(.{ .label = buf[0..n], .icon = .arrow_right, .section = .host, .action = .typed_host, .always = true });
    }
    for (self.hosts.items.items, 0..) |dest, h| {
        try p.add(.{
            .label = Hosts.label(dest),
            .right = if (self.hostLive(h)) L("connected") else &.{},
            .icon = .plug,
            .section = .host,
            .action = .{ .host = @intCast(h) },
        });
    }
}

/// Tab `t`'s workspace and host, for its palette entry: "name · host".
fn paletteTabDetail(self: *App, buf: []u16, t: *const Tab) []const u16 {
    var n: usize = 0;
    if (t.conn) |conn| if (self.workspaceIn(conn, t.ws)) |w| {
        n = appendUnits(buf, n, w.name);
    };
    if (t.focus.hostDest()) |d| {
        if (n > 0) n = appendUnits(buf, n, L(" · "));
        n = appendUnits(buf, n, Hosts.label(d));
    }
    return buf[0..n];
}

/// `text` into `buf` at `n`, as much as fits; returns the new length.
fn appendUnits(buf: []u16, n: usize, text: []const u16) usize {
    const len = @min(text.len, buf.len - n);
    @memcpy(buf[n..][0..len], text[0..len]);
    return n + len;
}

/// init.lua's actions, copied.
fn dupeNames(alloc: Allocator, names: []const []const u16) Allocator.Error![]const []const u16 {
    const out = try alloc.alloc([]const u16, names.len);
    var made: usize = 0;
    errdefer Daemon.freeWorkspaceDefs(alloc, out[0..made]);
    for (out, names) |*o, n| {
        o.* = try alloc.dupe(u16, n);
        made += 1;
    }
    return out;
}

fn dupeActions(alloc: Allocator, actions: []const Daemon.ConfigAction) Allocator.Error![]Daemon.ConfigAction {
    const copy = try alloc.alloc(Daemon.ConfigAction, actions.len);
    var made: usize = 0;
    errdefer Daemon.freeActions(alloc, copy[0..made]);
    for (copy, actions) |*c, a| {
        const name = try alloc.dupe(u8, a.name);
        errdefer alloc.free(name);
        c.* = .{ .name = name, .title = try alloc.dupe(u16, a.title) };
        made += 1;
    }
    return copy;
}

/// A key down while the host field is open. Returns false for keys it
/// doesn't take.
fn connectKey(self: *App, field: *TextField, vk: u32) bool {
    switch (vk) {
        win32.VK_RETURN => self.submitConnect(field),
        win32.VK_ESCAPE => self.cancelConnect(),
        else => if (!self.editKey(field, vk, true)) return false,
    }
    self.keyHandled();
    return true;
}

/// Give browser pane `s` the keys in its URL bar, its url all selected,
/// as browsers do. A click in a bar being edited leaves it be.
fn startUrl(self: *App, s: *Session) void {
    const url = s.pageUrl() orelse return;
    if (self.mode == .url and self.mode.url.pane == s.id) return;
    self.focusPane(s);
    self.closeConfirm();
    self.closePalette();
    self.mode = .{ .url = .{ .pane = s.id, .field = .{} } };
    const field = &self.mode.url.field;
    field.insert(url);
    field.press(.select_all, false, false);
    self.resetBlink();
    self.markDirty();
}

/// Close the URL bar, its url as it was, and give the keys back to the
/// pane.
fn cancelUrl(self: *App) void {
    if (self.mode != .url) return;
    self.mode = .terminal;
    self.markDirty();
}

/// Send the pane to the url in its bar, and close it.
fn submitUrl(self: *App, edit: *UrlEdit) void {
    const text = std.mem.trim(u16, edit.field.text(), &.{ ' ', '\t' });
    if (text.len > 0) if (self.findSession(edit.pane)) |found| go: {
        const url = Session.typedUrl(self.alloc, text) catch break :go;
        defer self.alloc.free(url);
        // A browser that failed gets another go, there.
        if (found.s.browser()) |b| b.failed = null;
        found.s.navigate(url) catch |err| log.err("navigating failed: {}", .{err});
    };
    self.cancelUrl();
}

/// A key down while a URL bar has the keyboard. Returns false for keys
/// it doesn't take.
fn urlKey(self: *App, field: *TextField, vk: u32) bool {
    switch (vk) {
        win32.VK_RETURN => self.submitUrl(&self.mode.url),
        win32.VK_ESCAPE => self.cancelUrl(),
        else => if (!self.editKey(field, vk, true)) return false,
    }
    self.keyHandled();
    return true;
}

/// Put a field in pane `s`'s title strip to name it in, holding what the
/// strip says now, all selected. Only a pane squish holds takes a name.
fn startName(self: *App, s: *Session) void {
    if (!s.canRename()) return;
    if (self.mode == .name and self.mode.name.pane == s.id) return;
    self.focusPane(s);
    self.closeConfirm();
    self.closePalette();
    self.cancelSearch(false);
    self.mode = .{ .name = .{ .pane = s.id, .field = .{} } };
    const field = &self.mode.name.field;
    field.insert(s.title());
    field.press(.select_all, false, false);
    _ = self.ui.setHover(.none);
    self.resetBlink();
    self.markDirty();
}

/// Close the name's field, the pane's title as it was, and give the
/// keys back to the pane.
fn cancelName(self: *App) void {
    if (self.mode != .name) return;
    self.mode = .terminal;
    self.markDirty();
}

/// Name the pane what its field says, and close it: squish keeps the
/// name, for every window. Emptied, the pane goes by its title again;
/// left as it was, nothing changes, so a title stays the program's.
fn submitName(self: *App) void {
    const edit = switch (self.mode) {
        .name => |*n| n,
        else => return,
    };
    if (self.findSession(edit.pane)) |found| {
        const text = std.mem.trim(u16, edit.field.text(), &.{ ' ', '\t' });
        if (!std.mem.eql(u16, text, found.s.title())) {
            found.s.rename(text) catch |err| log.err("renaming pane {d} failed: {}", .{ edit.pane, err });
        }
    }
    self.cancelName();
}

/// A key down while a pane's name is being typed. Returns false for
/// keys it doesn't take.
fn nameKey(self: *App, field: *TextField, vk: u32) bool {
    switch (vk) {
        win32.VK_RETURN => self.submitName(),
        win32.VK_ESCAPE => self.cancelName(),
        else => if (!self.editKey(field, vk, true)) return false,
    }
    self.keyHandled();
    return true;
}

/// Whether the name being typed is still on screen: its pane is shown.
fn nameShown(self: *App) bool {
    if (self.mode != .name) return true;
    return self.shownPane(.{ .pane = self.mode.name.pane }) != null;
}

/// Whether `pos`, on pane `hit`'s title strip, is on its title's text,
/// where a double click names the pane.
fn onTitleText(self: *App, hit: Id, pos: win32.POINT) bool {
    const n = Ui.find(self.currentTree(), hit.with(.terminal)) orelse return false;
    return PaneStrip.onTitle(self.ui, n, @floatFromInt(pos.x));
}

/// Whether the URL bar being edited is still on screen: its pane is
/// shown in the active tab.
fn urlShown(self: *App) bool {
    if (self.mode != .url) return true;
    const found = self.findSession(self.mode.url.pane) orelse return false;
    return found.tab == self.active and self.activeTab().shows(found.s);
}

/// Open the search card on pane `s`, with the selection as its needle
/// if there's one within a row, or bring an open card's keys back.
fn startSearch(self: *App, s: *Session) void {
    if (s.content != .terminal) return;
    // Copy mode searches its snapshot, with its prompt.
    if (s.inCopyMode()) return self.startPrompt(s, .up);
    if (self.mode == .search and self.mode.search.pane == s.id) {
        self.mode.search.field.press(.select_all, false, false);
        self.resetBlink();
        self.markDirty();
        return;
    }
    self.focusPane(s);
    self.closeConfirm();
    self.closePalette();
    self.mode = .{ .search = .{ .pane = s.id, .field = .{} } };
    // The field starts with the selection (within a row), selected, so
    // typing replaces it.
    var buf: [TextField.max_len]u16 = undefined;
    if (s.selectedRowText(&buf)) |text| {
        self.mode.search.field.insert(text);
        self.mode.search.field.press(.select_all, false, false);
        self.searchChanged();
    }
    self.resetBlink();
    self.markDirty();
}

/// Open the card as copy mode's prompt for a needle: it starts empty,
/// Up brings back the last one, and Enter searches `direction` once and
/// folds the card into its pill, the keys going back to copy mode (n
/// and N), as tmux's prompt does.
fn startPrompt(self: *App, s: *Session, direction: Session.SearchDirection) void {
    if (s.content != .terminal) return;
    self.focusPane(s);
    self.closeConfirm();
    self.closePalette();
    self.mode = .{ .search = .{ .pane = s.id, .field = .{}, .prompt = direction } };
    self.resetBlink();
    self.markDirty();
}

/// Enter in copy mode's prompt: search for the needle, if there's one,
/// and fold the card.
fn runPrompt(self: *App, direction: Session.SearchDirection) void {
    const se = &self.mode.search;
    if (self.findSession(se.pane)) |found| if (se.field.text().len > 0) {
        var buf: [TextField.max_len * 3]u8 = undefined;
        const n = std.unicode.utf16LeToUtf8(&buf, se.field.text()) catch 0;
        found.s.search(direction, buf[0..n]);
        found.s.setSearchNeedle(se.field.text());
    };
    self.cancelSearch(false);
}

/// The needle changed: search the pane for it, unless the card is copy
/// mode's prompt, which searches on Enter.
fn searchChanged(self: *App) void {
    const se = &self.mode.search;
    if (se.prompt != null) return;
    const found = self.findSession(se.pane) orelse return;
    var buf: [TextField.max_len * 3]u8 = undefined;
    const n = std.unicode.utf16LeToUtf8(&buf, se.field.text()) catch 0;
    found.s.search(.up, buf[0..n]);
    found.s.setSearchNeedle(se.field.text());
}

/// A key down while a search card has the keyboard: Enter and
/// shift+Enter step through the matches, Escape closes it. Returns
/// false for keys it doesn't take.
fn searchKey(self: *App, field: *TextField, vk: u32) bool {
    const se = &self.mode.search;
    if (se.prompt) |direction| switch (vk) {
        win32.VK_RETURN => {
            self.runPrompt(direction);
            self.keyHandled();
            return true;
        },
        // The prompt goes; copy mode's marks stay.
        win32.VK_ESCAPE => {
            self.cancelSearch(false);
            self.keyHandled();
            return true;
        },
        win32.VK_UP => {
            const found = self.findSession(se.pane) orelse return false;
            const last = found.s.searchNeedle();
            if (last.len > 0) {
                field.press(.select_all, false, false);
                field.insert(last);
                self.resetBlink();
                self.markDirty();
            }
            self.keyHandled();
            return true;
        },
        else => {},
    };
    switch (vk) {
        win32.VK_RETURN => if (self.findSession(se.pane)) |found| {
            found.s.searchStep(if (self.shell.keyDown(win32.VK_SHIFT)) .previous else .next);
        },
        win32.VK_ESCAPE => self.cancelSearch(true),
        else => {
            if (!self.editKey(field, vk, true)) return false;
            self.searchChanged();
        },
    }
    self.keyHandled();
    return true;
}

/// Whether the search card being typed in is still on screen: its pane
/// is shown in the active tab.
fn searchShown(self: *App) bool {
    if (self.mode != .search) return true;
    const found = self.findSession(self.mode.search.pane) orelse return false;
    return found.tab == self.active and self.activeTab().shows(found.s);
}

/// Close the card, ending the search too if `end`.
fn cancelSearch(self: *App, end: bool) void {
    if (self.mode != .search) return;
    if (end) if (self.findSession(self.mode.search.pane)) |found| found.s.endSearch();
    self.mode = .terminal;
    self.markDirty();
}

/// Edit `field` for an editing key, as Windows edit controls do.
/// `copyable` is false for passwords. Returns false for other keys.
fn editKey(self: *App, field: *TextField, vk: u32, copyable: bool) bool {
    const ctrl = self.shell.keyDown(win32.VK_CONTROL);
    const shift = self.shell.keyDown(win32.VK_SHIFT);
    switch (vk) {
        win32.VK_LEFT => field.press(.left, ctrl, shift),
        win32.VK_RIGHT => field.press(.right, ctrl, shift),
        win32.VK_HOME => field.press(.home, ctrl, shift),
        win32.VK_END => field.press(.end, ctrl, shift),
        win32.VK_BACK => field.press(.backspace, ctrl, false),
        win32.VK_DELETE => if (shift) self.fieldCopy(field, true, copyable) else field.press(.delete, ctrl, false),
        win32.VK_INSERT => if (ctrl) self.fieldCopy(field, false, copyable) else if (shift) self.fieldPaste(field) else return false,
        'A' => if (ctrl) field.press(.select_all, false, false) else return false,
        'C' => if (ctrl) self.fieldCopy(field, false, copyable) else return false,
        'X' => if (ctrl) self.fieldCopy(field, true, copyable) else return false,
        'V' => if (ctrl) self.fieldPaste(field) else return false,
        else => return false,
    }
    return true;
}

/// After a field took a key: drop its text (Enter's CR would reach the
/// session next), and show the change.
fn keyHandled(self: *App) void {
    self.shell.dropPendingChars();
    self.resetBlink();
    self.markDirty();
}

/// Copy `field`'s selection, cutting it if `cut`. A password's isn't
/// copied, or cut.
fn fieldCopy(self: *App, field: *TextField, cut: bool, copyable: bool) void {
    const units = field.selected();
    if (units.len == 0 or !copyable) return;
    const text = std.unicode.utf16LeToUtf8Alloc(self.alloc, units) catch return;
    defer self.alloc.free(text);
    self.shell.clipboardSet(text) catch |err| return log.warn("copy failed: {}", .{err});
    if (cut) field.press(.delete, false, false);
}

/// Paste the clipboard's first line into `field`.
fn fieldPaste(self: *App, field: *TextField) void {
    const text = (self.shell.clipboardGet(self.alloc) catch |err| return log.warn("paste failed: {}", .{err})) orelse return;
    defer self.alloc.free(text);
    var lines = std.mem.splitScalar(u8, std.mem.trim(u8, text, " \t\r\n"), '\n');
    const line = lines.first();
    const units = std.unicode.utf8ToUtf16LeAlloc(self.alloc, line) catch return;
    defer self.alloc.free(units);
    field.insert(units);
}

/// What has the keyboard: the host field, a rename, or the kill dialog
/// if one is open, else the active session's login dialog if it has
/// one, else its terminal.
pub fn keyboard(self: *App) Keyboard {
    switch (self.mode) {
        .connect => |*f| return .{ .connect = f },
        .rename => |*r| return .{ .rename = &r.field },
        .url => |*u| return .{ .url = &u.field },
        .name => |*n| return .{ .name = &n.field },
        .search => |*s| return .{ .search = &s.field },
        .confirm => |*c| return .{ .confirm = &c.dialog },
        .menu => |*m| return .{ .menu = m },
        .palette => |*p| return .{ .palette = p },
        .terminal => {},
    }
    const s = self.focusedSession() orelse return .terminal;
    if (s.login) |l| return .{ .login = l };
    if (s.browser()) |b| if (b.live()) return .{ .browser = s };
    return .terminal;
}

/// The active session's login dialog, while it has the keyboard.
fn activeLogin(self: *App) ?*Login {
    return switch (self.keyboard()) {
        .login => |l| l,
        else => null,
    };
}

/// The dialog over the terminal area, if one is up: the kill dialog, or
/// the active session's login.
fn activeDialog(self: *App) ?*Dialog {
    return switch (self.keyboard()) {
        .confirm => |d| d,
        .login => |l| &l.dialog,
        else => null,
    };
}

/// A key down for the active session's login dialog. Returns false for
/// keys it doesn't take.
fn loginKey(self: *App, login: *Login, vk: u32) bool {
    const d = &login.dialog;
    switch (vk) {
        win32.VK_RETURN => if (d.enterAction()) |action| self.loginAction(action),
        win32.VK_SPACE => if (d.focusedButton()) |b| self.loginAction(b.action) else return false,
        win32.VK_ESCAPE => self.loginAction(d.escapeAction()),
        // Ctrl+Tab still switches sessions.
        win32.VK_TAB => if (self.shell.keyDown(win32.VK_CONTROL))
            return false
        else
            d.cycleFocus(!self.shell.keyDown(win32.VK_SHIFT)),
        else => {
            const field = d.focused() orelse return false;
            if (!self.editKey(field, vk, d.fields[d.focus.field].echo)) return false;
        },
    }
    self.keyHandled();
    return true;
}

/// Act on a login dialog's button for the active session.
fn loginAction(self: *App, action: Dialog.Action) void {
    const s = self.focusedSession() orelse return;
    const login = s.login orelse return;
    const daemon = self.daemon orelse return;
    const e = self.hostEntry(s.hostDest() orelse return) orelse return;
    switch (action) {
        .accept, .skip => {
            var buf: [Dialog.max_fields][]const u16 = undefined;
            const choice: Daemon.Choice = if (action == .accept) .accept else .skip;
            daemon.hostAnswer(e.id, choice, login.answers(&buf)) catch |err| log.warn("answering failed: {}", .{err});
            login.answered();
        },
        .cancel => {
            // A prompt takes it as its answer; while the server works on
            // one, it gives up on logging in.
            daemon.hostAnswer(e.id, .cancel, &.{}) catch {};
            self.closeLogin(s);
        },
        .close => self.closeLogin(s),
    }
    self.updateSpinner();
    self.markDirty();
}

fn closeLogin(self: *App, s: *Session) void {
    const login = s.login orelse return;
    login.destroy();
    s.login = null;
    _ = self.ui.setHover(.none);
    self.updateSpinner();
    self.markDirty();
}

/// Run the spinner's timer while the active session's dialog waits, or a
/// pane is working.
fn updateSpinner(self: *App) void {
    const login: ?*Login = if (self.focusedSession()) |s| s.login else null;
    const waiting = if (login) |l| l.dialog.state == .waiting else self.anyWorking();
    if (waiting == self.spinning) return;
    self.spinning = waiting;
    if (waiting) {
        self.shell.setTimer(.spinner, spinner_ms);
    } else {
        self.shell.killTimer(.spinner);
    }
}

/// A pane reports work in progress, which the sidebar shows turning.
fn anyWorking(self: *App) bool {
    for (self.tabs.items) |t| {
        var it = t.iterator();
        while (it.next()) |s| {
            const summary = s.statusSummary() orelse continue;
            if (summary.state == .working) return true;
        }
    }
    return false;
}

/// The tree of widgets for the app's state now, laid out in the window's
/// frame: built in the arena, which is emptied first, so the last tree
/// is gone. The renderer calls this once a frame; `hitAt` reuses the
/// tree while nothing has changed (`currentTree`).
pub fn view(self: *App) *const Tree {
    // A menu about something that's gone goes too, and a URL bar, and a
    // question a page no longer asks.
    if (!self.menuTargetExists()) self.closeMenu();
    if (!self.urlShown()) self.cancelUrl();
    if (!self.nameShown()) self.cancelName();
    if (!self.searchShown()) self.cancelSearch(false);
    // And a recording of a pane that's gone ends.
    if (self.recording) |r| if (self.findSession(r.session) == null) self.stopRecording();
    // A stage holds its pane while it has its tab's keys: gone, or the
    // focus moved to a pane it hides, the tab is laid out again, and a
    // recording that staged it ends there, at the size it began.
    if (self.stage) |st| {
        const held = if (self.findSession(st.session)) |found| self.tabs.items[found.tab].focus == found.s else false;
        if (!held) {
            if (st.for_recording) {
                self.record_wanted = null;
                self.stopRecording();
            }
            self.unstage();
        }
    }
    self.startWanted();
    if (!self.confirmStillAsks()) {
        self.mode = .terminal;
        _ = self.ui.setHover(.none);
    }
    // The palette lists what's there now.
    if (self.mode == .palette) self.rebuildPalette() catch |err| log.err("listing the palette failed: {}", .{err});
    // The builder reads the placement.
    _ = self.placed();
    _ = self.arena.reset(.retain_capacity);
    self.tree = view_.build(self, self.arena.allocator()) catch |err| tree: {
        log.err("building the view failed: {}", .{err});
        break :tree .{ .root = .{ .kind = .{ .canvas = &.{} } }, .frame = self.frame.* };
    };
    self.ui.layout(&self.tree.?);
    // The sidebar's rows scroll only as far as they go.
    if (Ui.find(&self.tree.?, .window(.sidebar))) |list| self.ui.sidebar_scroll = list.kind.tree.scroll;
    // So do the strip's tabs, which bring the active one into view once.
    if (Ui.find(&self.tree.?, .window(.tab_strip))) |strip| {
        const s = strip.kind.tab_strip;
        self.ui.tab_strip_scroll = s.scroll;
        self.ui.tab_strip_revealed = if (s.active) |a| s.items[a].id.target.tab else null;
    } else self.ui.tab_strip_revealed = null;
    // The preview sits by its row, which layout has just placed.
    self.tree.?.preview = view_.preview(self, self.arena.allocator(), &self.tree.?) catch |err| preview: {
        log.err("building the preview failed: {}", .{err});
        break :preview null;
    };
    self.tree_stale = false;
    self.views +%= 1;
    // The field with the keyboard scrolls to show its caret, from where
    // it was.
    if (self.editingIn(&self.tree.?)) |e| e.field.scroll = self.ui.editScroll(e.inner, e.field, e.mask);
    return &self.tree.?;
}

/// The tree as things are now: the last one built, unless something has
/// changed since (`tree_stale`), when it's built again. So the mouse is
/// never tested against widgets that have moved or gone.
fn currentTree(self: *App) *const Tree {
    if (self.tree == null or self.tree_stale) return self.view();
    return &self.tree.?;
}

/// Where the active tab's panes are, placed anew if anything changed
/// since they were (`placement_stale`). The only way to read `placement`.
pub fn placed(self: *App) *const Placement {
    if (self.placement_stale) {
        self.placement_stale = false;
        self.placement.clear();
        // The preview's goes with it, so it never holds a session that's
        // gone either.
        self.preview_placement.clear();
        self.preview_placed_for = null;
        if (self.active < self.tabs.items.len) self.placeShown() catch |err| log.err("placing floats failed: {}", .{err});
    }
    return &self.placement;
}

/// The hidden tab whose row (or pane's row) the mouse has rested on
/// (`ui.tip`), whose panes are drawn for a preview beside the row. None
/// for a tab that's shown, or while a pane is dragged (the drag's
/// picture takes the renderer's copy).
pub fn previewTab(self: *App) ?*Tab {
    if (self.pane_drag != null) return null;
    // A button on the row (its close) shows its own tooltip instead.
    if (self.ui.tip.part != .body and self.ui.tip.part != .agent) return null;
    const i = switch (self.ui.tip.target) {
        .tab => |key| self.tabIndexOf(.{ .tab = key }) orelse return null,
        .pane => |id| (self.findSession(id) orelse return null).tab,
        else => return null,
    };
    const t = self.tabs.items[i];
    return if (self.isShown(t)) null else t;
}

/// Where `previewTab`'s panes go, in its area, placed anew for another
/// tab or once the placement is stale. The grids are the tab's current
/// ones, which were fit to the same area, so no session is resized.
pub fn previewPlaced(self: *App) ?*const Placement {
    const t = self.previewTab() orelse return null;
    _ = self.placed();
    if (self.preview_placed_for != t) {
        self.preview_placement.clear();
        self.placeTab(t, &self.preview_placement);
        self.preview_placed_for = t;
    }
    return &self.preview_placement;
}

/// Place the tab shown, then the floats over it bottom to top, each
/// under its header; those minimized aren't placed (the sidebar lists
/// them).
fn placeShown(self: *App) Allocator.Error!void {
    const p = &self.placement;
    const host = self.shownHost();
    self.placeTab(host, p);
    var buf: [max_floats]*Tab = undefined;
    const floats = self.floatsOver(host, &buf);
    for (floats) |t| {
        const f = t.float.?;
        if (f.minimized) continue;
        const frame = self.floatFrame(f);
        try p.floats.append(self.alloc, .{
            .tab = t,
            .frame = frame,
            .header = .{ .x = frame.x, .y = frame.y, .w = frame.w, .h = @min(frame.h, self.geometry.title_height) },
            .panes = p.panes.items.len,
            .dividers = p.dividers.items.len,
            .corners = p.corners.items.len,
        });
        self.placeTab(t, p);
    }
}

/// Whether a float over placed pane `p`'s float covers some of its page:
/// its browser, drawn over every float, is hidden then, and a picture of
/// the page stands in. The shown tab's pages are under the floats (the
/// renderer's float chain), so never covered.
pub fn pageCovered(self: *App, p: Placement.Pane) bool {
    if (p.session.content != .browser or p.tab.float == null) return false;
    const floats = self.placed().floats.items;
    // Only those over its own.
    var from: usize = 0;
    for (floats, 0..) |f, k| {
        if (f.tab == p.tab) from = k + 1;
    }
    const r = p.rect;
    for (floats[from..]) |f| {
        const b = f.frame;
        if (b.x < r.right() and r.x < b.right() and b.y < r.bottom() and r.y < b.bottom()) return true;
    }
    return false;
}

/// What's under a client position.
pub fn hitAt(self: *App, pos: win32.POINT) Id {
    return self.ui.hitTest(self.currentTree(), @floatFromInt(pos.x), @floatFromInt(pos.y));
}

/// What the mouse cursor should be at a client position: a text field's
/// I-beam, a divider's, corner's, or dragged pane's sizing arrows, or
/// the shape a pane's program set.
pub fn cursor(self: *App, pos: win32.POINT) Cursor {
    var cursor_: Cursor = .arrow;
    const hit = self.hitAt(pos);
    // A dialog's field, or a workspace's name being edited.
    if (hit.part == .field or hit.part == .search or self.field_drag != null) cursor_ = .ibeam;
    if (self.mode == .connect and hit.eql(.window(.connect))) cursor_ = .ibeam;
    const sizing: ?Cursor = if (self.drag) |d| d.cursor() else switch (hit.target) {
        .divider => |i| if (i < self.placed().dividers.items.len) dividerCursor(self.placed().dividers.items[i]) else null,
        .corner => |i| if (i < self.placed().corners.items.len) .size_all else null,
        else => null,
    };
    if (sizing) |c| cursor_ = c;
    if (self.float_drag) |d| {
        cursor_ = FloatDrag.cursor(d.edges);
    } else if (hit.target == .float and hit.part == .edge) {
        if (self.floatEdges(hit.target, pos)) |e| cursor_ = FloatDrag.cursor(e);
    }
    if (self.sidebar_drag != null or hit.eql(.window(.sidebar_edge))) cursor_ = .size_we;
    if (self.pane_drag) |d| if (d.at != null) {
        cursor_ = .size_all;
    };
    const pane = if (self.mouse_in_terminal) self.focusedSession() else if (hit.part == .terminal) self.shownPane(hit.target) else null;
    if (pane) |s| cursor_ = if (s.browser()) |b|
        (if (b.cursor) |c| .{ .handle = c } else .arrow)
    else
        .{ .shape = s.mouseShape() };
    return cursor_;
}

fn dividerCursor(d: Tab.Divider) Cursor {
    return if (d.axis() == .row) .size_we else .size_ns;
}

/// A client position relative to pane `s`'s terminal. A pane that isn't
/// placed (which the mouse can't be over) takes the position as is.
fn toPane(self: *App, s: *const Session, pos: win32.POINT) win32.POINT {
    const p = self.placed().find(s) orelse return pos;
    return .{ .x = pos.x - @as(i32, @intFromFloat(p.rect.x)), .y = pos.y - @as(i32, @intFromFloat(p.rect.y)) };
}

/// A mouse message for pane `s` at client position `pos`: its terminal's,
/// or its page's.
fn paneMouse(self: *App, s: *Session, msg: u32, wparam: win32.WPARAM, pos: win32.POINT) void {
    const b = s.browser() orelse return s.mouseInput(msg, wparam, self.toPane(s, pos));
    if (!b.live()) return;
    self.web_hover = s.id;
    self.shell.webMouse(s, msg, wparam, pos);
}

/// Tell the page the mouse was last over that it left.
fn leaveWeb(self: *App) void {
    const id = self.web_hover orelse return;
    self.web_hover = null;
    const found = self.findSession(id) orelse return;
    self.shell.webMouse(found.s, win32.WM_MOUSELEAVE, 0, .{ .x = 0, .y = 0 });
}

/// Track what the mouse is over, and time the tooltip of a button it
/// moves onto. Returns true if the hover changed.
fn setHover(self: *App, hit: Id) bool {
    const had_tip = self.ui.tip.target != .none;
    if (!self.ui.setHover(hit)) return false;
    // The keyboard follows the mouse through a menu's entries.
    if (hit.target == .menu and self.mode == .menu) self.mode.menu.focus = hit.target.menu;
    if (hit.target == .palette and self.mode == .palette) self.mode.palette.focus = hit.target.palette;
    self.markDirty();
    self.shell.killTimer(.tip);
    const now = self.shell.tickCount();
    if (had_tip) self.tip_warm_until = now + tip_warm_ms;
    if (!Ui.hasTip(self.currentTree(), self.ui.hover)) return true;
    const delay = self.tipDelay();
    if (now < self.tip_warm_until or delay == 0) {
        _ = self.ui.showTip(self.currentTree());
        return true;
    }
    self.shell.setTimer(.tip, delay);
    return true;
}

/// How long the mouse rests on what it's over before its tip shows: a
/// row's preview comes at the configured delay, a button's tooltip at
/// the system's hover time.
fn tipDelay(self: *App) u32 {
    const node = Ui.find(self.currentTree(), self.ui.hover) orelse return self.shell.hoverTime();
    return switch (node.kind) {
        .row => self.config.@"chrome-preview-delay",
        else => self.shell.hoverTime(),
    };
}

fn hideTip(self: *App) void {
    self.shell.killTimer(.tip);
    if (self.ui.hideTip()) self.markDirty();
}

fn setPressed(self: *App, hit: Id) void {
    if (self.ui.setPressed(hit)) self.markDirty();
}

/// Handle a client area mouse message: a pane gets it if a button went
/// down there (until all are up) or it's over the pane, and the widgets
/// otherwise. Pressing a button over a pane focuses it.
fn mouseInput(self: *App, m: Msg.Mouse) void {
    const msg = m.msg;
    const wparam = m.wparam;
    const pos = m.pos;
    const held = input.heldButton(wparam) != null;
    const press = if (input.mouseButton(msg, wparam)) |b| b[1] else false;

    if (self.drag) |d| {
        self.dragTo(d, pos);
        if (!held) self.endDrag();
        return;
    }
    if (self.pane_drag) |*d| {
        self.paneDragTo(d, pos);
        if (!held) self.endPaneDrag();
        return;
    }
    if (self.float_drag) |d| {
        self.floatDragTo(d, pos);
        if (!held) self.endFloatDrag();
        return;
    }
    if (self.sidebar_drag) |d| {
        self.sidebarDragTo(d, pos);
        if (!held) self.endSidebarDrag();
        return;
    }
    if (self.palette_scroll) |d| {
        self.paletteScrollTo(d, pos);
        if (!held) self.endPaletteScroll();
        return;
    }
    if (self.sidebar_scroll) |d| {
        self.sidebarScrollTo(d, pos);
        if (!held) self.endSidebarScroll();
        return;
    }
    if (self.field_drag) |*d| {
        if (held) self.fieldDragTo(d, pos) else self.endFieldDrag();
        return;
    }
    // What's left of a press whose drag was dropped: its moves, and the
    // release.
    if (self.press_dropped) {
        if (press or !held) self.press_dropped = false;
        if (!press and (held or msg != win32.WM_MOUSEMOVE)) return;
    }

    if (self.mouse_in_terminal) {
        if (self.focusedSession()) |s| self.paneMouse(s, msg, wparam, pos);
        if (!held) {
            self.mouse_in_terminal = false;
            // After the session's handled the release, so a selection
            // ends where the button came up.
            self.shell.releaseMouse();
        }
        return;
    }

    var hit = self.hitAt(pos);
    // What a row shows changes with the mouse over it (its buttons
    // appear), so what's under the mouse may too: look again.
    if (self.setHover(hit)) {
        hit = self.hitAt(pos);
        _ = self.setHover(hit);
    }
    self.trackGrip(hit, pos);
    if (msg == win32.WM_LBUTTONDOWN and hit.target == .pane) {
        if (self.gripNear(pos)) |grip| hit = grip;
    }
    if (press) self.hideTip();
    // A press outside an open menu closes it, and goes no further.
    if (press and self.mode == .menu and hit.target != .menu and !hit.eql(.window(.menu))) return self.closeMenu();
    // So does one outside the palette.
    if (press and self.mode == .palette and hit.target != .palette and !hit.eql(.window(.palette)) and !hit.eql(.window(.field)) and !hit.eql(.window(.scrollbar))) return self.closePalette();
    // Clicking anywhere else closes the host field, and a rename.
    if (press and !hit.eql(.window(.connect))) self.cancelConnect();
    if (press and !(hit.part == .field and hit.target == .workspace)) self.cancelRename();
    if (press and !(hit.part == .field and hit.target == .pane)) self.cancelUrl();
    if (press and hit.part != .name) self.cancelName();
    if (hit.part == .terminal) {
        const pane = self.shownPane(hit.target) orelse return self.leaveWeb();
        if (self.web_hover != null and self.web_hover != pane.id) self.leaveWeb();
        if (press) {
            self.focusPane(pane);
            // Capture the mouse while a button is down, so a drag past
            // the edge still reports and the release comes back to us.
            self.mouse_in_terminal = true;
            self.shell.captureMouse();
            // A browser that failed gets another go.
            if (pane.browser()) |b| if (b.failed != null) {
                self.shell.webRetry(pane);
                self.markDirty();
            };
        }
        self.paneMouse(pane, msg, wparam, pos);
        return;
    }
    self.leaveWeb();

    switch (msg) {
        // A double click is a press too, so a quick second click on a
        // button or row counts.
        win32.WM_LBUTTONDOWN, win32.WM_LBUTTONDBLCLK => {
            if (hit.target == .divider) return self.startDrag(hit.target.divider, pos);
            if (hit.target == .corner) return self.startCornerDrag(hit.target.corner, pos);
            if (hit.eql(.window(.sidebar_edge))) return self.startSidebarDrag(pos);
            if (hit.eql(.window(.scrollbar))) return self.startPaletteScroll(pos);
            if (hit.eql(.window(.sidebar_scrollbar))) return self.startSidebarScroll(pos);
            if (self.fieldPress(hit, m)) return;
            if (hit.target == .float) if (self.tabIndexOf(hit.target)) |i| switch (hit.part) {
                // Double-clicking a float's header takes it down to a chip.
                .title => return if (msg == win32.WM_LBUTTONDBLCLK) self.minimizeFloat(self.tabs.items[i]) else self.startFloatDrag(self.tabs.items[i], FloatDrag.all, pos),
                .edge => if (self.floatEdges(hit.target, pos)) |e| return self.startFloatDrag(self.tabs.items[i], e, pos),
                // Its box between its panes raises it, with the keys.
                .body => self.activate(i),
                else => {},
            };
            if (hit.part == .title) if (self.shownPane(hit.target)) |pane| {
                // Double-clicking a pane's title names it; the rest of
                // its strip zooms it, as its button does. The release
                // may then land on the zoomed pane's cells; squish
                // ignores a release without a press.
                if (msg == win32.WM_LBUTTONDBLCLK) return if (self.onTitleText(hit, pos)) self.startName(pane) else self.zoomFromTitle(pane);
                return self.startPaneDrag(pane, pos);
            };
            self.setPressed(hit);
            self.shell.captureMouse();
            // Rows switch on press, as tabs do.
            if (hit.part == .body) switch (hit.target) {
                .tab => if (self.tabIndexOf(hit.target)) |i| self.activate(i),
                .pane => self.showPane(hit.target),
                else => {},
            };
            if (hit.part == .agent) self.showAgent(hit.target);
        },
        win32.WM_LBUTTONUP => {
            const pressed = self.ui.pressed;
            self.setPressed(.none);
            self.shell.releaseMouse();
            if (pressed.eql(hit)) self.widgetClick(hit);
        },
        // A tab's row, or its close button.
        win32.WM_MBUTTONDOWN, win32.WM_MBUTTONDBLCLK => self.middle_pressed = if (hit.target == .tab and (hit.part == .body or hit.part == .close)) hit.target else null,
        win32.WM_MBUTTONUP => {
            const pressed = self.middle_pressed orelse return;
            self.middle_pressed = null;
            if (!hit.on(pressed) or (hit.part != .body and hit.part != .close)) return;
            if (self.tabIndexOf(pressed)) |i| self.closeTab(i);
        },
        else => {},
    }
}

/// A wheel turned at a client position: the pane under it, or the one
/// with the mouse, scrolls.
fn wheelInput(self: *App, m: Msg.Mouse) void {
    // What's under the wheel, once: the pane with the mouse needs no
    // looking up.
    const hit: Id = if (self.mode == .palette or !self.mouse_in_terminal) self.hitAt(m.pos) else .none;
    // Over the palette, its list scrolls.
    if (self.mode == .palette and m.msg == win32.WM_MOUSEWHEEL) {
        if (hit.target == .palette or hit.eql(.window(.palette)) or hit.eql(.window(.field))) {
            const p = &self.mode.palette;
            const delta: i16 = @bitCast(@as(u16, @truncate(m.wparam >> 16)));
            // Three rows a notch; a finer wheel's fraction of one, a row.
            const notches: isize = @divTrunc(@as(isize, delta), 120);
            const rows: isize = if (notches != 0) -notches * 3 else if (delta > 0) -1 else 1;
            p.scrollBy(rows, PaletteView.visibleRows(self.ui, self.frame, p));
            self.markDirty();
            return;
        }
    }
    // Over the title bar's tabs, they scroll sideways: a wheel's notch
    // (up is left), or a tilt's (right is right).
    if (!self.mouse_in_terminal and (m.msg == win32.WM_MOUSEWHEEL or m.msg == win32.WM_MOUSEHWHEEL)) if (self.tabStrip()) |strip| {
        if (hit.eql(.window(.tab_strip)) or (hit.target != .none and Ui.findIn(strip, hit) != null)) {
            const delta: f32 = @floatFromInt(@as(i16, @bitCast(@as(u16, @truncate(m.wparam >> 16)))));
            const notches = if (m.msg == win32.WM_MOUSEHWHEEL) delta / 120 else -delta / 120;
            const scroll = TabStrip.scrolledBy(strip, notches * self.ui.px(TabStrip.min_tab_w));
            if (scroll != self.ui.tab_strip_scroll) {
                self.ui.tab_strip_scroll = scroll;
                self.markDirty();
            }
            return;
        }
    };
    // Over the sidebar's rows (not a menu over them), they scroll.
    if (!self.mouse_in_terminal and m.msg == win32.WM_MOUSEWHEEL) if (self.sidebarList()) |list| {
        // (Rows' icons have no id: a miss elsewhere isn't one of them.)
        if (hit.eql(.window(.sidebar_scrollbar)) or (hit.target != .none and Ui.findIn(list, hit) != null)) {
            const delta: i16 = @bitCast(@as(u16, @truncate(m.wparam >> 16)));
            // Three rows a notch; a finer wheel, its fraction of that.
            self.scrollSidebarBy(-@as(f32, @floatFromInt(delta)) / 120 * self.ui.px(TreeList.wheel_notch));
            return;
        }
    };
    const pane = if (self.mouse_in_terminal) (self.focusedSession() orelse return) else pane: {
        if (hit.part != .terminal) return;
        break :pane self.shownPane(hit.target) orelse return;
    };
    // A page zooms itself on ctrl+wheel.
    if (pane.browser()) |b| {
        if (b.live()) self.shell.webMouse(pane, m.msg, m.wparam, m.pos);
        return;
    }
    if (self.wheelBinding(m, pane)) return;
    pane.mouseWheel(m.msg, m.wparam, self.toPane(pane, m.pos));
}

/// Run the binding of the wheel with the modifiers held, if it has one,
/// for terminal pane `pane` under the pointer, without moving the focus:
/// once per whole notch, so a finer wheel (a touchpad's pinch) builds up
/// its turns first. Returns false if the wheel goes on to the pane.
fn wheelBinding(self: *App, m: Msg.Mouse, pane: *Session) bool {
    const delta: i16 = @bitCast(@as(u16, @truncate(m.wparam >> 16)));
    if (delta == 0) return false;
    const wheel = binding.Wheel.fromMsg(m.msg, delta);
    // MK_ flags carry no alt or the Windows key.
    const held = self.shell.mods();
    const mods: input.Mods = .{
        .shift = m.wparam & win32.MK_SHIFT != 0,
        .ctrl = m.wparam & win32.MK_CONTROL != 0,
        .alt = held.alt,
        .super = held.super,
    };
    const b = self.keymap.find(@backingInt(wheel), mods) orelse return false;
    const axis: usize = @intFromBool(m.msg == win32.WM_MOUSEHWHEEL);
    // Turns with other modifiers don't add up with these.
    if (self.wheel_mods.int() != mods.keys().int()) self.wheel_rest = .{ 0, 0 };
    self.wheel_mods = mods.keys();
    const rest = &self.wheel_rest[axis];
    rest.* += delta;
    const notches = @divTrunc(rest.*, win32.WHEEL_DELTA);
    rest.* -= notches * win32.WHEEL_DELTA;
    for (0..@abs(notches)) |_| {
        if (!self.runActionOn(b.action, pane) and b.performable) return false;
    }
    return true;
}

/// Act on a click that went down and up on the widget `hit` names.
fn widgetClick(self: *App, hit: Id) void {
    switch (hit.part) {
        .toggle_sidebar => {
            self.ui.toggleSidebar();
            self.shell.relayout();
        },
        .dismiss => self.dismissNotice(),
        // A section's header makes a workspace on its daemon (connecting
        // a host first); a workspace's row, a tab in it. With no daemon
        // listing workspaces, Local's connects to one, which shows some.
        // The tab strip's, a tab where the active one is, as the key.
        .new_tab => switch (hit.target) {
            .window => self.newSession(),
            .local => if (self.localDaemon()) |conn| self.newWorkspace(conn),
            .host => |h| self.openOnHost(h) catch |err| log.err("new session failed: {}", .{err}),
            .workspace => |key| self.newTabInWorkspace(key),
            else => {},
        },
        .forget => switch (hit.target) {
            .host => |h| self.forgetHost(h),
            else => {},
        },
        .upgrade => switch (hit.target) {
            .local => self.askUpgrade(null),
            .host => |h| if (self.hostEntry(self.hosts.items.items[h])) |e| self.askUpgrade(e.id),
            else => {},
        },
        .disconnect => switch (hit.target) {
            .host => |h| self.disconnectHost(h),
            else => {},
        },
        .body => switch (hit.target) {
            .menu => |i| self.chooseItem(i),
            .palette => |i| self.choosePalette(i),
            else => if (self.workspaceOf(hit.target)) |ws| self.workspaceClicked(ws),
        },
        .show => if (self.workspaceOf(hit.target)) |ws| self.showWorkspace(ws.key),
        .hide => if (self.workspaceOf(hit.target)) |ws| self.hideWorkspace(ws.key),
        .kill => if (self.workspaceOf(hit.target)) |ws| self.askKillWorkspace(ws.key),
        .rename => if (self.workspaceOf(hit.target)) |ws| self.startRename(ws.key),
        .connect => self.startConnect(),
        .button => if (hit.target == .dialog) {
            const i = hit.target.dialog;
            const d = self.activeDialog() orelse return;
            var buf: [Dialog.max_buttons]Dialog.Button = undefined;
            const buttons = d.buttons(&buf);
            if (i >= buttons.len or buttons[i].disabled) return;
            if (self.mode == .confirm) self.confirmAction(buttons[i].action) else self.loginAction(buttons[i].action);
        },
        .field => switch (hit.target) {
            .dialog => |i| {
                const d = self.activeDialog() orelse return;
                d.focus = .{ .field = i };
                self.resetBlink();
                self.markDirty();
            },
            .pane => if (self.shownPane(hit.target)) |s| self.startUrl(s),
            else => {},
        },
        .search => if (self.shownPane(hit.target)) |s| self.startSearch(s),
        .search_prev, .search_next => if (self.shownPane(hit.target)) |s| {
            // The search runs up (searchChanged): the up chevron is next.
            s.searchStep(if (hit.part == .search_prev) .next else .previous);
        },
        .search_close => if (self.shownPane(hit.target)) |s| {
            if (self.mode == .search and self.mode.search.pane == s.id) {
                self.cancelSearch(true);
            } else {
                s.endSearch();
                self.markDirty();
            }
        },
        .close => if (self.tabIndexOf(hit.target)) |i| self.closeTab(i),
        .minimize => if (self.tabIndexOf(hit.target)) |i| self.minimizeFloat(self.tabs.items[i]),
        .chip => if (self.tabIndexOf(hit.target)) |i| self.restoreFloat(self.tabs.items[i]),
        .dock => switch (hit.target) {
            .float => if (self.tabIndexOf(hit.target)) |i| self.dockFloat(self.tabs.items[i]),
            .pane => if (self.findSession(hit.target.pane)) |found| self.dockFloat(self.tabs.items[found.tab]),
            else => {},
        },
        .float => switch (hit.target) {
            .tab => if (self.tabIndexOf(hit.target)) |i| self.floatTabOver(self.tabs.items[i]),
            .pane => if (self.findSession(hit.target.pane)) |found| self.floatPane(found.s),
            else => {},
        },
        .fold => if (self.tabIndexOf(hit.target)) |i| {
            const t = self.tabs.items[i];
            t.folded = !t.folded;
            _ = self.ui.setHover(.none);
            self.markDirty();
        },
        .split_right => if (self.shownPane(hit.target)) |s| self.splitPane(s, .right),
        .split_down => if (self.shownPane(hit.target)) |s| self.splitPane(s, .down),
        .open_browser => if (self.shownPane(hit.target)) |s| self.openBrowser(s),
        .zoom => if (self.shownPane(hit.target)) |s| self.toggleZoom(s),
        .back => if (self.shownPane(hit.target)) |s| self.shell.webGo(s, .back),
        .forward => if (self.shownPane(hit.target)) |s| self.shell.webGo(s, .forward),
        .reload => if (self.shownPane(hit.target)) |s| if (s.browser()) |b| {
            self.shell.webGo(s, if (b.loading) .stop else .reload);
        },
        else => {},
    }
}

/// A key went down or up: whatever has the keyboard takes it, then the
/// key bindings, then the focused pane's terminal. Alt+F4 is left to
/// Windows (`.default`).
fn keyInput(self: *App, k: Msg.Key) Result {
    const msg = k.msg;
    const wparam = k.wparam;
    const lparam = k.lparam;
    const down = msg == win32.WM_KEYDOWN or msg == win32.WM_SYSKEYDOWN;
    if (down) self.hideTip();
    // Escape drops a pane being dragged where it was.
    if (msg == win32.WM_KEYDOWN and wparam == win32.VK_ESCAPE and self.pane_drag != null) {
        self.cancelDrag();
        return .handled;
    }
    switch (self.keyboard()) {
        // A key the page's browser let through to the window: the
        // pane's stand-in takes it as a terminal's would.
        .terminal, .browser => {},
        inline else => |owner, tag| {
            const vk: u32 = @truncate(wparam);
            const taken = down and switch (tag) {
                .connect => self.connectKey(owner, vk),
                .rename => self.renameKey(owner, vk),
                .url => self.urlKey(owner, vk),
                .name => self.nameKey(owner, vk),
                .search => self.searchKey(owner, vk),
                .confirm => self.confirmKey(owner, vk),
                .menu => self.menuKey(owner, vk),
                .palette => self.paletteKey(owner, vk),
                .login => self.loginKey(owner, vk),
                .terminal, .browser => unreachable,
            };
            if (taken) {
                // Its release is kept from the terminal too, which has
                // the keys by then if the key closed the owner (Escape
                // on the palette): a release carries the key's character.
                self.bound_key = vk;
                return .handled;
            }
            if (self.keyBinding(k)) return .handled;
            // Keep alt+F4; the session gets nothing.
            if (msg == win32.WM_SYSKEYDOWN and wparam == win32.VK_F4) return .default;
            return .handled;
        },
    }
    if (self.keyBinding(k)) return .handled;
    // Nothing shown: the keys have nowhere to go but alt+F4.
    if (!self.hasTabs()) {
        if (msg == win32.WM_SYSKEYDOWN and wparam == win32.VK_F4) return .default;
        return .handled;
    }
    if (self.activeSession().ended) {
        if (down and !input.isModifier(wparam, lparam)) {
            // Drop the key's text, which would otherwise go to the
            // session shown next.
            self.shell.dropPendingChars();
            self.closePane(self.active, self.activeSession());
        }
        return .handled;
    }
    // The Menu key opens the focused pane's menu; shift+F10 is the
    // program's.
    if (down and wparam == win32.VK_APPS) {
        self.menuForFocused();
        return .handled;
    }
    switch (wparam) {
        // The text arrives as WM_CHAR.
        win32.VK_PACKET, win32.VK_PROCESSKEY => {},
        // Keep alt+F4.
        win32.VK_F4 => if (msg == win32.WM_SYSKEYDOWN and self.shell.keyDown(win32.VK_MENU)) {
            return .default;
        } else self.activeSession().keyInput(msg, wparam, lparam),
        else => self.activeSession().keyInput(msg, wparam, lparam),
    }
    // Not passing WM_SYSKEYUP on also keeps a lone alt from entering menu
    // mode.
    return .handled;
}

/// A UTF-16 unit of text: into the field with the keyboard, if one has
/// it, else the focused pane. A dialog without a field swallows it.
fn charInput(self: *App, unit: u16, sys: bool) void {
    switch (self.keyboard()) {
        .terminal, .browser => if (self.focusedSession()) |s| s.charInput(unit),
        else => |owner| if (!sys) if (owner.field()) |f| {
            f.insert(&.{unit});
            if (self.mode == .search) self.searchChanged();
            self.resetBlink();
            self.markDirty();
        },
    }
}

/// Set the window text, which the taskbar shows: the active session's
/// title, or the app's with nothing shown.
fn showTitle(self: *App) void {
    var text: [Session.max_title_len + 1]u16 = undefined;
    const title: []const u16 = if (self.focusedSession()) |s| s.title() else app_name;
    const len = @min(title.len, Session.max_title_len);
    @memcpy(text[0..len], title[0..len]);
    text[len] = 0;
    self.shell.setTitle(text[0..len :0]);
}

/// Fit tab `t`'s panes to the terminal area, whether it's shown or not:
/// a tab's panes keep their sizes in squish while it's out of sight. The
/// active tab's are placed again before they're drawn (`placed`), as
/// anything that changes them makes the placement stale.
fn layoutTab(self: *App, t: *Tab) void {
    self.fitTab(t);
    self.placement_stale = true;
    self.sweepFonts();
}

fn fitTab(self: *App, t: *Tab) void {
    var scratch: Placement = .{};
    defer scratch.deinit(self.alloc);
    self.placeTab(t, &scratch);
}

/// Place tab `t`'s panes in its area (`tabArea`), adding to `into`, and fit
/// their grids to them, each at its own font size. Each pane's terminal
/// is under its title strip, padded by the geometry's padding (but for
/// the chrome's inset at the top, which the strip stands in for), and
/// the grid is anchored at the top left of what's left, with the part
/// of a cell that doesn't fit all at the right and bottom, so a resize
/// never moves the text that stays.
fn placeTab(self: *App, t: *Tab, into: *Placement) void {
    const g = &self.geometry;
    const first = into.panes.items.len;
    // A staged pane is all of its tab that's placed, at its own size.
    const placing = if (self.stagedIn(t)) |s|
        into.panes.append(self.alloc, .{ .session = s, .tab = t, .frame = self.stageFrame(t, self.stage.?) })
    else
        t.placeInto(self.alloc, into, self.tabArea(t), g.gap, g.grip);
    placing catch |err| {
        log.err("laying out panes failed: {}", .{err});
        into.panes.shrinkRetainingCapacity(first);
    };
    var pad = g.padding;
    pad.top -|= g.inset;
    for (into.panes.items[first..]) |*p| {
        // A browser's page is under its address row too.
        const chrome = if (p.session.content == .browser) g.title_height + g.bar_height else g.title_height;
        p.rect = Placement.under(p.frame, chrome);
        p.size_pt = self.paneFontSize(p.session);
        const m = self.shell.cellFor(p.size_pt);
        p.cell = m;
        const w = @as(u32, @intFromFloat(p.rect.w)) -| pad.left -| pad.right;
        const h = @as(u32, @intFromFloat(p.rect.h)) -| pad.top -| pad.bottom;
        p.cols = @intCast(std.math.clamp(w / m.width, 1, std.math.maxInt(u16)));
        p.rows = @intCast(std.math.clamp(h / m.height, 1, std.math.maxInt(u16)));
        p.pad = .{
            .left = pad.left,
            .right = pad.right + (w -| @as(u32, p.cols) * m.width),
            .top = pad.top,
            .bottom = pad.bottom + (h -| @as(u32, p.rows) * m.height),
        };
        p.session.resize(p.*);
    }
}

/// The size pane `s` is drawn at: the window's, plus its own delta for
/// a terminal. Clamped as the window's is, without writing back, so a
/// pane at the floor grows back by the steps it shrank.
fn paneFontSize(self: *const App, s: *const Session) f32 {
    // Staged, its preset's.
    if (self.stage) |st| if (st.session == s.id) return self.stageFont(st);
    const window = self.shell.fontSize();
    if (s.content != .terminal or s.font_delta == 0) return window;
    return std.math.clamp(window + s.font_delta, 1, 255);
}

/// Tell the window the font sizes panes are drawn at, in every tab, so
/// the grids for sizes no pane is at any more go.
fn sweepFonts(self: *const App) void {
    var buf: [32]f32 = undefined;
    var n: usize = 0;
    for (self.tabs.items) |t| {
        var it = t.iterator();
        while (it.next()) |s| {
            const size = self.paneFontSize(s);
            if (std.mem.indexOfScalar(f32, buf[0..n], size) != null) continue;
            // So many sizes at once: keep every grid until fewer.
            if (n == buf.len) return;
            buf[n] = size;
            n += 1;
        }
    }
    self.shell.keepFonts(buf[0..n]);
}

/// The terminal area moved or changed size (or the cells did): fit every
/// pane's grid to it, and tell the daemons. The window draws after.
pub fn layout(self: *App, geometry: Geometry) void {
    self.geometry = geometry;
    // The tree is built for the frame; the window draws after. A menu's
    // anchor moved with everything else.
    self.markDirty();
    self.closeMenu();
    self.quiet_until = self.shell.tickCount() + resize_quiet_ms;
    for (self.tabs.items) |t| self.fitTab(t);
    self.placement_stale = true;
    self.sweepFonts();
    if (self.daemon) |conn| conn.resizeWorkspaces(self.daemonArea());
    for (self.remotes.items) |remote| if (remote.conn.attachState() == .attached) remote.conn.resizeWorkspaces(self.daemonArea());
}

/// A shell that does nothing and answers with constants, for an app
/// with no window.
pub const TestShell = struct {
    /// What `setTimer` and `killTimer` were last told, per timer.
    timers: std.EnumArray(Timer, ?u32) = .initFill(null),
    captured: bool = false,
    ticks: u64 = 1000,
    closed: bool = false,
    /// What `setFullscreen` was last told.
    fullscreen: bool = false,
    /// The window text last set, and how many times it was.
    title_buf: [64]u16 = undefined,
    title_len: usize = 0,
    titles: u32 = 0,
    /// The modifiers held, as `mods` reports them.
    held: input.Mods = .{},
    font_size: f32 = 12,
    /// The sizes last told `keepFonts`.
    kept_buf: [8]f32 = undefined,
    kept_len: usize = 0,
    /// The last answer to a page's permission question.
    answer: ?Web.Answer = null,
    stats_shown: bool = false,
    /// What the sidebar shows for the frame stats.
    stats_text: []const u16 = &.{},
    /// What `startRecording`'s recordings encode into; with none, it
    /// fails. How many files `clipboardSetFile` was given.
    record_stub: ?Recorder.Stub = null,
    record_limit: u32 = 0,
    files: u32 = 0,

    fn captureMouse(ctx: *anyopaque) void {
        self_(ctx).captured = true;
    }
    fn releaseMouse(ctx: *anyopaque) void {
        self_(ctx).captured = false;
    }
    fn setTimer(ctx: *anyopaque, timer: Timer, ms: u32) void {
        self_(ctx).timers.set(timer, ms);
    }
    fn killTimer(ctx: *anyopaque, timer: Timer) void {
        self_(ctx).timers.set(timer, null);
    }
    fn postClose(ctx: *anyopaque) void {
        self_(ctx).closed = true;
    }
    fn setTitle(ctx: *anyopaque, text: [:0]const u16) void {
        const self = self_(ctx);
        self.title_len = @min(text.len, self.title_buf.len);
        @memcpy(self.title_buf[0..self.title_len], text[0..self.title_len]);
        self.titles += 1;
    }
    fn caption(_: *anyopaque, _: Id.Part) void {}
    fn maximized(_: *anyopaque) bool {
        return false;
    }
    fn setFullscreen(ctx: *anyopaque, on: bool) void {
        self_(ctx).fullscreen = on;
    }
    fn tickCount(ctx: *anyopaque) u64 {
        return self_(ctx).ticks;
    }
    /// The modifiers are `held`; no other key is ever down.
    fn keyDown(ctx: *anyopaque, vk: i32) bool {
        const h = self_(ctx).held;
        return switch (vk) {
            win32.VK_CONTROL => h.ctrl,
            win32.VK_SHIFT => h.shift,
            win32.VK_MENU => h.alt,
            else => false,
        };
    }
    fn mods(ctx: *anyopaque) input.Mods {
        return self_(ctx).held;
    }
    fn dragThreshold(_: *anyopaque) [2]i32 {
        return .{ 4, 4 };
    }
    fn hoverTime(_: *anyopaque) u32 {
        return 400;
    }
    fn doubleClick(_: *anyopaque) DoubleClick {
        return .{ .ms = 500, .size = .{ 4, 4 } };
    }
    fn caretBlinkTime(_: *anyopaque) ?u32 {
        return 500;
    }
    fn dropPendingChars(_: *anyopaque) void {}
    fn clipboardHasText(_: *anyopaque) bool {
        return false;
    }
    fn clipboardGet(_: *anyopaque, _: Allocator) anyerror!?[]u8 {
        return null;
    }
    fn clipboardSet(_: *anyopaque, _: []const u8) anyerror!void {}
    fn clipboardSetFile(ctx: *anyopaque, _: [:0]const u16) anyerror!void {
        self_(ctx).files += 1;
    }
    /// A recording with no file or thread, into `record_stub`: the test
    /// runs it (`Recorder.run`) once it's stopped.
    fn startRecording(ctx: *anyopaque, s: *Session, format: binding.RecordFormat) ?*Recorder {
        const self = self_(ctx);
        return Recorder.create(.{
            .alloc = std.testing.allocator,
            .format = format,
            .session = s.id,
            .width = 2,
            .height = 2,
            .background = .{ 0, 0, 0, 255 },
            .opts = .{ .limit_ms = self.record_limit },
            .now = 0,
            .freq = 1000,
            .stub = if (self.record_stub) |*stub| stub else return null,
            .thread = false,
        }) catch null;
    }
    fn finishRecording(_: *anyopaque, r: *Recorder) void {
        r.stop(r.last_capture orelse 0);
    }
    fn frameInterval(_: *anyopaque) u32 {
        return 0;
    }
    fn fontSize(ctx: *anyopaque) f32 {
        return self_(ctx).font_size;
    }
    fn setFontSize(ctx: *anyopaque, size: f32) void {
        self_(ctx).font_size = size;
    }
    /// Cells that grow with the size, so tests see sizes differ.
    fn cellFor(_: *anyopaque, size_pt: f32) Session.CellSize {
        return .{ .width = @intFromFloat(@round(size_pt * 0.75)), .height = @intFromFloat(@round(size_pt * 1.5)) };
    }
    fn keepFonts(ctx: *anyopaque, sizes: []const f32) void {
        const self = self_(ctx);
        self.kept_len = @min(sizes.len, self.kept_buf.len);
        @memcpy(self.kept_buf[0..self.kept_len], sizes[0..self.kept_len]);
    }
    fn relayout(_: *anyopaque) void {}
    fn stats(ctx: *anyopaque) []const u16 {
        return self_(ctx).stats_text;
    }
    fn statsShown(ctx: *anyopaque) bool {
        return self_(ctx).stats_shown;
    }
    fn toggleStats(ctx: *anyopaque) void {
        self_(ctx).stats_shown = !self_(ctx).stats_shown;
    }
    fn webMouse(_: *anyopaque, _: *Session, _: u32, _: win32.WPARAM, _: win32.POINT) void {}
    fn webGo(_: *anyopaque, _: *Session, _: Nav) void {}
    fn webFollow(_: *anyopaque, _: *Session) void {}
    fn webHost(_: *anyopaque, _: u32) void {}
    fn webRetry(_: *anyopaque, s: *Session) void {
        if (s.browser()) |b| b.failed = null;
    }
    fn webCapture(_: *anyopaque, _: *Session, _: bool) void {}
    fn reloadConfig(_: *anyopaque, _: []const u8) void {}
    fn webAnswer(ctx: *anyopaque, _: *Session, answer: Web.Answer) void {
        self_(ctx).answer = answer;
    }

    fn self_(ctx: *anyopaque) *TestShell {
        return @ptrCast(@alignCast(ctx));
    }

    const vtable: Shell.VTable = .{
        .captureMouse = captureMouse,
        .releaseMouse = releaseMouse,
        .setTimer = setTimer,
        .killTimer = killTimer,
        .postClose = postClose,
        .setTitle = setTitle,
        .caption = caption,
        .maximized = maximized,
        .setFullscreen = setFullscreen,
        .tickCount = tickCount,
        .keyDown = keyDown,
        .mods = mods,
        .dragThreshold = dragThreshold,
        .hoverTime = hoverTime,
        .doubleClick = doubleClick,
        .caretBlinkTime = caretBlinkTime,
        .dropPendingChars = dropPendingChars,
        .clipboardHasText = clipboardHasText,
        .clipboardGet = clipboardGet,
        .clipboardSet = clipboardSet,
        .clipboardSetFile = clipboardSetFile,
        .startRecording = startRecording,
        .finishRecording = finishRecording,
        .frameInterval = frameInterval,
        .fontSize = fontSize,
        .setFontSize = setFontSize,
        .cellFor = cellFor,
        .keepFonts = keepFonts,
        .relayout = relayout,
        .stats = stats,
        .statsShown = statsShown,
        .toggleStats = toggleStats,
        .webMouse = webMouse,
        .webGo = webGo,
        .webFollow = webFollow,
        .webHost = webHost,
        .webRetry = webRetry,
        .webCapture = webCapture,
        .webAnswer = webAnswer,
        .reloadConfig = reloadConfig,
    };

    fn shell(self: *TestShell) Shell {
        return .{ .ctx = self, .vt = &vtable };
    }

    fn title(self: *const TestShell) []const u16 {
        return self.title_buf[0..self.title_len];
    }
};

/// An app with no window, daemon, or tabs, on `shell`.
pub const TestApp = struct {
    config: Config = .init(std.testing.allocator),
    hosts: Hosts,
    shown: Shown,
    ui: Ui,
    frame: Ui.Frame,
    /// Stands in for the local daemon as the connection the tests'
    /// workspaces are listed on (`workspace`); its calls fail quietly.
    daemon: Daemon = undefined,
    app: App = undefined,

    pub fn init(self: *TestApp, shell: *TestShell) !void {
        const alloc = std.testing.allocator;
        self.hosts = try Hosts.load(alloc, undefined, null);
        self.shown = try Shown.load(alloc, undefined, null);
        self.daemon = Daemon.unconnected(alloc);
        self.ui = .{ .scale = 1, .fonts = .none, .theme = .init(self.config.background, self.config.foreground) };
        self.frame = self.ui.frame(1000, 600);
        self.app = try App.init(.{
            .alloc = alloc,
            .config = &self.config,
            .local_command = &.{},
            .hosts = &self.hosts,
            .shown = &self.shown,
            .ui = &self.ui,
            .frame = &self.frame,
            .shell = shell.shell(),
            // Never posted to or set: there's no daemon or session.
            .hwnd = undefined,
            .output_event = undefined,
        });
    }

    pub fn deinit(self: *TestApp) void {
        self.app.deinit();
        self.shown.deinit();
        self.hosts.deinit();
        self.config.deinit();
    }

    /// List workspace `id` of the test daemon's, as it would describe it.
    /// Returns its key.
    pub fn workspace(self: *TestApp, id: u32, name: []const u16, tabs: usize, viewers: usize, shown: bool) !u32 {
        const alloc = std.testing.allocator;
        const owned = try alloc.dupe(u16, name);
        errdefer alloc.free(owned);
        const key = self.app.nextWorkspaceKey();
        try self.app.workspaces.append(alloc, .{ .key = key, .conn = &self.daemon, .id = id, .name = owned, .tabs = tabs, .viewers = viewers, .shown = shown });
        return key;
    }

    /// A tab of two terminal panes side by side, with no daemon behind
    /// them, laid out and shown; the second has the focus.
    pub fn twoPanes(self: *TestApp) ![2]*Session {
        const alloc = std.testing.allocator;
        const app = &self.app;
        const a = try app.createSession(.{ .failed = .{ .title = L("a"), .why = "test" } }, .{ .cols = 80, .rows = 24 });
        errdefer a.destroy();
        const b = try app.createSession(.{ .failed = .{ .title = L("b"), .why = "test" } }, .{ .cols = 80, .rows = 24 });
        errdefer b.destroy();
        const children = try alloc.alloc(Tab.Child, 2);
        children[0] = .{ .share = 1, .node = .{ .pane = a } };
        children[1] = .{ .share = 1, .node = .{ .pane = b } };
        const t = Tab.create(alloc, app.nextTabKey(), null, 0, .none, .{ .split = .{ .axis = .row, .children = children } }, b) catch |err| {
            alloc.free(children);
            return err;
        };
        errdefer t.destroy(alloc);
        try app.tabs.append(alloc, t);
        self.relayout();
        _ = app.view();
        return .{ a, b };
    }

    /// Lay the app out in the frame, as the window does on a change.
    pub fn relayout(self: *TestApp) void {
        self.app.layout(.{
            .terminal = .{ .width = @intFromFloat(self.frame.terminal.w), .height = @intFromFloat(self.frame.terminal.h) },
            .pane_area = self.ui.paneArea(&self.frame),
            .gap = self.ui.paneGap(),
            .grip = self.ui.paneGrip(),
            .title_height = self.ui.paneTitleHeight(),
            .cell = TestShell.cellFor(undefined, self.app.shell.fontSize()),
        });
    }
};

test "the connect field opens on its button, takes text, and closes on Escape" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;

    try std.testing.expectEqual(Keyboard.terminal, app.keyboard());
    try std.testing.expectEqual(Result.handled, app.update(.{ .click = .window(.connect) }));
    try std.testing.expect(app.mode == .connect);
    try std.testing.expect(app.dirty);
    app.dirty = false;

    _ = app.update(.{ .char = .{ .unit = 'h', .sys = false } });
    _ = app.update(.{ .char = .{ .unit = 'i', .sys = false } });
    try std.testing.expectEqualSlices(u16, L("hi"), app.keyboard().field().?.text());
    try std.testing.expect(app.dirty);
    // The view shows the field.
    try std.testing.expect(Ui.find(app.view(), .window(.connect)).?.kind == .text_field);

    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_ESCAPE, .lparam = 0 } }));
    try std.testing.expect(app.mode == .terminal);
    try std.testing.expectEqual(Keyboard.terminal, app.keyboard());
    try std.testing.expect(Ui.find(app.view(), .window(.connect)).?.kind == .button);
    // Its release goes nowhere, and alt+F4 is still Windows'.
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYUP, .wparam = win32.VK_ESCAPE, .lparam = 0 } }));
    try std.testing.expectEqual(Result.default, app.update(.{ .key = .{ .msg = win32.WM_SYSKEYDOWN, .wparam = win32.VK_F4, .lparam = 0 } }));
}

test "clicks in a field: one drops the selection, shift extends it, two select a word, three everything" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;

    _ = app.update(.{ .click = .window(.connect) });
    for (L("alde@host")) |u| _ = app.update(.{ .char = .{ .unit = u, .sys = false } });
    const field = &app.mode.connect;
    // Without fonts every x is the text's start.
    const r = Ui.find(app.view(), .window(.connect)).?.rect;
    const pos: win32.POINT = .{ .x = @intFromFloat(r.x + 20), .y = @intFromFloat(r.y + r.h / 2) };
    try std.testing.expectEqual(Cursor.ibeam, app.cursor(pos));
    const Click = struct {
        fn send(a: *App, msg: u32, wparam: win32.WPARAM, at: win32.POINT) void {
            _ = a.update(.{ .mouse = .{ .msg = msg, .wparam = wparam, .pos = at } });
        }
    };

    field.press(.select_all, false, false);
    Click.send(app, win32.WM_LBUTTONDOWN, win32.MK_LBUTTON, pos);
    try std.testing.expectEqual(TextField.Range{ .start = 0, .end = 0 }, field.selection());
    try std.testing.expect(app.field_drag != null);
    Click.send(app, win32.WM_LBUTTONUP, 0, pos);
    try std.testing.expect(app.field_drag == null);
    try std.testing.expect(app.mode == .connect);

    // Shift extends from the caret.
    field.place(field.len, false);
    Click.send(app, win32.WM_LBUTTONDOWN, win32.MK_LBUTTON | win32.MK_SHIFT, pos);
    Click.send(app, win32.WM_LBUTTONUP, win32.MK_SHIFT, pos);
    try std.testing.expectEqualSlices(u16, L("alde@host"), field.selected());

    Click.send(app, win32.WM_LBUTTONDOWN, win32.MK_LBUTTON, pos);
    Click.send(app, win32.WM_LBUTTONUP, 0, pos);
    Click.send(app, win32.WM_LBUTTONDBLCLK, win32.MK_LBUTTON, pos);
    try std.testing.expectEqualSlices(u16, L("alde"), field.selected());
    Click.send(app, win32.WM_LBUTTONUP, 0, pos);
    try std.testing.expectEqualSlices(u16, L("alde"), field.selected());
    Click.send(app, win32.WM_LBUTTONDOWN, win32.MK_LBUTTON, pos);
    try std.testing.expectEqualSlices(u16, L("alde@host"), field.selected());
    Click.send(app, win32.WM_LBUTTONUP, 0, pos);
    try std.testing.expectEqualSlices(u16, L("alde@host"), field.selected());
    // A fourth starts over.
    Click.send(app, win32.WM_LBUTTONDOWN, win32.MK_LBUTTON, pos);
    try std.testing.expectEqual(TextField.Range{ .start = 0, .end = 0 }, field.selection());
    Click.send(app, win32.WM_LBUTTONUP, 0, pos);
    try std.testing.expect(app.mode == .connect);
}

test "the notice shows the config's errors' first lines, counts the rest, and closes on its button" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    try std.testing.expect(Ui.find(app.view(), .window(.notice)) == null);

    // The daemon's errors come first, then the settings'; a Lua error's
    // trace stays out.
    try t.config.errors.append(t.config._arena.allocator(), "unknown setting font.weight");
    try app.setNotice(&.{"init.lua:3: nope\nstack traceback:\n\t[C]: in ?"});
    try std.testing.expectEqual(2, t.ui.notice_lines);
    try std.testing.expectEqualSlices(u16, L("init.lua:3: nope\nunknown setting font.weight"), app.notice);
    t.frame = t.ui.frame(1000, 600);
    try std.testing.expect(Ui.find(app.view(), .window(.notice)).?.kind == .row);
    try std.testing.expect(Ui.find(app.view(), .window(.dismiss)) != null);

    // Past the most lines shown, the rest are counted.
    try app.setNotice(&.{ "a", "b", "c", "d", "e", "f" });
    try std.testing.expectEqual(max_notice_lines + 1, t.ui.notice_lines);
    try std.testing.expect(std.mem.endsWith(u16, app.notice, L("d\n\u{2026} and 3 more")));

    // Its button closes it; a reload with nothing wrong clears it too.
    try std.testing.expectEqual(Result.handled, app.update(.{ .click = .window(.dismiss) }));
    try std.testing.expectEqual(0, t.ui.notice_lines);
    try std.testing.expectEqual(0, app.notice.len);
    t.frame = t.ui.frame(1000, 600);
    try std.testing.expect(Ui.find(app.view(), .window(.notice)) == null);
    t.config.errors.clearRetainingCapacity();
    try app.setNotice(&.{"again"});
    try std.testing.expectEqual(1, t.ui.notice_lines);
    try app.setNotice(&.{});
    try std.testing.expectEqual(0, t.ui.notice_lines);
}

test "a key sequence runs its binding on the last key; Escape or losing the focus ends it" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    try app.keymap.apply(&.{.{ .key = "ctrl+b>f1", .action = "increase_font_size", .args = "{\"amount\":2}" }});

    // Pressed as ctrl, b, c: the modifier's own message doesn't end the
    // sequence, and every key of it is consumed, releases too.
    const ctrl_lparam: win32.LPARAM = 0x1D << 16;
    shell.held = .{ .ctrl = true };
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_CONTROL, .lparam = ctrl_lparam } });
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = 'B', .lparam = 0 } }));
    try std.testing.expectEqual(1, app.keymap.pending().len);
    try std.testing.expectEqual(12, shell.font_size);
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYUP, .wparam = 'B', .lparam = 0 } }));
    shell.held = .{};
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYUP, .wparam = win32.VK_CONTROL, .lparam = ctrl_lparam } });
    try std.testing.expectEqual(1, app.keymap.pending().len);
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_F1, .lparam = 0 } }));
    try std.testing.expectEqual(14, shell.font_size);
    try std.testing.expectEqual(0, app.keymap.pending().len);

    // Escape cancels, and F1 alone then does nothing.
    shell.held = .{ .ctrl = true };
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = 'B', .lparam = 0 } });
    shell.held = .{};
    try std.testing.expectEqual(1, app.keymap.pending().len);
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_ESCAPE, .lparam = 0 } }));
    try std.testing.expectEqual(0, app.keymap.pending().len);
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_F1, .lparam = 0 } });
    try std.testing.expectEqual(14, shell.font_size);

    // So does the focus going.
    app.setFocus(true);
    shell.held = .{ .ctrl = true };
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = 'B', .lparam = 0 } });
    shell.held = .{};
    try std.testing.expectEqual(1, app.keymap.pending().len);
    app.setFocus(false);
    try std.testing.expectEqual(0, app.keymap.pending().len);
}

test "a repeatable binding runs again on its last key, until the repeat timer or another key ends it" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    try app.keymap.apply(&.{.{ .key = "ctrl+b>f1", .action = "increase_font_size", .args = "{\"amount\":2}", .repeat = true }});
    const f1: Msg = .{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_F1, .lparam = 0 } };

    shell.held = .{ .ctrl = true };
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = 'B', .lparam = 0 } });
    shell.held = .{};
    try std.testing.expectEqual(null, shell.timers.get(.repeat));
    try std.testing.expectEqual(Result.handled, app.update(f1));
    try std.testing.expectEqual(14, shell.font_size);
    try std.testing.expectEqual(repeat_ms, shell.timers.get(.repeat));
    try std.testing.expectEqual(1, app.keymap.pending().len);
    // F1 again, with no ctrl+b, runs it again and restarts the clock.
    shell.timers.set(.repeat, null);
    try std.testing.expectEqual(Result.handled, app.update(f1));
    try std.testing.expectEqual(16, shell.font_size);
    try std.testing.expectEqual(repeat_ms, shell.timers.get(.repeat));
    // The timer ends it: F1 then does nothing.
    _ = app.update(.{ .tick = .repeat });
    try std.testing.expectEqual(null, shell.timers.get(.repeat));
    try std.testing.expectEqual(0, app.keymap.pending().len);
    _ = app.update(f1);
    try std.testing.expectEqual(16, shell.font_size);

    // ctrl+b while repeating starts the sequence over, which the stale
    // timer then leaves alone.
    shell.held = .{ .ctrl = true };
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = 'B', .lparam = 0 } });
    shell.held = .{};
    _ = app.update(f1);
    try std.testing.expectEqual(18, shell.font_size);
    shell.held = .{ .ctrl = true };
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = 'B', .lparam = 0 } });
    shell.held = .{};
    try std.testing.expect(!app.keymap.isRepeating());
    try std.testing.expectEqual(1, app.keymap.pending().len);
    _ = app.update(.{ .tick = .repeat });
    try std.testing.expectEqual(1, app.keymap.pending().len);
    _ = app.update(f1);
    try std.testing.expectEqual(20, shell.font_size);
}

test "the keyboard goes to the host field, a rename, or the kill dialog, one at a time" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;

    app.mode = .{ .connect = .{} };
    try std.testing.expect(app.keyboard() == .connect);
    try std.testing.expect(app.keyboard().field() != null);

    app.mode = .{ .rename = .{ .ws = 7, .field = .{} } };
    try std.testing.expect(app.keyboard() == .rename);
    try std.testing.expectEqual(&app.mode.rename.field, app.keyboard().field().?);

    app.mode = .{ .confirm = .{ .about = .{ .kill = 7 }, .dialog = .{ .icon = .warning, .title = &.{} } } };
    try std.testing.expect(app.keyboard() == .confirm);
    try std.testing.expect(app.keyboard().field() == null);
    try std.testing.expectEqual(&app.mode.confirm.dialog, app.activeDialog().?);
    try std.testing.expect(Ui.find(app.view(), .window(.scrim)) != null);
    // Text has nowhere to go, and isn't a terminal's.
    _ = app.update(.{ .char = .{ .unit = 'x', .sys = false } });

    // Opening one closes the others.
    app.mode = .{ .connect = .{} };
    app.closeConfirm();
    try std.testing.expect(app.mode == .connect);
    app.cancelRename();
    try std.testing.expect(app.mode == .connect);
    app.cancelConnect();
    try std.testing.expectEqual(Keyboard.terminal, app.keyboard());
}

test "a right click opens a workspace's menu, which the keyboard works and a click outside closes" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    const key = try t.workspace(7, L("alpha"), 2, 1, false);

    const row = Ui.find(app.view(), .{ .target = .{ .workspace = key } }).?.rect;
    const at: win32.POINT = .{ .x = @intFromFloat(row.x + 30), .y = @intFromFloat(row.y + 5) };
    _ = app.update(.{ .context_menu = at });
    try std.testing.expect(app.mode == .menu);
    try std.testing.expect(app.keyboard() == .menu);
    const m = &app.mode.menu;
    try std.testing.expectEqual(Id.Target{ .workspace = key }, m.target);
    // New tab, Show (it's hidden), Rename, and Kill, in groups.
    try std.testing.expectEqual(@as(usize, 6), m.count);
    try std.testing.expectEqualSlices(u16, L("Show"), m.entry(2).?.label);
    try std.testing.expectEqual(Id.Part.show, m.entry(2).?.action.part);
    try std.testing.expect(m.entry(5).?.danger);
    try std.testing.expectEqual(@as(?usize, null), m.focus);
    // The box is at the click, and the window around it is its scrim.
    const built = app.view();
    const box = Ui.find(built, .window(.menu)).?.rect;
    try std.testing.expectEqual(@as(f32, @floatFromInt(at.x)), box.x);
    try std.testing.expectEqual(Id.window(.scrim), app.hitAt(.{ .x = 500, .y = 300 }));

    // Down goes to the first entry; the mouse over another moves it.
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_DOWN, .lparam = 0 } });
    try std.testing.expectEqual(@as(?usize, 0), m.focus);
    const second = Ui.find(app.view(), .window(.menu)).?.rect;
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = .{ .x = @intFromFloat(second.x + 20), .y = @intFromFloat(second.y + 6 + 28 + 9 + 5) } } });
    try std.testing.expectEqual(@as(?usize, 2), m.focus);
    try std.testing.expect(app.ui.hover.eql(.{ .target = .{ .menu = 2 } }));

    // Escape closes it; a press outside does too, and goes no further.
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_ESCAPE, .lparam = 0 } });
    try std.testing.expect(app.mode == .terminal);
    _ = app.update(.{ .context_menu = at });
    try std.testing.expect(app.mode == .menu);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = .{ .x = 500, .y = 300 } } });
    try std.testing.expect(app.mode == .terminal);
    try std.testing.expect(!shell.captured);

    // Losing focus closes it, and so does its workspace going away.
    _ = app.update(.{ .focus = true });
    _ = app.update(.{ .context_menu = at });
    _ = app.update(.{ .focus = false });
    try std.testing.expect(app.mode == .terminal);
    _ = app.update(.{ .context_menu = at });
    app.workspaceGone(&t.daemon, 7);
    try std.testing.expect(app.mode == .terminal);
    try std.testing.expectEqual(@as(usize, 0), app.workspaces.items.len);
    // Nothing there: no menu.
    _ = app.update(.{ .context_menu = .{ .x = 500, .y = 300 } });
    try std.testing.expect(app.mode == .terminal);
}

test "choosing a menu entry clicks the control, after the menu has closed" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    const key = try t.workspace(7, L("alpha"), 0, 1, true);

    app.openMenu(.{ .workspace = key }, .{ .point = .{ .x = 100, .y = 100 } });
    // Rename is the fourth item: Enter on it edits the name in the row.
    app.mode.menu.focus = 3;
    try std.testing.expectEqualSlices(u16, L("Rename"), app.mode.menu.entry(3).?.label);
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_RETURN, .lparam = 0 } });
    try std.testing.expect(app.mode == .rename);
    try std.testing.expectEqual(key, app.mode.rename.ws);
    try std.testing.expectEqualSlices(u16, L("alpha"), app.mode.rename.field.text());
    // Opening a menu ends the rename.
    app.openMenu(.{ .workspace = key }, .{ .point = .{ .x = 100, .y = 100 } });
    try std.testing.expect(app.mode == .menu);
    // A click on an entry chooses it too: Hide, as the workspace is shown.
    try std.testing.expectEqualSlices(u16, L("Hide"), app.mode.menu.entry(2).?.label);
    _ = app.update(.{ .click = .{ .target = .{ .menu = 2 } } });
    try std.testing.expect(app.mode == .terminal);
    try std.testing.expect(!app.workspaceEntry(key).?.shown);
    // A disabled entry can't be chosen. A host that isn't connected has
    // Connect and Forget host, and nothing to disconnect.
    _ = try app.hosts.add(L("ssh://devbox"));
    app.openMenu(.{ .host = 0 }, .{ .point = .{ .x = 100, .y = 100 } });
    try std.testing.expectEqual(@as(usize, 3), app.mode.menu.count);
    try std.testing.expectEqualSlices(u16, L("Connect"), app.mode.menu.entry(0).?.label);
    try std.testing.expect(!app.mode.menu.entry(2).?.disabled);
    app.mode.menu.items[2].entry.disabled = true;
    _ = app.update(.{ .click = .{ .target = .{ .menu = 2 } } });
    try std.testing.expect(app.mode == .menu);
    try std.testing.expectEqual(@as(usize, 1), app.hosts.items.items.len);
}

test "the blink timer toggles the phase and redraws only what blinks" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;

    // Nothing on screen blinks: the phase moves, nothing is drawn.
    try std.testing.expect(app.blink_visible);
    _ = app.update(.{ .tick = .blink });
    try std.testing.expect(!app.blink_visible);
    try std.testing.expect(!app.dirty);
    _ = app.update(.{ .tick = .blink });
    try std.testing.expect(app.blink_visible);
    try std.testing.expect(!app.dirty);

    // A field's caret blinks.
    app.mode = .{ .connect = .{} };
    _ = app.update(.{ .tick = .blink });
    try std.testing.expect(!app.blink_visible);
    try std.testing.expect(app.dirty);
    try std.testing.expect(!Ui.find(app.view(), .window(.connect)).?.kind.text_field.caret);

    // Focus starts the timer at the system's rate, in the on phase, and
    // losing it stops the timer.
    app.dirty = false;
    _ = app.update(.{ .focus = true });
    try std.testing.expect(app.blink_visible);
    try std.testing.expectEqual(@as(?u32, 500), shell.timers.get(.blink));
    _ = app.update(.{ .focus = false });
    try std.testing.expectEqual(@as(?u32, null), shell.timers.get(.blink));
}

test "a permission dialog: its buttons answer, Escape dismisses, and one asks at a time" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    try app.spawnFailed("a", error.A);
    const s = app.focusedSession().?;
    const escape: Msg = .{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_ESCAPE, .lparam = 0 } };
    const deny: Id = .{ .target = .{ .dialog = 0 }, .part = .button };
    const allow: Id = .{ .target = .{ .dialog = 1 }, .part = .button };

    try std.testing.expect(app.askPermission(s, L("example.com"), "show notifications"));
    try std.testing.expect(app.keyboard() == .confirm);
    try std.testing.expectEqualSlices(u16, L("example.com wants to show notifications"), app.mode.confirm.dialog.title);
    // Another while it's open isn't asked.
    try std.testing.expect(!app.askPermission(s, L("example.org"), "read the clipboard"));
    _ = app.update(escape);
    try std.testing.expect(app.mode == .terminal);
    try std.testing.expectEqual(Web.Answer.dismiss, shell.answer.?);

    try std.testing.expect(app.askPermission(s, L("example.com"), "show notifications"));
    _ = app.update(.{ .click = allow });
    try std.testing.expect(app.mode == .terminal);
    try std.testing.expectEqual(Web.Answer.allow, shell.answer.?);

    try std.testing.expect(app.askPermission(s, L("example.com"), "show notifications"));
    _ = app.update(.{ .click = deny });
    try std.testing.expect(app.mode == .terminal);
    try std.testing.expectEqual(Web.Answer.deny, shell.answer.?);

    // Replaced by another dialog: dismissed.
    try std.testing.expect(app.askPermission(s, L("example.com"), "show notifications"));
    shell.answer = null;
    app.startConnect();
    try std.testing.expectEqual(Web.Answer.dismiss, shell.answer.?);
}

test "the tabs can all go and a new one come while the active index is past them" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;

    // The first tab is shown and titled as it comes.
    try app.spawnFailed("a", error.A);
    try std.testing.expect(app.dirty);
    try std.testing.expectEqual(@as(u32, 1), shell.titles);
    try std.testing.expectEqualSlices(u16, app_name, shell.title());
    try std.testing.expectEqual(@as(usize, 1), app.placed().panes.items.len);
    // A second takes over, as a workspace's second tab would.
    try app.spawnFailed("b", error.B);
    try std.testing.expectEqual(@as(usize, 1), app.active);

    // squish's reader couldn't start: the tabs go, and a tab says why.
    app.destroyTabs();
    try std.testing.expectEqual(@as(usize, 0), app.active);
    try std.testing.expect(app.focusedSession() == null);
    try std.testing.expectEqual(@as(usize, 0), app.placed().panes.items.len);
    app.dirty = false;
    try app.spawnFailed("c", error.C);
    try std.testing.expectEqual(@as(usize, 1), app.tabs.items.len);
    try std.testing.expectEqual(app.activeTab().focus, app.focusedSession().?);
    try std.testing.expect(app.dirty);
    try std.testing.expectEqual(app.activeTab().focus, app.placed().panes.items[0].session);

    // A capture released while `active` points past the tabs (as it can
    // for a moment while they change) comes back harmlessly.
    app.active = 5;
    app.mouse_in_terminal = true;
    _ = app.update(.capture_lost);
    try std.testing.expect(!app.mouse_in_terminal);
    try std.testing.expect(app.focusedSession() == null);
    app.active = 0;
}

test "dragging the sidebar's edge resizes it, within its range" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;

    const edge: i32 = @intFromFloat(t.frame.sidebar.right());
    const y: i32 = 300;
    try std.testing.expectEqual(Cursor.size_we, app.cursor(.{ .x = edge - 2, .y = y }));
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = .{ .x = edge, .y = y } } });
    try std.testing.expect(app.sidebar_drag != null);
    try std.testing.expect(shell.captured);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = .{ .x = edge + 60, .y = y } } });
    try std.testing.expectEqual(@as(f32, Ui.default_sidebar_width + 60), app.ui.sidebar_width);
    // Dragged past the window, the sidebar stops at its widest.
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = .{ .x = 2000, .y = y } } });
    try std.testing.expectEqual(@as(f32, Ui.max_sidebar_width), app.ui.sidebar_width);
    try std.testing.expectEqual(Cursor.size_we, app.cursor(.{ .x = 2000, .y = y }));
    // And no narrower than its least.
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = .{ .x = -100, .y = y } } });
    try std.testing.expectEqual(@as(f32, Ui.min_sidebar_width), app.ui.sidebar_width);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONUP, .wparam = 0, .pos = .{ .x = -100, .y = y } } });
    try std.testing.expect(app.sidebar_drag == null);
    try std.testing.expect(!shell.captured);
    try std.testing.expectEqual(@as(f32, Ui.min_sidebar_width), app.ui.frame(1000, 600).sidebar.w);
}

test "a mouse move builds the tree at most once, even with a frame pending" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;

    const button = Ui.find(app.view(), .window(.connect)).?.rect;
    const pos: win32.POINT = .{ .x = @intFromFloat(button.x + 2), .y = @intFromFloat(button.y + 2) };
    // Output arrived: a frame is due, but the tree still shows what's
    // there.
    app.dirty = true;
    var before = app.views;
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = pos } });
    try std.testing.expect(app.ui.hover.eql(.window(.connect)));
    // Once: the hover changed what the tree shows.
    try std.testing.expectEqual(before + 1, app.views);
    // Still over it: nothing changed, so nothing is built.
    before = app.views;
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = pos } });
    _ = app.cursor(pos);
    try std.testing.expectEqual(before, app.views);
}

test "F11 shows the panes alone over the whole window, and again brings the chrome back" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    const f11 = win32.VK_F1 + 10;
    try std.testing.expect(Ui.find(app.view(), .window(.caption)) != null);
    try std.testing.expect(Ui.find(app.view(), .window(.sidebar)) != null);
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = f11, .lparam = 0 } }));
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYUP, .wparam = f11, .lparam = 0 } });
    try std.testing.expect(shell.fullscreen);
    t.frame = t.ui.frame(1000, 600);
    t.relayout();
    try std.testing.expectEqual(t.frame.window, t.frame.terminal);
    try std.testing.expectEqual(t.ui.paneArea(&t.frame), app.geometry.pane_area);
    try std.testing.expect(Ui.find(app.view(), .window(.caption)) == null);
    try std.testing.expect(Ui.find(app.view(), .window(.sidebar)) == null);
    // The sidebar is as it was left.
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = f11, .lparam = 0 } }));
    try std.testing.expect(!shell.fullscreen);
    t.frame = t.ui.frame(1000, 600);
    t.relayout();
    try std.testing.expect(Ui.find(app.view(), .window(.caption)) != null);
    try std.testing.expect(Ui.find(app.view(), .window(.sidebar)) != null);
}

test "ctrl+shift+p opens the command palette, which takes the keys until an entry runs or Escape" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    shell.held = .{ .ctrl = true, .shift = true };
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = 'P', .lparam = 0 } }));
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYUP, .wparam = 'P', .lparam = 0 } });
    shell.held = .{};
    try std.testing.expect(app.mode == .palette);
    try std.testing.expect(app.keyboard() == .palette);

    // Text goes to the query; the results follow it once the tree is
    // built, "sid" finding the sidebar's command first.
    for ("sid") |c| _ = app.update(.{ .char = .{ .unit = c, .sys = false } });
    try std.testing.expectEqualSlices(u16, L("sid"), app.mode.palette.query.text());
    _ = app.view();
    const pal = &app.mode.palette;
    try std.testing.expect(pal.count() >= 1);
    try std.testing.expectEqual(Palette.Action{ .part = Id.window(.toggle_sidebar) }, pal.focused().?.action);
    // ctrl+n and ctrl+p move the focus as the arrows do; plain n is text.
    shell.held = .{ .ctrl = true };
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = 'N', .lparam = 0 } }));
    try std.testing.expectEqual(@as(usize, @min(1, pal.count() - 1)), pal.focus);
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = 'P', .lparam = 0 } }));
    try std.testing.expectEqual(@as(usize, 0), pal.focus);
    shell.held = .{};
    try std.testing.expectEqualSlices(u16, L("sid"), pal.query.text());
    // Enter runs the focused entry and closes the palette.
    try std.testing.expect(app.ui.sidebar_shown);
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_RETURN, .lparam = 0 } }));
    try std.testing.expect(!app.ui.sidebar_shown);
    try std.testing.expect(app.mode == .terminal);

    // Escape closes it, and its release is kept from the terminal, as
    // a binding's is; then the key again closes it too.
    app.openPalette();
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_ESCAPE, .lparam = 0 } }));
    try std.testing.expect(app.mode == .terminal);
    try std.testing.expectEqual(@as(?u32, win32.VK_ESCAPE), app.bound_key);
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYUP, .wparam = win32.VK_ESCAPE, .lparam = 0 } }));
    try std.testing.expectEqual(@as(?u32, null), app.bound_key);
    app.openPalette();
    shell.held = .{ .ctrl = true, .shift = true };
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = 'P', .lparam = 0 } });
    shell.held = .{};
    try std.testing.expect(app.mode == .terminal);

    // The stats command toggles them through the shell.
    app.openPalette();
    for ("stats") |c| _ = app.update(.{ .char = .{ .unit = c, .sys = false } });
    _ = app.view();
    try std.testing.expectEqual(Palette.Action.toggle_stats, app.mode.palette.focused().?.action);
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_RETURN, .lparam = 0 } });
    try std.testing.expect(shell.stats_shown);
}

test "ctrl+shift+i opens the file step at the pane's cursor, and Escape closes it" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    // The calls fail on the unconnected daemon, but their list is kept.
    defer t.daemon.find_calls.deinit(std.testing.allocator);
    defer t.deinit();
    const app = &t.app;
    const panes = try t.twoPanes();
    // A pane squish doesn't run has no directory to search: nothing opens.
    shell.held = .{ .ctrl = true, .shift = true };
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = 'I', .lparam = 0 } }));
    shell.held = .{};
    try std.testing.expect(app.mode == .terminal);
    // Squish's pane, its cursor at column 3 of row 2: the box goes there.
    const b = panes[1];
    b.transport = .{ .daemon = .{ .conn = &t.daemon, .pane = .{ .ws = 1, .tab = 1, .n = 2 } } };
    b.term().?.screen.cursor.viewport = .{ .x = 3, .y = 2, .wide_tail = false };
    shell.held = .{ .ctrl = true, .shift = true };
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = 'I', .lparam = 0 } }));
    shell.held = .{};
    try std.testing.expect(app.mode == .palette);
    try std.testing.expectEqual(Palette.Step.file, app.mode.palette.step);
    try std.testing.expect(app.find != null);
    try std.testing.expectEqual(b.daemonPane().?, app.find.?.pane);
    const pl = for (app.placed().panes.items) |p| {
        if (p.session == b) break p;
    } else return error.TestUnexpectedResult;
    const anchor = app.mode.palette.anchor.?;
    try std.testing.expectEqual(pl.rect, anchor.pane);
    try std.testing.expectEqual(pl.rect.x + @as(f32, @floatFromInt(pl.pad.left + 3 * pl.cell.width)), anchor.cell.x);
    try std.testing.expectEqual(pl.rect.y + @as(f32, @floatFromInt(pl.pad.top + 2 * pl.cell.height)), anchor.cell.y);
    // No reply yet: no rows, no captions, and the text goes to the query.
    _ = app.view();
    try std.testing.expectEqual(@as(usize, 0), app.mode.palette.count());
    for ("vt") |c| _ = app.update(.{ .char = .{ .unit = c, .sys = false } });
    try std.testing.expectEqualSlices(u16, L("vt"), app.mode.palette.query.text());
    // Tab with nothing focused does nothing; Escape closes rather than
    // going back to the commands.
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_TAB, .lparam = 0 } }));
    try std.testing.expect(app.mode == .palette);
    try std.testing.expectEqual(Result.handled, app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_ESCAPE, .lparam = 0 } }));
    try std.testing.expect(app.mode == .terminal);
    try std.testing.expect(app.find == null);
    // Off the viewport, the box falls back to the centered one.
    b.term().?.screen.cursor.viewport = null;
    try std.testing.expect(app.pickFile());
    try std.testing.expect(app.mode.palette.anchor == null);
    app.closePalette();
}

test "the palette's host step lists the hosts and what's typed, and Escape goes back" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    _ = try app.hosts.add(L("ssh://devbox"));
    app.openPalette();
    _ = app.view();
    const pal = &app.mode.palette;
    const connect = for (0..pal.count()) |i| {
        if (pal.entryOf(i).?.action == .connect) break i;
    } else return error.TestUnexpectedResult;
    app.choosePalette(connect);
    try std.testing.expect(app.mode == .palette);
    try std.testing.expectEqual(Palette.Step.host, app.mode.palette.step);
    _ = app.view();
    try std.testing.expectEqual(@as(usize, 1), app.mode.palette.count());
    try std.testing.expectEqual(Palette.Action{ .host = 0 }, app.mode.palette.entryOf(0).?.action);
    // Typed, the destination comes first, and the hosts that match after.
    for ("dev") |c| _ = app.update(.{ .char = .{ .unit = c, .sys = false } });
    _ = app.view();
    try std.testing.expectEqual(@as(usize, 2), app.mode.palette.count());
    try std.testing.expectEqual(Palette.Action.typed_host, app.mode.palette.entryOf(0).?.action);
    try std.testing.expectEqualSlices(u16, L("Connect to dev"), app.mode.palette.entryOf(0).?.label);
    // Spaces aren't taken, as the host field doesn't take them.
    _ = app.update(.{ .char = .{ .unit = ' ', .sys = false } });
    try std.testing.expectEqualSlices(u16, L("dev"), app.mode.palette.query.text());
    // Escape: back to the commands with the query cleared, then closed.
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_ESCAPE, .lparam = 0 } });
    try std.testing.expect(app.mode == .palette);
    try std.testing.expectEqual(Palette.Step.commands, app.mode.palette.step);
    try std.testing.expectEqual(@as(usize, 0), app.mode.palette.query.len);
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_ESCAPE, .lparam = 0 } });
    try std.testing.expect(app.mode == .terminal);
}

test "a click outside the palette closes it, and the mouse over a row moves the focus" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    app.openPalette();
    const built = app.view();
    const box = Ui.find(built, .window(.palette)).?;
    // The second row: under the search row, the padding, and a caption.
    const row_y: i32 = @intFromFloat(box.rect.y + 44 + 6 + 24 + 32 + 10);
    const x: i32 = @intFromFloat(box.rect.x + 40);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = .{ .x = x, .y = row_y } } });
    try std.testing.expectEqual(@as(usize, 1), app.mode.palette.focus);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = 0, .pos = .{ .x = 5, .y = 5 } } });
    try std.testing.expect(app.mode == .terminal);
}

test "the palette's scrollbar pages on a click off the thumb and drags the list with the thumb" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    // A window short enough that the commands don't fit.
    t.frame = t.ui.frame(1000, 320);
    app.openPalette();
    _ = app.view();
    const pal = &app.mode.palette;
    const l = PaletteView.layoutIn(app.ui, app.frame, pal);
    const bar = l.bar orelse return error.TestUnexpectedResult;
    try std.testing.expect(pal.count() > l.row_count);
    try std.testing.expectEqual(bar.track.y, bar.thumb.y);
    // A click below the thumb pages down.
    const x: i32 = @intFromFloat(bar.thumb.x + 1);
    const low: i32 = @intFromFloat(bar.track.bottom() - 2);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = .{ .x = x, .y = low } } });
    try std.testing.expectEqual(Id.window(.scrollbar), app.ui.hover);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = .{ .x = x, .y = low } } });
    try std.testing.expectEqual(l.row_count, pal.scroll);
    try std.testing.expect(app.palette_scroll == null);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONUP, .wparam = 0, .pos = .{ .x = x, .y = low } } });
    // Dragging the thumb to the end of its track scrolls to the last page.
    pal.scroll = 0;
    _ = app.view();
    const top: i32 = @intFromFloat(bar.thumb.y + 2);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = .{ .x = x, .y = top } } });
    try std.testing.expect(app.palette_scroll != null);
    try std.testing.expect(shell.captured);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = .{ .x = x, .y = top + 1000 } } });
    try std.testing.expectEqual(pal.count() - PaletteView.layoutIn(app.ui, app.frame, pal).row_count, pal.scroll);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONUP, .wparam = 0, .pos = .{ .x = x, .y = top + 1000 } } });
    try std.testing.expect(app.palette_scroll == null);
    try std.testing.expect(!shell.captured);
    // Closing the palette ends a drag too.
    const again: i32 = @intFromFloat(PaletteView.layoutIn(app.ui, app.frame, pal).bar.?.thumb.y + 2);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = .{ .x = x, .y = again } } });
    try std.testing.expect(app.palette_scroll != null);
    app.closePalette();
    try std.testing.expect(app.palette_scroll == null);
}

test "a press just off a divider the mouse rested on drags it, and a dropped drag's press goes nowhere" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    _ = try t.twoPanes();
    // Only a daemon's tab has dividers to drag.
    app.tabs.items[0].conn = &t.daemon;
    const grip = app.placed().dividers.items[0].grip;
    const on: win32.POINT = .{ .x = @intFromFloat(grip.x + grip.w / 2), .y = @intFromFloat(grip.y + 5) };
    const off: win32.POINT = .{ .x = @intFromFloat(grip.right() + 8), .y = on.y };
    const divider: Id = .{ .target = .{ .divider = 0 } };

    // Passing over the grip isn't resting on it.
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = on } });
    try std.testing.expectEqual(divider, app.hitAt(on));
    try std.testing.expect(app.hitAt(off).target == .pane);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = off } });
    try std.testing.expectEqual(@as(?Id, null), app.gripNear(off));
    // Nor is a press long after leaving it the grip's.
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = on } });
    shell.ticks += grip_dwell_ms;
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = off } });
    shell.ticks += grip_grace_ms + 1;
    try std.testing.expectEqual(@as(?Id, null), app.gripNear(off));
    // Nor one far from it.
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = on } });
    shell.ticks += grip_dwell_ms;
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = off } });
    try std.testing.expectEqual(@as(?Id, null), app.gripNear(.{ .x = off.x + 100, .y = off.y }));

    // Rested on, then pressed with the mouse already off it: a drag.
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = on } });
    shell.ticks += grip_dwell_ms;
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = off } });
    try std.testing.expect(app.drag != null);
    try std.testing.expect(app.pane_drag == null);
    try std.testing.expect(shell.captured);

    // Dropped (squish's tree came), the rest of the press reaches nothing.
    // (A pane's terminal takes the hover; its title strip, pressed on,
    // doesn't.)
    app.cancelDrag();
    try std.testing.expect(!shell.captured);
    const far: win32.POINT = .{ .x = off.x + 100, .y = @intFromFloat(grip.y + grip.h / 2) };
    try std.testing.expect(app.hitAt(far).part == .terminal);
    try std.testing.expectEqual(Id.none, app.ui.hover);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = far } });
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONUP, .wparam = 0, .pos = far } });
    try std.testing.expectEqual(Id.none, app.ui.hover);
    // The next move is the pane's again.
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = far } });
    try std.testing.expectEqual(app.hitAt(far), app.ui.hover);
}

test "the sidebar's rows scroll with the wheel and their scrollbar, which pages on a click off the thumb" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    // A window short enough that a dozen workspaces don't fit.
    t.frame = t.ui.frame(1000, 240);
    var last_key: u32 = 0;
    for (0..12) |i| last_key = try t.workspace(@intCast(10 + i), L("ws"), 0, 1, false);
    _ = app.view();
    const list = app.sidebarList() orelse return error.TestUnexpectedResult;
    // (Copied: each view's arena drops the last tree's nodes.)
    const list_rect = list.rect;
    const m = TreeList.metrics(list) orelse return error.TestUnexpectedResult;
    try std.testing.expect(m.total > m.visible);
    try std.testing.expectEqual(@as(f32, 0), app.ui.sidebar_scroll);
    const notch: f32 = app.ui.px(TreeList.wheel_notch);
    const x: i32 = @intFromFloat(list_rect.x + 40);
    const y: i32 = @intFromFloat(list_rect.y + 10);
    // A notch down over a row scrolls three rows; back up, back to the top.
    const down: win32.WPARAM = @as(u32, @bitCast(@as(i32, -120))) << 16;
    const up: win32.WPARAM = @as(u32, 120) << 16;
    _ = app.update(.{ .wheel = .{ .msg = win32.WM_MOUSEWHEEL, .wparam = down, .pos = .{ .x = x, .y = y } } });
    try std.testing.expectEqual(notch, app.ui.sidebar_scroll);
    _ = app.update(.{ .wheel = .{ .msg = win32.WM_MOUSEWHEEL, .wparam = up, .pos = .{ .x = x, .y = y } } });
    try std.testing.expectEqual(@as(f32, 0), app.ui.sidebar_scroll);
    // Over the terminal area, the wheel isn't the sidebar's.
    _ = app.update(.{ .wheel = .{ .msg = win32.WM_MOUSEWHEEL, .wparam = down, .pos = .{ .x = @intFromFloat(t.frame.terminal.x + 100), .y = @intFromFloat(t.frame.terminal.y + 100) } } });
    try std.testing.expectEqual(@as(f32, 0), app.ui.sidebar_scroll);
    // Many notches stop at the end, and the view keeps the clamped value.
    for (0..20) |_| _ = app.update(.{ .wheel = .{ .msg = win32.WM_MOUSEWHEEL, .wparam = down, .pos = .{ .x = x, .y = y } } });
    const most: f32 = @floatFromInt(m.most());
    try std.testing.expectEqual(most, app.ui.sidebar_scroll);
    _ = app.view();
    try std.testing.expectEqual(most, app.ui.sidebar_scroll);
    // The last row ends at the list's bottom now.
    const last = Ui.find(app.view(), .{ .target = .{ .workspace = last_key } }).?;
    try std.testing.expectEqual(app.sidebarList().?.rect.bottom(), last.rect.bottom());

    // A click above the thumb pages up.
    app.ui.sidebar_scroll = most;
    _ = app.view();
    const bar = TreeList.bar(app.ui, app.sidebarList().?) orelse return error.TestUnexpectedResult;
    const bx: i32 = @intFromFloat(bar.thumb.x + 1);
    const high: i32 = @intFromFloat(bar.track.y + 2);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = .{ .x = bx, .y = high } } });
    try std.testing.expectEqual(Id.window(.sidebar_scrollbar), app.ui.hover);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = .{ .x = bx, .y = high } } });
    try std.testing.expectEqual(@round(most - list_rect.h), app.ui.sidebar_scroll);
    try std.testing.expect(app.sidebar_scroll == null);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONUP, .wparam = 0, .pos = .{ .x = bx, .y = high } } });
    // Dragging the thumb to the top of its track scrolls to the start;
    // losing the capture ends the drag.
    _ = app.view();
    const thumb = TreeList.bar(app.ui, app.sidebarList().?).?.thumb;
    const grab: i32 = @intFromFloat(thumb.y + 2);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = .{ .x = bx, .y = grab } } });
    try std.testing.expect(app.sidebar_scroll != null);
    try std.testing.expect(shell.captured);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = .{ .x = bx, .y = grab - 1000 } } });
    try std.testing.expectEqual(@as(f32, 0), app.ui.sidebar_scroll);
    _ = app.update(.capture_lost);
    try std.testing.expect(app.sidebar_scroll == null);
    try std.testing.expectEqual(Id.none, app.ui.pressed);
}

/// A notch of the wheel over pane `s`, `delta` up (or down, below 0),
/// with the MK_ flags `keys`.
fn testWheel(app: *App, s: *const Session, keys: win32.WPARAM, delta: i16) void {
    const r = app.placed().find(s).?.rect;
    const pos: win32.POINT = .{ .x = @intFromFloat(r.x + r.w / 2), .y = @intFromFloat(r.y + r.h / 2) };
    const wparam = keys | @as(win32.WPARAM, @as(u16, @bitCast(delta))) << 16;
    _ = app.update(.{ .wheel = .{ .msg = win32.WM_MOUSEWHEEL, .wparam = wparam, .pos = pos } });
}

test "ctrl+shift+wheel over a pane sizes only that pane, and ctrl+wheel the window, keeping its difference" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    const a, const b = try t.twoPanes();
    const tab = app.activeTab();

    testWheel(app, a, win32.MK_CONTROL | win32.MK_SHIFT, 120);
    try std.testing.expectEqual(1, a.font_delta);
    try std.testing.expectEqual(0, b.font_delta);
    try std.testing.expectEqual(12, shell.font_size);
    // The pane under the pointer, without the focus moving to it.
    try std.testing.expectEqual(b, tab.focus);
    const pa = app.placed().find(a).?;
    const pb = app.placed().find(b).?;
    try std.testing.expectEqual(13, pa.size_pt);
    try std.testing.expectEqual(TestShell.cellFor(undefined, 13), pa.cell);
    try std.testing.expectEqual(TestShell.cellFor(undefined, 12), pb.cell);
    try std.testing.expect(pa.cols < pb.cols);
    // The window keeps a grid for each size in use.
    try std.testing.expectEqualSlices(f32, &.{ 13, 12 }, shell.kept_buf[0..shell.kept_len]);

    // ctrl+wheel: the window's size, which the window lays out again.
    testWheel(app, b, win32.MK_CONTROL, 120);
    try std.testing.expectEqual(13, shell.font_size);
    t.relayout();
    try std.testing.expectEqual(14, app.placed().find(a).?.size_pt);
    try std.testing.expectEqual(13, app.placed().find(b).?.size_pt);
    try std.testing.expectEqual(1, a.font_delta);
    // Down, a notch at a time.
    testWheel(app, a, win32.MK_CONTROL | win32.MK_SHIFT, -240);
    try std.testing.expectEqual(-1, a.font_delta);
    try std.testing.expectEqual(12, app.placed().find(a).?.size_pt);
}

test "a fine wheel builds up whole notches before a binding runs" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    const a, _ = try t.twoPanes();
    const keys = win32.MK_CONTROL | win32.MK_SHIFT;
    for (0..3) |_| testWheel(app, a, keys, 30);
    try std.testing.expectEqual(0, a.font_delta);
    testWheel(app, a, keys, 30);
    try std.testing.expectEqual(1, a.font_delta);
    // Turned back, the turns cancel out.
    testWheel(app, a, keys, 90);
    testWheel(app, a, keys, -90);
    try std.testing.expectEqual(1, a.font_delta);
    // Another chord starts over: ctrl's 90 and ctrl+shift's 30 make no
    // notch.
    testWheel(app, a, win32.MK_CONTROL, 90);
    testWheel(app, a, keys, 30);
    try std.testing.expectEqual(1, a.font_delta);
    try std.testing.expectEqual(12, shell.font_size);
}

test "an unbound wheel chord, or a bare wheel, goes to the pane" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    try app.keymap.apply(&.{ .{ .key = "ctrl+wheel_up" }, .{ .key = "alt+wheel_up", .action = "next_tab" } });
    const a, _ = try t.twoPanes();
    testWheel(app, a, win32.MK_CONTROL, 120);
    testWheel(app, a, 0, 120);
    try std.testing.expectEqual(12, shell.font_size);
    try std.testing.expectEqual(0, a.font_delta);
    // The rest of the defaults stand.
    testWheel(app, a, win32.MK_CONTROL, -120);
    try std.testing.expectEqual(11, shell.font_size);
    // alt comes from the keyboard's state, as MK_ flags don't carry it.
    shell.held = .{ .alt = true };
    try std.testing.expect(app.wheelBinding(.{ .msg = win32.WM_MOUSEWHEEL, .wparam = @as(win32.WPARAM, 120) << 16, .pos = .{ .x = 0, .y = 0 } }, a));
}

test "the pane font actions: on the focused pane, reset to the window's, and not for a browser" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    const a, const b = try t.twoPanes();
    try std.testing.expect(app.runAction(.{ .increase_pane_font_size = 2 }));
    try std.testing.expectEqual(2, b.font_delta);
    try std.testing.expectEqual(0, a.font_delta);
    // The window's reset leaves the pane's difference; the pane's own
    // takes it.
    try std.testing.expect(app.runAction(.reset_font_size));
    try std.testing.expectEqual(2, b.font_delta);
    try std.testing.expect(app.runAction(.reset_pane_font_size));
    try std.testing.expectEqual(0, b.font_delta);
    try std.testing.expectEqualSlices(f32, &.{12}, shell.kept_buf[0..shell.kept_len]);
    // Clamped at the floor without writing back: the steps down come
    // back up the same.
    try std.testing.expect(app.runAction(.{ .decrease_pane_font_size = 20 }));
    try std.testing.expectEqual(1, app.placed().find(b).?.size_pt);
    try std.testing.expect(app.runAction(.{ .increase_pane_font_size = 20 }));
    try std.testing.expectEqual(12, app.placed().find(b).?.size_pt);

    var browser = try Session.testBrowser(std.testing.allocator, &t.config, L("https://example.com/"));
    defer browser.deinitContent();
    try std.testing.expect(!app.runActionOn(.{ .increase_pane_font_size = 1 }, &browser));
    try std.testing.expectEqual(0, browser.font_delta);
}

/// A tab of one terminal pane titled `title` in workspace 1 of the test
/// daemon, numbered `n` there, with no daemon behind its pane.
fn testTab(t: *TestApp, n: u32, title: []const u16) !*Tab {
    const alloc = std.testing.allocator;
    const app = &t.app;
    const s = try app.createSession(.{ .failed = .{ .title = title, .why = "test" } }, .{ .cols = 80, .rows = 24 });
    errdefer s.destroy();
    const tab = try Tab.create(alloc, app.nextTabKey(), &t.daemon, 1, .{ .ws = 1, .n = n }, .{ .pane = s }, s);
    errdefer tab.destroy(alloc);
    try app.tabs.append(alloc, tab);
    return tab;
}

/// Tabs A (two panes, side by side), F, G, and B of workspace 1, shown;
/// F and G float over A, G minimized and on top.
fn testFloats(t: *TestApp) !struct { a: *Tab, f: *Tab, g: *Tab, b: *Tab } {
    const app = &t.app;
    _ = try t.workspace(1, L("w"), 4, 1, true);
    const a = try testTab(t, 1, L("a"));
    // A second pane beside A's.
    const alloc = std.testing.allocator;
    const s = try app.createSession(.{ .failed = .{ .title = L("a2"), .why = "test" } }, .{ .cols = 80, .rows = 24 });
    const children = try alloc.alloc(Tab.Child, 2);
    children[0] = .{ .share = 5000, .node = a.root };
    children[1] = .{ .share = 5000, .node = .{ .pane = s } };
    a.root = .{ .split = .{ .axis = .row, .children = children } };
    const f = try testTab(t, 2, L("f"));
    const g = try testTab(t, 3, L("g"));
    const b = try testTab(t, 4, L("b"));
    f.float = .{ .host = a, .rect = Daemon.default_float, .z = 1 };
    g.float = .{ .host = a, .rect = Daemon.default_float, .minimized = true, .z = 2 };
    app.active = 0;
    t.relayout();
    return .{ .a = a, .f = f, .g = g, .b = b };
}

test "a float is placed over the tab shown, under its header, and a minimized one is listed in the sidebar" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    const tabs = try testFloats(&t);

    const p = app.placed();
    // A's two panes, then F's; G, minimized, isn't placed.
    try std.testing.expectEqual(@as(usize, 3), p.panes.items.len);
    try std.testing.expectEqual(tabs.a, p.panes.items[0].tab);
    try std.testing.expectEqual(tabs.f, p.panes.items[2].tab);
    try std.testing.expectEqual(@as(usize, 1), p.floats.items.len);
    try std.testing.expectEqual(@as(usize, 2), p.floats.items[0].panes);
    try std.testing.expectEqual(@as(usize, 1), p.hostEnd().dividers);
    // F's pane is in its box, a gap under its header, over both of A's.
    const box = p.floats.items[0].frame;
    const fp = p.panes.items[2].frame;
    try std.testing.expect(fp.x >= box.x and fp.right() <= box.right() and fp.bottom() <= box.bottom());
    try std.testing.expectEqual(box.y + app.geometry.title_height + app.geometry.gap, fp.y);
    try std.testing.expectEqual(box.x + app.geometry.gap, fp.x);
    const mid_x = fp.x + fp.w / 2;
    const mid_y = fp.y + fp.h / 2;
    try std.testing.expectEqual(tabs.f, p.at(mid_x, mid_y).?.tab);
    try std.testing.expect(app.isShown(tabs.f) and app.isShown(tabs.a));
    try std.testing.expect(!app.isShown(tabs.g) and !app.isShown(tabs.b));

    // The tree: F's box over A's panes, its header, its band, and G's
    // row at the sidebar's bottom.
    const built = app.view();
    const fid: Id = .{ .target = .{ .float = tabs.f.key } };
    const gid: Id = .{ .target = .{ .float = tabs.g.key } };
    try std.testing.expectEqual(Id{ .target = .{ .pane = tabs.f.focus.id }, .part = .terminal }, app.ui.hitTest(built, mid_x, mid_y));
    try std.testing.expectEqual(fid.with(.title), app.ui.hitTest(built, box.x + 40, box.y + 5));
    try std.testing.expectEqual(fid.with(.edge), app.ui.hitTest(built, box.x - 2, mid_y));
    try std.testing.expectEqual(fid.with(.close), app.ui.hitTest(built, box.right() - 10, box.y + app.geometry.title_height / 2));
    const chip = Ui.find(built, gid.with(.chip)).?.rect;
    try std.testing.expect(t.frame.sidebar.contains(chip.x + 5, chip.y + 5));
    try std.testing.expectEqual(gid.with(.chip), app.ui.hitTest(built, chip.x + 5, chip.y + 5));
    try std.testing.expect(Ui.find(built, fid.with(.chip)) == null);
    try std.testing.expectEqual(@as(usize, 1), Ui.floatCount(built));
    // The sidebar's rows list A and B, not the floats.
    try std.testing.expect(Ui.find(built, .{ .target = .{ .tab = tabs.a.key } }) != null);
    try std.testing.expect(Ui.find(built, .{ .target = .{ .tab = tabs.b.key } }) != null);
    try std.testing.expect(Ui.find(built, .{ .target = .{ .tab = tabs.f.key } }) == null);
    try std.testing.expect(Ui.find(built, .{ .target = .{ .tab = tabs.g.key } }) == null);

    // A press on F's pane gives F the keys; F's box is lit, A's panes dim.
    app.focusPane(tabs.f.focus);
    try std.testing.expectEqual(tabs.f, app.activeTab());
    try std.testing.expectEqual(tabs.a, app.shownHost());
    const lit = app.view();
    try std.testing.expect(Ui.find(lit, fid).?.kind.float.focused);
    try std.testing.expect(Ui.find(lit, .{ .target = .{ .pane = tabs.a.focus.id }, .part = .terminal }).?.kind.pane.dimmed);
    // Its row restores G, on top, with the keys, and the list goes.
    app.widgetClick(gid.with(.chip));
    try std.testing.expectEqual(tabs.g, app.activeTab());
    try std.testing.expect(!tabs.g.float.?.minimized and tabs.g.float.?.z > tabs.f.float.?.z);
    try std.testing.expectEqual(@as(usize, 2), app.placed().floats.items.len);
    try std.testing.expect(Ui.find(app.view(), gid.with(.chip)) == null);
}

test "next tab goes through the tabs that don't float, and the palette lists workspaces, not tabs" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    const tabs = try testFloats(&t);

    app.cycle(true);
    try std.testing.expectEqual(tabs.b, app.activeTab());
    app.cycle(true);
    try std.testing.expectEqual(tabs.a, app.activeTab());
    // From a float, from the tab under it.
    app.activate(app.tabIndex(tabs.f).?);
    app.cycle(false);
    try std.testing.expectEqual(tabs.b, app.activeTab());
    // By number, the floats aren't counted, and a number past the last
    // tab is the last.
    app.gotoTab(1);
    try std.testing.expectEqual(tabs.a, app.activeTab());
    app.gotoTab(2);
    try std.testing.expectEqual(tabs.b, app.activeTab());
    app.gotoTab(1);
    app.gotoTab(9);
    try std.testing.expectEqual(tabs.b, app.activeTab());
    app.gotoTab(1);
    app.gotoTab(null);
    try std.testing.expectEqual(tabs.b, app.activeTab());

    // The palette lists the workspaces, shown or hidden, and no tabs:
    // the one the tab shown is in says so, a hidden one that it is.
    const w_key = app.workspaces.items[0].key;
    app.workspaces.items[0].active_tab = tabs.a.id;
    const hidden_key = try t.workspace(2, L("v"), 1, 1, false);
    app.openPalette();
    _ = app.view();
    const p = &app.mode.palette;
    try std.testing.expectEqual(Palette.Action{ .workspace = w_key }, p.entryOf(0).?.action);
    try std.testing.expectEqualSlices(u16, L("current"), p.entryOf(0).?.right);
    try std.testing.expectEqual(Palette.Action{ .workspace = hidden_key }, p.entryOf(1).?.action);
    try std.testing.expectEqualSlices(u16, L("hidden"), p.entryOf(1).?.right);
    try std.testing.expectEqual(Palette.Section.command, p.entryOf(2).?.section);
    // Choosing a shown one shows the tab squish has active in it.
    app.choosePalette(0);
    try std.testing.expect(app.mode == .terminal);
    try std.testing.expectEqual(tabs.a, app.activeTab());
}

test "the palette's float commands have no keys, and Float tab… lists the tabs that can float over the one shown" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    const tabs = try testFloats(&t);

    app.openPalette();
    _ = app.view();
    const p = &app.mode.palette;
    for ([_]binding.Action{ .float_pane, .float_tab, .dock_float, .toggle_floats, .focus_float }) |action| {
        const e = for (0..p.count()) |k| {
            const e = p.entryOf(k).?;
            if (std.meta.eql(e.action, Palette.Action{ .binding = action })) break e;
        } else return error.TestUnexpectedResult;
        try std.testing.expectEqual(@as(usize, 0), e.right.len);
    }
    // Float tab… goes on to the tabs: B alone, not A (shown) or the floats.
    const ft = for (0..p.count()) |k| {
        if (std.meta.eql(p.entryOf(k).?.action, Palette.Action{ .binding = .float_tab })) break k;
    } else return error.TestUnexpectedResult;
    app.choosePalette(ft);
    try std.testing.expect(app.mode == .palette);
    _ = app.view();
    try std.testing.expectEqual(Palette.Step.float_tab, app.mode.palette.step);
    try std.testing.expectEqual(@as(usize, 1), app.mode.palette.count());
    try std.testing.expectEqual(Palette.Action{ .float_tab = tabs.b.key }, app.mode.palette.entryOf(0).?.action);
    app.closePalette();
    tabs.b.float = .{ .host = tabs.a, .rect = Daemon.default_float, .z = 3 };
    // Toggling minimizes every float over A and gives A the keys; again
    // restores them.
    app.toggleFloats();
    try std.testing.expectEqual(tabs.a, app.activeTab());
    try std.testing.expectEqual(@as(usize, 0), app.placed().floats.items.len);
    const down = app.view();
    for ([_]*Tab{ tabs.f, tabs.g, tabs.b }) |tab| {
        try std.testing.expect(Ui.find(down, .{ .target = .{ .float = tab.key }, .part = .chip }) != null);
    }
    app.toggleFloats();
    try std.testing.expectEqual(@as(usize, 3), app.placed().floats.items.len);
}

test "dragging a float's header moves it, and its edge resizes it, kept in the area" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    const tabs = try testFloats(&t);
    const box = app.placed().floats.items[0].frame;
    const down: win32.POINT = .{ .x = @intFromFloat(box.x + 40), .y = @intFromFloat(box.y + 5) };
    const area = app.geometry.pane_area;

    // Far up and left: it stops at the area's corner, the same size.
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = down } });
    try std.testing.expect(app.float_drag != null);
    try std.testing.expectEqual(tabs.f, app.activeTab());
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = .{ .x = down.x - 2000, .y = down.y - 2000 } } });
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONUP, .wparam = 0, .pos = .{ .x = down.x - 2000, .y = down.y - 2000 } } });
    try std.testing.expect(app.float_drag == null);
    const moved = tabs.f.float.?.rect;
    try std.testing.expectEqual(@as(u16, 0), moved.x);
    try std.testing.expectEqual(@as(u16, 0), moved.y);
    try std.testing.expectEqual(Daemon.default_float.w, moved.w);
    try std.testing.expectEqual(area.x, app.placed().floats.items[0].frame.x);

    // Its right edge, far left: no narrower than the least.
    const now = app.placed().floats.items[0].frame;
    const edge: win32.POINT = .{ .x = @intFromFloat(now.right() + 1), .y = @intFromFloat(now.y + now.h / 2) };
    _ = app.view();
    try std.testing.expectEqual(Id{ .target = .{ .float = tabs.f.key }, .part = .edge }, app.hitAt(edge));
    try std.testing.expectEqual(Cursor.size_we, app.cursor(edge));
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = edge } });
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = .{ .x = edge.x - 2000, .y = edge.y } } });
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONUP, .wparam = 0, .pos = .{ .x = edge.x - 2000, .y = edge.y } } });
    try std.testing.expectEqual(@as(u16, Daemon.min_float), tabs.f.float.?.rect.w);
    try std.testing.expectEqual(Daemon.default_float.h, tabs.f.float.?.rect.h);
}

test "a pane drags between a float and the tab under it: along an edge, or beside a pane, never swapping" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    // The test daemon takes no calls, but a focus call keeps a list.
    defer t.daemon.focus_calls.deinit(std.testing.allocator);
    defer t.deinit();
    const app = &t.app;
    const tabs = try testFloats(&t);
    // Squish's panes, so they can go between tabs.
    const a2 = app.placed().panes.items[1].session;
    for ([_]*Session{ tabs.a.focus, a2, tabs.f.focus }, [_]Daemon.PaneRef{ .{ .ws = 1, .tab = 1, .n = 1 }, .{ .ws = 1, .tab = 1, .n = 2 }, .{ .ws = 1, .tab = 2, .n = 1 } }) |s, ref| {
        s.transport = .{ .daemon = .{ .conn = &t.daemon, .pane = ref } };
    }
    const area = app.geometry.pane_area;
    const box = app.placed().floats.items[0].frame;
    const fp = app.placed().panes.items[2].frame;
    const band = app.ui.px(24);

    // F's lone pane, out of its float: along A's right edge, then beside
    // A's second pane (never in its place), then back over its own box,
    // where it has nowhere to go.
    const strip: win32.POINT = .{ .x = @intFromFloat(fp.x + 40), .y = @intFromFloat(fp.y + 5) };
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = strip } });
    try std.testing.expect(app.pane_drag != null);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = .{ .x = @intFromFloat(area.right() - band / 2), .y = @intFromFloat(area.y + area.h / 2) } } });
    var drop = app.pane_drag.?.drop orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(tabs.a, drop.tab);
    try std.testing.expectEqual(Tab.Place{ .edge = .right }, drop.place);
    const a2f = app.placed().panes.items[1].frame;
    const mid_a2: win32.POINT = .{ .x = @intFromFloat(a2f.x + a2f.w / 2), .y = @intFromFloat(a2f.y + a2f.h / 2) };
    try std.testing.expect(box.contains(@floatFromInt(mid_a2.x), @floatFromInt(mid_a2.y)));
    const beside_a2: win32.POINT = .{ .x = mid_a2.x, .y = @intFromFloat(a2f.y + band + 10) };
    try std.testing.expect(!box.contains(@floatFromInt(beside_a2.x), @floatFromInt(beside_a2.y)));
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = beside_a2 } });
    drop = app.pane_drag.?.drop orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(tabs.a, drop.tab);
    try std.testing.expectEqual(Tab.Place{ .beside = .{ .target = a2, .side = .up } }, drop.place);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = .{ .x = @intFromFloat(fp.x + fp.w / 2), .y = @intFromFloat(fp.y + fp.h / 2) } } });
    try std.testing.expect(app.pane_drag.?.drop == null);
    // Let go over A: squish is asked (and can't answer here); the trees
    // here wait for its structure.
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = beside_a2 } });
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONUP, .wparam = 0, .pos = beside_a2 } });
    try std.testing.expect(app.pane_drag == null);
    try std.testing.expectEqual(@as(usize, 1), tabs.f.count());
    try std.testing.expectEqual(@as(usize, 2), tabs.a.count());

    // A's pane into the float: beside F's pane, not in its place, from
    // its middle; between F's panes and its box, nothing.
    const a2_strip: win32.POINT = .{ .x = @intFromFloat(a2f.x + 40), .y = @intFromFloat(a2f.y + 5) };
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = a2_strip } });
    try std.testing.expect(app.pane_drag != null);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = .{ .x = @intFromFloat(fp.x + fp.w / 2), .y = @intFromFloat(fp.y + fp.h / 2) } } });
    drop = app.pane_drag.?.drop orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(tabs.f, drop.tab);
    try std.testing.expect(drop.place == .beside);
    try std.testing.expectEqual(tabs.f.focus, drop.place.beside.target);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = win32.MK_LBUTTON, .pos = .{ .x = @intFromFloat(box.x + 2), .y = @intFromFloat(fp.y + fp.h / 2) } } });
    try std.testing.expect(app.pane_drag.?.drop == null);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONUP, .wparam = 0, .pos = .{ .x = @intFromFloat(box.x + 2), .y = @intFromFloat(fp.y + fp.h / 2) } } });
    try std.testing.expect(app.pane_drag == null);
}

test "panes that report a status are listed under Agents, and a press on one shows its pane" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    const tabs = try testFloats(&t);
    var it = tabs.a.iterator();
    const a1 = it.next().?;
    const a2 = it.next().?;
    const b = tabs.b.focus;
    const a1_row: Id = .{ .target = .{ .pane = a1.id }, .part = .agent };
    const b_row: Id = .{ .target = .{ .pane = b.id }, .part = .agent };

    // None reports anything: no section.
    try std.testing.expect(Ui.find(app.view(), b_row) == null);

    // Two do: each has a row with its status, in the tabs' order, under
    // the rows of its own tab; a pane that reports nothing has none.
    b.program_status.restore("", .working, 40);
    a1.program_status.restore("", .blocked, null);
    const built = app.view();
    const a1_rect = Ui.find(built, a1_row).?.rect;
    const b_rect = Ui.find(built, b_row).?.rect;
    try std.testing.expect(Ui.find(built, .{ .target = .{ .pane = a2.id }, .part = .agent }) == null);
    try std.testing.expect(a1_rect.y > Ui.find(built, .{ .target = .{ .pane = a1.id } }).?.rect.y);
    try std.testing.expect(b_rect.y > a1_rect.y);
    try std.testing.expectEqual(b_row, app.ui.hitTest(built, b_rect.x + b_rect.w / 2, b_rect.y + b_rect.h / 2));

    // A press shows the pane's tab, and gives the pane the keys.
    const Press = struct {
        fn on(a: *App, r: Rect) void {
            const at: win32.POINT = .{ .x = @intFromFloat(r.x + r.w / 2), .y = @intFromFloat(r.y + r.h / 2) };
            _ = a.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = at } });
            _ = a.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONUP, .wparam = 0, .pos = at } });
        }
    };
    Press.on(app, b_rect);
    try std.testing.expectEqual(tabs.b, app.activeTab());
    tabs.a.focus = a2;
    Press.on(app, Ui.find(app.view(), a1_row).?.rect);
    try std.testing.expectEqual(tabs.a, app.activeTab());
    try std.testing.expectEqual(a1, tabs.a.focus);

    // Its record cleared, its row goes.
    a1.program_status = .{};
    try std.testing.expect(Ui.find(app.view(), a1_row) == null);
}

test "resting on a hidden tab's row previews it beside the row, until the mouse leaves, a key, or a drag" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    const tabs = try testFloats(&t);
    // The layout's quiet time would hide activity.
    app.quiet_until = 0;
    const a_row: Id = .{ .target = .{ .tab = tabs.a.key } };
    const b_row: Id = .{ .target = .{ .tab = tabs.b.key } };
    const Move = struct {
        fn to(a: *App, r: Rect) void {
            _ = a.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = .{ .x = @intFromFloat(r.x + r.w / 2), .y = @intFromFloat(r.y + r.h / 2) } } });
        }
    };

    // The shown tab's row starts no timer, and previews nothing.
    Move.to(app, Ui.find(app.view(), a_row).?.rect);
    try std.testing.expect(app.ui.hover.eql(a_row));
    try std.testing.expectEqual(null, shell.timers.get(.tip));
    _ = app.update(.{ .tick = .tip });
    try std.testing.expect(app.previewTab() == null);

    // The hidden tab's: the hover time, then the preview beside the row,
    // of the tab's area, its pane placed there; the shown tab's
    // placement is untouched.
    Move.to(app, Ui.find(app.view(), b_row).?.rect);
    // At the configured delay, not the system's hover time (400 here).
    try std.testing.expectEqual(@as(?u32, 100), shell.timers.get(.tip));
    try std.testing.expect(app.previewTab() == null);
    _ = app.update(.{ .tick = .tip });
    try std.testing.expect(app.ui.tip.eql(b_row));
    try std.testing.expectEqual(tabs.b, app.previewTab().?);
    const built = app.view();
    const pv = built.preview.?;
    try std.testing.expectEqual(Ui.find(built, b_row).?.rect, pv.anchor);
    try std.testing.expectEqual(app.geometry.pane_area, pv.source);
    try std.testing.expectEqual(@as(usize, 0), pv.pages.len);
    const pp = app.previewPlaced().?;
    try std.testing.expectEqual(@as(usize, 1), pp.panes.items.len);
    try std.testing.expectEqual(tabs.b, pp.panes.items[0].tab);
    try std.testing.expectEqual(pv.source.w, pp.panes.items[0].frame.w);
    try std.testing.expectEqual(@as(usize, 3), app.placed().panes.items.len);

    // A frame for the previewed pane draws, and lights no dot.
    app.dirty = false;
    tabs.b.focus.unseen.store(true, .release);
    _ = app.update(.output);
    try std.testing.expect(app.dirty);
    try std.testing.expect(!tabs.b.focus.activity);

    // A key hides it, and the dot works again.
    _ = app.update(.{ .key = .{ .msg = win32.WM_KEYDOWN, .wparam = win32.VK_F1, .lparam = 0 } });
    try std.testing.expect(app.previewTab() == null);
    try std.testing.expect(app.view().preview == null);
    tabs.b.focus.unseen.store(true, .release);
    _ = app.update(.output);
    try std.testing.expect(tabs.b.focus.activity);

    // Its pane's row previews the tab as well.
    const b_pane: Id = .{ .target = .{ .pane = tabs.b.focus.id } };
    Move.to(app, Ui.find(app.view(), b_pane).?.rect);
    if (shell.timers.get(.tip) != null) _ = app.update(.{ .tick = .tip });
    try std.testing.expectEqual(tabs.b, app.previewTab().?);
    try std.testing.expectEqual(Ui.find(app.view(), b_pane).?.rect, app.view().preview.?.anchor);

    // A pane drag takes the renderer's copy: no preview while it lasts,
    // and the next rest on the row shows it again.
    Move.to(app, Ui.find(app.view(), b_row).?.rect);
    if (shell.timers.get(.tip) != null) _ = app.update(.{ .tick = .tip });
    try std.testing.expectEqual(tabs.b, app.previewTab().?);
    app.startPaneDrag(tabs.a.focus, .{ .x = 300, .y = 100 });
    try std.testing.expect(app.pane_drag != null);
    try std.testing.expect(app.previewTab() == null);
    try std.testing.expect(app.view().preview == null);
    _ = app.update(.capture_lost);
    try std.testing.expect(app.pane_drag == null);
    _ = app.update(.mouse_leave);
    Move.to(app, Ui.find(app.view(), b_row).?.rect);
    if (shell.timers.get(.tip) != null) _ = app.update(.{ .tick = .tip });
    try std.testing.expectEqual(tabs.b, app.previewTab().?);

    // Shown, the tab previews no more: a press on its row activates it.
    const r = Ui.find(app.view(), b_row).?.rect;
    const pos: win32.POINT = .{ .x = @intFromFloat(r.x + r.w / 2), .y = @intFromFloat(r.y + r.h / 2) };
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = pos } });
    try std.testing.expect(app.previewTab() == null);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONUP, .wparam = 0, .pos = pos } });
    try std.testing.expectEqual(tabs.b, app.activeTab());
    try std.testing.expect(app.previewTab() == null);
    try std.testing.expect(!Ui.find(app.view(), b_row).?.kind.row.preview);
    try std.testing.expect(Ui.find(app.view(), a_row).?.kind.row.preview);
}

test "with the tabs on top, the title bar lists the active workspace's tabs, its row is lit, and a row switches to its own" {
    var shell: TestShell = .{};
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    app.ui.setTabs(.top);
    const tabs = try testFloats(&t);
    // A second shown workspace, with a tab of its own.
    _ = try t.workspace(2, L("v"), 1, 1, true);
    const alloc = std.testing.allocator;
    const cs = try app.createSession(.{ .failed = .{ .title = L("c"), .why = "test" } }, .{ .cols = 80, .rows = 24 });
    const c = Tab.create(alloc, app.nextTabKey(), &t.daemon, 2, .{ .ws = 2, .n = 1 }, .{ .pane = cs }, cs) catch |err| {
        cs.destroy();
        return err;
    };
    try app.tabs.append(alloc, c);
    t.relayout();
    app.quiet_until = 0;
    const a_id: Id = .{ .target = .{ .tab = tabs.a.key } };
    const b_id: Id = .{ .target = .{ .tab = tabs.b.key } };
    const c_id: Id = .{ .target = .{ .tab = c.key } };
    const Move = struct {
        fn to(a: *App, r: Rect) void {
            _ = a.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = center(r) } });
        }
        fn center(r: Rect) win32.POINT {
            return .{ .x = @intFromFloat(r.x + r.w / 2), .y = @intFromFloat(r.y + r.h / 2) };
        }
    };

    const Row = struct {
        /// Whether workspace `i`'s row keeps the highlight.
        fn lit(ap: *App, i: usize) bool {
            return Ui.find(ap.view(), .{ .target = .{ .workspace = ap.workspaces.items[i].key } }).?.kind.row.bg != null;
        }
        fn click(ap: *App, i: usize) void {
            const r = Ui.find(ap.view(), .{ .target = .{ .workspace = ap.workspaces.items[i].key } }).?.rect;
            const pos: win32.POINT = .{ .x = @intFromFloat(r.x + 30), .y = @intFromFloat(r.y + r.h / 2) };
            _ = ap.update(.{ .mouse = .{ .msg = win32.WM_MOUSEMOVE, .wparam = 0, .pos = pos } });
            _ = ap.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = pos } });
            _ = ap.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONUP, .wparam = 0, .pos = pos } });
            _ = ap.update(.mouse_leave);
        }
    };

    // The strip has the active workspace's docked tabs alone; the
    // active one is A. Its workspace's row keeps the highlight.
    var built = app.view();
    const strip = Ui.find(built, .window(.tab_strip)).?;
    const s = strip.kind.tab_strip;
    // Then the button for a new tab.
    try std.testing.expectEqual(@as(usize, 3), s.items.len);
    try std.testing.expectEqual(a_id, s.items[0].id);
    try std.testing.expectEqual(b_id, s.items[1].id);
    try std.testing.expectEqual(Id.window(.new_tab), s.items[2].id);
    try std.testing.expectEqual(@as(?usize, 0), s.active);
    try std.testing.expect(Ui.find(built, c_id) == null);
    try std.testing.expect(t.frame.titlebar.contains(s.items[1].rect.x + 1, s.items[1].rect.y + 1));
    // It starts in line with the panes.
    try std.testing.expectEqual(app.geometry.pane_area.x, strip.rect.x);
    try std.testing.expect(Row.lit(app, 0));
    try std.testing.expect(!Row.lit(app, 1));
    // The sidebar lists the workspaces, with no tab or pane rows: the
    // tab ids are the strip's alone, and panes are in the terminal area
    // only.
    built = app.view();
    try std.testing.expect(Ui.findIn(Ui.find(built, .window(.tab_strip)).?, a_id) == Ui.find(built, a_id));
    try std.testing.expect(Ui.find(built, .{ .target = .{ .pane = tabs.a.focus.id } }) == null);
    // Nor has a workspace's row a tab button: the strip's is the one.
    for (app.workspaces.items) |w| {
        try std.testing.expect(Ui.find(built, .{ .target = .{ .workspace = w.key }, .part = .new_tab }) == null);
    }
    // Between the tabs is the strip's own: not a tab (and past them
    // and the button, the caption's, `TabStrip.pastTabs`).
    const b_rect = Ui.find(built, b_id).?.rect;
    try std.testing.expectEqual(Id.window(.tab_strip), app.ui.hitTest(built, b_rect.x - 1, b_rect.y + 5));
    const strip_now = Ui.find(built, .window(.tab_strip)).?;
    const add_rect = Ui.find(built, .window(.new_tab)).?.rect;
    try std.testing.expectEqual(b_rect.right() + app.ui.px(TabStrip.item_gap), add_rect.x);
    try std.testing.expectEqual(Id.window(.new_tab), app.ui.hitTest(built, add_rect.x + 1, add_rect.y + 5));
    try std.testing.expect(!TabStrip.pastTabs(strip_now, b_rect.x - 1));
    try std.testing.expect(!TabStrip.pastTabs(strip_now, b_rect.right() + 1));
    try std.testing.expect(TabStrip.pastTabs(strip_now, add_rect.right()));

    // Fullscreen, the strip goes with the bar, unless `fullscreen.tabs`
    // keeps it: then the bar has the strip alone, in line with the
    // panes, which start under it.
    app.ui.toggleFullscreen();
    t.frame = t.ui.frame(1000, 600);
    t.relayout();
    try std.testing.expect(Ui.find(app.view(), .window(.tab_strip)) == null);
    app.ui.fullscreen_tabs = true;
    t.frame = t.ui.frame(1000, 600);
    t.relayout();
    built = app.view();
    try std.testing.expectEqual(app.geometry.pane_area.x, Ui.find(built, .window(.tab_strip)).?.rect.x);
    try std.testing.expectEqual(t.frame.titlebar.bottom(), app.geometry.pane_area.y);
    try std.testing.expect(Ui.find(built, a_id) != null);
    try std.testing.expect(Ui.find(built, .window(.toggle_sidebar)) == null);
    try std.testing.expect(Ui.find(built, .window(.close)) == null);
    try std.testing.expect(Ui.find(built, .window(.sidebar)) == null);
    app.ui.fullscreen_tabs = false;
    app.ui.toggleFullscreen();
    t.frame = t.ui.frame(1000, 600);
    t.relayout();
    built = app.view();

    // Resting on hidden B previews it under its tab.
    Move.to(app, b_rect);
    try std.testing.expect(app.ui.hover.eql(b_id));
    try std.testing.expectEqual(@as(?u32, 100), shell.timers.get(.tip));
    _ = app.update(.{ .tick = .tip });
    try std.testing.expectEqual(tabs.b, app.previewTab().?);
    built = app.view();
    const pv = built.preview.?;
    try std.testing.expectEqual(Ui.find(built, b_id).?.rect, pv.anchor);
    try std.testing.expect(pv.side == .below);
    // Under the mouse, its close button shows, and is hit.
    const close = Ui.find(built, b_id.with(.close)).?.rect;
    try std.testing.expectEqual(b_id.with(.close), app.ui.hitTest(built, close.x + close.w / 2, close.y + close.h / 2));
    // Resting on the button shows its tooltip, and no preview.
    Move.to(app, close);
    try std.testing.expect(app.previewTab() == null);
    if (shell.timers.get(.tip) != null) _ = app.update(.{ .tick = .tip });
    try std.testing.expect(app.ui.tip.eql(b_id.with(.close)));
    try std.testing.expect(app.previewTab() == null);
    try std.testing.expect(app.view().preview == null);

    // A right click opens the tab's menu.
    _ = app.update(.{ .context_menu = Move.center(Ui.find(app.view(), b_id).?.rect) });
    try std.testing.expect(app.mode == .menu);
    try std.testing.expectEqual(b_id.target, app.mode.menu.target);
    app.closeMenu();

    // A press activates it.
    const at = Move.center(Ui.find(app.view(), b_id).?.rect);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONDOWN, .wparam = win32.MK_LBUTTON, .pos = at } });
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_LBUTTONUP, .wparam = 0, .pos = at } });
    try std.testing.expectEqual(tabs.b, app.activeTab());
    try std.testing.expectEqual(@as(?usize, 1), Ui.find(app.view(), .window(.tab_strip)).?.kind.tab_strip.active);

    // A click on the other workspace's row switches to it: the strip
    // has its tab, and its row the highlight. Clicked again, it stays.
    Row.click(app, 1);
    try std.testing.expectEqual(c, app.activeTab());
    built = app.view();
    const strip_v = Ui.find(built, .window(.tab_strip)).?.kind.tab_strip;
    try std.testing.expectEqual(@as(usize, 2), strip_v.items.len);
    try std.testing.expectEqual(c_id, strip_v.items[0].id);
    try std.testing.expect(Ui.find(built, a_id) == null);
    try std.testing.expect(Row.lit(app, 1));
    try std.testing.expect(!Row.lit(app, 0));
    Row.click(app, 1);
    try std.testing.expect(app.workspaces.items[1].shown);
    try std.testing.expectEqual(c, app.activeTab());
    // Back on the first, one of its tabs is shown.
    Row.click(app, 0);
    try std.testing.expectEqual(@as(u32, 1), app.activeTab().ws);
    try std.testing.expect(Row.lit(app, 0));

    // A middle click closes the hidden one of its two.
    const hidden_id = if (app.activeTab() == tabs.a) b_id else a_id;
    const h_at = Move.center(Ui.find(app.view(), hidden_id).?.rect);
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MBUTTONDOWN, .wparam = 0, .pos = h_at } });
    _ = app.update(.{ .mouse = .{ .msg = win32.WM_MBUTTONUP, .wparam = 0, .pos = h_at } });
    try std.testing.expect(Ui.find(app.view(), hidden_id) == null);

    // In a window too narrow for them, the tabs scroll with the wheel,
    // as far as they go; with the sidebar hidden, the strip stays.
    t.frame = t.ui.frame(300, 600);
    t.relayout();
    built = app.view();
    const narrow = Ui.find(built, .window(.tab_strip)).?;
    const most = narrow.kind.tab_strip.content_w - narrow.kind.tab_strip.view_w;
    try std.testing.expect(most > 0);
    const wheel_at: win32.POINT = .{ .x = @intFromFloat(narrow.rect.x + 10), .y = @intFromFloat(narrow.rect.y + narrow.rect.h / 2) };
    const down: win32.WPARAM = @as(u32, @bitCast(@as(i32, -120))) << 16;
    _ = app.update(.{ .wheel = .{ .msg = win32.WM_MOUSEWHEEL, .wparam = down, .pos = wheel_at } });
    try std.testing.expectEqual(@min(most, app.ui.px(TabStrip.min_tab_w)), app.ui.tab_strip_scroll);
    // Too narrow to start in line with the panes, the strip keeps a
    // tab's width.
    t.frame = t.ui.frame(400, 600);
    t.relayout();
    const squeezed = Ui.find(app.view(), .window(.tab_strip)).?;
    try std.testing.expect(squeezed.rect.x < app.geometry.pane_area.x);
    try std.testing.expectEqual(app.ui.px(TabStrip.min_tab_w), squeezed.kind.tab_strip.view_w);
    app.ui.toggleSidebar();
    t.frame = t.ui.frame(300, 600);
    try std.testing.expect(Ui.find(app.view(), .window(.tab_strip)) != null);
    try std.testing.expectEqual(@as(f32, Ui.titlebar_height_plain), t.frame.titlebar.h);

    // Back in the sidebar, the strip goes and the rows come back.
    app.ui.setTabs(.sidebar);
    built = app.view();
    try std.testing.expect(Ui.find(built, .window(.tab_strip)) == null);
    app.ui.toggleSidebar();
    t.frame = t.ui.frame(1000, 600);
    built = app.view();
    try std.testing.expect(Ui.find(built, .{ .target = .{ .pane = tabs.a.focus.id } }) != null);
}

/// The word on pane `s`'s strip, as the view shows it.
fn testBadge(app: *App, s: *const Session) []const u16 {
    const id: Id = .{ .target = .{ .pane = s.id } };
    return Ui.find(app.view(), id.with(.terminal)).?.kind.pane.badge;
}

test "toggle_recording records the focused pane until it's toggled again: its strip says REC, then SAVE, then nothing" {
    var shell: TestShell = .{ .record_stub = .{ .alloc = std.testing.allocator }, .record_limit = 5000 };
    defer shell.record_stub.?.deinit();
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;

    // Nothing shown, nothing to record.
    try std.testing.expect(!app.runAction(.{ .toggle_recording = .{} }));
    const panes = try t.twoPanes();
    try std.testing.expectEqual(0, testBadge(app, panes[1]).len);
    try std.testing.expect(app.runAction(.{ .toggle_recording = .{ .format = .gif } }));
    const rec = app.recording.?;
    try std.testing.expectEqual(panes[1].id, rec.session);
    try std.testing.expectEqual(5000, shell.timers.get(.record_limit).?);
    try std.testing.expectEqualSlices(u16, L("REC"), testBadge(app, panes[1]));
    try std.testing.expect(Ui.find(app.view(), (Id{ .target = .{ .pane = panes[1].id } }).with(.terminal)).?.kind.pane.badge_tone == .danger);
    try std.testing.expectEqual(0, testBadge(app, panes[0]).len);
    const px: [16]u8 = @splat(7);
    rec.push(&px, 8, 2, 2, 0);

    // Again stops it, whichever pane has the keys; its thread still has
    // the file.
    app.focusPane(panes[0]);
    try std.testing.expect(app.runAction(.{ .toggle_recording = .{} }));
    try std.testing.expect(rec.stopped);
    try std.testing.expectEqual(null, shell.timers.get(.record_limit));
    try std.testing.expectEqualSlices(u16, L("SAVE"), testBadge(app, panes[1]));
    // Not done yet: a message that says so is early.
    _ = app.update(.record_done);
    try std.testing.expect(app.recording != null);
    // And toggling while it saves starts no other.
    try std.testing.expect(app.runAction(.{ .toggle_recording = .{} }));
    try std.testing.expectEqual(rec, app.recording.?);

    rec.run();
    _ = app.update(.record_done);
    try std.testing.expect(app.recording == null);
    try std.testing.expectEqual(1, shell.files);
    try std.testing.expectEqual(1, shell.record_stub.?.calls.items.len);
    try std.testing.expectEqual(0, testBadge(app, panes[1]).len);

    // A file that can't be made records nothing, and a browser has no
    // picture here to record.
    var browser = try Session.testBrowser(std.testing.allocator, &t.config, L("https://example.com/"));
    defer browser.deinitContent();
    try std.testing.expect(!app.recordPane(&browser, null));
    var none: TestShell = .{};
    app.shell = none.shell();
    try std.testing.expect(!app.runAction(.{ .toggle_recording = .{} }));
    try std.testing.expect(app.recording == null);
}

test "a recording stops when its pane closes, or its time runs out, and one with nothing in it leaves no file" {
    var shell: TestShell = .{ .record_stub = .{ .alloc = std.testing.allocator } };
    defer shell.record_stub.?.deinit();
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;

    const panes = try t.twoPanes();
    try std.testing.expect(app.runAction(.{ .toggle_recording = .{} }));
    var rec = app.recording.?;
    // No limit, no timer.
    try std.testing.expectEqual(null, shell.timers.get(.record_limit));
    app.closePane(app.active, panes[1]);
    _ = app.view();
    try std.testing.expect(rec.stopped);
    rec.run();
    _ = app.update(.record_done);
    try std.testing.expect(app.recording == null);
    try std.testing.expectEqual(0, shell.files);

    shell.record_limit = 1000;
    try std.testing.expect(app.runAction(.{ .toggle_recording = .{} }));
    rec = app.recording.?;
    try std.testing.expectEqual(panes[0].id, rec.session);
    _ = app.update(.{ .tick = .record_limit });
    try std.testing.expect(rec.stopped);
    try std.testing.expectEqual(null, shell.timers.get(.record_limit));
    // Left for the app to free with the window.
}

test "a pane staged at a preset is shown alone at its grid and font size, and a recording at one stages its pane while it runs" {
    var shell: TestShell = .{ .record_stub = .{ .alloc = std.testing.allocator } };
    defer shell.record_stub.?.deinit();
    var t: TestApp = .{ .hosts = undefined, .shown = undefined, .ui = undefined, .frame = undefined };
    try t.init(&shell);
    defer t.deinit();
    const app = &t.app;
    const arena = t.config._arena.allocator();
    try t.config.@"record-presets".append(arena, .{ .name = "demo", .cols = 40, .rows = 10, .font_size = 16 });
    try t.config.@"record-presets".append(arena, .{ .name = "huge", .cols = 1000, .rows = 500 });

    const panes = try t.twoPanes();
    const before = app.placed().find(panes[1]).?;
    try std.testing.expectEqual(2, app.placed().panes.items.len);

    // No such preset, or one the window has no room for: as it was.
    try std.testing.expect(!app.runAction(.{ .stage_pane = .of("nope") }));
    try std.testing.expect(!app.runAction(.{ .stage_pane = .of("huge") }));
    try std.testing.expect(app.stage == null);

    // Staged: alone, in the middle of the area, 40 x 10 at 16 points.
    try std.testing.expect(app.runAction(.{ .stage_pane = .of("demo") }));
    try std.testing.expectEqual(1, app.placed().panes.items.len);
    const staged = app.placed().find(panes[1]).?;
    const cell = TestShell.cellFor(undefined, 16);
    try std.testing.expectEqual([2]u16{ 40, 10 }, [2]u16{ staged.cols, staged.rows });
    try std.testing.expectEqual(16, staged.size_pt);
    try std.testing.expectEqual(@as(f32, @floatFromInt(40 * cell.width)), staged.rect.w);
    try std.testing.expectEqual(@as(f32, @floatFromInt(10 * cell.height)), staged.rect.h);
    const area = app.tabArea(app.activeTab());
    try std.testing.expectEqual(@round(area.x + (area.w - staged.frame.w) / 2), staged.frame.x);
    try std.testing.expectEqualSlices(u16, L("STAGE"), testBadge(app, panes[1]));
    // Its preset again puts it back.
    try std.testing.expect(app.runAction(.{ .stage_pane = .of("demo") }));
    try std.testing.expect(app.stage == null);
    try std.testing.expectEqual(2, app.placed().panes.items.len);
    try std.testing.expectEqual(before.frame, app.placed().find(panes[1]).?.frame);
    try std.testing.expectEqual(before.size_pt, app.placed().find(panes[1]).?.size_pt);

    // A recording at the preset stages its pane, and unstages it as it
    // stops.
    try std.testing.expect(app.runAction(.{ .toggle_recording = .{ .preset = .of("demo") } }));
    try std.testing.expect(app.stage.?.for_recording);
    const rec = app.recording.?;
    try std.testing.expectEqual(panes[1].id, rec.session);
    try std.testing.expectEqual(1, app.placed().panes.items.len);
    try std.testing.expect(app.runAction(.{ .toggle_recording = .{} }));
    try std.testing.expect(app.stage == null);
    try std.testing.expectEqual(2, app.placed().panes.items.len);
    rec.run();
    _ = app.update(.record_done);

    // One staged by hand stays staged when its recording stops, and
    // goes when the keys go to a pane it hides.
    try std.testing.expect(app.runAction(.{ .stage_pane = .of("demo") }));
    try std.testing.expect(app.runAction(.{ .toggle_recording = .{ .preset = .of("demo") } }));
    try std.testing.expect(!app.stage.?.for_recording);
    try std.testing.expect(app.runAction(.{ .toggle_recording = .{} }));
    try std.testing.expect(app.stage != null);
    app.recording.?.run();
    _ = app.update(.record_done);
    app.focusPane(panes[0]);
    _ = app.view();
    try std.testing.expect(app.stage == null);
    try std.testing.expectEqual(2, app.placed().panes.items.len);

    // The keys leaving a pane staged for its recording end the recording
    // with the stage.
    app.focusPane(panes[1]);
    try std.testing.expect(app.runAction(.{ .toggle_recording = .{ .preset = .of("demo") } }));
    const staged_rec = app.recording.?;
    app.focusPane(panes[0]);
    _ = app.view();
    try std.testing.expect(staged_rec.stopped);
    try std.testing.expect(app.stage == null);
    staged_rec.run();
    _ = app.update(.record_done);
    try std.testing.expect(app.recording == null);
}
