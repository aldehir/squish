//! User configuration: the settings init.lua's `squish.config{...}` set,
//! which the daemon hands every window as one JSON object (config.get).
//! The window takes the keys it understands and keeps a line about each
//! of the rest (`errors`), which it shows under its title bar with the
//! daemon's; a bad value keeps its default. The field names are
//! Ghostty's, which the theme files (Ghostty's format, `key = value`
//! lines) still use.
//!
//! ```lua
//! squish.config{
//!   font = { family = { "Cascadia Code", "Consolas" }, size = 12, antialias = "grayscale" },
//!   theme = "Catppuccin Mocha",            -- a bundled theme or a file under themes/; or { light = "...", dark = "..." }
//!   colors = { background = "#282c34", foreground = "#ffffff", cursor = "#ffcc00",
//!              cursor_text = "cell-background", selection_background = "#345",
//!              selection_foreground = "cell-foreground", palette = { "#000", "#800" } },
//!   window = { padding = { x = 3, y = { 3, 6 } } },  -- points; a pair is left/top, right/bottom
//!   chrome = { scale = 1, preview_delay = 100,  -- ms resting on a hidden tab's row before its preview
//!              tabs = "sidebar" },         -- or "top": the active workspace's tabs in the title bar, workspaces alone in the sidebar
//!   pane = { gap = 10, radius = 10,        -- DIPs, like the chrome
//!            inactive_opacity = 0.7,       -- of a pane while another has the keys; 1 doesn't dim it
//!            active_border = 2,            -- DIPs, around the pane with the keys; 0 (the default) is none
//!            active_border_color = "#3fa2f2" },  -- unset, the chrome's accent
//!   selection = { word_chars = " \t'\"" },
//!   clipboard = { read = "ask", write = "allow" },
//!   ssh = { terminfo = true },
//!   browser = { idle = 600 },              -- seconds; 0 keeps hidden browsers open
//!   record = { format = "gif", fps = 15,   -- toggle_recording's file ("gif" or "mp4"), and its most frames a second (1 to 60)
//!              quality = 60,               -- an MP4's, 1 to 100; or bitrate = 800 (kbps) for a fixed budget instead
//!              idle = 3, limit = 600,      -- seconds: a longer pause is cut to idle; it stops itself at limit (0: never)
//!              dir = "D:\\clips",          -- where files go; unset, squish under the user's Videos
//!              presets = { demo = { cols = 100, rows = 30, font_size = 14 } } },  -- stage_pane's sizes, by name
//! }
//! ```
//!
//! The theme loads first (`themes` beside init.lua, then the bundled
//! ones, embedded), and every color the user set applies over it.
const Config = @This();

const std = @import("std");
/// The bundled themes, Ghostty's iTerm2-Color-Schemes release, which
/// the build embeds (`embedThemes` in build.zig).
const themes = @import("themes");
const Allocator = std.mem.Allocator;
const ghostty_vt = @import("ghostty-vt");
const font = @import("font/font.zig");
const binding = @import("binding.zig");
const win32 = @import("win32/win32.zig");

const RGB = ghostty_vt.color.RGB;

const log = std.log.scoped(.config);

/// Where the window lists its tabs: in the sidebar, under their
/// workspace, or as a strip in the title bar (the sidebar then lists
/// workspaces alone).
pub const Tabs = enum { sidebar, top };

/// Font families tried in order; the first one installed is used. Empty
/// tries Cascadia Code, Cascadia Mono, Consolas, then Courier New.
@"font-family": std.ArrayList([]const u8) = .empty,
/// In points.
@"font-size": f32 = 12,
/// `grayscale`, `cleartype` (for RGB-striped displays), or `aliased`, for
/// the terminal's text and the chrome's. The values are Windows
/// Terminal's.
@"font-antialias": font.Antialias = .grayscale,
/// How much larger than the monitor's scale to draw the chrome: the
/// title bar, session list, and dialogs. From 0.5 to 3.
@"chrome-scale": f32 = 1,

/// Milliseconds the mouse rests on a hidden tab's row (or a pane's row
/// under it) before a picture of the tab shows beside it; 0 shows it at
/// once. Buttons' tooltips keep the system's hover time.
@"chrome-preview-delay": u32 = 100,
/// Where the window lists its tabs.
@"chrome-tabs": Tabs = .sidebar,
/// Between panes, and around them in the terminal area, in DIPs (the
/// chrome's units, so `chrome-scale` grows it too). From 0 to 64.
@"pane-gap": f32 = 10,
/// The radius of each pane's corners, in DIPs. From 0 (square) to 32.
@"pane-radius": f32 = 10,
/// Around the panes, between them and the chrome or the window's edges,
/// in DIPs. From 0 to 64; null is the gap between them.
@"pane-margin": ?f32 = null,
/// Inside each pane, between its edges and its grid (none at the top,
/// where its title strip is), in DIPs, under `window-padding`. From 0
/// to 64.
@"pane-padding": f32 = 10,
/// How much of a pane shows while another has the keys, the rest its
/// own background over it (Ghostty's `unfocused-split-opacity`). From
/// 0.15 to 1, which doesn't dim it.
@"pane-inactive-opacity": f32 = 0.7,
/// The width of a border around the pane with the keys, while its tab
/// shows several, in DIPs. From 0 (none) to 8.
@"pane-active-border": f32 = 0,
/// That border's color. Null is the chrome's accent.
@"pane-active-border-color": ?RGB = null,
/// Fullscreen's own of the four above, in the same units and ranges.
/// Null takes the window's; for the margins, with none there either,
/// fullscreen's gap.
@"fullscreen-gap": ?f32 = null,
@"fullscreen-radius": ?f32 = null,
@"fullscreen-margin": ?f32 = null,
@"fullscreen-padding": ?f32 = null,
/// Fullscreen keeps the title bar's strip of tabs (`chrome-tabs` on
/// top; with the sidebar's, there's no strip to keep).
@"fullscreen-tabs": bool = false,

/// Ghostty's default colors. Programs can override these with OSC 10/11.
background: RGB = .{ .r = 0x28, .g = 0x2c, .b = 0x34 },
foreground: RGB = .{ .r = 0xff, .g = 0xff, .b = 0xff },
palette: Palette = .{},
/// Null is the foreground color. OSC 12 overrides it.
@"cursor-color": ?TerminalColor = null,
/// The color of text under a block cursor. Null is the cell's background.
@"cursor-text": ?TerminalColor = null,
/// Null for both is the default foreground on the default background,
/// inverted.
@"selection-background": ?TerminalColor = null,
@"selection-foreground": ?TerminalColor = null,
/// Behind a search's matches, faintly, and solid behind the current
/// one. Null takes the palette's yellow.
@"search-match": ?TerminalColor = null,

/// In points. Ghostty defaults to 2; 3 keeps our original padding.
@"window-padding-x": Padding = .{ .top_left = 3, .bottom_right = 3 },
@"window-padding-y": Padding = .{ .top_left = 3, .bottom_right = 3 },

/// Characters that end a word for double-click selection. Always
/// includes U+0000.
@"selection-word-chars": WordChars = .{},

/// Whether programs may read the clipboard (OSC 52, OSC 5522). `ask`,
/// Ghostty's default, needs a prompt we don't have yet, so it denies.
@"clipboard-read": ClipboardAccess = .ask,
/// Whether programs may set the clipboard. `ask` denies, as for reads.
@"clipboard-write": ClipboardAccess = .allow,

/// Give SSH sessions TERM=xterm-ghostty, compiling Ghostty's terminfo
/// into ~/.terminfo on hosts that lack it (Ghostty's ssh-terminfo). Hosts
/// it can't be installed on get xterm-256color, as do all with this off.
@"ssh-terminfo": bool = true,

/// Seconds a browser pane's page stays open while it isn't shown (its tab
/// switched away, or another pane zoomed) before its browser is closed,
/// to open its url again when it's shown. 0 keeps them open.
@"browser-idle": u32 = 600,

/// What `toggle_recording` makes when it names no format.
@"record-format": binding.RecordFormat = .gif,
/// The most frames a second a recording takes. From 1 to 60. A
/// terminal reads well at few: a GIF's size follows it.
@"record-fps": u32 = 15,
/// How good an MP4's frames look, from 1 to 100: its size follows what
/// the screen does, and a scroll is as sharp as a screen at rest.
@"record-quality": u32 = 60,
/// An MP4's bitrate in kbps, from 50 to 50000, in place of a quality:
/// its size follows its length, and a scroll softens to fit. Null goes
/// by `record-quality`.
@"record-bitrate": ?u32 = null,
/// Seconds: a pause in a recording longer than this is cut to it. 0
/// keeps real time.
@"record-idle": u32 = 3,
/// Seconds after which a recording stops by itself. 0 never.
@"record-limit": u32 = 600,
/// Where recordings go, an absolute path, made if it isn't there. Null
/// is `squish` under the user's Videos.
@"record-dir": ?[]const u8 = null,
/// Sizes to stage a pane at before recording it (`stage_pane`), by
/// name, in the order given.
@"record-presets": std.ArrayList(RecordPreset) = .empty,

/// A theme name or absolute path, or a light/dark pair to follow the
/// Windows app mode. Names are looked up in `themes` next to init.lua,
/// then among the bundled themes.
theme: ?Theme = null,

/// What the settings got wrong, a line each: unknown keys, bad values
/// (which keep their defaults), a theme that wasn't found. Logged too.
errors: std.ArrayList([]const u8) = .empty,

/// Owns every string and list above.
_arena: std.heap.ArenaAllocator,

pub const Palette = struct {
    colors: ghostty_vt.color.Palette = ghostty_vt.color.default,

    /// `N=COLOR`, setting one entry (a theme file's line). Repeatable.
    fn parse(self: *Palette, _: Allocator, value: []const u8) !void {
        const entry = try ghostty_vt.color.parsePaletteEntry(value);
        self.colors[entry.index] = entry.color;
    }
};

/// A grid, and the font size to draw it at (null: the window's), which
/// together fix a recording's size in pixels at a given DPI.
pub const RecordPreset = struct {
    name: []const u8,
    cols: u16,
    rows: u16,
    font_size: ?f32 = null,

    fn fromJson(name: []const u8, value: std.json.Value) !RecordPreset {
        const fields = switch (value) {
            .object => |o| o,
            else => return error.InvalidValue,
        };
        var self: RecordPreset = .{ .name = name, .cols = 0, .rows = 0 };
        var it = fields.iterator();
        while (it.next()) |f| {
            const key = f.key_ptr.*;
            if (std.mem.eql(u8, key, "cols")) {
                self.cols = std.math.cast(u16, try unsignedOf(f.value_ptr.*)) orelse return error.InvalidValue;
            } else if (std.mem.eql(u8, key, "rows")) {
                self.rows = std.math.cast(u16, try unsignedOf(f.value_ptr.*)) orelse return error.InvalidValue;
            } else if (std.mem.eql(u8, key, "font_size")) {
                const size = try floatOf(f.value_ptr.*);
                if (size <= 0 or size > 200) return error.InvalidValue;
                self.font_size = size;
            } else return error.InvalidValue;
        }
        if (self.cols == 0 or self.rows == 0 or self.cols > 1000 or self.rows > 500) return error.InvalidValue;
        return self;
    }
};

/// The preset called `name`, if there is one.
pub fn recordPreset(self: *const Config, name: []const u8) ?RecordPreset {
    for (self.@"record-presets".items) |p| {
        if (std.mem.eql(u8, p.name, name)) return p;
    }
    return null;
}

/// A color, or one of the colors of the cell it applies to.
pub const TerminalColor = union(enum) {
    color: RGB,
    @"cell-foreground",
    @"cell-background",

    fn parse(value: []const u8) !TerminalColor {
        if (std.mem.eql(u8, value, "cell-foreground")) return .@"cell-foreground";
        if (std.mem.eql(u8, value, "cell-background")) return .@"cell-background";
        return .{ .color = try RGB.parse(value) };
    }

    /// The color for a cell drawn in `fg` on `bg`, after any inverse.
    pub fn resolve(self: TerminalColor, fg: RGB, bg: RGB) RGB {
        return switch (self) {
            .color => |c| c,
            .@"cell-foreground" => fg,
            .@"cell-background" => bg,
        };
    }
};

/// Padding on the two sides of one axis: `N`, or `A,B` for left/top then
/// right/bottom.
pub const Padding = struct {
    top_left: u32,
    bottom_right: u32,

    fn parse(self: *Padding, _: Allocator, value: []const u8) !void {
        if (std.mem.indexOfScalar(u8, value, ',')) |comma| {
            self.top_left = try parseUnsigned(value[0..comma]);
            self.bottom_right = try parseUnsigned(value[comma + 1 ..]);
        } else {
            self.top_left = try parseUnsigned(value);
            self.bottom_right = self.top_left;
        }
    }

    fn parseUnsigned(value: []const u8) !u32 {
        return std.fmt.parseInt(u32, std.mem.trim(u8, value, whitespace), 10);
    }

    /// A number, or a pair.
    fn fromJson(self: *Padding, value: std.json.Value) !void {
        switch (value) {
            .integer, .float => {
                self.top_left = try unsignedOf(value);
                self.bottom_right = self.top_left;
            },
            .array => |a| {
                if (a.items.len != 2) return error.InvalidValue;
                self.top_left = try unsignedOf(a.items[0]);
                self.bottom_right = try unsignedOf(a.items[1]);
            },
            else => return error.InvalidValue,
        }
    }
};

/// Sized, so a session can hold it atomically.
pub const ClipboardAccess = enum(u8) {
    allow,
    deny,
    ask,
};

pub const WordChars = struct {
    codepoints: []const u21 = &.{ 0, ' ', '\t', '\'', '"', '\u{2502}', '`', '|', ':', ';', ',', '(', ')', '[', ']', '{', '}', '<', '>', '$' },

    /// A string with Zig escapes (`\t`, `\"`, `\u{2502}`).
    fn parse(self: *WordChars, alloc: Allocator, value: []const u8) !void {
        var list: std.ArrayList(u21) = .empty;
        try list.append(alloc, 0);
        var view = try std.unicode.Utf8View.init(value);
        var it = view.iterator();
        while (it.i < value.len) {
            if (value[it.i] == '\\') {
                switch (std.zig.string_literal.parseEscapeSequence(value, &it.i)) {
                    .success => |cp| try list.append(alloc, cp),
                    .failure => return error.InvalidEscape,
                }
            } else {
                try list.append(alloc, it.nextCodepoint().?);
            }
        }
        self.codepoints = list.items;
    }
};

pub const Theme = struct {
    light: []const u8,
    dark: []const u8,

    /// A name, or `{ light = ..., dark = ... }`.
    fn fromJson(alloc: Allocator, value: std.json.Value) !Theme {
        switch (value) {
            .string => |name| {
                const owned = try alloc.dupe(u8, name);
                return .{ .light = owned, .dark = owned };
            },
            .object => |o| {
                const light = o.get("light") orelse return error.InvalidValue;
                const dark = o.get("dark") orelse return error.InvalidValue;
                if (light != .string or dark != .string) return error.InvalidValue;
                return .{ .light = try alloc.dupe(u8, light.string), .dark = try alloc.dupe(u8, dark.string) };
            },
            else => return error.InvalidValue,
        }
    }
};

pub const LoadOptions = struct {
    /// Where init.lua is: its `themes` directory comes before the
    /// bundled themes. Null looks only at the bundled ones.
    dir: ?[]const u8,
    /// Pick the light theme of a light/dark pair.
    light: bool = false,
};

/// The config directory: `%XDG_CONFIG_HOME%\squish` if that's set,
/// else `%APPDATA%\squish`: where the daemon's init.lua is unless
/// SQUISH_CONFIG says otherwise, and where the window keeps its own
/// files (hosts, workspaces).
pub fn defaultDir(alloc: Allocator, environ: *const std.process.Environ.Map) !?[]u8 {
    const base = environ.get("XDG_CONFIG_HOME") orelse environ.get("APPDATA") orelse return null;
    return try std.fs.path.join(alloc, &.{ base, "squish" });
}

/// Where a config's files are: what `loadFrom` needs besides the
/// settings, so the window can build one again on a reload.
pub const Source = struct {
    /// The daemon's init.lua, whose directory's `themes` comes first.
    /// Empty for none (no daemon).
    path: []const u8 = "",
    /// The config directory (`defaultDir`), looked in when the path
    /// says nothing.
    dir: ?[]const u8 = null,
};

/// The defaults alone: what a window uses with no daemon to ask.
pub fn init(gpa: Allocator) Config {
    return .{ ._arena = .init(gpa) };
}

/// Build the config from the daemon's settings, with user themes in
/// `themes` next to init.lua (else in the config directory) over the
/// bundled ones, and the light theme of a pair if Windows' app mode is
/// light.
pub fn loadFrom(gpa: Allocator, io: std.Io, settings: std.json.Value, source: Source) Allocator.Error!Config {
    const init_dir: ?[]const u8 = if (source.path.len > 0) std.fs.path.dirname(source.path) else null;
    return load(gpa, io, settings, .{
        .dir = init_dir orelse source.dir,
        .light = appsUseLightTheme(),
    });
}

/// Windows' app mode is light (Settings > Personalization > Colors).
fn appsUseLightTheme() bool {
    const L = std.unicode.utf8ToUtf16LeStringLiteral;
    var value: u32 = 0;
    var size: u32 = @sizeOf(u32);
    const status = win32.RegGetValueW(
        win32.HKEY_CURRENT_USER,
        L("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize"),
        L("AppsUseLightTheme"),
        win32.RRF_RT_REG_DWORD,
        null,
        &value,
        &size,
    );
    return status == 0 and value != 0;
}

/// Build the config from `settings`, the object the daemon describes
/// init.lua's squish.config with (null or not an object: the defaults).
/// The theme it names loads first; every color it sets applies over it.
pub fn load(gpa: Allocator, io: std.Io, settings: std.json.Value, opts: LoadOptions) Allocator.Error!Config {
    var self: Config = .init(gpa);
    errdefer self.deinit();
    const alloc = self._arena.allocator();
    const root = switch (settings) {
        .object => |o| o,
        .null => return self,
        else => {
            try self.warn("settings aren't a table", .{});
            return self;
        },
    };

    if (root.get("theme")) |value| {
        if (Theme.fromJson(alloc, value)) |theme| {
            self.theme = theme;
            const name = if (opts.light) theme.light else theme.dark;
            if (!std.fs.path.isAbsolute(name) and std.mem.indexOfAny(u8, name, "/\\") != null) {
                try self.warn("theme \"{s}\" must be a name or an absolute path", .{name});
            } else if (try self.findTheme(io, name, opts)) |path| {
                try self.loadTheme(io, path);
            } else if (bundledTheme(name)) |text| {
                log.info("loading bundled theme {s}", .{name});
                try self.applyTheme(text, name);
            } else try self.warn("theme \"{s}\" not found", .{name});
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try self.warn("theme: a name or {{ light, dark }}", .{}),
        }
    }

    var it = root.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        const value = kv.value_ptr.*;
        if (std.mem.eql(u8, key, "theme") or std.mem.eql(u8, key, "shell") or std.mem.eql(u8, key, "host")) continue; // handled above; the daemon's
        const Section = enum { font, colors, window, chrome, pane, fullscreen, selection, clipboard, ssh, browser, record };
        const section = std.meta.stringToEnum(Section, key) orelse {
            try self.warn("unknown setting \"{s}\"", .{key});
            continue;
        };
        const fields = switch (value) {
            .object => |o| o,
            else => {
                try self.warn("{s}: a table is needed", .{key});
                continue;
            },
        };
        var fit = fields.iterator();
        while (fit.next()) |f| {
            const name = f.key_ptr.*;
            self.setJson(alloc, section, name, f.value_ptr.*) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.UnknownKey => try self.warn("unknown setting {s}.{s}", .{ key, name }),
                else => try self.warn("{s}.{s}: invalid value: {t}", .{ key, name, err }),
            };
        }
    }
    return self;
}

pub fn deinit(self: *Config) void {
    self._arena.deinit();
    self.* = undefined;
}

/// Note something wrong with the settings: logged, and kept in `errors`
/// for the window to show.
fn warn(self: *Config, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    log.warn(fmt, args);
    const alloc = self._arena.allocator();
    try self.errors.append(alloc, try std.fmt.allocPrint(alloc, fmt, args));
}

/// Set one setting of a section from its JSON value.
fn setJson(self: *Config, alloc: Allocator, section: anytype, name: []const u8, value: std.json.Value) !void {
    const eql = std.mem.eql;
    switch (section) {
        .font => if (eql(u8, name, "family")) {
            self.@"font-family" = .empty;
            switch (value) {
                .string => |s| try self.@"font-family".append(alloc, try alloc.dupe(u8, s)),
                .array => |a| for (a.items) |item| {
                    if (item != .string) return error.InvalidValue;
                    try self.@"font-family".append(alloc, try alloc.dupe(u8, item.string));
                },
                else => return error.InvalidValue,
            }
        } else if (eql(u8, name, "size")) {
            const size = try floatOf(value);
            if (size <= 0 or size > 200) return error.InvalidValue;
            self.@"font-size" = size;
        } else if (eql(u8, name, "antialias")) {
            self.@"font-antialias" = try enumOf(font.Antialias, value);
        } else return error.UnknownKey,
        .colors => if (eql(u8, name, "background")) {
            self.background = try RGB.parse(try stringOf(value));
        } else if (eql(u8, name, "foreground")) {
            self.foreground = try RGB.parse(try stringOf(value));
        } else if (eql(u8, name, "cursor")) {
            self.@"cursor-color" = try TerminalColor.parse(try stringOf(value));
        } else if (eql(u8, name, "cursor_text")) {
            self.@"cursor-text" = try TerminalColor.parse(try stringOf(value));
        } else if (eql(u8, name, "selection_background")) {
            self.@"selection-background" = try TerminalColor.parse(try stringOf(value));
        } else if (eql(u8, name, "selection_foreground")) {
            self.@"selection-foreground" = try TerminalColor.parse(try stringOf(value));
        } else if (eql(u8, name, "search_match")) {
            self.@"search-match" = try TerminalColor.parse(try stringOf(value));
        } else if (eql(u8, name, "palette")) {
            try self.setPalette(value);
        } else return error.UnknownKey,
        .window => if (eql(u8, name, "padding")) {
            const pad = switch (value) {
                .object => |o| o,
                else => return error.InvalidValue,
            };
            var pit = pad.iterator();
            while (pit.next()) |p| {
                if (eql(u8, p.key_ptr.*, "x")) {
                    try self.@"window-padding-x".fromJson(p.value_ptr.*);
                } else if (eql(u8, p.key_ptr.*, "y")) {
                    try self.@"window-padding-y".fromJson(p.value_ptr.*);
                } else return error.UnknownKey;
            }
        } else return error.UnknownKey,
        .chrome => if (eql(u8, name, "scale")) {
            const scale = try floatOf(value);
            if (scale < 0.5 or scale > 3) return error.InvalidValue;
            self.@"chrome-scale" = scale;
        } else if (eql(u8, name, "preview_delay")) {
            const ms = try unsignedOf(value);
            if (ms > 10_000) return error.InvalidValue;
            self.@"chrome-preview-delay" = ms;
        } else if (eql(u8, name, "tabs")) {
            self.@"chrome-tabs" = try enumOf(Tabs, value);
        } else return error.UnknownKey,
        .pane => if (eql(u8, name, "gap")) {
            const gap = try floatOf(value);
            if (gap < 0 or gap > 64) return error.InvalidValue;
            self.@"pane-gap" = gap;
        } else if (eql(u8, name, "radius")) {
            const radius = try floatOf(value);
            if (radius < 0 or radius > 32) return error.InvalidValue;
            self.@"pane-radius" = radius;
        } else if (eql(u8, name, "margin")) {
            self.@"pane-margin" = try gapOf(value);
        } else if (eql(u8, name, "padding")) {
            self.@"pane-padding" = try gapOf(value);
        } else if (eql(u8, name, "inactive_opacity")) {
            const opacity = try floatOf(value);
            if (!(opacity >= 0.15 and opacity <= 1)) return error.InvalidValue;
            self.@"pane-inactive-opacity" = opacity;
        } else if (eql(u8, name, "active_border")) {
            const width = try floatOf(value);
            if (!(width >= 0 and width <= 8)) return error.InvalidValue;
            self.@"pane-active-border" = width;
        } else if (eql(u8, name, "active_border_color")) {
            self.@"pane-active-border-color" = try RGB.parse(try stringOf(value));
        } else return error.UnknownKey,
        .fullscreen => if (eql(u8, name, "gap")) {
            self.@"fullscreen-gap" = try gapOf(value);
        } else if (eql(u8, name, "radius")) {
            const radius = try floatOf(value);
            if (radius < 0 or radius > 32) return error.InvalidValue;
            self.@"fullscreen-radius" = radius;
        } else if (eql(u8, name, "margin")) {
            self.@"fullscreen-margin" = try gapOf(value);
        } else if (eql(u8, name, "padding")) {
            self.@"fullscreen-padding" = try gapOf(value);
        } else if (eql(u8, name, "tabs")) {
            self.@"fullscreen-tabs" = switch (value) {
                .bool => |b| b,
                else => return error.InvalidValue,
            };
        } else return error.UnknownKey,
        .selection => if (eql(u8, name, "word_chars")) {
            try self.@"selection-word-chars".parse(alloc, try stringOf(value));
        } else return error.UnknownKey,
        .clipboard => if (eql(u8, name, "read")) {
            self.@"clipboard-read" = try enumOf(ClipboardAccess, value);
        } else if (eql(u8, name, "write")) {
            self.@"clipboard-write" = try enumOf(ClipboardAccess, value);
        } else return error.UnknownKey,
        .ssh => if (eql(u8, name, "terminfo")) {
            self.@"ssh-terminfo" = switch (value) {
                .bool => |b| b,
                else => return error.InvalidValue,
            };
        } else return error.UnknownKey,
        .browser => if (eql(u8, name, "idle")) {
            self.@"browser-idle" = try unsignedOf(value);
        } else return error.UnknownKey,
        .record => if (eql(u8, name, "format")) {
            self.@"record-format" = try enumOf(binding.RecordFormat, value);
        } else if (eql(u8, name, "fps")) {
            self.@"record-fps" = std.math.clamp(try unsignedOf(value), 1, 60);
        } else if (eql(u8, name, "quality")) {
            const quality = try unsignedOf(value);
            if (quality < 1 or quality > 100) return error.InvalidValue;
            self.@"record-quality" = quality;
        } else if (eql(u8, name, "bitrate")) {
            const kbps = try unsignedOf(value);
            if (kbps < 50 or kbps > 50_000) return error.InvalidValue;
            self.@"record-bitrate" = kbps;
        } else if (eql(u8, name, "idle")) {
            self.@"record-idle" = try unsignedOf(value);
        } else if (eql(u8, name, "limit")) {
            self.@"record-limit" = try unsignedOf(value);
        } else if (eql(u8, name, "dir")) {
            self.@"record-dir" = try alloc.dupe(u8, try stringOf(value));
        } else if (eql(u8, name, "presets")) {
            const presets = switch (value) {
                .object => |o| o,
                else => return error.InvalidValue,
            };
            // All of them or none: a typo in one isn't a preset short.
            var list: std.ArrayList(RecordPreset) = .empty;
            var it = presets.iterator();
            while (it.next()) |p| try list.append(alloc, try .fromJson(try alloc.dupe(u8, p.key_ptr.*), p.value_ptr.*));
            self.@"record-presets" = list;
        } else return error.UnknownKey,
    }
}

/// The palette: a list of colors from index 0, or a table of index to
/// color.
fn setPalette(self: *Config, value: std.json.Value) !void {
    switch (value) {
        .array => |a| {
            if (a.items.len > self.palette.colors.len) return error.InvalidValue;
            for (a.items, 0..) |item, i| self.palette.colors[i] = try RGB.parse(try stringOf(item));
        },
        .object => |o| {
            var it = o.iterator();
            while (it.next()) |kv| {
                const index = std.fmt.parseInt(u8, kv.key_ptr.*, 10) catch return error.InvalidValue;
                self.palette.colors[index] = try RGB.parse(try stringOf(kv.value_ptr.*));
            }
        },
        else => return error.InvalidValue,
    }
}

/// A gap, margin, or padding: DIPs from 0 to 64.
fn gapOf(value: std.json.Value) !f32 {
    const gap = try floatOf(value);
    if (gap < 0 or gap > 64) return error.InvalidValue;
    return gap;
}

fn stringOf(value: std.json.Value) ![]const u8 {
    return switch (value) {
        .string => |s| s,
        else => error.InvalidValue,
    };
}

fn floatOf(value: std.json.Value) !f32 {
    return switch (value) {
        .integer => |i| @floatFromInt(i),
        .float => |f| @floatCast(f),
        else => error.InvalidValue,
    };
}

fn unsignedOf(value: std.json.Value) !u32 {
    return switch (value) {
        .integer => |i| std.math.cast(u32, i) orelse error.InvalidValue,
        .float => |f| if (f >= 0 and f == @trunc(f) and f <= std.math.maxInt(u32)) @intFromFloat(f) else error.InvalidValue,
        else => error.InvalidValue,
    };
}

fn enumOf(comptime T: type, value: std.json.Value) !T {
    return std.meta.stringToEnum(T, try stringOf(value)) orelse error.InvalidValue;
}

/// An absolute path as is, else `themes\<name>` in the config directory
/// if it exists. Null for a name to look up among the bundled themes.
fn findTheme(self: *Config, io: std.Io, name: []const u8, opts: LoadOptions) !?[]const u8 {
    if (std.fs.path.isAbsolute(name)) return name;
    const path = try std.fs.path.join(self._arena.allocator(), &.{ opts.dir orelse return null, "themes", name });
    return if (fileExists(io, path)) path else null;
}

/// The text of the bundled theme called `name`, if there is one.
pub fn bundledTheme(name: []const u8) ?[]const u8 {
    for (themes.list) |t| {
        if (std.mem.eql(u8, t.name, name)) return t.text;
    }
    return null;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Read a theme file, Ghostty's format: `key = value` lines, `#`
/// comments on lines of their own, surrounding double quotes stripped
/// from values. Only the color keys apply; the rest are logged.
fn loadTheme(self: *Config, io: std.Io, path: []const u8) Allocator.Error!void {
    const alloc = self._arena.allocator();
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(1 << 20)) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        try self.warn("{s}: {t}", .{ path, err });
        return;
    };
    log.info("loading theme {s}", .{path});
    try self.applyTheme(text, path);
}

fn applyTheme(self: *Config, text: []const u8, path: []const u8) Allocator.Error!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: u32 = 0;
    while (lines.next()) |raw| {
        number += 1;
        const line = std.mem.trim(u8, raw, whitespace ++ "\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse {
            try self.warn("{s}:{d}: expected key = value", .{ path, number });
            continue;
        };
        const key = std.mem.trim(u8, line[0..eq], whitespace);
        const value = std.mem.trim(u8, line[eq + 1 ..], whitespace);
        const quoted = value.len >= 2 and value[0] == '"' and value[value.len - 1] == '"';
        self.setThemeKey(key, if (quoted) value[1 .. value.len - 1] else value) catch |err| switch (err) {
            error.UnknownKey => try self.warn("{s}:{d}: themes set colors only, not \"{s}\"", .{ path, number, key }),
            else => try self.warn("{s}:{d}: invalid value for {s}: {t}", .{ path, number, key, err }),
        };
    }
}

/// The keys a theme file may set, by their Ghostty names: the colors.
/// An empty value resets one to its default.
fn setThemeKey(self: *Config, key: []const u8, value: []const u8) !void {
    const alloc = self._arena.allocator();
    const info = @typeInfo(Config).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |name, Field, attrs| {
        if (comptime themeKey(name)) {
            if (std.mem.eql(u8, key, name)) {
                const ptr = &@field(self, name);
                if (value.len == 0) {
                    ptr.* = attrs.defaultValue(Field).?;
                    return;
                }
                switch (Field) {
                    RGB => ptr.* = try RGB.parse(value),
                    ?TerminalColor => ptr.* = try TerminalColor.parse(value),
                    else => try ptr.parse(alloc, value),
                }
                return;
            }
        }
    }
    return error.UnknownKey;
}

fn themeKey(comptime name: []const u8) bool {
    for ([_][]const u8{ "background", "foreground", "palette", "cursor-color", "cursor-text", "selection-background", "selection-foreground", "search-match" }) |k| {
        if (std.mem.eql(u8, name, k)) return true;
    }
    return false;
}

const whitespace = " \t";

/// Parse `text` as the settings object, with no files involved.
fn testConfig(text: []const u8) !Config {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
    defer parsed.deinit();
    return load(std.testing.allocator, std.testing.io, parsed.value, .{ .dir = null });
}

test "colors and fonts" {
    var c = try testConfig(
        \\{"font": {"family": ["A", "B"], "size": 10.5, "antialias": "cleartype"},
        \\ "colors": {"background": "#1e1e2e", "foreground": "cdd6f4", "palette": {"1": "#f38ba8", "15": "white"},
        \\            "cursor": "cell-foreground", "selection_background": "#345"},
        \\ "shell": {"command": "pwsh"}}
    );
    defer c.deinit();
    try std.testing.expectEqual(2, c.@"font-family".items.len);
    try std.testing.expectEqualStrings("B", c.@"font-family".items[1]);
    try std.testing.expectEqual(10.5, c.@"font-size");
    try std.testing.expectEqual(.cleartype, c.@"font-antialias");
    try std.testing.expectEqual(RGB{ .r = 0x1e, .g = 0x1e, .b = 0x2e }, c.background);
    try std.testing.expectEqual(RGB{ .r = 0xcd, .g = 0xd6, .b = 0xf4 }, c.foreground);
    try std.testing.expectEqual(RGB{ .r = 0xf3, .g = 0x8b, .b = 0xa8 }, c.palette.colors[1]);
    try std.testing.expectEqual(RGB{ .r = 0xff, .g = 0xff, .b = 0xff }, c.palette.colors[15]);
    try std.testing.expectEqual(ghostty_vt.color.default[2], c.palette.colors[2]);
    try std.testing.expectEqual(TerminalColor.@"cell-foreground", c.@"cursor-color".?);
    try std.testing.expectEqual(RGB{ .r = 0x33, .g = 0x44, .b = 0x55 }, c.@"selection-background".?.color);

    var list = try testConfig(
        \\{"font": {"family": "Consolas"}, "colors": {"palette": ["#000000", "#111111"]}}
    );
    defer list.deinit();
    try std.testing.expectEqualStrings("Consolas", list.@"font-family".items[0]);
    try std.testing.expectEqual(RGB{ .r = 0x11, .g = 0x11, .b = 0x11 }, list.palette.colors[1]);
    try std.testing.expectEqual(ghostty_vt.color.default[2], list.palette.colors[2]);
}

test "padding, word chars, theme, clipboard, and bad values keep defaults" {
    var c = try testConfig(
        \\{"window": {"padding": {"x": [2, 4], "y": 6}},
        \\ "selection": {"word_chars": "\\t;\\u{2502}"},
        \\ "theme": {"light": "No Such Latte", "dark": "No Such Mocha"},
        \\ "clipboard": {"write": "deny"}, "chrome": {"scale": 1.25, "preview_delay": 50}, "ssh": {"terminfo": false}, "browser": {"idle": 30},
        \\ "font": {"size": -1, "antialias": "subpixel", "weight": 3}, "colors": {"background": "nope"}, "nonsense": 1}
    );
    defer c.deinit();
    try std.testing.expectEqual(Padding{ .top_left = 2, .bottom_right = 4 }, c.@"window-padding-x");
    try std.testing.expectEqual(Padding{ .top_left = 6, .bottom_right = 6 }, c.@"window-padding-y");
    try std.testing.expectEqualSlices(u21, &.{ 0, '\t', ';', 0x2502 }, c.@"selection-word-chars".codepoints);
    try std.testing.expectEqualStrings("No Such Latte", c.theme.?.light);
    try std.testing.expectEqualStrings("No Such Mocha", c.theme.?.dark);
    try std.testing.expectEqual(.ask, c.@"clipboard-read");
    try std.testing.expectEqual(.deny, c.@"clipboard-write");
    try std.testing.expectEqual(1.25, c.@"chrome-scale");
    try std.testing.expectEqual(50, c.@"chrome-preview-delay");
    try std.testing.expect(!c.@"ssh-terminfo");
    try std.testing.expectEqual(30, c.@"browser-idle");
    try std.testing.expectEqual(12, c.@"font-size");
    try std.testing.expectEqual(.grayscale, c.@"font-antialias");
    try std.testing.expectEqual(RGB{ .r = 0x28, .g = 0x2c, .b = 0x34 }, c.background);
    // A line for each thing wrong, in the settings' order, after the
    // theme's, which is looked at first and names a file that isn't
    // there.
    try std.testing.expectEqual(6, c.errors.items.len);
    try std.testing.expectEqualStrings("theme \"No Such Mocha\" not found", c.errors.items[0]);
    try std.testing.expectEqualStrings("font.size: invalid value: InvalidValue", c.errors.items[1]);
    try std.testing.expectEqualStrings("unknown setting font.weight", c.errors.items[3]);
    try std.testing.expectEqualStrings("unknown setting \"nonsense\"", c.errors.items[5]);

    var none = try testConfig("null");
    defer none.deinit();
    try std.testing.expectEqual(12, none.@"font-size");
    try std.testing.expectEqual(600, none.@"browser-idle");
    try std.testing.expectEqual(100, none.@"chrome-preview-delay");
    try std.testing.expectEqual(.sidebar, none.@"chrome-tabs");

    var pane = try testConfig(
        \\{"pane": {"gap": 0, "radius": 4.5}}
    );
    defer pane.deinit();
    try std.testing.expectEqual(0, pane.@"pane-gap");
    try std.testing.expectEqual(4.5, pane.@"pane-radius");
    try std.testing.expectEqual(null, pane.@"pane-margin");
    try std.testing.expectEqual(10, pane.@"pane-padding");
    try std.testing.expectEqual(0, pane.errors.items.len);
    // Panes without the keys dim as Ghostty's, and the one with them
    // has no border, until they're set.
    try std.testing.expectEqual(0.7, pane.@"pane-inactive-opacity");
    try std.testing.expectEqual(0, pane.@"pane-active-border");
    try std.testing.expectEqual(null, pane.@"pane-active-border-color");
    var lit = try testConfig(
        \\{"pane": {"inactive_opacity": 1, "active_border": 2, "active_border_color": "#ff8800"}}
    );
    defer lit.deinit();
    try std.testing.expectEqual(1, lit.@"pane-inactive-opacity");
    try std.testing.expectEqual(2, lit.@"pane-active-border");
    try std.testing.expectEqual(RGB{ .r = 0xff, .g = 0x88, .b = 0 }, lit.@"pane-active-border-color".?);
    try std.testing.expectEqual(0, lit.errors.items.len);
    var unlit = try testConfig(
        \\{"pane": {"inactive_opacity": 0, "active_border": 9, "active_border_color": 3}}
    );
    defer unlit.deinit();
    try std.testing.expectEqual(0.7, unlit.@"pane-inactive-opacity");
    try std.testing.expectEqual(0, unlit.@"pane-active-border");
    try std.testing.expectEqual(null, unlit.@"pane-active-border-color");
    try std.testing.expectEqual(3, unlit.errors.items.len);
    // Fullscreen takes the window's until it's given its own.
    try std.testing.expectEqual(null, pane.@"fullscreen-gap");
    try std.testing.expectEqual(null, pane.@"fullscreen-radius");
    try std.testing.expectEqual(null, pane.@"fullscreen-margin");
    try std.testing.expectEqual(null, pane.@"fullscreen-padding");
    try std.testing.expect(!pane.@"fullscreen-tabs");

    var full = try testConfig(
        \\{"pane": {"margin": 4, "padding": 6, "outer_gap": 1},
        \\ "fullscreen": {"gap": 2, "radius": 0, "margin": 0, "tabs": true, "padding": 65}}
    );
    defer full.deinit();
    try std.testing.expect(full.@"fullscreen-tabs");
    try std.testing.expectEqual(4, full.@"pane-margin".?);
    try std.testing.expectEqual(6, full.@"pane-padding");
    try std.testing.expectEqual(2, full.@"fullscreen-gap".?);
    try std.testing.expectEqual(0, full.@"fullscreen-radius".?);
    try std.testing.expectEqual(0, full.@"fullscreen-margin".?);
    try std.testing.expectEqual(null, full.@"fullscreen-padding");
    try std.testing.expectEqual(2, full.errors.items.len);
    try std.testing.expectEqualStrings("unknown setting pane.outer_gap", full.errors.items[0]);
    try std.testing.expectEqualStrings("fullscreen.padding: invalid value: InvalidValue", full.errors.items[1]);

    var bad = try testConfig(
        \\{"pane": {"gap": -1,"radius": 40, "border": 1}}
    );
    defer bad.deinit();
    try std.testing.expectEqual(10, bad.@"pane-gap");
    try std.testing.expectEqual(10, bad.@"pane-radius");
    try std.testing.expectEqual(3, bad.errors.items.len);
    try std.testing.expectEqualStrings("pane.gap: invalid value: InvalidValue", bad.errors.items[0]);
    try std.testing.expectEqualStrings("pane.radius: invalid value: InvalidValue", bad.errors.items[1]);
    try std.testing.expectEqualStrings("unknown setting pane.border", bad.errors.items[2]);

    var text = try testConfig(
        \\{"pane": {"gap": "x"}}
    );
    defer text.deinit();
    try std.testing.expectEqual(10, text.@"pane-gap");
    try std.testing.expectEqualStrings("pane.gap: invalid value: InvalidValue", text.errors.items[0]);

    var top = try testConfig(
        \\{"chrome": {"tabs": "top"}}
    );
    defer top.deinit();
    try std.testing.expectEqual(.top, top.@"chrome-tabs");
    var side = try testConfig(
        \\{"chrome": {"tabs": "side"}}
    );
    defer side.deinit();
    try std.testing.expectEqual(.sidebar, side.@"chrome-tabs");
    try std.testing.expectEqualStrings("chrome.tabs: invalid value: InvalidValue", side.errors.items[0]);

    var rec = try testConfig(
        \\{"record": {"format": "gif", "fps": 240, "idle": 0, "limit": 30, "dir": "D:\\clips"}}
    );
    defer rec.deinit();
    try std.testing.expectEqual(.gif, rec.@"record-format");
    try std.testing.expectEqual(60, rec.@"record-fps");
    try std.testing.expectEqual(0, rec.@"record-idle");
    try std.testing.expectEqual(30, rec.@"record-limit");
    try std.testing.expectEqualStrings("D:\\clips", rec.@"record-dir".?);
    try std.testing.expectEqual(0, rec.errors.items.len);
    try std.testing.expectEqual(null, rec.recordPreset("demo"));
    var presets = try testConfig(
        \\{"record": {"presets": {"demo": {"cols": 100, "rows": 30, "font_size": 14}, "wide": {"cols": 140, "rows": 40}}}}
    );
    defer presets.deinit();
    try std.testing.expectEqual(2, presets.@"record-presets".items.len);
    const demo = presets.recordPreset("demo").?;
    try std.testing.expectEqual([2]u16{ 100, 30 }, [2]u16{ demo.cols, demo.rows });
    try std.testing.expectEqual(14, demo.font_size.?);
    try std.testing.expectEqual(null, presets.recordPreset("wide").?.font_size);
    // One that's wrong, and none is taken.
    var wrong = try testConfig(
        \\{"record": {"presets": {"demo": {"cols": 100, "rows": 30}, "tall": {"cols": 80}}}}
    );
    defer wrong.deinit();
    try std.testing.expectEqual(0, wrong.@"record-presets".items.len);
    try std.testing.expectEqualStrings("record.presets: invalid value: InvalidValue", wrong.errors.items[0]);
    var mp4 = try testConfig(
        \\{"record": {"format": "mp4", "quality": 80, "bitrate": 800}}
    );
    defer mp4.deinit();
    try std.testing.expectEqual(.mp4, mp4.@"record-format");
    try std.testing.expectEqual(80, mp4.@"record-quality");
    try std.testing.expectEqual(800, mp4.@"record-bitrate".?);
    var rates = try testConfig(
        \\{"record": {"quality": 0, "bitrate": 10}}
    );
    defer rates.deinit();
    try std.testing.expectEqual(60, rates.@"record-quality");
    try std.testing.expectEqual(null, rates.@"record-bitrate");
    try std.testing.expectEqual(2, rates.errors.items.len);
    // Windows has no encoder for it.
    var webm = try testConfig(
        \\{"record": {"format": "webm", "fps": 0}}
    );
    defer webm.deinit();
    try std.testing.expectEqual(.gif, webm.@"record-format");
    try std.testing.expectEqual(1, webm.@"record-fps");
    try std.testing.expectEqual(3, webm.@"record-idle");
    try std.testing.expectEqual(null, webm.@"record-dir");
    try std.testing.expectEqualStrings("record.format: invalid value: InvalidValue", webm.errors.items[0]);
}

test "theme under user colors" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/Dark", .data = "# a theme\nbackground = #111111\nforeground = #222222\npalette = 3=#333333\ncursor-color = #444444\nfont-size = 9\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/Light", .data = "background = \"#eeeeee\"\n" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);

    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator,
        \\{"theme": {"light": "Light", "dark": "Dark"}, "colors": {"foreground": "#333333"}, "font": {"size": 14}}
    , .{});
    defer parsed.deinit();
    var dark = try load(std.testing.allocator, io, parsed.value, .{ .dir = dir });
    defer dark.deinit();
    try std.testing.expectEqual(RGB{ .r = 0x11, .g = 0x11, .b = 0x11 }, dark.background);
    try std.testing.expectEqual(RGB{ .r = 0x33, .g = 0x33, .b = 0x33 }, dark.foreground);
    try std.testing.expectEqual(RGB{ .r = 0x33, .g = 0x33, .b = 0x33 }, dark.palette.colors[3]);
    try std.testing.expectEqual(RGB{ .r = 0x44, .g = 0x44, .b = 0x44 }, dark.@"cursor-color".?.color);
    try std.testing.expectEqual(14, dark.@"font-size");

    var light = try load(std.testing.allocator, io, parsed.value, .{ .dir = dir, .light = true });
    defer light.deinit();
    try std.testing.expectEqual(RGB{ .r = 0xee, .g = 0xee, .b = 0xee }, light.background);
}

test "bundled themes, under a user file of the same name" {
    var mocha = try testConfig(
        \\{"theme": "Catppuccin Mocha", "colors": {"foreground": "#333333"}}
    );
    defer mocha.deinit();
    try std.testing.expectEqual(0, mocha.errors.items.len);
    try std.testing.expectEqual(RGB{ .r = 0x1e, .g = 0x1e, .b = 0x2e }, mocha.background);
    try std.testing.expectEqual(RGB{ .r = 0x33, .g = 0x33, .b = 0x33 }, mocha.foreground);
    try std.testing.expect(bundledTheme("Catppuccin Latte") != null);
    try std.testing.expect(bundledTheme("catppuccin mocha") == null);

    // A user's themes\Catppuccin Mocha wins over the bundled one.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "themes");
    try tmp.dir.writeFile(io, .{ .sub_path = "themes/Catppuccin Mocha", .data = "background = #101010\n" });
    const dir = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(dir);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"theme\": \"Catppuccin Mocha\"}", .{});
    defer parsed.deinit();
    var user = try load(std.testing.allocator, io, parsed.value, .{ .dir = dir });
    defer user.deinit();
    try std.testing.expectEqual(RGB{ .r = 0x10, .g = 0x10, .b = 0x10 }, user.background);
}
