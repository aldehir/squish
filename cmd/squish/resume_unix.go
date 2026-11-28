//go:build unix

package main

import (
	"os"
	"syscall"
)

// execProgram replaces this process with the program at path: its
// shell's job is then the program itself, to suspend and bring back.
func execProgram(path string, argv []string) error {
	return syscall.Exec(path, argv, os.Environ())
}
