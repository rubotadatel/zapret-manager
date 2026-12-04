package main

import (
	"errors"
	"os"
	"syscall"
)

func lockInstance(path string) (*os.File, bool, error) {
	file, err := os.OpenFile(path, os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return nil, false, err
	}
	err = syscall.Flock(int(file.Fd()), syscall.LOCK_EX|syscall.LOCK_NB)
	if err == nil || errors.Is(err, syscall.EWOULDBLOCK) {
		return file, err == nil, nil
	}
	_ = file.Close()
	return nil, false, err
}
