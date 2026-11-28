// Package rpc is the control plane's vocabulary: the JSON-RPC 2.0
// objects that ride in the daemon's Call, Reply, and Notify envelopes,
// and the params and results of every method and notification. The
// ops live with the daemon (internal/daemon); clients in Go use these
// types, and clients in other languages read them as the definition.
//
// Every method is one entry in the daemon's table: a name here, a
// params struct, a result struct, and the op. A client that omits an id
// a method needs gets an error; the daemon fills nothing from context
// yet.
package rpc

import (
	"encoding/json"
	"errors"
	"fmt"
	"strings"
)

// Request is a Call's payload. ID is the caller's; a Reply echoes it.
type Request struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      uint32          `json:"id"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

// Response is a Reply's payload: Result or Error, never both.
type Response struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      uint32          `json:"id"`
	Result  json.RawMessage `json:"result,omitempty"`
	Error   *Error          `json:"error,omitempty"`
}

// Notification is a Notify's payload: an event, with no id and no
// reply.
type Notification struct {
	JSONRPC string          `json:"jsonrpc"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

// Error is a failed call's answer.
type Error struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func (e *Error) Error() string { return e.Message }

// Error codes: JSON-RPC's, and the daemon's own from 1000.
const (
	CodeParse          = -32700
	CodeInvalidRequest = -32600
	CodeMethodNotFound = -32601
	CodeInvalidParams  = -32602
	CodeInternal       = -32603
	// CodeNotFound: no such workspace, tab, pane, or host.
	CodeNotFound = 1000
	// CodeUnsupported: this daemon can't (hosts on a non-Windows daemon).
	CodeUnsupported = 1001
	// CodeFailed: the op ran and didn't work (a child didn't start).
	CodeFailed = 1002
)

// Errorf makes an Error with code.
func Errorf(code int, format string, args ...any) *Error {
	return &Error{Code: code, Message: fmt.Sprintf(format, args...)}
}

// Methods, as the wire names them. The daemon's table has one op per
// name.
const (
	WorkspaceList   = "workspace.list"
	WorkspaceNew    = "workspace.new"
	WorkspaceAttach = "workspace.attach"
	WorkspaceDetach = "workspace.detach"
	WorkspaceKill   = "workspace.kill"
	WorkspaceRename = "workspace.rename"
	WorkspaceResize = "workspace.resize"
	WorkspaceFocus  = "workspace.focus"
	WorkspaceInfo   = "workspace.info"
	TabNew          = "tab.new"
	TabClose        = "tab.close"
	TabRename       = "tab.rename"
	TabLayout       = "tab.layout"
	TabInfo         = "tab.info"
	TabFloat        = "tab.float"
	TabDock         = "tab.dock"
	PaneSplit       = "pane.split"
	PaneFind        = "pane.find"
	PaneMove        = "pane.move"
	PaneKill        = "pane.kill"
	PaneRename      = "pane.rename"
	PaneWrite       = "pane.write"
	PaneText        = "pane.text"
	PaneInfo        = "pane.info"
	PaneResume      = "pane.resume"
	PaneNavigate    = "pane.navigate"
	PaneVisited     = "pane.visited"
	Subscribe       = "subscribe"
	HostConnect     = "host.connect"
	HostAnswer      = "host.answer"
	HostDisconnect  = "host.disconnect"
	HostList        = "host.list"
	ScriptRun       = "script.run"
	ScriptCancel    = "script.cancel"
	ScriptList      = "script.list"
	ConfigGet       = "config.get"
	ConfigReload    = "config.reload"
	ConfigCheck     = "config.check"
	ActionInvoke    = "action.invoke"
	ClientQueue     = "client.queue"
	ClientCopyKeys  = "client.copy_keys"
	DaemonStop      = "daemon.stop"
	DaemonInfo      = "daemon.info"
	HostUpgrade     = "host.upgrade"
	WorkspaceOpen   = "workspace.open"
	WorkspaceExport = "workspace.export"
)

// Notifications. A workspace's viewers get their workspace's without
// subscribing; everyone else subscribes to what it wants.
const (
	EvWorkspaceCreated      = "workspace.created"
	EvWorkspaceDestroyed    = "workspace.destroyed"
	EvWorkspaceChanged      = "workspace.changed"
	EvWorkspaceDetached     = "workspace.detached"
	EvWorkspaceOpen         = "workspace.open"
	EvWorkspaceViewerJoined = "workspace.viewer_joined"
	EvWorkspaceViewerLeft   = "workspace.viewer_left"
	EvTabCreated            = "tab.created"
	EvTabClosed             = "tab.closed"
	EvTabRenamed            = "tab.renamed"
	EvTabSelected           = "tab.selected"
	EvTabFloated            = "tab.floated"
	EvTabDocked             = "tab.docked"
	EvPaneCreated           = "pane.created"
	EvPaneMoved             = "pane.moved"
	EvPaneAttached          = "pane.attached"
	EvPaneExited            = "pane.exited"
	EvPaneTitle             = "pane.title"
	EvPaneRenamed           = "pane.renamed"
	EvPanePwd               = "pane.pwd"
	EvPaneBell              = "pane.bell"
	EvPaneStatus            = "pane.status"
	EvPaneURL               = "pane.url"
	EvHostChanged           = "host.changed"
	EvHostPrompt            = "host.prompt"
	EvScriptOutput          = "script.output"
	EvScriptDone            = "script.done"
	EvConfigChanged         = "config.changed"
	EvClientAction          = "client.action"
	EvDaemonRestarting      = "daemon.restarting"
)

// MatchEvent says whether event name is one pattern asks for: the name
// itself, its group ("host.*"), or everything ("*"). Subscriptions and
// a script's hooks are lists of patterns.
func MatchEvent(pattern, name string) bool {
	switch {
	case pattern == "*", pattern == name:
		return true
	case strings.HasSuffix(pattern, ".*") && strings.HasPrefix(name, pattern[:len(pattern)-1]):
		return true
	}
	return false
}

// Size is a terminal's grid and, if known, its cell size in pixels.
type Size struct {
	Cols  uint16 `json:"cols"`
	Rows  uint16 `json:"rows"`
	CellW uint32 `json:"cell_width,omitempty"`
	CellH uint32 `json:"cell_height,omitempty"`
}

// Area is a tab's space in pixels, which a layout's shares divide, and
// the cell size for panes that haven't reported their own.
type Area struct {
	Width  uint32 `json:"width"`
	Height uint32 `json:"height"`
	CellW  uint32 `json:"cell_width"`
	CellH  uint32 `json:"cell_height"`
}

// Whole is 100% of a split, in basis points.
const Whole = 10000

// Axis is the way a split lays out its children: "row" left to right,
// sharing the width; "column" top to bottom, sharing the height.
type Axis uint8

const (
	Row    Axis = 1
	Column Axis = 2
)

var axisNames = map[Axis]string{Row: "row", Column: "column"}

func (a Axis) String() string {
	if s, ok := axisNames[a]; ok {
		return s
	}
	return fmt.Sprintf("axis %d", uint8(a))
}

func (a Axis) MarshalText() ([]byte, error) {
	s, ok := axisNames[a]
	if !ok {
		return nil, fmt.Errorf("rpc: bad axis %d", uint8(a))
	}
	return []byte(s), nil
}

func (a *Axis) UnmarshalText(b []byte) error {
	for k, v := range axisNames {
		if v == string(b) {
			*a = k
			return nil
		}
	}
	return fmt.Errorf("rpc: axis is row or column, not %q", b)
}

// Direction is where a split puts the new pane beside the old.
type Direction uint8

const (
	Right Direction = 1
	Down  Direction = 2
	Left  Direction = 3
	Up    Direction = 4
)

var directionNames = map[Direction]string{Right: "right", Down: "down", Left: "left", Up: "up"}

func (d Direction) String() string {
	if s, ok := directionNames[d]; ok {
		return s
	}
	return fmt.Sprintf("direction %d", uint8(d))
}

func (d Direction) MarshalText() ([]byte, error) {
	s, ok := directionNames[d]
	if !ok {
		return nil, fmt.Errorf("rpc: bad direction %d", uint8(d))
	}
	return []byte(s), nil
}

func (d *Direction) UnmarshalText(b []byte) error {
	for k, v := range directionNames {
		if v == string(b) {
			*d = k
			return nil
		}
	}
	return fmt.Errorf("rpc: direction is right, down, left, or up, not %q", b)
}

// Axis is the axis a split in direction d lies along.
func (d Direction) Axis() Axis {
	if d == Right || d == Left {
		return Row
	}
	return Column
}

// Node is a tab's layout tree: a pane (Pane set) or a split whose
// children each have a share of it in basis points, summing to Whole.
// On the wire a pane is {"pane": "1.2.3"} and a split {"split":
// {"axis": "row", "children": [{"share": 5000, "from": "1.2.3", "node":
// ...}, ...]}}: the shape a tagged union takes in Zig's std.json.
type Node struct {
	Pane     PaneID
	Axis     Axis
	Children []Child
}

type Child struct {
	Share uint16 `json:"share"`
	// From is the pane this child's space was carved from when it was
	// split off, or zero: laid out whole, joined along an edge, or its
	// origin moved or gone. Closing a pane gives its share back that
	// way (internal/daemon's removeNode). A nonzero From names a pane in
	// a sibling's subtree, never this child's own.
	From PaneID `json:"from,omitzero"`
	Node *Node  `json:"node"`
}

// MaxDepth bounds a tree's nesting, on the wire and in the daemon.
const MaxDepth = 32

var ErrTooDeep = errors.New("rpc: layout nested too deep")

func (n *Node) IsLeaf() bool { return !n.Pane.IsZero() }

// Panes lists the tree's panes in order: left to right, top to bottom.
func (n *Node) Panes() []PaneID {
	if n == nil {
		return nil
	}
	if n.IsLeaf() {
		return []PaneID{n.Pane}
	}
	var ids []PaneID
	for _, c := range n.Children {
		ids = append(ids, c.Node.Panes()...)
	}
	return ids
}

// Clone copies the tree, so a copy can go out while the original changes.
func (n *Node) Clone() *Node {
	if n == nil {
		return nil
	}
	c := &Node{Pane: n.Pane, Axis: n.Axis}
	for _, ch := range n.Children {
		c.Children = append(c.Children, Child{Share: ch.Share, From: ch.From, Node: ch.Node.Clone()})
	}
	return c
}

type splitJSON struct {
	Axis     Axis    `json:"axis"`
	Children []Child `json:"children"`
}

type nodeJSON struct {
	Pane  *PaneID    `json:"pane,omitempty"`
	Split *splitJSON `json:"split,omitempty"`
}

func (n *Node) MarshalJSON() ([]byte, error) {
	if n.IsLeaf() {
		return json.Marshal(nodeJSON{Pane: &n.Pane})
	}
	return json.Marshal(nodeJSON{Split: &splitJSON{Axis: n.Axis, Children: n.Children}})
}

func (n *Node) UnmarshalJSON(b []byte) error {
	return n.unmarshal(b, 0)
}

func (n *Node) unmarshal(b []byte, depth int) error {
	if depth > MaxDepth {
		return ErrTooDeep
	}
	var raw struct {
		Pane  *PaneID `json:"pane"`
		Split *struct {
			Axis     Axis `json:"axis"`
			Children []struct {
				Share uint16          `json:"share"`
				From  PaneID          `json:"from"`
				Node  json.RawMessage `json:"node"`
			} `json:"children"`
		} `json:"split"`
	}
	if err := json.Unmarshal(b, &raw); err != nil {
		return err
	}
	switch {
	case raw.Pane != nil && raw.Split == nil && !raw.Pane.IsZero():
		*n = Node{Pane: *raw.Pane}
	case raw.Split != nil && raw.Pane == nil:
		*n = Node{Axis: raw.Split.Axis}
		for _, c := range raw.Split.Children {
			child := &Node{}
			if err := child.unmarshal(c.Node, depth+1); err != nil {
				return err
			}
			n.Children = append(n.Children, Child{Share: c.Share, From: c.From, Node: child})
		}
	default:
		return errors.New("rpc: a layout node is a pane or a split")
	}
	return nil
}

// Workspace is a workspace's structure: what workspace.new and
// workspace.attach return, and what workspace.changed carries. Focus
// is the daemon's, shared by every viewer: ActiveTab is the tab shown,
// and each tab has the pane that gets input and the one zoomed.
type Workspace struct {
	ID        uint32 `json:"id"`
	Name      string `json:"name"`
	ActiveTab TabID  `json:"active_tab,omitzero"`
	Tabs      []Tab  `json:"tabs"`
}

// Tab is one tab's layout and focus.
type Tab struct {
	ID   TabID  `json:"id"`
	Name string `json:"name,omitempty"` // empty unless renamed
	Tree *Node  `json:"tree"`
	// Focus is the pane that gets input; Zoomed the pane filling the
	// tab, or none.
	Focus  PaneID `json:"focus,omitzero"`
	Zoomed PaneID `json:"zoomed,omitzero"`
	// Recent is the panes that have had the focus, the latest first:
	// moving by direction picks among the panes on that side by it.
	Recent []PaneID `json:"recent,omitempty"`
	// Float is set while the tab floats over another: shown over it,
	// not in a slot of its own. Nil for an ordinary tab.
	Float *Float `json:"float,omitempty"`
}

// Float places a floating tab over its host.
type Float struct {
	// The tab it floats over: same workspace, never itself floating.
	Over TabID `json:"over"`
	// Where, in basis points (of Whole) of the host's tab area, so
	// windows of different sizes show it in the same place.
	Rect FloatRect `json:"rect"`
	// Minimized: off the screen, listed by the window; panes unshown.
	Minimized bool `json:"minimized,omitempty"`
	// Stacking among the host's floats: higher is on top. Raised on
	// focus; only the order means anything.
	Z uint32 `json:"z"`
}

// FloatRect is a float's place in its host's tab area, in basis points:
// X+W and Y+H are at most Whole, W and H at least MinFloat.
type FloatRect struct {
	X uint16 `json:"x"`
	Y uint16 `json:"y"`
	W uint16 `json:"w"`
	H uint16 `json:"h"`
}

// MinFloat is the least a float spans each way: 15% of the area.
const MinFloat = 1500

// DefaultFloat is a new float's place: centered, 60% by 60%.
var DefaultFloat = FloatRect{X: 2000, Y: 2000, W: 6000, H: 6000}

// Validate checks that r fits the area and isn't too small.
func (r FloatRect) Validate() error {
	if r.W < MinFloat || r.H < MinFloat || uint32(r.X)+uint32(r.W) > Whole || uint32(r.Y)+uint32(r.H) > Whole {
		return fmt.Errorf("rpc: float rect %d,%d %dx%d out of range", r.X, r.Y, r.W, r.H)
	}
	return nil
}

// Layout is a tab to build: a tree whose leaves say what to run,
// which tab.new and workspace.new take. On the wire a leaf is
// {"pane": {"command": ..., "cwd": ..., "env": {...}}} and a split
// {"split": {"axis": "row", "children": [{"share": 5000, "node": ...},
// ...]}}, as Node is. Shares that are all zero divide a split equally.
type Layout struct {
	Pane     *PaneSpec
	Axis     Axis
	Children []LayoutChild
}

type LayoutChild struct {
	Share uint16  `json:"share,omitempty"`
	Node  *Layout `json:"node"`
}

// PaneSpec says what a new pane is: of Kind terminal (the default),
// it runs Command (CreateProcessW syntax on Windows; empty for the
// default shell) in Cwd, with Env added to the daemon's environment;
// a browser shows URL, which it must have, and takes no command.
type PaneSpec struct {
	Kind    PaneKind          `json:"kind,omitempty"`
	URL     string            `json:"url,omitempty"`
	Command string            `json:"command,omitempty"`
	Cwd     string            `json:"cwd,omitempty"`
	Env     map[string]string `json:"env,omitempty"`
}

// PaneKind is what fills a pane: a terminal (""), or a browser, whose
// page is the window's and of which the daemon keeps only the url and
// title.
type PaneKind string

const (
	PaneTerminal PaneKind = ""
	PaneBrowser  PaneKind = "browser"
)

// Validate checks a spec: a known kind, and a browser with a url and
// no command.
func (p *PaneSpec) Validate() error {
	switch p.Kind {
	case PaneTerminal:
	case PaneBrowser:
		if p.Command != "" {
			return errors.New("rpc: a browser pane runs no command")
		}
		if p.URL == "" {
			return errors.New("rpc: a browser pane needs a url")
		}
	default:
		return fmt.Errorf("rpc: no pane kind %q", p.Kind)
	}
	return nil
}

func (l *Layout) IsLeaf() bool { return l.Pane != nil }

// Leaves lists the layout's panes in order: left to right, top to
// bottom.
func (l *Layout) Leaves() []*PaneSpec {
	if l == nil {
		return nil
	}
	if l.IsLeaf() {
		return []*PaneSpec{l.Pane}
	}
	var out []*PaneSpec
	for _, c := range l.Children {
		out = append(out, c.Node.Leaves()...)
	}
	return out
}

// Validate checks a layout: splits have at least two children, and
// shares either all zero or summing to Whole. It fills in equal shares
// for the zeros.
func (l *Layout) Validate() error {
	if l == nil {
		return errors.New("rpc: empty layout")
	}
	if l.IsLeaf() {
		return l.Pane.Validate()
	}
	if l.Axis != Row && l.Axis != Column {
		return fmt.Errorf("rpc: bad split axis %d", uint8(l.Axis))
	}
	if len(l.Children) < 2 {
		return errors.New("rpc: a split with fewer than two children")
	}
	var sum int
	for _, c := range l.Children {
		if c.Node == nil {
			return errors.New("rpc: an empty split child")
		}
		sum += int(c.Share)
		if err := c.Node.Validate(); err != nil {
			return err
		}
	}
	switch {
	case sum == 0:
		n := len(l.Children)
		left := Whole
		for i := range l.Children {
			share := Whole / n
			if i == n-1 {
				share = left
			}
			l.Children[i].Share = uint16(share)
			left -= share
		}
	case sum != Whole:
		return fmt.Errorf("rpc: split shares sum to %d, not %d", sum, Whole)
	}
	return nil
}

type layoutSplitJSON struct {
	Axis     Axis          `json:"axis"`
	Children []LayoutChild `json:"children"`
}

type layoutJSON struct {
	Pane  *PaneSpec        `json:"pane,omitempty"`
	Split *layoutSplitJSON `json:"split,omitempty"`
}

func (l *Layout) MarshalJSON() ([]byte, error) {
	if l.IsLeaf() {
		return json.Marshal(layoutJSON{Pane: l.Pane})
	}
	return json.Marshal(layoutJSON{Split: &layoutSplitJSON{Axis: l.Axis, Children: l.Children}})
}

func (l *Layout) UnmarshalJSON(b []byte) error {
	return l.unmarshal(b, 0)
}

func (l *Layout) unmarshal(b []byte, depth int) error {
	if depth > MaxDepth {
		return ErrTooDeep
	}
	var raw struct {
		Pane  *PaneSpec `json:"pane"`
		Split *struct {
			Axis     Axis `json:"axis"`
			Children []struct {
				Share uint16          `json:"share"`
				Node  json.RawMessage `json:"node"`
			} `json:"children"`
		} `json:"split"`
	}
	if err := json.Unmarshal(b, &raw); err != nil {
		return err
	}
	switch {
	case raw.Pane != nil && raw.Split == nil:
		*l = Layout{Pane: raw.Pane}
	case raw.Split != nil && raw.Pane == nil:
		*l = Layout{Axis: raw.Split.Axis}
		for _, c := range raw.Split.Children {
			child := &Layout{}
			if err := child.unmarshal(c.Node, depth+1); err != nil {
				return err
			}
			l.Children = append(l.Children, LayoutChild{Share: c.Share, Node: child})
		}
	default:
		return errors.New("rpc: a layout node is a pane or a split")
	}
	return nil
}

// WorkspaceListResult answers workspace.list.
type WorkspaceListResult struct {
	Workspaces []WorkspaceDesc `json:"workspaces"`
	Panes      []PaneDesc      `json:"panes"`
}

// WorkspaceDesc is a workspace as workspace.list and workspace.info
// describe it.
type WorkspaceDesc struct {
	ID   uint32 `json:"id"`
	Name string `json:"name"`
	// Attached: it has viewers, Viewers of them.
	Attached bool `json:"attached"`
	Viewers  int  `json:"viewers,omitempty"`
	// DetachedAt is when its last viewer left, in unix milliseconds;
	// zero while attached or if it never was.
	DetachedAt int64 `json:"detached_at,omitempty"`
	ActiveTab  TabID `json:"active_tab,omitzero"`
	Tabs       []Tab `json:"tabs"`
}

// PaneDesc is a pane as workspace.list and pane.info describe it. ID
// names its tab and workspace too.
type PaneDesc struct {
	ID PaneID `json:"id"`
	// Kind is the pane's (omitted for a terminal); a browser has URL
	// and Title, and no command, pid, or size.
	Kind    PaneKind `json:"kind,omitempty"`
	URL     string   `json:"url,omitempty"`
	Command string   `json:"command"`
	Name    string   `json:"name,omitempty"` // empty unless renamed
	Title   string   `json:"title,omitempty"`
	Pwd     string   `json:"pwd,omitempty"`
	Cols    uint16   `json:"cols"`
	Rows    uint16   `json:"rows"`
	Created int64    `json:"created"` // unix milliseconds
	PID     uint32   `json:"pid"`
	// Status is what the pane's programs report doing (OSC 7501),
	// oldest update first.
	Status []StatusRecord `json:"status,omitempty"`
	// Resume is what a program in the pane said starts it again (OSC
	// 7577), which a daemon restoring the pane runs.
	Resume *ResumeDesc `json:"resume,omitempty"`
}

// ResumeDesc is a pane's resume record: the command, an argument an
// element, the directory it runs in ("" for the pane's own), and the
// process that reported it.
type ResumeDesc struct {
	Argv []string `json:"argv"`
	Cwd  string   `json:"cwd,omitempty"`
	PID  uint32   `json:"pid"`
}

// PaneResumeResult is what a restored pane is to resume, for `squish
// resume` to run there; no argv if it has nothing, or was asked before.
type PaneResumeResult struct {
	Argv []string `json:"argv,omitempty"`
	Cwd  string   `json:"cwd,omitempty"`
}

// StatusRecord is one program status record: its id (empty for the
// program itself), state (vt.StatusState: idle, working, done, blocked,
// or error), and progress (0 to 100, or -1 for none).
type StatusRecord struct {
	ID       string `json:"id"`
	State    uint8  `json:"state"`
	Progress int8   `json:"progress"`
}

// Created answers tab.new, pane.split, and pane.move with the pane it
// made or moved, which names its tab: the tab's first pane for a
// tab.new of several, and a moved pane's new id.
type Created struct {
	Pane PaneID `json:"pane"`
}

// WorkspaceNewParams: the name ("default" if empty) and the tabs to
// start it with, one layout each; a connection calling it becomes a
// viewer. With no tabs, a connection that then hangs up loses the
// empty workspace. Attach names a workspace whose viewers are to open
// the new one too: once its tabs are up, they get workspace.open, and
// a window attaches it beside what it shows. A script run from a pane
// fills it with the pane's workspace.
type WorkspaceNewParams struct {
	Name   string    `json:"name,omitempty"`
	Tabs   []*Layout `json:"tabs,omitempty"`
	Attach uint32    `json:"attach,omitempty"`
}

// WorkspaceAttachParams adds the caller to workspace ID's viewers,
// beside any it has. Area is what the window gives a tab, which the
// daemon sizes its panes to; zero leaves them as they are. The viewer
// gets pane.attached per pane, then the Workspace result: panes come
// before the structure that refers to them. Each pane's frames follow,
// starting with a full one. Where viewers differ in size a pane takes
// the smallest's, as tmux does.
type WorkspaceAttachParams struct {
	ID   uint32 `json:"id"`
	Area Area   `json:"area,omitempty"`
}

// WorkspaceFocusParams moves a workspace's focus, for every viewer:
// Tab becomes the active tab, Pane the focus of its tab (which is Tab
// if that's given, else the pane's own), and Zoomed, if given, the
// pane zoomed in that tab ("" for none). The other viewers get
// workspace.changed; the caller doesn't, having made the change.
//
// With Direction, the focus goes instead to the pane on that side of
// Pane (of the tab's focused pane, with none given): of the panes
// across that edge, the one focused last, as tmux picks, then the one
// most in line. The tab unzooms unless Zoomed says otherwise. With no
// pane that way nothing changes, the active tab included.
type WorkspaceFocusParams struct {
	Tab       TabID     `json:"tab,omitzero"`
	Pane      PaneID    `json:"pane,omitzero"`
	Zoomed    *PaneID   `json:"zoomed,omitempty"`
	Direction Direction `json:"direction,omitzero"`
}

// WorkspaceFocused is workspace.focus's reply: for a call with a
// direction, the pane that took the focus, or none if there's no pane
// that way.
type WorkspaceFocused struct {
	Pane PaneID `json:"pane,omitzero"`
}

// WorkspaceParams names a workspace: detach, kill, info.
type WorkspaceParams struct {
	ID uint32 `json:"id"`
}

type WorkspaceRenameParams struct {
	ID   uint32 `json:"id"`
	Name string `json:"name"`
}

// WorkspaceResizeParams tells the daemon the caller's tab area, for
// estimating pane sizes in its tabs. The window still resizes each pane
// itself.
type WorkspaceResizeParams struct {
	ID   uint32 `json:"id"`
	Area Area   `json:"area"`
}

// TabNewParams adds a tab: Layout's panes, or one running Command
// (CreateProcessW syntax on Windows; empty for the default shell) in
// Cwd with Env, or of Kind browser showing URL, sized Size if given.
// Name names the tab. The
// workspace's viewers get pane.attached and workspace.changed, then
// the caller gets Created; a viewer's own call focuses the new tab.
type TabNewParams struct {
	Workspace uint32            `json:"workspace"`
	Name      string            `json:"name,omitempty"`
	Layout    *Layout           `json:"layout,omitempty"`
	Kind      PaneKind          `json:"kind,omitempty"`
	URL       string            `json:"url,omitempty"`
	Command   string            `json:"command,omitempty"`
	Cwd       string            `json:"cwd,omitempty"`
	Env       map[string]string `json:"env,omitempty"`
	Size      Size              `json:"size,omitempty"`
}

// TabParams names a tab: close, info.
type TabParams struct {
	ID TabID `json:"id"`
}

type TabRenameParams struct {
	ID   TabID  `json:"id"`
	Name string `json:"name"`
}

// TabLayoutParams replaces a tab's tree, which must hold the same panes:
// a divider was dragged. The viewer gets workspace.changed back.
type TabLayoutParams struct {
	ID   TabID `json:"id"`
	Tree *Node `json:"tree"`
}

// PaneSplitParams starts a pane beside Pane, on side Direction, taking
// Share basis points of its space (half if zero): a terminal running
// Command, or of Kind browser showing URL, as PaneSpec says. Replies as
// tab.new does; a viewer's own call focuses the new pane.
type PaneSplitParams struct {
	Pane      PaneID            `json:"pane"`
	Direction Direction         `json:"direction"`
	Share     uint16            `json:"share,omitempty"`
	Kind      PaneKind          `json:"kind,omitempty"`
	URL       string            `json:"url,omitempty"`
	Command   string            `json:"command,omitempty"`
	Cwd       string            `json:"cwd,omitempty"`
	Env       map[string]string `json:"env,omitempty"`
}

// PaneMoveParams moves Pane to tab Tab of its workspace, along its
// whole Side (right if zero), taking half of it; with no Tab, into a
// new tab after its own. A tab left empty closes. The pane takes its
// new tab's next number: Created names it, and the old id forwards to
// it for as long as the pane lives, so a shell's SQUISH_PANE still
// finds it. The viewers see the old id detach and the new attach
// (pane.attached with moved_from); a viewer's own call focuses the
// pane.
//
// With At, the pane goes beside pane At instead, on Side of it, taking
// half its space (as a split does), in At's tab; Tab and Float don't go
// with it. Within its own tab the pane keeps its id.
//
// With Float, the new tab is born floating: over the pane's tab (or the
// tab that one floats over), else Float.Over, at Float.Rect if given.
type PaneMoveParams struct {
	Pane  PaneID       `json:"pane"`
	Tab   TabID        `json:"tab,omitzero"`
	At    PaneID       `json:"at,omitzero"`
	Side  Direction    `json:"side,omitempty"`
	Float *FloatTarget `json:"float,omitempty"`
}

// FloatTarget is where pane.move floats a pane: both members optional,
// and true on the wire is the same as {}.
type FloatTarget struct {
	Over TabID      `json:"over,omitzero"`
	Rect *FloatRect `json:"rect,omitempty"`
}

func (f *FloatTarget) UnmarshalJSON(b []byte) error {
	if string(b) == "true" {
		*f = FloatTarget{}
		return nil
	}
	type plain FloatTarget
	return json.Unmarshal(b, (*plain)(f))
}

// TabFloatParams floats tab ID over tab Over, or changes how it floats:
// its Rect, whether it's Minimized, and Raise puts it on top of its
// host's other floats. An ordinary tab without Over floats over the
// active tab (or the tab that one floats over). Its own floats move
// onto the new host.
type TabFloatParams struct {
	ID        TabID      `json:"id"`
	Over      TabID      `json:"over,omitzero"`
	Rect      *FloatRect `json:"rect,omitempty"`
	Minimized *bool      `json:"minimized,omitempty"`
	Raise     bool       `json:"raise,omitempty"`
}

// PaneParams names a pane: kill, info.
type PaneParams struct {
	ID PaneID `json:"id"`
}

// PaneWriteParams writes Text to the pane's child as typed.
type PaneWriteParams struct {
	ID   PaneID `json:"id"`
	Text string `json:"text"`
}

// PaneFindParams asks for the paths under the pane's shell's directory
// that fuzzy-match Query (fd and fzf style: files and directories both,
// best first), Limit of them (50; at most 200). Root narrows the search
// to a directory under it (relative, no ".."); Refresh drops the cached
// scan first.
type PaneFindParams struct {
	ID      PaneID `json:"id"`
	Query   string `json:"query"`
	Root    string `json:"root,omitempty"`
	Limit   int    `json:"limit,omitempty"`
	Refresh bool   `json:"refresh,omitempty"`
}

// PaneFindResult is the directory searched, as the host spells it
// (C:\Users\..., /home/...) and home-relative (~/dev/squish), and the
// items that match. An empty Root with Reason set is a pane with
// nothing to search: no-pwd (its shell reported no directory),
// other-host (it reported another host's), or gone (the directory, or
// the shell, is). Total is how many entries the scan has found so far,
// Matched how many the query matches, Scanning whether the scan is
// still running (ask again for more), Truncated whether it stopped at
// its budget, and Tool which scanner ran: fd, or squish's own walk.
type PaneFindResult struct {
	Root      string     `json:"root"`
	Pretty    string     `json:"pretty"`
	Reason    string     `json:"reason,omitempty"`
	Items     []FindItem `json:"items"`
	Total     int        `json:"total"`
	Matched   int        `json:"matched"`
	Scanning  bool       `json:"scanning"`
	Truncated bool       `json:"truncated"`
	Tool      string     `json:"tool"`
}

// FindItem is one match: Path relative to the root searched, with
// forward slashes and no trailing slash; Pos the rune offsets into it
// the query matched, ascending; and Insert what typing it into the
// shell takes: the path relative to the pane's directory (not Root),
// quoted for the pane's shell when it needs it.
type FindItem struct {
	Path   string `json:"path"`
	Dir    bool   `json:"dir"`
	Pos    []int  `json:"pos"`
	Insert string `json:"insert"`
}

// PaneTextParams asks for the text of a pane's screen and scrollback
// without taking it: plain, or with VT the sequences that redraw it.
type PaneTextParams struct {
	ID PaneID `json:"id"`
	VT bool   `json:"vt,omitempty"`
}

type PaneTextResult struct {
	Text string `json:"text"`
}

// PaneRenameParams gives pane ID a name, which windows show in place
// of its title; an empty one gives it its title back.
type PaneRenameParams struct {
	ID   PaneID `json:"id"`
	Name string `json:"name"`
}

// PaneNavigateParams sends browser pane Pane to URL: the daemon keeps
// it, and the pane's viewers get pane.url, each window's browser
// following. The title is dropped until a viewer reports the page's.
type PaneNavigateParams struct {
	Pane PaneID `json:"pane"`
	URL  string `json:"url"`
}

// PaneVisitedParams is a viewer's report that its browser for pane
// Pane is at URL, titled Title: the daemon keeps both, and the pane's
// other viewers and the subscribers get pane.url and pane.title.
type PaneVisitedParams struct {
	Pane  PaneID `json:"pane"`
	URL   string `json:"url"`
	Title string `json:"title,omitempty"`
}

// SubscribeParams says which notifications this connection wants
// beyond its own workspaces': names, "group.*" for a group, or "*" for
// all. It replaces the last subscription.
type SubscribeParams struct {
	Events []string `json:"events"`
}

// Empty is the result of a method that has nothing to say.
type Empty struct{}

// WorkspaceCreatedParams: workspace.created.
type WorkspaceCreatedParams struct {
	ID   uint32 `json:"id"`
	Name string `json:"name"`
}

// WorkspaceOpenParams: workspace.open, to the viewers of the workspace
// a workspace.new named in attach: workspace ID is for them to attach
// as well.
type WorkspaceOpenParams struct {
	ID   uint32 `json:"id"`
	Name string `json:"name"`
}

// WorkspaceDestroyedParams: workspace.destroyed.
type WorkspaceDestroyedParams struct {
	ID uint32 `json:"id"`
}

// WorkspaceDetachedParams ends a viewer's hold on a workspace it didn't
// let go of: killed.
type WorkspaceDetachedParams struct {
	ID     uint32 `json:"id"`
	Reason string `json:"reason"`
}

// WorkspaceViewerParams: workspace.viewer_joined and
// workspace.viewer_left, with how many viewers the workspace has now.
type WorkspaceViewerParams struct {
	ID      uint32 `json:"id"`
	Viewers int    `json:"viewers"`
}

// TabEventParams: tab.created, tab.closed, tab.renamed, and
// tab.selected (the workspace's active tab changed).
type TabEventParams struct {
	ID   TabID  `json:"id"`
	Name string `json:"name,omitempty"`
}

// TabFloatedParams: tab.floated, a tab floated over Over (or moved onto
// it from another host).
type TabFloatedParams struct {
	ID   TabID `json:"id"`
	Over TabID `json:"over"`
}

// PaneCreatedParams: pane.created.
type PaneCreatedParams struct {
	ID PaneID `json:"id"`
}

// PaneMovedParams: pane.moved, to another tab, under a new id.
type PaneMovedParams struct {
	ID   PaneID `json:"id"`
	From PaneID `json:"from"`
}

// PaneAttachedParams starts a pane's attachment to the viewer it goes
// to: a terminal's frames follow, the first a full one, with a Notice
// for its title and pwd if it has them; a browser (Kind) has URL and
// nothing follows. ID places it, for a viewer of several workspaces.
// MovedFrom is the id it had, if it just moved tabs: the viewer's
// attachment under that id is over.
type PaneAttachedParams struct {
	ID        PaneID   `json:"id"`
	MovedFrom PaneID   `json:"moved_from,omitzero"`
	Kind      PaneKind `json:"kind,omitempty"`
	URL       string   `json:"url,omitempty"`
	// Title is a browser's page title as its viewers last reported it.
	Title string `json:"title,omitempty"`
	// Name is the pane's, if it was renamed.
	Name string `json:"name,omitempty"`
	// Command is what the pane runs, for a client that didn't start it.
	Command string         `json:"command"`
	Status  []StatusRecord `json:"status,omitempty"`
}

// PaneExitedParams says the pane's child exited. The viewer gets
// workspace.changed after, with the pane gone from its tab.
type PaneExitedParams struct {
	ID     PaneID `json:"id"`
	Status uint32 `json:"status"`
}

// PaneTitleParams: pane.title, the pane's title as the program set it
// (OSC 0/2), or a browser's page title.
type PaneTitleParams struct {
	ID    PaneID `json:"id"`
	Title string `json:"title"`
}

// PaneRenamedParams: pane.renamed, the pane goes by Name now, or with
// none by its title again.
type PaneRenamedParams struct {
	ID   PaneID `json:"id"`
	Name string `json:"name"`
}

// PaneURLParams: pane.url, a browser pane was sent to URL.
type PaneURLParams struct {
	ID  PaneID `json:"id"`
	URL string `json:"url"`
}

// PanePwdParams: pane.pwd, the pane's working directory as the shell
// reported it (OSC 7; a file:// URI as sent).
type PanePwdParams struct {
	ID  PaneID `json:"id"`
	Pwd string `json:"pwd"`
}

// PaneBellParams: pane.bell, the program rang the bell.
type PaneBellParams struct {
	ID PaneID `json:"id"`
}

// PaneStatusParams: pane.status, a program's status report changed
// (OSC 7501): Status is every record now, oldest update first, as
// PaneDesc carries them.
type PaneStatusParams struct {
	ID     PaneID         `json:"id"`
	Status []StatusRecord `json:"status"`
}

// ClientQueueParams: client.queue asks the viewers of Workspace to
// perform the window action Name (copy_to_clipboard, increase_font_size,
// ...) with Args, a JSON object or nothing: the daemon sends them
// client.action, and every window showing the workspace performs it.
// So an action that changes the workspace is refused: it has a method
// that does it once, for the pane named (DaemonActions). Lua's
// squish.client.queue fills Workspace from what the script runs for.
type ClientQueueParams struct {
	Workspace uint32          `json:"workspace"`
	Name      string          `json:"name"`
	Args      json.RawMessage `json:"args,omitempty"`
}

// ClientCopyKeysParams: client.copy_keys gives the connection's views
// of every pane, now and later, copy mode keys of their own over the
// daemon config's: Keys is copy mode's table (ConfigDesc.CopyKeys), ""
// for the defaults, or null to drop the connection's for the config's.
// A window sends its own daemon's to a host's, so a host's panes take
// the keys of the init.lua where they're pressed.
type ClientCopyKeysParams struct {
	Keys json.RawMessage `json:"keys"`
}

// ClientCopyKeysResult: the lines of the table that didn't parse, which
// were skipped; the rest apply.
type ClientCopyKeysResult struct {
	Skipped []string `json:"skipped"`
}

// DaemonActions are the window actions client.queue refuses, each with
// the method that does the same for one pane, once: a window's own
// would run in every viewer.
var DaemonActions = map[string]string{
	"new_tab":           TabNew,
	"new_split":         PaneSplit,
	"close_surface":     PaneKill,
	"next_tab":          WorkspaceFocus,
	"previous_tab":      WorkspaceFocus,
	"goto_tab":          WorkspaceFocus,
	"last_tab":          WorkspaceFocus,
	"goto_split":        WorkspaceFocus,
	"toggle_split_zoom": WorkspaceFocus,
	"resize_split":      TabLayout,
	"equalize_splits":   TabLayout,
	"float_pane":        PaneMove,
	"float_tab":         TabFloat,
	"dock_float":        TabDock,
	"toggle_floats":     TabFloat,
	"focus_float":       WorkspaceFocus,
}

// ClientActionParams: client.action, to a workspace's viewers.
type ClientActionParams struct {
	Workspace uint32          `json:"workspace"`
	Name      string          `json:"name"`
	Args      json.RawMessage `json:"args,omitempty"`
}

// Hosts: SSH hosts the daemon connects to, on Windows. A host's id is
// stable for its destination while the daemon lives, so a window can
// group by it across reconnects.

// HostState is a host's state as the daemon reports it.
type HostState string

const (
	// HostConnecting: logging in or installing squish.
	HostConnecting HostState = "connecting"
	HostConnected  HostState = "connected"
	// HostFailed: logging in or installing didn't work.
	HostFailed HostState = "failed"
	// HostLost: the connection dropped.
	HostLost HostState = "lost"
	// HostGone: disconnected on request.
	HostGone HostState = "gone"
)

// Host describes a host: host.connect's result, host.list's items, and
// host.changed. Text is a status line while connecting (the server's,
// or ours: "installing squish"), or why it failed, was lost, or went.
// Proxy is the SOCKS5 proxy into the host's network while it's
// connected ("socks5://127.0.0.1:<port>"; names resolve on the host),
// unless the config's host.proxy is false.
type Host struct {
	ID    uint32    `json:"id"`
	Dest  string    `json:"dest"`
	State HostState `json:"state"`
	Text  string    `json:"text,omitempty"`
	Proxy string    `json:"proxy,omitempty"`
	// Build is the id of the build of squish this daemon installed on
	// the host, while connected: a window compares it with the host
	// daemon's own to offer an upgrade (host.upgrade).
	Build string `json:"build,omitempty"`
}

// HostConnectParams logs in to Dest (ssh://[user@]host[:port],
// [user@]host, or a Host alias), puts squish there, and answers with the
// host as it is then; host.changed follows as it goes. A host already
// connected or connecting answers at once with its state. Prompts while
// logging in go to the caller only, as host.prompt; if it hangs up,
// logging in is cancelled.
type HostConnectParams struct {
	Dest string `json:"dest"`
}

// NormalizeDest is a destination as the daemon names hosts: with its
// ssh:// scheme, so one spelled bare is the same host.
func NormalizeDest(dest string) string {
	if strings.Contains(dest, "://") {
		return dest
	}
	return "ssh://" + dest
}

// HostParams names a host: disconnect.
type HostParams struct {
	Host uint32 `json:"host"`
}

// HostListResult answers host.list.
type HostListResult struct {
	Hosts []Host `json:"hosts"`
}

// Choice is the button a prompt was answered with.
type Choice string

const (
	// ChoiceCancel gives up: on logging in for most prompts, on the
	// host for host key prompts.
	ChoiceCancel Choice = "cancel"
	// ChoiceAccept submits the answers, or trusts the host key.
	ChoiceAccept Choice = "accept"
	// ChoiceSkip moves on without this key (passphrase prompts).
	ChoiceSkip Choice = "skip"
)

// HostAnswerParams replies to the last host.prompt for Host: the button
// pressed, and one answer per question. A cancel with no prompt waiting
// gives up on logging in.
type HostAnswerParams struct {
	Host    uint32   `json:"host"`
	Choice  Choice   `json:"choice"`
	Answers []string `json:"answers,omitempty"`
}

// PromptKind says what a host.prompt asks.
type PromptKind string

const (
	PromptPassword    PromptKind = "password"
	PromptPassphrase  PromptKind = "passphrase"
	PromptInteractive PromptKind = "interactive"
	PromptUnknownHost PromptKind = "unknown_host"
	PromptChangedHost PromptKind = "changed_host"
)

// HostPromptParams asks the client whose host.connect is logging in to
// Host something: a password, a passphrase, a keyboard-interactive
// round, or whether to trust a host key (no questions; accept trusts
// it). Text is the body, Detail is shown in a monospace box (a key's
// path, fingerprints), and Error says why the last answer didn't work.
// The reply is host.answer.
type HostPromptParams struct {
	Host      uint32     `json:"host"`
	Kind      PromptKind `json:"kind"`
	Title     string     `json:"title,omitempty"`
	Text      string     `json:"text,omitempty"`
	Detail    string     `json:"detail,omitempty"`
	Error     string     `json:"error,omitempty"`
	Questions []Question `json:"questions,omitempty"`
}

// Question is one field to fill in. Label may run over several lines,
// as keyboard-interactive prompts do; its last line names the field.
type Question struct {
	Label string `json:"label"`
	Echo  bool   `json:"echo,omitempty"`
}

// Scripts: Lua the daemon runs (internal/lua), each in a state of its
// own, against its own method table in process.

// ScriptRunParams starts a script: Source, compiled as chunk Name (a
// file name, for error messages), with Args as squish.args (a JSON
// object). Pane is the pane it runs for, filled into squish.pane_id and,
// through it, tab_id and workspace_id; none for none. The caller gets
// script.output and script.done for it without subscribing, and a
// caller that hangs up before it's done cancels it unless Detach is set.
// The reply comes as soon as it's started; the result comes with
// script.done.
type ScriptRunParams struct {
	Source string          `json:"source"`
	Name   string          `json:"name,omitempty"`
	Args   json.RawMessage `json:"args,omitempty"`
	Pane   PaneID          `json:"pane,omitzero"`
	Detach bool            `json:"detach,omitempty"`
}

// ScriptRunResult answers script.run with the script's id.
type ScriptRunResult struct {
	ID uint32 `json:"id"`
}

// ScriptParams names a script: cancel.
type ScriptParams struct {
	ID uint32 `json:"id"`
}

// ScriptListResult answers script.list.
type ScriptListResult struct {
	Scripts []ScriptDesc `json:"scripts"`
}

// ScriptDesc is a running script.
type ScriptDesc struct {
	ID      uint32 `json:"id"`
	Name    string `json:"name,omitempty"`
	Pane    PaneID `json:"pane,omitzero"`
	Started int64  `json:"started"` // unix milliseconds
	// Detached: it outlives the connection that started it.
	Detached bool `json:"detached,omitempty"`
}

// ScriptOutputParams: script.output, what a script printed. Stream is
// "stdout" (print) or "stderr" (squish.log).
type ScriptOutputParams struct {
	ID     uint32 `json:"id"`
	Stream string `json:"stream"`
	Data   string `json:"data"`
}

// ScriptDoneParams: script.done. OK with Result (what the chunk
// returned, as JSON; null for nothing) when it ran to the end or called
// squish.stop; otherwise Error says what went wrong, with the Lua stack
// trace, or that it was cancelled.
type ScriptDoneParams struct {
	ID     uint32          `json:"id"`
	OK     bool            `json:"ok"`
	Result json.RawMessage `json:"result,omitempty"`
	Error  string          `json:"error,omitempty"`
}

// Config: the daemon's init.lua (internal/config), evaluated at start
// and on config.reload. What it set is described to clients, which
// take the settings they understand and the key bindings; its actions
// run in the daemon.

// ConfigDesc answers config.get and config.check, and config.changed
// carries it after a reload. Path is the file (evaluated or not).
// Settings is the one table squish.config was given, merged, as JSON:
// the daemon takes shell.command, a window the rest. Keymap lists the
// bindings in the order made; Actions the actions. Errors is why the
// last evaluation failed, if it did (what's described is then the last
// good config, or nothing): a missing file isn't an error.
type ConfigDesc struct {
	Path     string          `json:"path"`
	Settings json.RawMessage `json:"settings"`
	Keymap   []Binding       `json:"keymap"`
	// CopyMode holds the bindings whose key starts with "copy-mode:",
	// copy mode's own table, which the daemon applies to its terminals;
	// the window ignores them.
	CopyMode []Binding `json:"copy_mode,omitempty"`
	// CopyKeys is CopyMode as copy mode's table ("key\taction" lines),
	// for a client to hand another daemon with client.copy_keys.
	CopyKeys string       `json:"copy_keys,omitempty"`
	Actions  []ActionDesc `json:"actions"`
	// Workspaces is what squish.workspace.define set, in order.
	Workspaces []WorkspaceDef `json:"workspaces,omitempty"`
	Errors     []string       `json:"errors,omitempty"`
}

// Binding is one squish.bind: Key as it was written (a chord such as
// "ctrl+shift+d", or a sequence of them joined by ">", which the window
// parses), and what it runs: Action
// with Args, a window action by name (new_split, copy_to_clipboard,
// ...) or else a config action to invoke; or Lua, a function the config
// file gave, which the window runs with action.invoke{lua}. Neither is
// an unbind: the key does nothing, even if the window had a default.
// Repeat keeps a sequence's earlier keys pressed once it runs, so its
// last key again runs it again (tmux's bind -r).
type Binding struct {
	Key    string          `json:"key"`
	Action string          `json:"action,omitempty"`
	Args   json.RawMessage `json:"args,omitempty"`
	Lua    uint32          `json:"lua,omitempty"`
	Repeat bool            `json:"repeat,omitempty"`
}

// ActionDesc is one squish.action: Args is its argument spec as given
// ({file = "string"}), for listing.
type ActionDesc struct {
	Name  string          `json:"name"`
	Title string          `json:"title,omitempty"`
	Args  json.RawMessage `json:"args,omitempty"`
}

// ConfigCheckParams evaluates Path (the daemon's own file if empty)
// without applying it, answering with what it would set, or the errors.
type ConfigCheckParams struct {
	Path string `json:"path,omitempty"`
}

// ActionInvokeParams runs a config action, Name with Args, or the
// function binding Lua, for Pane (none if zero): the ids its calls fill
// in, and its ctx. Origin says who asked: key (a window), cli (squish
// do), script (squish.invoke), or api. Like script.run, it answers at
// once with a script id, and the run's output and end come as
// script.output and script.done.
type ActionInvokeParams struct {
	Name   string          `json:"name,omitempty"`
	Lua    uint32          `json:"lua,omitempty"`
	Args   json.RawMessage `json:"args,omitempty"`
	Pane   PaneID          `json:"pane,omitzero"`
	Origin string          `json:"origin,omitempty"`
}

// Build identifies the executable a daemon runs: ID is its build
// directory's name when it sits in one (bin/<id>/squish, as squish-gui
// copies it and hosts install it), else "<size>-<mtime>" as squish-gui
// names its copies; Time is the executable's mtime in unix seconds,
// which orders takeovers: later is newer.
type Build struct {
	ID   string `json:"id"`
	Time int64  `json:"time"`
}

// DaemonInfoResult answers daemon.info: the process, its build, when
// it started, and where it keeps its state (model.json).
type DaemonInfoResult struct {
	PID      uint32 `json:"pid"`
	Build    Build  `json:"build"`
	Started  int64  `json:"started"` // unix milliseconds
	StateDir string `json:"state_dir"`
	// Args are the daemon's command line after `serve`, for the daemon
	// replacing it to run with the same.
	Args []string `json:"args,omitempty"`
}

// DaemonStopParams: with Save, the daemon writes model.json as things
// are and keeps it, so the daemon that starts next restores the
// workspaces (each pane relaunched: the programs end), and tells every
// client daemon.restarting (with Build, the one replacing it) before
// hanging up, so they reconnect. squish upgrade stops a daemon so.
type DaemonStopParams struct {
	Save  bool  `json:"save,omitempty"`
	Build Build `json:"build,omitzero"`
}

// DaemonRestartingParams is daemon.restarting: the build replacing
// the daemon (daemon.stop with save). A client that gets EOF after it
// reconnects rather than reporting the daemon lost; the workspaces
// come back under the same ids.
type DaemonRestartingParams struct {
	Build Build `json:"build"`
}

// WorkspaceOpenNamedParams is the workspace.open method: the workspace
// named Name if one exists, else one made from the config's definition
// of that name (squish.workspace.define). With Attach, a connection
// calling it becomes a viewer. (WorkspaceOpenParams is the event's.)
type WorkspaceOpenNamedParams struct {
	Name   string `json:"name"`
	Attach bool   `json:"attach,omitempty"`
	// Beside names a workspace whose viewers are to open it too, as
	// workspace.new's attach does.
	Beside uint32 `json:"beside,omitempty"`
}

// WorkspaceExportResult is workspace.export's: the workspace as a
// squish.workspace.define call for init.lua.
type WorkspaceExportResult struct {
	Lua string `json:"lua"`
}

// WorkspaceDef is one squish.workspace.define: a workspace by name and
// the tabs to make it with, opened by workspace.open, or at a daemon
// start with nothing to restore when Autostart.
type WorkspaceDef struct {
	Name      string    `json:"name"`
	Tabs      []*Layout `json:"tabs"`
	Autostart bool      `json:"autostart,omitempty"`
}
