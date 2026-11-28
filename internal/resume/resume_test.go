package resume

import (
	"encoding/base64"
	"runtime"
	"strings"
	"testing"
	"time"
)

// The specification's test token, and the time its examples were made.
const (
	specToken = "dummy-token-replace-me"
	specTime  = 1795543200
)

// TestSpecVectors checks the specification's own examples, whose macs
// are the real hashes of their reports.
func TestSpecVectors(t *testing.T) {
	now := time.Unix(specTime, 0)
	for _, tc := range []struct {
		name, body string
		want       Report
	}{
		{"neovim", "pid=74877:time=1795543200:argv=bnZpbQ==,LVM=,L2hvbWUvdXNlci8ubG9jYWwvc3RhdGUvbnZpbS9zZXNzaW9ucy84ZjJjMWQudmlt:mac=9dbb99bfb856749a87563839d7ce9062818d78cf25909db93f309e0cd3b1909b",
			Report{PID: 74877, Time: specTime, Argv: []string{"nvim", "-S", "/home/user/.local/state/nvim/sessions/8f2c1d.vim"}}},
		{"clear", "pid=74877:time=1795543200:clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93",
			Report{PID: 74877, Time: specTime, Clear: true}},
		{"lazygit", "pid=74877:time=1795543200:argv=bGF6eWdpdA==:cwd=L2hvbWUvdXNlci9zcmMvcHJvamVjdA==:mac=35cb909805c380336efd3689a125acc774a9dec8422a1d21492ebec06ca758e1",
			Report{PID: 74877, Time: specTime, Argv: []string{"lazygit"}, Cwd: "/home/user/src/project"}},
		{"wrapper", "pid=90412:time=1795543200:argv=cmVzdW1lLXdyYXA=,c3No,ZGV2Ym94:mac=e76149d0ba54a83570ffab0583867dacdfa23928ba9d18604f0badea88b62b65",
			Report{PID: 90412, Time: specTime, Argv: []string{"resume-wrap", "ssh", "devbox"}}},
	} {
		if tc.want.Cwd != "" && runtime.GOOS == "windows" {
			// Its directory is absolute only on a POSIX system.
			continue
		}
		r, v, err := Parse(tc.body, specToken, now)
		if v != Accepted {
			t.Errorf("%s: %v (%v)", tc.name, v, err)
			continue
		}
		if r.PID != tc.want.PID || r.Time != tc.want.Time || r.Cwd != tc.want.Cwd || r.Clear != tc.want.Clear || strings.Join(r.Argv, "\x00") != strings.Join(tc.want.Argv, "\x00") {
			t.Errorf("%s: got %+v, want %+v", tc.name, r, tc.want)
		}
	}
}

// TestMac checks the hash against the specification's clear example on
// any system: it has no path in it.
func TestMac(t *testing.T) {
	const want = "pid=74877:time=1795543200:clear=1:mac=c30603369f98fef581a4098be889175b0c74f0641e49f8b25f4326cb38f97c93"
	if got := Sign("pid=74877:time=1795543200:clear=1", specToken); got != want {
		t.Errorf("Sign: %s", got)
	}
	r, v, err := Parse(want, specToken, time.Unix(specTime+30, 0))
	if v != Accepted || !r.Clear || r.PID != 74877 {
		t.Errorf("clear: %v %+v (%v)", v, r, err)
	}
}

func b64(s string) string { return base64.StdEncoding.EncodeToString([]byte(s)) }

// abs is an absolute path here.
func abs(name string) string {
	if runtime.GOOS == "windows" {
		return `C:\` + name
	}
	return "/" + name
}

func TestParse(t *testing.T) {
	now := time.Unix(specTime, 0)
	const zeros = "0000000000000000000000000000000000000000000000000000000000000000"
	signed := func(s string) string { return Sign(s, specToken) }
	mac := strings.TrimPrefix(signed("pid=74877:time=1795543200:argv=bnZpbQ=="), "pid=74877:time=1795543200:argv=bnZpbQ==:mac=")
	for _, tc := range []struct {
		name, body string
		want       Verdict
		pid        uint32
	}{
		// The specification's table of reports that aren't taken.
		{"wrong mac", "pid=74877:time=1795543200:argv=bnZpbQ==:mac=" + zeros, Ignored, 0},
		{"no mac", "pid=74877:time=1795543200:argv=bnZpbQ==", Ignored, 0},
		{"mac not last", "mac=" + mac + ":pid=74877:time=1795543200:argv=bnZpbQ==", Ignored, 0},
		{"old time", signed("pid=74877:time=1000000000:argv=bnZpbQ=="), Ignored, 0},
		{"no time", signed("pid=74877:argv=bnZpbQ=="), Ignored, 0},
		{"relative argv", signed("pid=74877:time=1795543200:argv=Li9ydW4uc2g="), Rejected, 74877},
		{"argv and clear", signed("pid=74877:time=1795543200:argv=bnZpbQ==:clear=1"), Rejected, 74877},
		{"relative cwd", signed("pid=74877:time=1795543200:argv=bnZpbQ==:cwd=cHJvamVjdA=="), Rejected, 74877},
		{"unknown need", signed("pid=74877:time=1795543200:argv=bnZpbQ==:need=later"), Rejected, 74877},

		{"query", "?", Ignored, 0},
		{"mac in upper case", strings.ToUpper(signed("pid=1:time=1795543200:clear=1")), Ignored, 0},
		{"time in the future", signed("pid=74877:time=1795543300:argv=bnZpbQ=="), Ignored, 0},
		{"time too large", signed("pid=74877:time=99999999999999999999:argv=bnZpbQ=="), Ignored, 0},
		{"time at the window's edge", signed("pid=74877:time=1795543260:argv=bnZpbQ=="), Accepted, 74877},
		{"neither argv nor clear", signed("pid=74877:time=1795543200"), Rejected, 74877},
		{"no pid", signed("time=1795543200:argv=bnZpbQ=="), Rejected, 0},
		{"pid too large", signed("pid=99999999999:time=1795543200:argv=bnZpbQ=="), Rejected, 0},
		{"pid zero", signed("pid=0:time=1795543200:argv=bnZpbQ=="), Rejected, 0},
		{"repeated key", signed("pid=74877:time=1795543200:argv=bnZpbQ==:argv=bnZpbQ=="), Rejected, 74877},
		{"repeated mac", signed("pid=74877:mac=" + zeros + ":time=1795543200:argv=bnZpbQ=="), Rejected, 74877},
		{"malformed pair", signed("pid=74877:time=1795543200:argv=bnZpbQ==:oops"), Rejected, 74877},
		{"key in upper case", signed("pid=74877:time=1795543200:argv=bnZpbQ==:Cwd=x"), Rejected, 74877},
		{"value with a space", signed("pid=74877:time=1795543200:argv=bnZp bQ=="), Rejected, 74877},
		{"empty argv", signed("pid=74877:time=1795543200:argv="), Rejected, 74877},
		{"empty first element", signed("pid=74877:time=1795543200:argv=,bnZpbQ=="), Rejected, 74877},
		{"empty later element", signed("pid=74877:time=1795543200:argv=bnZpbQ==,,LVM="), Accepted, 74877},
		{"no padding", signed("pid=74877:time=1795543200:argv=bnZpbQ,LVM"), Accepted, 74877},
		{"wrong padding", signed("pid=74877:time=1795543200:argv=bnZpbQ="), Rejected, 74877},
		{"url-safe base64", signed("pid=74877:time=1795543200:argv=bnZpbQ,_-8"), Rejected, 74877},
		{"not UTF-8", signed("pid=74877:time=1795543200:argv=bnZpbQ==,/w=="), Rejected, 74877},
		{"control character", signed("pid=74877:time=1795543200:argv=bnZpbQ==," + b64("a\nb")), Rejected, 74877},
		{"C1 control character", signed("pid=74877:time=1795543200:argv=bnZpbQ==," + b64("a\u009bb")), Rejected, 74877},
		{"leading dash", signed("pid=74877:time=1795543200:argv=" + b64("-rf")), Rejected, 74877},
		{"absolute program", signed("pid=74877:time=1795543200:argv=" + b64(abs("bin"))), Accepted, 74877},
		{"shell text stays text", signed("pid=74877:time=1795543200:argv=bnZpbQ==," + b64("$(reboot); a && b")), Accepted, 74877},
		{"clear not 1", signed("pid=74877:time=1795543200:clear=2"), Rejected, 74877},
		{"unknown key", signed("pid=74877:time=1795543200:argv=bnZpbQ==:later=x"), Accepted, 74877},
		{"need of known keys", signed("pid=74877:time=1795543200:argv=bnZpbQ==:need=argv,cwd"), Accepted, 74877},
		{"empty need", signed("pid=74877:time=1795543200:argv=bnZpbQ==:need="), Rejected, 74877},
		{"absolute cwd", signed("pid=74877:time=1795543200:argv=bnZpbQ==:cwd=" + b64(abs("work"))), Accepted, 74877},
		{"cwd with clear", signed("pid=74877:time=1795543200:clear=1:cwd=" + b64(abs("work"))), Accepted, 74877},
	} {
		r, v, err := Parse(tc.body, specToken, now)
		if v != tc.want || r.PID != tc.pid {
			t.Errorf("%s: %v pid %d (%v), want %v pid %d", tc.name, v, r.PID, err, tc.want, tc.pid)
		}
		if (v == Accepted) != (err == nil) {
			t.Errorf("%s: %v with error %v", tc.name, v, err)
		}
	}
	if _, v, _ := Parse(signed("pid=74877:time=1795543200:clear=1"), "another-token-entirely-here", now); v != Ignored {
		t.Errorf("another terminal's token: %v", v)
	}
}

func TestNewToken(t *testing.T) {
	a, b := NewToken(), NewToken()
	if a == b || len(a) < 22 || len(a) > 64 || strings.Trim(a, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-") != "" {
		t.Errorf("tokens %q, %q", a, b)
	}
}

func TestDisplay(t *testing.T) {
	got := Display([]string{"nvim", "-S", "a b", "", "x\u202ey"})
	if want := `nvim -S "a b" "" "x\u202ey"`; got != want {
		t.Errorf("Display: %s, want %s", got, want)
	}
}
