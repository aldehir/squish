package main

import (
	"errors"
	"fmt"
	"os"
	"os/exec"
	"os/signal"
	"path/filepath"
	"strings"
)

// execProgram runs the program at path with this console and exits as
// it does: Windows has no way to become another program. Ctrl+C is the
// program's to handle; this process sits it out.
func execProgram(path string, argv []string) error {
	if ext := strings.ToLower(filepath.Ext(path)); ext == ".cmd" || ext == ".bat" {
		// cmd.exe reads a batch file's arguments its own way, which no
		// quoting holds to one argument each.
		for _, a := range argv[1:] {
			if strings.ContainsAny(a, "\"%!^&|<>()") {
				return fmt.Errorf("resume: %s is a batch file, and argument %q isn't plain text to cmd.exe", filepath.Base(path), a)
			}
		}
	}
	cmd := exec.Command(path, argv[1:]...)
	cmd.Stdin, cmd.Stdout, cmd.Stderr = os.Stdin, os.Stdout, os.Stderr
	signal.Ignore(os.Interrupt)
	err := cmd.Run()
	var exit *exec.ExitError
	if errors.As(err, &exit) {
		os.Exit(exit.ExitCode())
	}
	if err != nil {
		return fmt.Errorf("resume: %w", err)
	}
	os.Exit(0)
	return nil
}
