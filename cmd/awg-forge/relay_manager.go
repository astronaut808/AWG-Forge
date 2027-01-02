package main

import (
	"context"
	"encoding/json"
	"errors"
	"flag"
	"os"
	"os/signal"
	"strings"
	"syscall"

	"github.com/astronaut808/awg-forge/internal/app/relaymanager"
)

func runRelayManager(args []string) error {
	if len(args) == 0 {
		return errors.New("usage: awg-forge relay-manager serve|rpc|offline|health|version")
	}
	if len(args) == 1 && args[0] == "version" {
		return json.NewEncoder(os.Stdout).Encode(relaymanager.VersionResponse())
	}
	flags := flag.NewFlagSet("relay-manager "+args[0], flag.ContinueOnError)
	var opts relaymanager.Options
	flags.StringVar(&opts.StateDir, "state-dir", relaymanager.DefaultStateDir, "private relay manager state directory")
	flags.StringVar(&opts.Socket, "socket", relaymanager.DefaultSocket, "local relay manager socket")
	flags.StringVar(&opts.HostDir, "host-dir", relaymanager.DefaultHostDir, "read-only mount of the relay installer root")
	flags.StringVar(&opts.Image, "image", "", "pinned digest of this relay manager")
	flags.BoolVar(&opts.Staged, "staged", false, "start with network mutations disabled pending upgrade commit")
	if err := flags.Parse(args[1:]); err != nil {
		return err
	}
	if flags.NArg() != 0 || (args[0] != "serve" && (opts.Image != "" || opts.Staged)) {
		return errors.New("invalid relay manager arguments")
	}
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()
	switch args[0] {
	case "serve":
		oldMask := syscall.Umask(0o077)
		defer syscall.Umask(oldMask)
		return relaymanager.Serve(ctx, opts)
	case "health":
		return relaymanager.RPC(ctx, opts, strings.NewReader("{\"v\":1,\"op\":\"health\"}\n"), os.Stdout)
	case "rpc":
		return relaymanager.RPC(ctx, opts, os.Stdin, os.Stdout)
	case "offline":
		return relaymanager.Offline(ctx, opts, os.Stdin, os.Stdout)
	default:
		return errors.New("usage: awg-forge relay-manager serve|rpc|offline|health|version")
	}
}
