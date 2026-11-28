package pty

import (
	"io"
	"os"
	"strings"
	"testing"
	"time"
)

func TestOutputAndExit(t *testing.T) {
	p, err := Start(Options{Command: `cmd.exe /c echo hello-pty & exit 7`, Cols: 80, Rows: 24})
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	t.Logf("bundled ConPTY: %v", Bundled())
	out := readAll(t, p)
	if !strings.Contains(out, "hello-pty") {
		t.Errorf("output %q", out)
	}
	code, err := p.Wait()
	if err != nil || code != 7 {
		t.Errorf("exit %d, %v; want 7", code, err)
	}
}

func TestInputAndResize(t *testing.T) {
	p, err := Start(Options{Command: `cmd.exe /q /k prompt $g`, Cols: 80, Rows: 24})
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	if err := p.Resize(100, 30, 0, 0); err != nil {
		t.Fatal(err)
	}
	if _, err := p.Write([]byte("echo typed-%PROCESSOR_ARCHITECTURE%\r")); err != nil {
		t.Fatal(err)
	}
	if _, err := p.Write([]byte("exit 3\r")); err != nil {
		t.Fatal(err)
	}
	out := readAll(t, p)
	if !strings.Contains(out, "typed-AMD64") {
		t.Errorf("output %q", out)
	}
	if code, _ := p.Wait(); code != 3 {
		t.Errorf("exit %d, want 3", code)
	}
}

// TestCtrlC interrupts a child that would run for a minute, though the
// process starting it ignores ctrl+c, as the daemon does: one made with
// CREATE_NEW_PROCESS_GROUP has it off, and its children inherit that.
func TestCtrlC(t *testing.T) {
	if err := ignoreCtrlC(true); err != nil {
		t.Fatal(err)
	}
	p, err := Start(Options{Command: `ping -n 60 127.0.0.1`, Cols: 80, Rows: 24})
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	go io.Copy(io.Discard, p)
	time.Sleep(time.Second)
	if _, err := p.Write([]byte{0x03}); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() {
		p.Wait()
		close(done)
	}()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("ctrl+c didn't end the child")
	}
}

// TestClose kills a child that would run for a minute.
func TestClose(t *testing.T) {
	p, err := Start(Options{Command: `ping -n 60 127.0.0.1`, Cols: 80, Rows: 24})
	if err != nil {
		t.Fatal(err)
	}
	done := make(chan string)
	go func() {
		b, _ := io.ReadAll(p)
		done <- string(b)
	}()
	time.Sleep(500 * time.Millisecond)
	start := time.Now()
	p.Close()
	select {
	case <-done:
	case <-time.After(10 * time.Second):
		t.Fatal("reader didn't see EOF after Close")
	}
	if d := time.Since(start); d > 5*time.Second {
		t.Errorf("Close took %v", d)
	}
}

// TestOwns checks a pty knows its child's processes from others.
func TestOwns(t *testing.T) {
	p, err := Start(Options{Command: `ping -n 60 127.0.0.1`, Cols: 80, Rows: 24})
	if err != nil {
		t.Fatal(err)
	}
	defer p.Close()
	go io.Copy(io.Discard, p)
	owner := p.(interface{ Owns(pid uint32) bool })
	if !owner.Owns(p.PID()) {
		t.Error("the pty doesn't own its child")
	}
	if owner.Owns(uint32(os.Getpid())) {
		t.Error("the pty owns this process")
	}
	if owner.Owns(0xfffffff0) {
		t.Error("the pty owns a process that isn't there")
	}
}
