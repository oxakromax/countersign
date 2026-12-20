//go:build windows

package proc

import (
	"strings"
	"unsafe"

	"golang.org/x/sys/windows"
)

// systemReader lists the processes once. Windows does not give the command
// line of other processes here, so agents that run as node.exe show as "node".
func systemReader() reader {
	procs := make(map[int]procInfo)
	if snap, err := windows.CreateToolhelp32Snapshot(windows.TH32CS_SNAPPROCESS, 0); err == nil {
		defer windows.CloseHandle(snap)
		var entry windows.ProcessEntry32
		entry.Size = uint32(unsafe.Sizeof(entry))
		for err = windows.Process32First(snap, &entry); err == nil; err = windows.Process32Next(snap, &entry) {
			name := windows.UTF16ToString(entry.ExeFile[:])
			if len(name) > 4 && strings.EqualFold(name[len(name)-4:], ".exe") {
				name = name[:len(name)-4]
			}
			procs[int(entry.ProcessID)] = procInfo{comm: name, ppid: int(entry.ParentProcessID)}
		}
	}
	return func(pid int) (procInfo, bool) {
		info, ok := procs[pid]
		if ok {
			info.started = startTime(uint32(pid))
		}
		return info, ok
	}
}

func startTime(pid uint32) int64 {
	h, err := windows.OpenProcess(windows.PROCESS_QUERY_LIMITED_INFORMATION, false, pid)
	if err != nil {
		return 0
	}
	defer windows.CloseHandle(h)
	var created, exited, kernel, user windows.Filetime
	if windows.GetProcessTimes(h, &created, &exited, &kernel, &user) != nil {
		return 0
	}
	return created.Nanoseconds()
}
