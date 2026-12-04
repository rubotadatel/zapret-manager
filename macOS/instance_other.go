//go:build !darwin

package main

import (
	"errors"
	"os"
)

func lockInstance(_ string) (*os.File, bool, error) {
	return nil, false, errors.New("эта сборка предназначена для macOS")
}
