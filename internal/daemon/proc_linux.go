package daemon

import (
	"fmt"
	"os"
	"strconv"
	"strings"
)

// procStart is when process pid started, in the system's own units,
// which with the pid names one process for good; not ok if there's no
// such process running.
func procStart(pid uint32) (int64, bool) {
	b, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", pid))
	if err != nil {
		return 0, false
	}
	// The command's name, in parentheses, can hold anything; the fields
	// after it are counted from its end. The state is the first of
	// them, the start time the twentieth.
	i := strings.LastIndexByte(string(b), ')')
	if i < 0 {
		return 0, false
	}
	fields := strings.Fields(string(b[i+1:]))
	if len(fields) < 20 || fields[0] == "Z" || fields[0] == "X" {
		return 0, false
	}
	start, err := strconv.ParseInt(fields[19], 10, 64)
	return start, err == nil
}

// procCwd is process pid's working directory, "" if it can't be read.
func procCwd(pid uint32) string {
	dir, err := os.Readlink(fmt.Sprintf("/proc/%d/cwd", pid))
	if err != nil {
		return ""
	}
	return cleanDir(dir)
}

// elevated says whether the daemon runs as root.
func elevated() bool { return os.Geteuid() == 0 }
