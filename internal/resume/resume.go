// Package resume reads the Program Resume Protocol's reports (OSC 7577):
// a program in a terminal says what command would start it again where
// it left off, and the terminal that restarts may run it.
//
// Specification: https://www.superlogical.com/rex/docs/build/program-resume
// (0.5). A report is key=value pairs joined by colons, the last of them
// a mac over the rest and a token only the terminal's own programs have:
//
//	ESC ] 7577 ; pid=74877:time=1795543200:argv=bnZpbQ==:mac=<64 hex> ESC \
//
// This package only reads and checks one report. Keeping records, and
// running them, is the daemon's (internal/daemon/resume.go).
package resume

import (
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"
)

// TokenEnv is the variable a pane's first process finds its token in.
// Having it is how a program knows the terminal takes reports.
const TokenEnv = "OSC7577_TOKEN"

// Prefix starts an OSC 7577's content; the body follows.
const Prefix = "7577;"

// MaxSequence is the longest sequence taken, from ESC ] through the
// terminator: the specification's minimum.
const MaxSequence = 2048

// Window is how far a report's time may be from the clock.
const Window = 60 * time.Second

// maxArgv is the most arguments a report may carry; the specification
// asks for at least 64, and the sequence's length bounds it anyway.
const maxArgv = 1024

// NewToken is a token for one pane: 32 characters of [A-Za-z0-9_-],
// 192 random bits.
func NewToken() string {
	var b [24]byte
	rand.Read(b[:])
	return base64.RawURLEncoding.EncodeToString(b[:])
}

// Verdict is what became of a report.
type Verdict uint8

const (
	// Ignored: the report has no effect at all. Its mac or time failed,
	// so nothing says who sent it.
	Ignored Verdict = iota
	// Rejected: the report is its program's, but isn't one to keep, and
	// the records of its pid (Report.PID, zero if it had none usable)
	// go: the command they held isn't the program's any more.
	Rejected
	// Accepted: the report sets its pid's record, or with Clear removes
	// it.
	Accepted
)

func (v Verdict) String() string {
	switch v {
	case Rejected:
		return "rejected"
	case Accepted:
		return "accepted"
	}
	return "ignored"
}

// Report is one report, decoded.
type Report struct {
	// PID owns the record: the program to resume, which a wrapper may
	// report for.
	PID uint32
	// Time is when the report was made, in seconds since the epoch.
	Time int64
	// Argv is the command, each element one argument as it is. The
	// first is a bare name, for PATH where the command starts, or an
	// absolute path.
	Argv []string
	// Cwd is the directory to run it in, absolute; "" if the report
	// named none.
	Cwd string
	// Clear removes the record instead of setting it.
	Clear bool
}

// known are the keys Parse implements, which need may name.
var known = map[string]bool{"pid": true, "time": true, "mac": true, "argv": true, "cwd": true, "clear": true, "need": true}

// Parse reads a report's body (what follows "7577;") sent to the
// terminal whose token is token, at now. The error says why a report
// wasn't accepted, for the log.
//
// The mac and the time are checked before anything else is looked at:
// until they hold, the body is anyone's.
func Parse(body, token string, now time.Time) (Report, Verdict, error) {
	var r Report
	if token == "" {
		return r, Ignored, errors.New("no token")
	}
	// "?" is kept for a later version.
	if body == "?" {
		return r, Ignored, errors.New("a query")
	}
	i := strings.LastIndex(body, ":mac=")
	if i < 0 {
		return r, Ignored, errors.New("no mac, or not last")
	}
	signed, mac := body[:i], body[i+len(":mac="):]
	if len(mac) != sha256.Size*2 || strings.Trim(mac, "0123456789abcdef") != "" {
		return r, Ignored, errors.New("mac isn't 64 hex characters, or not last")
	}
	sum := sha256.Sum256([]byte(signed + ":" + token))
	if subtle.ConstantTimeCompare([]byte(hex.EncodeToString(sum[:])), []byte(mac)) != 1 {
		return r, Ignored, errors.New("mac doesn't match")
	}
	pairs := strings.Split(signed, ":")
	stamp, ok := "", false
	for _, p := range pairs {
		if v, found := strings.CutPrefix(p, "time="); found {
			stamp, ok = v, true
			break
		}
	}
	if !ok {
		return r, Ignored, errors.New("no time")
	}
	t, ok := number(stamp, 63)
	if !ok {
		return r, Ignored, errors.New("time isn't a number")
	}
	if d := now.Unix() - int64(t); d > int64(Window/time.Second) || d < -int64(Window/time.Second) {
		return r, Ignored, fmt.Errorf("time is %ds from the clock", d)
	}
	r.Time = int64(t)

	// The report is its program's from here: what's wrong with it now
	// rejects it, and takes its pid's records along.
	values := map[string]string{}
	var bad error
	for _, p := range pairs {
		k, v, ok := strings.Cut(p, "=")
		switch {
		case !ok || k == "" || strings.Trim(k, "abcdefghijklmnopqrstuvwxyz") != "":
			bad = cmpErr(bad, fmt.Errorf("malformed pair %q", clip(p)))
		case !valueOK(v):
			bad = cmpErr(bad, fmt.Errorf("%s has a character values don't", k))
		default:
			if _, dup := values[k]; dup || k == "mac" {
				bad = cmpErr(bad, fmt.Errorf("%s is repeated", k))
			}
			values[k] = v
		}
	}
	// The pid first, so that a rejection knows whose records go.
	if pid, ok := number(values["pid"], 32); ok {
		r.PID = uint32(pid)
	} else {
		bad = cmpErr(bad, errors.New("no pid, or not one"))
	}
	if bad != nil {
		return r, Rejected, bad
	}
	if need, ok := values["need"]; ok {
		for _, k := range strings.Split(need, ",") {
			if !known[k] {
				return r, Rejected, fmt.Errorf("needs %q, which isn't implemented", clip(k))
			}
		}
	}
	argv, hasArgv := values["argv"]
	clear, hasClear := values["clear"]
	if hasArgv == hasClear {
		return r, Rejected, errors.New("a report has exactly one of argv and clear")
	}
	if hasClear {
		if clear != "1" {
			return r, Rejected, errors.New("clear isn't 1")
		}
		r.Clear = true
	} else {
		elems := strings.Split(argv, ",")
		if len(elems) > maxArgv {
			return r, Rejected, errors.New("too many arguments")
		}
		for i, e := range elems {
			arg, err := text(e)
			if err != nil {
				return r, Rejected, fmt.Errorf("argv[%d]: %w", i, err)
			}
			r.Argv = append(r.Argv, arg)
		}
		if err := checkProgram(r.Argv[0]); err != nil {
			return r, Rejected, err
		}
	}
	if cwd, ok := values["cwd"]; ok {
		dir, err := text(cwd)
		if err != nil {
			return r, Rejected, fmt.Errorf("cwd: %w", err)
		}
		if !filepath.IsAbs(dir) {
			return r, Rejected, errors.New("cwd isn't an absolute path")
		}
		r.Cwd = dir
	}
	return r, Accepted, nil
}

// cmpErr keeps the first error.
func cmpErr(first, next error) error {
	if first != nil {
		return first
	}
	return next
}

// clip shortens what a log line quotes of a report.
func clip(s string) string {
	if len(s) > 32 {
		return s[:32] + "..."
	}
	return s
}

// number reads [1-9][0-9]* that fits in bits bits.
func number(s string, bits int) (uint64, bool) {
	if s == "" || s[0] == '0' || strings.Trim(s, "0123456789") != "" {
		return 0, false
	}
	n, err := strconv.ParseUint(s, 10, bits)
	return n, err == nil
}

// valueOK says whether v has only a value's characters:
// [A-Za-z0-9_.,+/=-]*.
func valueOK(v string) bool {
	for i := 0; i < len(v); i++ {
		c := v[i]
		switch {
		case c >= 'A' && c <= 'Z', c >= 'a' && c <= 'z', c >= '0' && c <= '9':
		case strings.IndexByte("_.,+/=-", c) >= 0:
		default:
			return false
		}
	}
	return true
}

// text decodes an argument or a directory: standard base64, padded
// rightly or not at all, of UTF-8 with no control characters.
func text(s string) (string, error) {
	enc := base64.RawStdEncoding
	if strings.Contains(s, "=") {
		enc = base64.StdEncoding
	}
	b, err := enc.Strict().DecodeString(s)
	if err != nil {
		return "", errors.New("not base64")
	}
	if !utf8.Valid(b) {
		return "", errors.New("not UTF-8")
	}
	for _, c := range string(b) {
		if c < 0x20 || (c >= 0x7f && c <= 0x9f) {
			return "", errors.New("has a control character")
		}
	}
	return string(b), nil
}

// checkProgram says whether name can be argv's first: a bare command
// name, which PATH finds where the command starts, or an absolute
// path. A relative path would mean whatever directory that is.
func checkProgram(name string) error {
	if name == "" {
		return errors.New("argv's first element is empty")
	}
	if filepath.IsAbs(name) {
		return nil
	}
	seps := "/"
	if runtime.GOOS == "windows" {
		// A drive's own directory (C:tool) is relative too.
		seps = `/\:`
	}
	if strings.ContainsAny(name, seps) {
		return errors.New("argv's first element is a relative path")
	}
	if name[0] == '-' {
		return errors.New("argv's first element starts with -")
	}
	return nil
}

// Sign is a report's body with its mac: what a program sends after
// "7577;". signed is the pairs before the mac, joined by colons.
func Sign(signed, token string) string {
	sum := sha256.Sum256([]byte(signed + ":" + token))
	return signed + ":mac=" + hex.EncodeToString(sum[:])
}

// Display is argv as a line to show: an argument with anything but
// plain printable ASCII in it is quoted and escaped, since a character
// that reorders the line would show a different command than runs.
func Display(argv []string) string {
	var b strings.Builder
	for i, a := range argv {
		if i > 0 {
			b.WriteByte(' ')
		}
		plain := a != ""
		for _, c := range a {
			if c <= ' ' || c > '~' || c == '"' || c == '\\' && runtime.GOOS != "windows" {
				plain = false
				break
			}
		}
		if plain {
			b.WriteString(a)
		} else {
			b.WriteString(strconv.QuoteToASCII(a))
		}
	}
	return b.String()
}
