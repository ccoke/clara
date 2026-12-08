package main

import (
	"fmt"
	"os"
	"strconv"
	"syscall"
)

func sameHLSSourceChangeTime(a, b os.FileInfo) bool {
	return a.Sys().(*syscall.Stat_t).Ctim == b.Sys().(*syscall.Stat_t).Ctim
}

func hlsSourceRevision(info os.FileInfo) string {
	stat := info.Sys().(*syscall.Stat_t)
	return fmt.Sprintf("%d:%d:%d:%d:%d:%d",
		stat.Dev, stat.Ino, info.Size(), info.ModTime().UnixNano(), stat.Ctim.Sec, stat.Ctim.Nsec)
}

func posterFileIdentity(info os.FileInfo) string {
	stat := info.Sys().(*syscall.Stat_t)
	return strconv.FormatUint(stat.Dev, 10) + ":" + strconv.FormatUint(stat.Ino, 10) + ":" + strconv.FormatInt(stat.Ctim.Nano(), 10)
}
