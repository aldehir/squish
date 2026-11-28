# Deferred

Features and fixes we've chosen to leave for later, and why. Move an
item out when it's done.

## Chrome

The window draws its own title bar and session list with Direct2D over
the terminal, from a tree of widgets (`clients/gui/src/ui/`) that
`clients/gui/src/view.zig` builds from the app's state each frame. The
list has two layouts (`chrome.tabs`): a sidebar of workspaces, tabs, and
panes, or the active workspace's tabs in a strip in the title bar with
the sidebar listing workspaces alone (a click on one switches to it);
the title bar's toggle hides the sidebar in either. The sidebar is a
tree: each tab's row folds open to a row per pane, with what its
programs report doing (OSC 7501,
`clients/gui/src/ProgramStatus.zig`), which squish keeps while no window
is attached. Under the hosts, an Agents section lists the panes that
report one, each with its title and status; a press shows the pane.

- **The title bar's tab strip** (`chrome.tabs = "top"`) can't reorder
  tabs by drag or take a pane dragged onto a tab, and the layout isn't
  kept per window or flipped from the palette. Tabs in no workspace (a
  section's) have no row to switch to; they're reached by the keyboard
  or when one becomes active.
- **Fullscreen** (F11, `toggle_fullscreen`) shows the panes alone, with
  the window's gap, corners, margins, and padding or its own (the
  `fullscreen` table), and
  only the key or the palette leaves it: the chrome doesn't come back
  at the top edge under the mouse. `fullscreen.tabs` keeps the title
  bar's strip of tabs (`chrome.tabs = "top"`), always shown: it doesn't
  hide until the mouse is at the top edge, has no button that leaves
  fullscreen, and there's no action to flip it. It isn't kept across
  runs, and there's no config key to start in it.
- **The sidebar's scroll follows nothing.** Its rows scroll with the
  wheel and the overlay scrollbar (`clients/gui/src/ui/Scrollbar.zig`,
  shared with the palette), but switching tabs from the keyboard or the
  palette, or opening one, doesn't bring the row into view, and the
  offset isn't kept across windows. The terminal's scrollback needs the
  frame to carry its length and viewport offset first.
- **Reordering and renaming** tab rows. Rows have a context menu
  (`clients/gui/src/ui/Menu.zig`, built in `App.openMenu`); a tab's
  only closes it.
- **Right-click goes to the program** that tracks the mouse: the frame
  carries only whether it wants motion (`Flags.motion`), not that it
  tracks buttons, so a right click in a pane opens the menu as well as
  reporting. Ghostty gives the click to the program and keeps the menu
  for shift+right-click.
- **The Menu key** opens the focused pane's menu; shift+F10 goes to the
  program. Menus can't be opened on rows from the keyboard.
- **Closing a window with several sessions** doesn't ask.
- **A session whose child exits** closes its row at once, whatever the
  exit status. The mockups keep a failed one open with its status.
- **Keyboard access** to the chrome (focusing the list, UI Automation)
  and default keys for jumping to a tab by number: `goto_tab {index}`
  and `last_tab` are there to bind (`examples/config/tmux.lua` does),
  but Ghostty's alt+1..9 are the shell's and programs' here. The command
  palette (Ctrl+Shift+P) toggles the sidebar and switches workspaces by
  name.
- **The command palette** lists every workspace, window
  command, init.lua action, and host, but no tabs: a tab is reached by
  name only through its workspace, and a minimized float by "Restore
  floats". It doesn't yet put recently used
  entries first, list the Host blocks of `~/.ssh/config` (the daemon
  reads them, but nothing lists them), or take a Lua action's args.
  Its own commands (show the stats, reload the
  config, connect to a host) aren't window actions, so init.lua can't
  bind keys to them.
- **The file picker** (ctrl+shift+i, `pane.find`, the palette's file step)
  takes fzf's plain fuzzy terms, not its operators (`'exact`, `^prefix`,
  `!not`); picks one path (Tab on a file does nothing; a multi-select
  that inserts several is a follow-up); shows no preview; inserts no
  trailing space; and follows the shell's directory only on the pane's
  own host (a shell on a further ssh hop gets the no-directory state).
  The scan reads `.gitignore` only where fd is installed; the walk
  fallback skips dot-names and a short deny list. The box's anchor is
  taken when it opens; a prompt redrawn under it doesn't move it. The palette's
  own keys (arrows and fzf's ctrl+n/p, ctrl+j/k to move; Enter, Tab,
  Backspace, ctrl+r, Esc) are fixed in `App.paletteKey`; a
  `palette_keys` table in init.lua, as copy mode has, would make them
  rebindable.
- **The chrome's colors** come from the configured background and
  foreground at startup. They don't follow a program's OSC 10/11, and
  switching between a light/dark theme pair waits on following the
  system's mode live (see Configuration).
- **Remembering the layout** (sidebar or tabs) and the sidebar width.
  Folding a tab's panes isn't remembered either, nor kept by squish.
- **Pane rows have no close button**; a pane closes from its terminal.
- **Program status shows only its state.** A report's message, title,
  progress, and kind (what a blocked program needs) aren't shown, say in
  a tooltip; nor are records other than the most pressing, and `done`
  stays until the program replaces or clears it, with no notion of the
  user having seen it.
- **The Agents section** lists only the panes this window has: those of
  a hidden workspace aren't there, nor counted. Its rows keep the tabs'
  order (the most pressing doesn't come first), a pane at rest (`idle`)
  stays listed with no icon, and the section can't be folded or turned
  off.
- **Floating tabs** (a tab with `float {over, rect}`: `tab.float`,
  `tab.dock`, `pane.move` with `float`) stop at what the window's
  placement can do in one tab area. A pane dragged into another tab
  (a float, or the tab under one) goes along its edge or beside a pane,
  never in a pane's place: a swap across tabs would move two panes.
  Floats don't float over floats (floating a host moves its floats onto the
  new one), a tab of a session not run in squish can't float (no daemon
  tab to keep it), and a float stays in its workspace. The shown tab's
  browser pages stay live under floats (the renderer draws floats into
  a chain over them), but a float's page under another float is hidden
  for a still picture while that float covers any of it, and the still
  comes out blank (the page is hidden before its capture completes, as
  a dragged browser pane's thumbnail is). Text on floats is grayscale
  antialiased while a browser is shown, like dialogs and menus. A
  dragged pane's thumbnail is copied from the ground, so a float's pane
  drags as its box without its contents.

## Needs app chrome

These wait for UI on top of the chrome (menus, dialogs, banners) rather
than being piecemealed with MessageBox and the like.

- **Clipboard access prompts.** `clipboard-read` and `clipboard-write`
  accept `ask`, Ghostty's default for reads, but treat it as `deny`.
- **Paste protection.** Ghostty asks before pasting text that could run
  commands: unbracketed text with a newline, or any paste containing the
  bracketed-paste terminator `ESC [201~`. We paste without asking. The
  control-byte stripping in `encodePaste` still applies.
- **Select all** in a pane's context menu: squish has no event for it.
- **A field's context menu** (cut, copy, paste) on the host field and a
  workspace's name being edited; a right click there does nothing.
- **Scrollbar.**

## Clipboard and selection

- **HTML clipboard format.** Ghostty's copy puts styled HTML on the
  clipboard alongside plain text (`copy_to_clipboard = mixed`). We copy
  plain text only.
- **Copy on select.** Windows has no selection clipboard, so Ghostty's
  default doesn't carry over directly.
- **Clear selection on copy** (`selection-clear-on-copy`), off by default
  in Ghostty too.
- **Double-click a URL selects the whole URL**, and link detection in
  general (OSC 8 hyperlinks, regex links, ctrl+click to open).
- **Ctrl+triple-click selects a command's output.** Needs shell
  integration (OSC 133).
- **Kitty paste events** (mode 5522). squish encodes pastes itself
  rather than going through libghostty-vt's `handler.paste`, so programs
  that ask for paste events get plain pastes.
- **Large pastes** go to squish as one event, so one over 8 MiB (the
  protocol's largest message) is dropped. squish writes them to the pty
  outside the pane's lock, but its connection reader waits until the
  child reads them.
- **OSC 52 reads** aren't answered. The terminal is in squish, which
  would have to ask the window for the clipboard and wait for it inside
  the program's write.

## Rendering

- **Emoji scaling** to the cell width.
- **Default emoji presentation.** A codepoint like U+2B50 (⭐) is drawn
  by the primary font whenever it has the glyph; only U+FE0F asks for
  Segoe UI Emoji. Ghostty picks emoji presentation from the codepoint.
- **Color layers in the text color** (palette index 0xFFFF) are drawn
  white: color glyphs are cached without their cell's colors.
- **Bitmap and COLRv1 color fonts** (PNG, SVG, gradients) need
  `IDWriteFactory4::TranslateColorGlyphRun`; we only composite COLRv0
  layers. Segoe UI Emoji has those.
- **ClearType's pixel geometry** is always RGB. BGR panels would need the
  subpixels swapped, from the monitor's rendering params or a setting.
- **The system's font smoothing setting** isn't followed:
  `font-antialias` defaults to grayscale whatever Windows uses.
- **Gamma and contrast** tuning for text.
- **ClearType over browser panes.** While a browser pane is placed,
  menus, dialogs, and tooltips draw into a transparent overlay chain,
  where Direct2D can't blend ClearType, so their text is grayscale. A
  tab or zoom that hides every browser pane removes the overlay, so its
  UI draws with ClearType again; the cost is that hiding and showing
  tears the overlay chain down and recreates it (two clear presents).
- **Independent flip for the composition chain.** Its `Present` takes
  `ALLOW_TEARING`, but whether DWM still promotes it to an independent
  flip (maximized, VRR) is unmeasured; it needs a display, not a remote
  session.
- **Distinct underline styles** (double, curly, dotted, dashed).

## Kitty graphics

squish's terminals keep the images (PNGs decoded by Go's `image/png`,
Ghostty's default storage limit of 320 MB a screen). Each image a frame
places goes to the window once, deflated, in pieces (wire.go's `Image`),
and every frame carries the placements in the viewport (`frame.zig`'s
`ImageSender`), which `renderer/image.zig` lays out on the window's grid
for the renderer to draw in kitty's three z layers. Placements at a
cell and Unicode placeholders (`U=1`, `U+10EEEE` cells) are drawn.

- **Relative placements** (`P=`/`Q=`). Ghostty's `renderer/image.zig`
  has the placement walk to port; `ImageSender.gather` skips them.
- **Animation.** Nothing calls `ImageStorage.animationTick` in squish,
  so animated images stay on one frame. Advancing one changes the
  image's generation, which resends it whole.
- **File and temp-file media.** `image_limits` is left at `.direct`.
  Shared memory is POSIX `shm_open`; Windows would need its own scheme.
- **`image-storage-limit`** config; squish's is fixed.
- **Device loss.** Image pixels are freed after upload, so recreating
  textures would need squish to send them again, which nothing asks.
- **A placement's pixel size comes from squish**, from the cell size
  the window last sent, so a font size change draws images at the old
  size until the resize comes back.
- **Images inflate on the connection's reader thread**, which holds
  every pane's frames for the tens of milliseconds a big one takes.

## Terminal and window

- **PSEUDOCONSOLE_INHERIT_CURSOR.** Skipped because the screen starts
  empty.
- **Keyboard protocols under ConPTY.** ConPTY passes a program's kitty
  push and query (`CSI >1u`, `CSI ?u`) and modifyOtherKeys (`CSI >4;2m`)
  through, so the pane's terminal takes them up and answers `CSI ?1u`,
  but the keys go as win32-input-mode records, which conhost encodes in
  plain legacy whatever was asked (ConPTY 1.25: ctrl+i is TAB,
  shift+enter is CR). WSL and `ssh.exe` programs in a local pane are
  told kitty is on and never get it. While 9001 is on, the daemon should
  neither apply nor answer them, which needs a hook in the fork.
- **Win32-input-mode survives a reset.** The daemon tracks 9001 itself
  (libghostty-vt leaves it unknown), so RIS doesn't clear it. Local
  ConPTY sends `?9001l` as it closes; `ssh` to a Windows host from an SSH
  pane that drops before then leaves the shell getting records.
- **Kitty key codes past ASCII.** `unshiftedCodepoint` (`input.zig`)
  lowercases only ASCII; if `MapVirtualKeyW` gives uppercase Cyrillic or
  Latin-1 letters, kitty gets the uppercase code. Unchecked: only the US
  layout was installed.
- **Event meaning across versions.** A host's daemon encodes the keys
  for its panes, and a newer `squish connect` attaches to an older daemon
  still running there (one socket per user). The wire `Version` only
  guards the layout, so a change to what an event's fields mean needs a
  bump too: the GUI sending ctrl keys' plain character (0.3.7) gives
  `CSI 91;5u` for ctrl+[ through an older host daemon.

## SSH

`command = ssh://[user@]host[:port]` (or `squish-gui ssh://...`) opens a
host: the local squish logs in (internal/sshbridge), puts its Linux
build of squish there from `remote/` beside the exe, and bridges the
window to it. The connection is the daemon's: every window shares it,
and it stays when the last window closes, so the next one finds the
host connected without logging in. `squish host connect|ls|disconnect`
drive it from a console.

The sidebar lists every host connected to before (`hosts` in the config
directory), and any the daemon is connecting (from a console, or another
window), each a section like Local: once the daemon has the host
connected, every window bridges to the host's squish to list its
workspaces, each a row that shows, hides, renames, and kills as a local
one does, with the ones the last window showed there attached
(`workspaces` keeps a list per host). A host's header button connects
(a plug) or, once connected, makes a workspace there (`+`); its menu
also disconnects the host. A host nothing uses can be forgotten with
the × that shows on hover.

Icon buttons name themselves in a tooltip once the mouse rests on them
(the system hover time), with the key that does the same where there is
one.

- **Tooltips on the caption buttons.** Left to Windows, whose Snap
  Layouts flyout takes hover over maximize.

- **Reordering hosts.** They're listed in the order first connected to.
- **Auto-scrolling a text field's drag.** Dragging past a field's edge
  scrolls it only as the mouse moves, not on a timer while it's held
  still, as edit controls do.
- **IME composition in text fields.** Committed text arrives as
  WM_CHAR, but the candidate window isn't placed at the caret.
- **Long keyboard-interactive rounds.** One past eight questions is cut
  short.

- **Logging in, in the header.** A host shows `+` from the moment the
  daemon starts connecting, before it's logged in. Sessions left from a
  dead connection aren't dimmed, and sit flat under the host (their
  workspace rows go with the connection) until a new connection there
  shows a tab, which replaces them; one that lists the host but shows
  nothing leaves them.
- **A bridge that fails with nobody waiting** (the window listing a
  connected host's workspaces at startup, say against a host daemon
  from another build) says so only in the log; the host's header shows
  it connected, and the next `+` there tries again with a stand-in that
  shows why.
- **The new session key hint** went with the "New session" button.
  Ctrl+Shift+T opens one in the active session's group.
- **More of `~/.ssh/config`.** The daemon reads Host blocks and
  Include, and acts on `HostName`, `User`, `Port`, `IdentityFile`,
  `IdentitiesOnly`, `IdentityAgent`, the known hosts settings,
  `ConnectTimeout`, `ServerAlive*`, and `ProxyJump`. `Match` blocks
  never apply, `ProxyCommand` is refused rather than bypassed, and a
  jump host's own `ProxyJump` isn't followed. Certificates
  (`CertificateFile`) and `HostKeyAlias` are ignored.
- **Agent forwarding, port forwarding, SFTP.** Only the `ssh -D`
  piece exists: while a host is connected the daemon runs a SOCKS5
  proxy over its connection, on loopback with no auth (`squish host ls`
  shows it; `curl --proxy socks5h://127.0.0.1:<port> http://intranet/`
  reaches what the host reaches, names resolved there; `host.proxy =
  false` turns it off). A reconnect asks for the same port, remembered
  only while the daemon lives. A host's browser panes browse through
  it (Browser panes). `-L` and `-R` forwards, the agent, and SFTP are
  still to do.
- **Launching with an `ssh://` URL** attaches the local workspace too,
  since hosts are reached through the local daemon; the host opens
  beside it.

## Persistent workspaces

Every session runs in squish (cmd/squish), a daemon that holds each
pane's ConPTY and terminal, arranged in tabs (each a layout tree) and
workspaces. The window draws what it sends: frames of each pane's screen
(internal/vt/frame.zig), with scrollback, selection, and copying
done in the daemon; keys, the mouse, and the wheel go back as events
(event.zig). A window attaches the workspace detached last, or a new
one, and mirrors it: closing the window detaches the workspace, closing
a pane ends it. Any number of windows can attach one workspace; each
gets its own frames, a pane takes the smallest window's size, input
comes from any of them, and the active tab, focused pane, and zoom are
the daemon's, shared by all. Each sidebar row is a tab, drawn as its tree of panes,
each under a title strip whose buttons split it or zoom it; a double
click on the title names the pane in its place (`pane.rename`: the
daemon keeps the name, every window shows it, and emptied the title is
back), and one on the rest of the strip zooms it. Dragging the
gap between panes resizes them, and dragging a corner where gaps meet
resizes both ways; dragging a pane by its strip moves it beside another,
along a side of the tab, or into another's place.
`squish tab new`, `split`, and the rest change a workspace from scripts,
attached or not. If squish can't be started, a tab says why.

On SSH hosts it's the same daemon, built for Linux on x86-64 and
carried in `remote/` beside the exe. The local squish installs it as
`~/.cache/squish/bin/<build>/squish` and splices a second connection from
each window to `squish connect` there (its socket is
`/tmp/squish-<uid>/sock`), which lists the host's workspaces as the
first lists the local ones. While a user waits for a pane there, a
session stands in for the host's panes, where logging in asks what it
needs. Where squish can't run (another OS, no gzip, a full disk),
connecting fails and the stand-in says why; ssh.exe in a local tab
still reaches the host. A dropped connection leaves its panes saying
so; the host's button reconnects, reattaches, and replaces them.

- **A daemon that goes** (a crash, `squish upgrade` replacing it, or
  the palette's Restart squish, which is the local daemon's only: a
  host's has no restart as the build it is) comes back from `model.json`: the same workspaces, tabs, and ids,
  each pane relaunched with its command in the directory its shell
  last reported. The programs that ran in them are gone, but for one
  that reported how to start it again (below); the pane's first line
  says which. A crashed daemon restarts only when a window or
  command next connects (a window already attached starts one as it
  reconnects); hosts drop to lost and are logged in to again by the
  next window that wants them, 2FA included. Keeping the programs
  themselves alive across daemons (a holder process per pane) was
  built and parked on branch `pane-holders` as not worth its cost.
- **A program resumes only if it says how** (the Program Resume
  Protocol, OSC 7577, spec 0.5: `squish resume`), and what's kept is
  the least the protocol asks:
  - One record a pane, the last report's. A shell with several
    reporting jobs resumes the one that reported last.
  - A record is spent when its pane is relaunched, and the resumed
    program reports again. A daemon that goes twice before it has
    brings the pane back bare the second time.
  - Under a shell, PowerShell and cmd are started to run it; bash and
    zsh need `squish shell-integration` in their rc file, and say what
    to type without it. Any other shell (nu, fish, `wsl.exe`), or one
    started with a script or command of its own, comes back bare.
  - A reporter must be a process of the pane the system can see: a
    program in WSL or an MSYS shell script reports a pid of another
    numbering and is turned away (WSL programs don't get the token in
    the first place). On Linux one that left for a session of its own
    is too.
  - A report with no directory runs where its program was when it
    reported (read from the process); never the shell's OSC 7
    directory, which anything printed can set, though the shell
    itself still starts there.
  - Nothing asks before a command runs, and there's no allowlist: it
    is on unless `resume = {enabled = false}`, and off for a daemon
    running elevated or as root unless set true. The line a restored
    pane starts with shows the first 48 characters of the command:
    each row of it is a row ConPTY's cursor is off by, as the line
    without a command already was by one.
  - A batch file (`.cmd`, `.bat`: most of what npm installs) is run
    only with arguments cmd.exe takes as plain text.
- **Frames pace to the display the window started on**, when built with
  `-Dmax-fps=0` (the default caps at 300 fps regardless of display). The
  refresh period goes to squish when connecting, not when the window moves
  to another display.
- **A frame that fails to apply** (out of memory, or a bad one) leaves
  the pane wrong until the next full frame, which nothing asks for.
- **A new tab doesn't start in the focused pane's directory**; a split
  does (`pane.split` reads the pane's reported pwd), but `tab.new` names
  no pane to take it from, and the window doesn't pass one. **The bell**
  comes from squish but does nothing.
- **The pwd hook is manual** (`squish shell-integration`, one line in
  the rc file); squish doesn't inject it as Ghostty does with `ENV` and
  `ZDOTDIR`. Bash reports only at the prompt, so a `cd` in a script that
  doesn't return to one goes unseen; PowerShell's hook wraps `prompt`, so
  a profile that redefines it afterwards (oh-my-posh, starship) drops it
  unless the squish line comes last.
- **Link detection** (OSC 8 hyperlinks, regex links, ctrl+click) would
  run in squish over the terminal it holds, marked in frames as search's
  matches are (`internal/vt/search.zig`, frame row highlights).

- **A pane can't be dragged to another tab**, or out into a tab of its
  own, in the window: `pane.move` (`squish pane move`) does it in squish,
  but the drag has no drop target for it.
- **Pane keys unzoom.** Moving focus or resizing from the keyboard while
  a pane is zoomed shows every pane again; there's no Ghostty
  `split-preserve-zoom`, which keeps the newly focused pane zoomed.
- **Dragging a divider resizes the ptys on every move**, so shells
  redraw as it goes; ConPTY copes, but a full-screen program may flicker.
  Holding resizes until the drag ends would need the panes drawn
  scaled or cropped meanwhile.
- **A pane's font size lives in the window** (`Session.font_delta`,
  points on the window's): another window on the workspace draws the
  pane at its own size, and reattaching forgets it. Keeping it in
  squish would need a pane property and its RPC, and viewers at
  different DPIs may want different points anyway.
- **Splits don't inherit a pane's font size.** A new pane starts at the
  window's: `split` arrives later through `workspace.changed`, and
  nothing ties the new pane to the one split.
- **No keyboard default for a pane's font size**: ctrl+alt+plus/minus
  is AltGr+plus/minus on many layouts, which types. ctrl+shift+wheel,
  the palette, and `squish.bind` reach it.
- **Wheel bindings take whole chords from programs**: with the defaults,
  ctrl+wheel and ctrl+shift+wheel never reach the program under the
  pointer (a TUI that zooms on them) until init.lua unbinds them. A
  wheel can't be part of a key sequence.
- **A zoomed pane's pty takes the whole tab's size** while it's zoomed,
  so the others reflow when it's unzoomed.
- **`SQUISH_WORKSPACE` names a local workspace only.** On a host the
  window lists what the last one showed there, or everything.
- **`SQUISH_WORKSPACE` is in every pane's shell**, so a `squish-gui`
  started from a pane shows that pane's workspace alone, as the
  variable has always meant, rather than what the last window showed.
- **A pane is named from its strip only**: no menu entry, palette
  command, or key starts the field, and a float's header (its focused
  pane's title) doesn't take a double click for it. A name isn't in
  `workspace.export`'s Lua or a `PaneSpec`, so a defined workspace
  can't start with one.
- **A new workspace is named `default`**, as the daemon names one made
  without a name, so two made from the sidebar look alike until
  renamed. The daemon could number them.
- **Hidden workspaces say nothing but a tab count.** Their tabs' titles
  and activity aren't shown (the window isn't attached, so it has no
  panes), and nothing says which window has one shown beyond an eye.
- **A tab can't move to another workspace**; `pane.move` stays within
  one, and there is no `tab.move`.
- **Hiding, renaming, and killing a workspace have no keys**: they're
  the sidebar's menu only. The command palette goes to one, showing it
  if it's hidden, and makes one.
- **An empty shown workspace goes when the window hides it** or closes:
  the daemon drops a workspace with no tabs once no window views it, so
  one emptied by closing its tabs lives only while shown.

- **New panes take squish's environment**, from whichever squish-gui started
  it, not the window's (`SQUISH_PANE`, `SQUISH_WORKSPACE`, `SQUISH_EXE`,
  `SQUISH_INSTANCE`, and the daemon's directory leading `PATH` added, and
  whatever `env` a `tab.new` or `pane.split` carries; the window sends
  none). A shell profile that resets `PATH` loses `squish`; `SQUISH_EXE`
  still names it.
- **Only Linux hosts on x86-64.** Others get a tab saying squish can't
  run there: squish would need libghostty-vt built for them with Zig,
  and `remote/` carries none.
- **Nothing shows while a host's squish starts.** The stand-in is blank
  between logging in and the panes coming, which on a first install
  includes sending about 3 MiB.
- **Old builds go at the next daemon start**, locally
  (`%LOCALAPPDATA%\squish\bin\<build>\`) and on hosts
  (`~/.cache/squish/bin/<build>/`), all but the daemon's own; one a
  daemon of another instance still runs from survives on Windows (in
  use) and is removed under it on Unix, where that's harmless.

- **Hosts can still end the daemon.** It runs in a session of its own,
  but systemd-logind with `KillUserProcesses=yes` ends it with the
  user's last login, as it does tmux.
- **A host's panes take the environment of the SSH session that started
  its daemon**, so `SSH_CONNECTION` and the like go stale once that
  connection's gone.
- **Login notices** (banners, "Permanently added") go to squish's log,
  there being no terminal yet to print them in.
- **Nothing reconnects by itself** when a host's connection drops. The
  daemon has the destination and could retry and reopen the bridges.
- **Idle hosts stay connected** for as long as the daemon runs, even
  with no window showing them.
- **Windows sharing a workspace share its colors.** Each window's
  `settings` event sets the terminal's default colors and palette, so
  with two windows on different themes the last to send wins for both.
  Per-window colors would be a remap when the frame is cut.
- **Windows sharing a workspace share its tab.** Both show the active
  tab; per-window views (tmux's grouped sessions) are the model if
  that's wanted. A window showing several workspaces has its own
  current tab among them, so this only bites windows on the same one.

## Search

ctrl+shift+f (`start_search`) opens a card at the pane's top right; the
daemon searches the screen and scrollback with libghostty-vt's `search`
module (`internal/vt/search.zig`) as the needle is typed, frames carry
the matches as row highlights and the count in their header, and the
current match is the selection. A second window on the pane shows the
matches and a pill with the count.

- **Case-sensitive only.** libghostty-vt matches bytes; a smart-case
  toggle on the card would need a lowercased copy of the needle and
  rows, or a change in the fork.
- **No regex, whole-word, or history** of needles.
- **The needle isn't in frames**: another window's pill shows the count
  alone, and a window that reconnects loses the text it typed.
- **The first match is the newest**, wherever the viewport is; the
  window's own cursor isn't a position to search from. Enter steps up
  (older) and shift+Enter down, wrapping at the ends.
- **The card covers the grid's top-right cells**; a row under the strip
  would resize the pty on every open. Scrolling to a match doesn't
  allow for it, so in a narrow pane a match can land under the card.

## Copy mode

tmux's copy mode with its vi keys runs in squish
(`internal/vt/copymode.zig`): ctrl+shift+m (the `copy_mode` action)
puts the focused pane in it. As tmux's, it shows a snapshot: a terminal
of its own with a clone of the screen and its scrollback, which frames
show while the program's output goes on into the pane unseen; a resize
reflows it. The motions are tmux's (window-copy.c, grid-reader.c, checked
against tmux 3.5a), its search too: `/` and `?` open the search card as a
prompt that searches once on Enter, from the cursor, with tmux's smart
case and wrapping, and `n N * #` go on. The frame carries copy mode's
cursor and a flag the strip shows as a `COPY` tag, and its matches as
the search's. init.lua rebinds its keys with
`squish.bind("copy-mode:v", "begin-selection")`, tmux's names working.
A host's panes take the window's keys: the window sends its daemon's
table to each host's squish (`client.copy_keys`, again on every reload),
which looks that connection's keys up in it over the host's init.lua.

- **Regex search.** tmux treats a needle with `^$*+()?[].\` as a POSIX
  extended regex; here every needle is literal (`foo.bar` still finds
  foo.bar). Zig's std has no regex; it wants a small matcher.
- **The position** (`[12/345]` at tmux's top right) isn't shown: the
  frame carries neither the scrollback's length nor the viewport's
  offset (Chrome: "Sidebar scrolling"). The count shows in the card.
- **Refreshing the snapshot**: tmux 3.8's `r` (refresh-now, and the
  automatic refresh it toggles) isn't here; leave and enter again.
- **Kitty images** don't come along into the snapshot (Screen.clone
  doesn't copy them).
- **The prompt for a count** (tmux opens `(repeat) 3` for a digit) and
  `:` (goto-line, which needs another prompt); digits count silently.
- **Emacs keys** (`mode-keys emacs`, its incremental search), the mark
  (`X`, `M-x`), tmux's `append-selection`, `copy-pipe` with a command,
  `select-word`, the OSC 133 output commands, and `-N` counts on bound
  actions. Keys with alt, and ctrl with a named key (`C-Up`), can't be
  named in the table.
- **Words split at tmux's `word-separators`**, fixed; it isn't an option,
  and the mouse still uses `selection-word-chars`.
- **A drag's end copies and leaves** in tmux (`MouseDragEnd1Pane`); here
  it leaves the selection for the keys to go on with.
- **Function bindings** (`squish.bind("copy-mode:x", fn)`) aren't taken:
  the table is the daemon's terminal code, not the config's state.

## Browser panes

A pane is a terminal or a browser (`squish pane split --browser <url>`, or
Open browser in a pane's context menu: a blank one split off its right,
its URL bar ready to type in).
The daemon keeps a browser's url and title; the window fills the pane
with WebView2 in visual mode (`Web.zig`), under its title strip (the
page's title, and the split and zoom buttons) and an address row with
back, forward, reload (stop while loading), and a URL bar (a click
selects it all, and a click in it then places the caret; Enter sends
`pane.navigate`, Escape puts it back); only
the strip drags the pane. A pane keeps its page zoom (Ctrl+wheel,
Ctrl+plus and minus) across reloads, navigations, and its browser closed
while hidden, for every site it goes to, not per site as browsers keep
it; Ctrl+0 in the page puts it back to 100% (not squish's font reset),
and the window going loses it. The mouse is forwarded to the page (a right
click opens the page's own menu, not squish's; the strip and row open
squish's), its keys go to it but for the app's bindings,
and a pane without a browser (no runtime, or one that failed) shows its
title and url and why (`.plans/browser-pane-plan.md`). The URL bar shows
the site's favicon (a globe without one), a dragged pane's picture has
the page in it (`CapturePreview` at drag start), and a page opening a
window on a click (`target=_blank`, `window.open`) splits its pane with
a browser pane to the right, or navigates in place where the pane can't
be split; one its script opens by itself (a timer, on load) opens
nothing. A window that follows a url squish sent shows where the page
lands but reports only the title, so two windows on a site that bounces
to a fresh url each load don't send each other round.
A browser hidden (tab switched away, another pane zoomed) longer than
`browser.idle` seconds (600; 0 never) is closed, and opens its url again
when shown. Camera, microphone, and location requests are denied
without asking; other permissions (notifications, clipboard read, ...)
ask in the window's dialog, "<site> wants to <...>" with Deny and Allow,
one question at a time per pane (a second while one is open is denied,
as is one while another dialog is up). A clicked Allow or Deny is kept
for the site, as browsers keep them; Escape, or the dialog going any
other way (replaced, its pane gone), denies that request alone
(`SavesInProfile` false), so the site asks again next time.

A browser pane in a host's workspace browses the host's network: its
WebView2 environment is the host's
(`%LOCALAPPDATA%\squish\webview\host-<hash of dest>`, cookies apart from
local's and kept per destination), started with `--proxy-server=` the daemon's SOCKS proxy
plus `--host-resolver-rules="MAP * ~NOTFOUND , EXCLUDE 127.0.0.1"`,
`--proxy-bypass-list="<-loopback>"`, and
`--force-webrtc-ip-handling-policy=disable_non_proxied_udp` (SOCKS
carries TCP only; WebRTC must not send UDP from here), so every
connection and name lookup happens on the host, localhost and
127.0.0.0/8 included (a dev server on the host is
`http://localhost:3000`). With the proxy
off (`host.proxy = false`) the folder is still the host's but pages go
out locally. A browser keeps the arguments it started with, and a
second environment on the folder silently joins it, so when a host is
lost, disconnected, or comes back on another port, the window closes
its views, waits for the browser process to exit
(`BrowserProcessExited`), and the panes say "Reconnecting the host's
browser…" until the next one starts by itself.

- **A host's browser is untested against a real host.** The arguments
  were tried in a throwaway WebView2 harness against `internal/socks`
  on loopback: a name only the proxy knew loaded, example.com went
  through it by name, a second environment on a running folder with
  other arguments joined the old browser (pid 0, never navigated), and
  after the views closed `BrowserProcessExited` came within 250 ms and
  the next environment used its new proxy. The window's reconnect path
  (`Web.hostChanged`, `retire`) ran only in unit tests of its decision.
- **WebView2's own traffic goes through the host too**: SmartScreen,
  `config.edge.skype.com`, and `edge.microsoft.com` lookups are dialed
  through the proxy, so a host without internet makes them fail.
- **No `browser.follow`**: two windows on one browser pane always
  follow each other's navigation (the plan's open question).
- **A host browser's pid is a guess while it starts**: the window learns
  it from its first WebView; an environment retired before any (or
  after a crash it hasn't heard of), or whose pid is no longer a
  running `msedgewebview2.exe`, is dropped at once, not waited on.
- **A browser that never exits** (another window with a WebView on the
  same host's folder, or a hung one) leaves the panes saying
  "Reconnecting…": a click there stops waiting, lets the old
  environment go, and the next placement makes a new one, which may
  join the old browser and its old proxy if it still runs.
- **No find in page**: `ICoreWebView2Find` waits for the terminal's
  own search (Persistent workspaces: "Search and link detection"), so
  both use one find bar rather
  than the browser getting one of its own.
- **An idle-closed browser comes back as a new page**: its url opens
  again, but its history (back and forward), scroll, and form state are
  gone. A browser asking a permission question isn't closed while it
  asks.
- **Permission answers are WebView2's to keep**: a clicked Allow or
  Deny is saved in the profile and the site isn't asked again; there's
  no list of sites' permissions to change one. A kind WebView2 can't name (`unknown`, or
  newer than its 1.0.4258.31 header) is denied. A page in a pane whose
  tab isn't shown still asks, over the tab that is.
- **A narrow URL bar has no site icon**: under four icons' width of
  text, the favicon (or globe) goes; the sidebar always shows a globe.
- **A dragged browser pane's picture is its strip over an empty box**
  until `CapturePreview` comes back (tens of ms); the page in it is as
  it was when the drag began.
- **A hidden tab's preview shows a browser pane as a labelled box**
  (favicon and title), its page only if a drag happened to leave a
  picture: WebView2 can't be captured while hidden. A capture at
  switch-away, or `CapturePreview` of a hidden control, would fill it.
- **A failed browser comes back on a click** in its stand-in or Enter
  in its URL bar; a crash shows only the last page's title and url.
- **Untried on a real display**: modifier chords into a page (posted
  keys can't fake the modifier state; bindings reach the keymap through
  `AcceleratorKeyPressed`, tried with an unmodified F-key), IME in a
  page, the page's cursor, and a DPI change across monitors
  (`RasterizationScale`) were checked only by reading the code.
- **A narrow pane's URL bar** is cut short with an ellipsis; at rest it
  drops `https://`, so the host comes first; when the bar itself would
  be under 140 DIPs the history buttons go (a half-width pane at 1300
  px wide loses them; zoom the pane to get them back).

## Recording

`toggle_recording` (the palette's "Record pane", a pane's menu, or a key
init.lua binds) records the focused terminal pane to an animated GIF or
an MP4 (`record.format`, or the action's `format`), as the window draws
it: on the frames the recording wants, the renderer draws the pane
first and alone (square, no border or shadow, nothing of the window
over it), reads its viewport back, and hands it to
`clients/gui/src/record/Recorder.zig`, whose thread encodes it
(`record/gif.zig`: the box of changed pixels a frame, a color table
each, no dither; or `record/mp4.zig`: H.264 from Windows' encoder,
through Media Foundation's sink writer, the GPU's where it takes the
size). The strip says `REC`, then `SAVE` while the thread
finishes; the file (`record.dir`, or `squish` under Videos) then goes on
the clipboard as a file and as its path. An idle pane adds no frames,
and a pause over `record.idle` is cut to it.

`stage_pane {preset}` shows the focused pane alone, centered in its
tab's area, at one of `record.presets`' grid and font size (the window
places it so; squish hears a resize), so a recording of it is the same
size whatever the window's; `toggle_recording {preset}` stages its pane
for as long as it records, starting once the daemon's frames at the new
size have come. The palette lists both for each preset.

- **A preset's pixels follow the display's scale**: its font size is in
  points, so the same preset records larger at 150% than at 100%. A
  cell size in pixels would fix the picture across machines.
- **A preset that doesn't fit the window** is refused, with a line in
  the log and nothing shown; the window isn't resized to make room.
- **A stage is this window's alone**, and isn't kept: another window on
  the workspace sees only the pane's new size, and the stage goes when
  the keys move to a pane it hides (as a zoom does), or with the window;
  a recording that staged its pane ends with the stage. The tab's other
  panes keep their sizes unseen meanwhile.
- **Staging has no menu entry** and no key; the palette and `squish.bind`
  reach it. A recording waiting for its staged pane's frames shows
  nothing until it starts (toggling again cancels it).
- **An MP4 that can't be made says so only in the log.** Its encoder
  is made on the recording's thread, so a Windows without one (an N
  edition without the Media Feature Pack) starts the recording, shows
  `REC` for a moment, and stops; the action has already returned true.
- **An MP4's frame rate comes out constant**, `record.fps`: the frames
  go in with their own times, but the encoder fills between them, so
  an idle stretch costs a little where a GIF's costs nothing, and
  `record.fps` barely changes its size. Its picture is cropped a pixel
  to even sizes.
- **An MP4 is encoded by quality** (`record.quality`, 60), which the
  software encoder and this machine's GPU take; an encoder that
  doesn't know the mode isn't told apart, and spends a budget from
  the picture's size instead (a bit a second a pixel). `record.bitrate`
  sets a fixed budget in its place. Neither is per recording: the
  action takes no quality.
- **No WebM**: Windows has no encoder for it.
- **Browser panes** aren't recorded: the window doesn't draw their
  pages. `Windows.Graphics.Capture` would.
- **A hidden pane records nothing.** While its tab isn't shown, another
  pane is zoomed, or the window is minimized, the last frame holds (and
  the idle cut shortens the gap). Drawing it anyway would need a
  placement of its own, as the tab preview has.
- **The picture is the pane's size at the start**, in device pixels: a
  pane resized later is cropped, or padded with its background at the
  right and bottom; nothing is scaled down, so a large pane makes a
  large file. A font size change mid-recording is recorded as drawn.
- **The cursor doesn't blink** in a pane being recorded, on screen or
  in the file: each blink would be a frame. It does go hollow in the
  file whenever the pane loses the keys (the palette opening, another
  pane or window focused), since the file is the pane as drawn.
- **ClearType fringes are recorded** as drawn, with
  `font.antialias = "cleartype"`; grayscale records cleaner.
- **More than 255 colors in a frame's changed box** are cut down to
  fit (median cut, no dither), so a kitty image or a wide gradient
  bands.
- **No key by default**, and no notice of where the file went beyond the
  clipboard and the log.
- **One recording per window**, of the pane focused at the start; there
  is no `squish pane record` to record a named pane, and as with every
  `client.action`, `squish.client.queue("toggle_recording")` runs in
  each window viewing the workspace.
- **A recording still saving holds the next**: toggling while the strip
  says `SAVE` does nothing.
- **A window closed while recording** waits for the file to be written,
  and leaves the clipboard alone.

## Scripting

`squish do` runs Lua in the daemon (internal/lua, gopher-lua): the
`squish` table calls any method of the control plane in process, with
the pane, tab, and workspace the script runs for filled into the ids
it leaves out. `init.lua` (internal/config) is a state of its own that
lives as long as the daemon: `squish.config` sets the settings, `squish.bind`
the keys, and `squish.action` the actions that `squish do <name>`, bound
keys, and `squish.invoke` run (`action.invoke`, which runs as a script).
Scripts and `init.lua` see the daemon's events (`squish.on`, `squish.wait`),
sleep and set timers, run programs (`squish.exec`), and ask the windows on
their workspace to act (`squish.client.queue`): each hook or timer call is
a task on a goroutine with a thread of the state, and a baton lets one
run Lua at a time, so a blocking call lets the others run.

- **An event nobody waits for yet is dropped**: a script that causes an
  event and then calls `squish.wait` could miss one that came in between,
  if the cause were as quick as a few Lua instructions. Keeping recent
  events for a late `wait` would need a rule for how recent.
- **`squish.wait` filters are tables of equal fields** only; a function
  filter would need to run under the baton in the dispatcher.
- **A run ending kills the processes it started**, and a running process
  doesn't keep a run alive: `squish.exec.start` then returning kills it.
  A `detach` option could leave it running.
- **`squish.exec` kills the process alone**, not what it started (a
  killed `cmd.exe`'s `ping` runs on, holding the pipes for up to a
  second).
- **`pane.clipboard`** (OSC 52 writes) isn't an event; viewers get the
  Notice.
- **A `client.action` runs in every window viewing the workspace**, on
  each one's own focus, so `client.queue` refuses the actions that
  change the workspace (`rpc.DaemonActions`: their methods do it once,
  for the pane named) and takes the window-local ones: clipboard and
  font size, the window's and its focused pane's. Sending one to a single viewer (the one that last sent
  input, say) would need the daemon to track that.
- **Hooks in `init.lua` can't fall back to a window**: `squish.on` runs
  in the daemon; there's no `client.on`.

- **`ctx.client_id`** isn't filled in: connections have no ids, so an
  action can't tell which window pressed its key.
- **A key's function runs for the local daemon only.** A function binding
  pressed while a host's pane is focused runs with no pane, since the
  local `init.lua` doesn't know the host's panes. A key bound to an
  action by name runs it in the host's daemon, from the host's
  `init.lua`, which nothing copies there: a host without the action
  logs the failure and the key does nothing.
- **Bound keys can't fall through** to the program: a function binding
  or an action binding always consumes its key, since the key has left
  the window by the time Lua runs.
- **A failed `init.lua` is reported in the log and by `squish config
  show`** only; a window started under one shows the defaults with no
  banner (see Needs app chrome).
- **Lists come back as objects when empty**: an action returning
  `squish.workspace.list{}.workspaces` with no workspaces prints `{}`.

- **No `io` library.** `print` is a script's stdout and `squish.log` its
  stderr, one `script.output` each; there's no `io.write`, `io.read`,
  or file access beyond `dofile` and `require`.
- **`pcall` catches `squish.stop`**, which ends a run by raising a
  sentinel error, so a script that wraps it in `pcall` runs on.
- **Empty Lua tables are JSON objects**, so a method that takes a list
  can't be given an empty one; `tabs = {}` fails where no tabs would.
- **`squish.layout.pane{name}`** is passed through and ignored: panes
  have no name.
- **A script's `workspace.new` needs tabs.** With none, the workspace
  would have no viewer to keep it; `squish.tab.new` can't add to it
  first.

## Configuration

The daemon's `init.lua` (`squish config path`) is the configuration:
`squish.config{...}` is one table the daemon hands every window
(`config.get`), which `Config.zig` maps onto its fields (fonts, colors,
themes, padding, word characters, clipboard, ssh); the daemon keeps
`shell.command`. Themes stay Ghostty theme files, looked up beside
`init.lua`, then among the bundled ones (embedded in squish-gui.exe,
`embedThemes` in its build.zig). `squish.bind` lays bindings over
`binding.zig`'s defaults. The daemon evaluates the file again when it
or a `.lua` beside it changes (`internal/daemon/watch.go` polls once a
second) and on `squish config reload`; `config.changed` carries the
result to every window, which takes up the keys and builds its config
again (`Window.applyConfig`: theme, chrome scale, a new `Grid` when the
font changed, every session's colors), and shows what's wrong with it
in a strip under the title bar (`App.setNotice`): a file that failed to
load, with the last good config kept, or settings it couldn't take.

- **The notice shows first lines only**, four at most, and nothing of a
  Lua error's trace; `squish config show` has the daemon's in full. It's
  dismissed by its button alone (no key), and isn't an element of the
  keyboard's.
- **The window's own warnings** (unknown keys, bad values) go only to
  the notice and the window's stderr: the daemon doesn't know the
  settings' schema, so `squish config show` and `check` can't list them.
- **Settings sessions read at their start** don't change for the ones
  running: `ssh.terminfo` (the TERM a host was logged in to with), and
  a pane's `browser.idle` timer already armed.
- **A font-size change on reload** resets what ctrl+plus/minus set,
  as Ghostty's does; a pane's own difference stays.
- **Watching the config polls**, so a change shows within a second or
  two; `ReadDirectoryChangesW` would be instant, at the cost of its own
  code per platform and of handling editors that rename over the file.
- **Following light/dark changes** live (`WM_SETTINGCHANGE` with
  "ImmersiveColorSet"), and reporting them with mode 2031
  (`CSI ?997;1n`/`2n`). The mode is read once at startup.
- **Font fallback families.** Ghostty uses every `font.family` after the
  first as a fallback ahead of the system's; we use the first one that's
  installed and fall back through DirectWrite.
- **Key modes** (Rex's `resize/left`, entered and left by actions), and
  Ghostty's physical-key triggers: chords are virtual keys with
  modifiers only.
- **A sequence under way shows nothing**: Rex hints the keys that can
  follow; a strip or tooltip here needs chrome. And a key that's not
  in the sequence is dropped with it, not sent on (while a `repeat:`
  binding's prefix is kept, such a key does go on, as tmux's does).
- **Repeat time** is 500 ms (`App.repeat_ms`), tmux's default, with no
  setting for it.
- **Unbinding by prefix** (`squish.unbind("ctrl+b>*")`), and `ctx` for a
  function bound to a sequence doesn't say which keys ran it (Rex's
  `ev.prefix`): one function per sequence for now.
- **`chrome.layout`** (sidebar or tabs) waits on the tabs layout.
- **A window attached to a host keeps the local settings**; a host's
  `init.lua` can't restyle the panes drawn from it.
- **CLI overrides** (`--key=value`) and `+list-themes`.
