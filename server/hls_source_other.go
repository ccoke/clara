//go:build !linux

package main

import "os"

func sameHLSSourceChangeTime(a, b os.FileInfo) bool {
	return true
}

func hlsSourceRevision(_ os.FileInfo) string {
	return ""
}

func posterFileIdentity(_ os.FileInfo) string {
	return ""
}
