package daemon

import (
	"encoding/binary"
	"unsafe"

	"golang.org/x/sys/windows"
)

// procStart is when process pid started, in the system's own units,
// which with the pid names one process for good; not ok if there's no
// such process running.
func procStart(pid uint32) (int64, bool) {
	h, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if err != nil {
		return 0, false
	}
	defer windows.CloseHandle(h)
	var created, exited, kernel, user windows.Filetime
	if err := windows.GetProcessTimes(h, &created, &exited, &kernel, &user); err != nil {
		return 0, false
	}
	// A process that has exited is still there to open while anything
	// holds a handle to it, as its parent does.
	if exited.LowDateTime != 0 || exited.HighDateTime != 0 {
		return 0, false
	}
	return created.Nanoseconds(), true
}

// procCwd is process pid's working directory, "" if it can't be read:
// Windows keeps it in the process's own memory (its parameters, which
// its PEB points to), so it's read from there. The addresses read are
// another process's and never held as pointers.
func procCwd(pid uint32) string {
	h, err := windows.OpenProcess(windows.PROCESS_QUERY_INFORMATION|windows.PROCESS_VM_READ, false, pid)
	if err != nil {
		return ""
	}
	defer windows.CloseHandle(h)
	// As words, which the call wants aligned as its struct is.
	var info [unsafe.Sizeof(windows.PROCESS_BASIC_INFORMATION{}) / unsafe.Sizeof(uintptr(0))]uintptr
	if err := windows.NtQueryInformationProcess(h, windows.ProcessBasicInformation, unsafe.Pointer(&info[0]), uint32(unsafe.Sizeof(info)), nil); err != nil {
		return ""
	}
	peb := info[unsafe.Offsetof(windows.PROCESS_BASIC_INFORMATION{}.PebBaseAddress)/unsafe.Sizeof(uintptr(0))]
	var word [8]byte
	if !readProc(h, peb+unsafe.Offsetof(windows.PEB{}.ProcessParameters), word[:]) {
		return ""
	}
	// The directory is a counted UTF-16 string: its length in bytes,
	// then, a word in, where its text is.
	dir := readWord(word[:]) + unsafe.Offsetof(windows.RTL_USER_PROCESS_PARAMETERS{}.CurrentDirectory) + unsafe.Offsetof(windows.CURDIR{}.DosPath)
	var str [16]byte
	if !readProc(h, dir, str[:]) {
		return ""
	}
	n := int(binary.LittleEndian.Uint16(str[:]))
	if n == 0 || n%2 != 0 {
		return ""
	}
	text := make([]byte, n)
	if !readProc(h, readWord(str[8:]), text) {
		return ""
	}
	units := make([]uint16, n/2)
	for i := range units {
		units[i] = binary.LittleEndian.Uint16(text[2*i:])
	}
	return cleanDir(windows.UTF16ToString(units))
}

func readWord(b []byte) uintptr { return uintptr(binary.LittleEndian.Uint64(b)) }

// readProc fills buf from process h's memory at addr.
func readProc(h windows.Handle, addr uintptr, buf []byte) bool {
	var n uintptr
	err := windows.ReadProcessMemory(h, addr, &buf[0], uintptr(len(buf)), &n)
	return err == nil && n == uintptr(len(buf))
}

// elevated says whether the daemon runs with an administrator's rights.
func elevated() bool { return windows.GetCurrentProcessToken().IsElevated() }
