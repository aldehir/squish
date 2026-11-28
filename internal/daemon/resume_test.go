package daemon

import (
	"encoding/base64"
	"fmt"
	"os"
	"os/exec"
	goruntime "runtime"
	"strings"
	"testing"
	"time"

	"github.com/aldehir/squish/internal/pty"
	"github.com/aldehir/squish/internal/resume"
	"github.com/aldehir/squish/internal/rpc"
)

// report is a resume report as a program holding token writes it: pid's
// command argv, or its clear with none.
func report(token string, pid uint32, extra string, argv ...string) string {
	body := fmt.Sprintf("pid=%d:time=%d", pid, time.Now().Unix())
	if len(argv) == 0 {
		body += ":clear=1"
	} else {
		elems := make([]string, len(argv))
		for i, a := range argv {
			elems[i] = base64.StdEncoding.EncodeToString([]byte(a))
		}
		body += ":argv=" + strings.Join(elems, ",")
	}
	return "\x1b]7577;" + resume.Sign(body+extra, token) + "\x1b\\"
}

// resumeOf is what pane.info says the pane would resume.
func (w *window) resumeOf(pane PaneID) *rpc.ResumeDesc {
	w.t.Helper()
	var d rpc.PaneDesc
	if _, err := w.call(rpc.PaneInfo, rpc.PaneParams{ID: pane}, &d); err != nil {
		w.t.Fatal(err)
	}
	return d.Resume
}

// TestResumeRecord checks a pane keeps the last report signed with its
// token, and drops it on a clear or a report that can't be kept.
func TestResumeRecord(t *testing.T) {
	if elevated() {
		t.Skip("resuming is off for an elevated daemon")
	}
	h := newHarness(t)
	w := h.window()
	pane := w.newWorkspace()
	token := h.spawned(0).Env[resume.TokenEnv]
	if len(token) < 22 {
		t.Fatalf("the pane's token is %q", token)
	}
	p := h.pty(0)
	has := func(want string) {
		t.Helper()
		eventually(t, "resume "+want, func() bool {
			r := w.resumeOf(pane)
			if want == "" {
				return r == nil
			}
			return r != nil && strings.Join(r.Argv, " ") == want
		})
	}

	// Output that isn't the pane's program's sets nothing.
	p.emit(report("not-this-pane's-token-at-all", 500, "", "evil"))
	p.emit("\x1b]7577;pid=500:time=1:argv=ZXZpbA==\x1b\\")
	p.emit(report(token, 500, "", "nvim", "-S", "a b"))
	has("nvim -S a b")
	if r := w.resumeOf(pane); r.PID != 500 {
		t.Errorf("record of pid %d", r.PID)
	}
	// The last report is the record; another program's clear isn't its.
	p.emit(report(token, 501, "", "lazygit"))
	has("lazygit")
	p.emit(report(token, 500, ""))
	p.emit(report(token, 501, "", "lazygit", "-p", "x"))
	has("lazygit -p x")
	p.emit(report(token, 501, ""))
	has("")

	// A report that can't be kept takes its program's record with it.
	p.emit(report(token, 502, "", "tig"))
	has("tig")
	p.emit(report(token, 503, "", "./relative"))
	p.emit(report(token, 502, ":need=later", "tig"))
	has("")

	// The pane's own command is marked: it's relaunched as one.
	p.emit(report(token, p.PID(), "", "htop"))
	has("htop")
	pn := h.srv.pane(pane).(*Pane)
	pn.mu.Lock()
	first := pn.resume.First
	pn.mu.Unlock()
	if !first {
		t.Error("the pane's own process isn't its first")
	}
}

// TestResumeOff checks resume.enabled = false gives panes no token and
// takes no report.
func TestResumeOff(t *testing.T) {
	h, _ := newConfigHarness(t, `squish.config{ resume = { enabled = false } }`)
	w := h.window()
	pane := w.newWorkspace()
	if token, ok := h.spawned(0).Env[resume.TokenEnv]; ok {
		t.Fatalf("a token %q with resuming off", token)
	}
	h.pty(0).emit(report("", 500, "", "nvim") + "seen")
	w.until(pane, "seen")
	if r := w.resumeOf(pane); r != nil {
		t.Errorf("a record with resuming off: %+v", r)
	}
}

// TestResumeRestore checks model.json keeps the records and a daemon
// restoring it starts each pane to run its own: the pane's command as
// `squish resume`, a shell's program from the shell, each handed its
// command once.
func TestResumeRestore(t *testing.T) {
	if elevated() {
		t.Skip("resuming is off for an elevated daemon")
	}
	dir, cwd := t.TempDir(), t.TempDir()
	h := newStateHarness(t, dir)
	w := h.window()
	shell := w.newWorkspace()
	a, own := w.split(shell, Right, 5000, "nvim notes.txt")
	w.absorb(a)
	a, gone := w.split(shell, Down, 5000, "")
	w.absorb(a)
	inCwd := ":cwd=" + base64.StdEncoding.EncodeToString([]byte(cwd))
	missing := ":cwd=" + base64.StdEncoding.EncodeToString([]byte(cwd+"-gone"))
	h.pty(0).emit(report(h.spawned(0).Env[resume.TokenEnv], 600, inCwd, "claude", "--resume", "$(reboot); x"))
	h.pty(1).emit(report(h.spawned(1).Env[resume.TokenEnv], h.pty(1).PID(), "", "nvim", "-S", "s.vim"))
	h.pty(2).emit(report(h.spawned(2).Env[resume.TokenEnv], 601, missing, "lazygit"))
	records := func(m *Model) map[PaneID]*ModelResume {
		out := map[PaneID]*ModelResume{}
		for _, mp := range m.Workspaces[0].Tabs[0].Panes {
			if mp.Resume != nil {
				out[mp.ID] = mp.Resume
			}
		}
		return out
	}
	m := waitModel(t, dir, func(m *Model) bool { return len(records(m)) == 3 })
	if r := records(m)[shell]; r.First || !r.Reported || r.Cwd != cwd || r.PID != 600 {
		t.Errorf("the shell's record: %+v", r)
	}
	if r := records(m)[own.Pane]; !r.First {
		t.Errorf("the command's record: %+v", r)
	}
	if b, _ := os.ReadFile(dir + "/model.json"); strings.Contains(string(b), h.spawned(0).Env[resume.TokenEnv]) {
		t.Error("model.json has a pane's token")
	}

	h2 := newStateHarness(t, dir)
	h2.restoreFrom(dir)
	byPane := map[string]pty.Options{}
	for i := range 3 {
		o := h2.spawned(i)
		byPane[o.Env["SQUISH_PANE"]] = o
	}
	// The shell's: started by the shell, once its startup files have run.
	o := byPane[shell.String()]
	wrapped, hook, ok := shellResume(pty.DefaultCommand(), goruntime.GOOS == "windows")
	switch {
	case !ok:
		t.Logf("no way to resume in %s here", pty.DefaultCommand())
	case hook:
		if o.Command != "" || o.Env[resumeEnv] != "1" {
			t.Errorf("the shell's pane started as %q with %s=%q", o.Command, resumeEnv, o.Env[resumeEnv])
		}
	default:
		if o.Command != wrapped {
			t.Errorf("the shell's pane started as %q, want %q", o.Command, wrapped)
		}
	}
	if strings.Contains(o.Command, "claude") || strings.Contains(o.Command, "reboot") {
		t.Errorf("the report reached a command line: %q", o.Command)
	}
	if o.Env[resume.TokenEnv] == "" || o.Env[resume.TokenEnv] == h.spawned(0).Env[resume.TokenEnv] {
		t.Errorf("the restored pane's token is %q", o.Env[resume.TokenEnv])
	}
	// The command's own: `squish resume` in its place.
	if o := byPane[own.Pane.String()]; o.Command != selfResume() {
		t.Errorf("the command's pane started as %q, want %q", o.Command, selfResume())
	}
	// One whose directory is gone comes back as it would have.
	if o := byPane[gone.Pane.String()]; o.Command != "" || o.Env[resumeEnv] != "" {
		t.Errorf("the pane with no directory started as %q", o.Command)
	}

	c := h2.connect()
	take := func(id PaneID) rpc.PaneResumeResult {
		t.Helper()
		var r rpc.PaneResumeResult
		if err := c.Call(rpc.PaneResume, rpc.PaneParams{ID: id}, &r); err != nil {
			t.Fatal(err)
		}
		return r
	}
	if ok {
		r := take(shell)
		if strings.Join(r.Argv, "|") != "claude|--resume|$(reboot); x" || r.Cwd != cwd {
			t.Errorf("the shell's pane resumes %q in %q", r.Argv, r.Cwd)
		}
		if again := take(shell); len(again.Argv) != 0 {
			t.Errorf("handed out twice: %q", again.Argv)
		}
		if text := h2.serverText(shell); !strings.Contains(text, "resuming: claude --resume") {
			t.Errorf("the pane's first line: %q", text)
		}
	}
	if r := take(own.Pane); strings.Join(r.Argv, "|") != "nvim|-S|s.vim" {
		t.Errorf("the command's pane resumes %q", r.Argv)
	}
	if r := take(gone.Pane); len(r.Argv) != 0 {
		t.Errorf("the pane with no directory resumes %q", r.Argv)
	}
	waitModel(t, dir, func(m *Model) bool { return len(records(m)) == 0 && len(m.Workspaces) == 1 })
	// What reports there next is still the pane's own command, though
	// `squish resume` is its process and the program a child of it.
	for i := range 3 {
		if o := h2.spawned(i); o.Env["SQUISH_PANE"] == own.Pane.String() {
			h2.pty(i).emit(report(o.Env[resume.TokenEnv], 700, "", "nvim", "-S", "s2.vim"))
		}
	}
	waitModel(t, dir, func(m *Model) bool { r := records(m)[own.Pane]; return r != nil && r.First && r.PID == 700 })
	// The pane is still what it was, for the next model, and the records
	// are spent, but for the one reported since: the others aren't run
	// again by a daemon after this one.
	m = waitModel(t, dir, func(m *Model) bool { return len(records(m)) == 1 && len(m.Workspaces) == 1 })
	for _, mp := range m.Workspaces[0].Tabs[0].Panes {
		want := ""
		if mp.ID == own.Pane {
			want = "nvim notes.txt"
		}
		if mp.Command != want || mp.Env[resumeEnv] != "" {
			t.Errorf("pane %s is kept as %q, env %v", mp.ID, mp.Command, mp.Env)
		}
	}
}

// TestResumeWatch checks a record goes once its process has, and not
// while it runs.
func TestResumeWatch(t *testing.T) {
	if elevated() {
		t.Skip("resuming is off for an elevated daemon")
	}
	if _, ok := procStart(uint32(os.Getpid())); !ok {
		t.Skip("no process start times here")
	}
	poll, grace := resumePoll, resumeGrace
	resumePoll, resumeGrace = 10*time.Millisecond, 50*time.Millisecond
	t.Cleanup(func() { resumePoll, resumeGrace = poll, grace })

	// A process to outlive: this test binary, running nothing, waiting
	// on its input.
	child := exec.Command(os.Args[0], "-test.run=^TestResumeWatchChild$")
	child.Env = append(os.Environ(), "SQUISH_TEST_WAIT=1")
	stdin, err := child.StdinPipe()
	if err != nil {
		t.Fatal(err)
	}
	if err := child.Start(); err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { stdin.Close(); child.Wait() })

	h := newHarness(t)
	w := h.window()
	pane := w.newWorkspace()
	h.pty(0).emit(report(h.spawned(0).Env[resume.TokenEnv], uint32(child.Process.Pid), "", "nvim"))
	eventually(t, "the record", func() bool { return w.resumeOf(pane) != nil })
	time.Sleep(10 * resumePoll)
	if w.resumeOf(pane) == nil {
		t.Fatal("the record went while its process ran")
	}
	stdin.Close()
	child.Wait()
	eventually(t, "the record to go", func() bool { return w.resumeOf(pane) == nil })
}

// TestResumeWatchChild is TestResumeWatch's process: it waits for its
// input to close.
func TestResumeWatchChild(t *testing.T) {
	if os.Getenv("SQUISH_TEST_WAIT") == "" {
		return
	}
	os.Stdin.Read(make([]byte, 1))
}

func TestShellResume(t *testing.T) {
	const pwsh = ` -NoExit -Command "& $env:SQUISH_EXE resume"`
	const cmd = ` /s /k ""%SQUISH_EXE%" resume"`
	for _, tc := range []struct {
		command string
		windows bool
		want    string
		hook    bool
		ok      bool
	}{
		{`C:\Windows\System32\cmd.exe`, true, `C:\Windows\System32\cmd.exe` + cmd, false, true},
		{`cmd /q`, true, `cmd /q` + cmd, false, true},
		{`cmd.exe /k vcvars64.bat`, true, "", false, false},
		{`cmd /C dir`, true, "", false, false},
		{`pwsh.exe -NoLogo`, true, `pwsh.exe -NoLogo` + pwsh, false, true},
		{`"C:\Program Files\PowerShell\7\pwsh.exe" -NoLogo -ExecutionPolicy Bypass`, true, `"C:\Program Files\PowerShell\7\pwsh.exe" -NoLogo -ExecutionPolicy Bypass` + pwsh, false, true},
		{`C:\Program Files\PowerShell\7\pwsh.exe -nol`, true, `C:\Program Files\PowerShell\7\pwsh.exe -nol` + pwsh, false, true},
		{`PowerShell.EXE`, true, `PowerShell.EXE` + pwsh, false, true},
		{`pwsh -NoProfile -Command Get-Date`, true, "", false, false},
		{`pwsh -c ls`, true, "", false, false},
		{`pwsh -File setup.ps1`, true, "", false, false},
		{`pwsh -e ZQBjAGgAbwA=`, true, "", false, false},
		{`pwsh setup.ps1`, true, "", false, false},
		{`"C:\Program Files\Git\bin\bash.exe" -l -i`, true, `"C:\Program Files\Git\bin\bash.exe" -l -i`, true, true},
		{`wsl.exe`, true, "", false, false},
		{`nu`, true, "", false, false},
		{`/bin/zsh`, false, `/bin/zsh`, true, true},
		{`-bash`, false, `-bash`, true, true},
		{`/usr/bin/fish`, false, "", false, false},
		{`pwsh -NoLogo`, false, "", false, false},
		{``, false, "", false, false},
	} {
		got, hook, ok := shellResume(tc.command, tc.windows)
		if got != tc.want || hook != tc.hook || ok != tc.ok {
			t.Errorf("%q: %q hook %v ok %v, want %q hook %v ok %v", tc.command, got, hook, ok, tc.want, tc.hook, tc.ok)
		}
	}
}

// TestProcCwd checks a process's directory is read where the system
// gives it: this process's own.
func TestProcCwd(t *testing.T) {
	want, err := os.Getwd()
	if err != nil {
		t.Fatal(err)
	}
	got := procCwd(uint32(os.Getpid()))
	if got == "" && goruntime.GOOS != "windows" && goruntime.GOOS != "linux" {
		t.Skip("no process directories here")
	}
	if !strings.EqualFold(got, want) {
		t.Errorf("procCwd: %q, want %q", got, want)
	}
}
