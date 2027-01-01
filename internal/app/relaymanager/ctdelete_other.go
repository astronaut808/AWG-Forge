//go:build !linux

package relaymanager

import "context"

func kernelDelete(context.Context, flow) error { return netUnavailable }
