//go:build !windows

package proc

func systemReader() reader { return dirReader(systemRoot) }
