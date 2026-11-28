package daemon

import (
	"fmt"
	"maps"
	"os"
	"path/filepath"
	goruntime "runtime"
	"strings"
	"time"

	"github.com/aldehir/squish/internal/resume"
	"github.com/aldehir/squish/internal/rpc"
)

// Resuming programs: the Program Resume Protocol (OSC 7577,
// internal/resume). Every pane starts with a token of its own in
// OSC7577_TOKEN, and a program in it that can be started again where it
// left off says how, signed with the token: a command, and maybe a
// directory. The pane keeps the last such record, model.json with it
// (state.go), and a daemon restoring the model runs the command in the
// relaunched pane instead of leaving a bare shell.
//
// A record goes when its program says so (clear), sends a report that
// can't be kept, or exits; a pane closed takes its record with it. It
// stays when the daemon is what ends.
//
// The command runs from `squish resume` in the pane, which asks for it
// (pane.resume) and starts it from its argument list: no part of a
// report is ever given to a shell to read. Where the reporter was the
// pane's own command, `squish resume` is the relaunched pane's command.
// Where it ran under the pane's shell, the shell starts first, so its
// startup files run, and then runs `squish resume` itself: PowerShell
// and cmd by their own switches, bash and zsh from the hook squish
// shell-integration gives them, which SQUISH_RESUME sets off.

// ModelResume is a pane's resume record, as model.json keeps it.
type ModelResume struct {
	// Argv is the command, an argument an element.
	Argv []string `json:"argv"`
	// Cwd is where it runs: the directory the report named (Reported),
	// else the one its program was in when it reported, where the
	// system says ("" where it doesn't).
	Cwd      string `json:"cwd,omitempty"`
	Reported bool   `json:"cwd_reported,omitempty"`
	// PID owns the record, a process that started at Start (procStart;
	// zero if the system doesn't say), and Time is its report's.
	PID   uint32 `json:"pid"`
	Start int64  `json:"start,omitempty"`
	Time  int64  `json:"time"`
	// First: the owner was the pane's own command, not something its
	// shell ran.
	First bool `json:"first,omitempty"`
}

// resumeEnv is set for a restored shell whose integration is to run
// `squish resume` at its first prompt.
const resumeEnv = "SQUISH_RESUME"

// How often a record's process is looked for, and how long after it's
// found gone the record goes: a program that exits as the daemon does
// (a logoff, a shutdown) was still running, for what's restored.
var (
	resumePoll  = time.Second
	resumeGrace = 2 * time.Second
)

// maxShown is how much of a command a restored pane's first line shows.
const maxShown = 48

// ptyOwner is a pty that can say whether a process is one of its
// child's. A pty that can't takes every pid.
type ptyOwner interface {
	Owns(pid uint32) bool
}

// resumeEnabled says whether panes take resume reports and restored
// panes run them: the config's resume.enabled, on unless set false. A
// daemon with more rights than its user has (elevated, or root) takes
// none unless the config says to.
func (s *Server) resumeEnabled() bool {
	if cfg := s.currentConfig(); cfg != nil {
		if on, set := cfg.Resume(); set {
			return on
		}
	}
	return !elevated()
}

// resumeReport takes a program's resume report. Runs inside term.Write,
// under p.mu.
func (p *Pane) resumeReport(body []byte) {
	if p.token == "" {
		return
	}
	log := p.srv.log
	r, verdict, err := resume.Parse(string(body), p.token, time.Now())
	switch verdict {
	case resume.Ignored:
		log.Debug("resume report ignored", "pane", p.id, "why", err)
		return
	case resume.Rejected:
		log.Info("resume report rejected", "pane", p.id, "pid", r.PID, "why", err)
		p.dropResumeLocked(r.PID)
		return
	}
	// One made before the last taken from the same program arrived late.
	if r.PID == p.resumeLast.pid && r.Time < p.resumeLast.time {
		log.Debug("resume report ignored", "pane", p.id, "why", "older than the last")
		return
	}
	p.resumeLast.pid, p.resumeLast.time = r.PID, r.Time
	if r.Clear {
		p.dropResumeLocked(r.PID)
		return
	}
	if o, ok := p.pty.(ptyOwner); ok && !o.Owns(r.PID) {
		log.Info("resume report rejected", "pane", p.id, "pid", r.PID, "why", "not a process of this pane")
		p.dropResumeLocked(r.PID)
		return
	}
	// A pane relaunched as `squish resume` has that for its process, and
	// its program under it where one can't become the other (Windows):
	// what reports there is still the pane's own command.
	rec := &ModelResume{Argv: r.Argv, PID: r.PID, Time: r.Time, First: r.PID == p.pty.PID() || p.resumedOwn}
	rec.Start, _ = procStart(r.PID)
	if r.Cwd != "" {
		rec.Cwd, rec.Reported = r.Cwd, true
	} else {
		rec.Cwd = procCwd(r.PID)
	}
	p.resume = rec
	p.srv.markDirty()
	// The arguments can hold what a log shouldn't.
	log.Info("resume record set", "pane", p.id, "pid", r.PID, "program", r.Argv[0], "args", len(r.Argv)-1)
	if rec.Start != 0 && !p.resumeWatched {
		p.resumeWatched = true
		go p.watchResume()
	}
}

// dropResumeLocked removes the record pid owns, if the pane's is its.
func (p *Pane) dropResumeLocked(pid uint32) {
	if p.resume != nil && p.resume.PID == pid {
		p.resume = nil
		p.srv.markDirty()
		p.srv.log.Info("resume record cleared", "pane", p.id, "pid", pid)
	}
}

// watchResume drops the pane's record once its process has been gone
// for resumeGrace: a program that exits without clearing it isn't there
// to resume. A daemon that stops inside the grace leaves the record in
// model.json, which is what's wanted of a program that ended with it.
// It returns when there is no record to watch.
func (p *Pane) watchResume() {
	for {
		time.Sleep(resumePoll)
		p.mu.Lock()
		rec := p.resume
		if rec == nil || rec.Start == 0 || p.done {
			p.resumeWatched = false
			p.mu.Unlock()
			return
		}
		p.mu.Unlock()
		if start, ok := procStart(rec.PID); ok && start == rec.Start {
			continue
		}
		time.Sleep(resumeGrace)
		p.mu.Lock()
		if p.resume == rec && !p.done {
			p.resume = nil
			p.srv.markDirty()
			p.srv.log.Info("resume record cleared", "pane", p.id, "pid", rec.PID, "why", "its program exited")
		}
		p.mu.Unlock()
	}
}

// takePending is what the restored pane is to resume, once: nil after,
// and in a pane that has nothing.
func (p *Pane) takePending() *ModelResume {
	p.mu.Lock()
	defer p.mu.Unlock()
	rec := p.pending
	p.pending = nil
	return rec
}

// paneResume answers `squish resume` in a restored pane with the
// command it's to run, and forgets it: a command that fails isn't run
// again.
func (s *Server) paneResume(_ *callCtx, p rpc.PaneParams) (*rpc.PaneResumeResult, error) {
	pn := s.pane(p.ID)
	if pn == nil {
		return nil, errNoPane
	}
	out := &rpc.PaneResumeResult{}
	if term, ok := pn.(*Pane); ok {
		if rec := term.takePending(); rec != nil {
			s.log.Info("pane resuming", "pane", term.paneID(), "program", rec.Argv[0], "args", len(rec.Argv)-1)
			out.Argv, out.Cwd = rec.Argv, rec.Cwd
		}
	}
	return out, nil
}

// spendResumes rewrites model.json without the records about to be
// run, before any is: a command that takes the daemon down with it
// isn't run by the next one too.
func (s *Server) spendResumes(m *Model) {
	spent := false
	for _, mw := range m.Workspaces {
		for _, mt := range mw.Tabs {
			for i := range mt.Panes {
				if mt.Panes[i].Resume != nil {
					mt.Panes[i].Resume = nil
					spent = true
				}
			}
		}
	}
	if !spent {
		return
	}
	if err := s.writeModel(m); err != nil {
		s.log.Error("writing model", "err", err)
	}
}

// resumeLaunch is how a restored pane starts when the model has a
// record for it: the spec to start in place of spec, the record
// `squish resume` will be given, and the pane's first line. A nil
// record is a pane that starts as it would have: resuming is off, the
// directory the report named is gone, or nothing here knows how to
// have the pane's shell run a command once it's up.
func (s *Server) resumeLaunch(mp ModelPane, spec *rpc.PaneSpec) (*rpc.PaneSpec, *ModelResume, string) {
	if mp.Resume == nil || len(mp.Resume.Argv) == 0 || !s.resumeEnabled() {
		return spec, nil, ""
	}
	rec := *mp.Resume
	if rec.Cwd != "" && !isDir(rec.Cwd) {
		if rec.Reported {
			s.log.Info("pane not resumed", "pane", mp.ID, "why", "its directory is gone")
			return spec, nil, ""
		}
		rec.Cwd = ""
	}
	launch := *spec
	// The line is written to the terminal behind the pty's back, and
	// each row it takes is a row ConPTY's idea of the screen is off by:
	// it stays short. squish pane info has the whole command.
	shown := resume.Display(rec.Argv)
	if r := []rune(shown); len(r) > maxShown {
		shown = string(r[:maxShown]) + "..."
	}
	if rec.First {
		launch.Command = selfResume()
		if launch.Command == "" {
			return spec, nil, ""
		}
		if rec.Cwd != "" {
			launch.Cwd = rec.Cwd
		}
		return &launch, &rec, fmt.Sprintf(resumeBanner, shown)
	}
	shell, _ := s.paneCommand(spec)
	command, hook, ok := shellResume(shell, goruntime.GOOS == "windows")
	if !ok {
		s.log.Info("pane not resumed", "pane", mp.ID, "why", "no way to have its shell run a command", "shell", shell)
		return spec, nil, ""
	}
	if hook {
		launch.Env = maps.Clone(spec.Env)
		if launch.Env == nil {
			launch.Env = map[string]string{}
		}
		launch.Env[resumeEnv] = "1"
		return &launch, &rec, fmt.Sprintf(resumeHookBanner, shown)
	}
	launch.Command = command
	return &launch, &rec, fmt.Sprintf(resumeBanner, shown)
}

// selfResume is the command line that runs `squish resume` as a pane's
// own command; "" if the daemon can't name itself.
func selfResume() string {
	if exePath() == "" {
		return ""
	}
	if goruntime.GOOS == "windows" {
		return `"` + exePath() + `" resume`
	}
	// The pty hands this to the user's shell; the path stays out of it.
	return `"$SQUISH_EXE" resume`
}

// shellResume is how the shell a command line starts is made to run
// `squish resume` once its startup files have, and stay: the command
// line to start instead, or hook, for a shell whose integration does
// it (SQUISH_RESUME says to). Not ok for a shell nothing here knows, or
// one already given something to run.
func shellResume(command string, windows bool) (wrapped string, hook, ok bool) {
	name, args := shellOf(command, windows)
	switch {
	case name == "bash" || name == "zsh":
		return command, true, true
	case !windows:
		// The pty runs a command through the user's shell here, which
		// would read the switches below itself.
		return "", false, false
	case name == "pwsh" || name == "powershell":
		for i := 0; i < len(args); i++ {
			a := strings.ToLower(args[i])
			if a == "" || (a[0] != '-' && a[0] != '/') {
				// A script to run.
				return "", false, false
			}
			a = "-" + a[1:]
			if a == "-ec" || a == "-cwa" || len(a) >= 2 && (strings.HasPrefix("-command", a) || strings.HasPrefix("-commandwithargs", a) ||
				strings.HasPrefix("-file", a) || strings.HasPrefix("-encodedcommand", a)) {
				return "", false, false
			}
			for _, valued := range pwshValued {
				if len(a) >= 3 && strings.HasPrefix(valued, a) || a == "-ep" || a == "-wd" {
					i++
					break
				}
			}
		}
		return command + ` -NoExit -Command "& $env:SQUISH_EXE resume"`, false, true
	case name == "cmd":
		for _, a := range args {
			a = strings.ToLower(a)
			if strings.HasPrefix(a, "/c") || strings.HasPrefix(a, "/k") || strings.HasPrefix(a, "/r") {
				return "", false, false
			}
		}
		// /s has cmd drop the outer quotes and run what's left as typed.
		return command + ` /s /k ""%SQUISH_EXE%" resume"`, false, true
	}
	return "", false, false
}

// pwshValued are PowerShell's switches that take a value, which isn't
// a script to run.
var pwshValued = []string{"-executionpolicy", "-workingdirectory", "-windowstyle", "-inputformat", "-outputformat",
	"-configurationname", "-configurationfile", "-settingsfile", "-custompipename", "-version", "-psconsolefile"}

// shellOf is the program a command line starts, by its name alone in
// lower case (no directory, no .exe, no login shell's dash), and the
// arguments after it, split at spaces.
func shellOf(command string, windows bool) (name string, args []string) {
	command = strings.TrimSpace(command)
	var exe, rest string
	if !windows {
		exe, rest, _ = strings.Cut(command, " ")
		return strings.TrimPrefix(exe[strings.LastIndexByte(exe, '/')+1:], "-"), strings.Fields(rest)
	}
	lower := strings.ToLower(command)
	switch {
	case strings.HasPrefix(command, `"`):
		exe, rest, _ = strings.Cut(command[1:], `"`)
	case strings.Contains(lower, ".exe "):
		// CreateProcess takes a path with spaces unquoted.
		i := strings.Index(lower, ".exe ") + len(".exe")
		exe, rest = command[:i], command[i:]
	case strings.HasSuffix(lower, ".exe"):
		exe = command
	default:
		exe, rest, _ = strings.Cut(command, " ")
	}
	name = strings.ToLower(exe[strings.LastIndexAny(exe, `\/`)+1:])
	return strings.TrimSuffix(name, ".exe"), strings.Fields(rest)
}

// isDir says whether path is a directory that's there.
func isDir(path string) bool {
	fi, err := os.Stat(path)
	return err == nil && fi.IsDir()
}

// cleanDir is a directory the system reported, as a path to keep: ""
// unless absolute.
func cleanDir(dir string) string {
	if dir == "" || !filepath.IsAbs(dir) {
		return ""
	}
	return filepath.Clean(dir)
}
