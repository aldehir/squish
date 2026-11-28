//go:build !windows && !linux

package daemon

import "os"

// procStart and procCwd say nothing here: a resume record is kept
// until its program clears it, and runs where its report says.
func procStart(uint32) (int64, bool) { return 0, false }

func procCwd(uint32) string { return "" }

// elevated says whether the daemon runs as root.
func elevated() bool { return os.Geteuid() == 0 }
