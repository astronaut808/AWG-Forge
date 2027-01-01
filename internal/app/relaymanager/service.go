package relaymanager

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"syscall"
	"time"
)

const requestTimeout = 2 * time.Minute

// Options selects the trusted private relay store, socket, host mounts and image.
type Options struct {
	StateDir string
	Socket   string
	HostDir  string
	Image    string
	Staged   bool
}

// VersionResponse reports compatibility before mounting a state directory.
func VersionResponse() Response {
	return Response{V: Version, Schema: Version, Code: "OK", Phase: "READY"}
}

func readLine(r io.Reader) ([]byte, error) {
	scan := bufio.NewScanner(r)
	scan.Buffer(make([]byte, 4096), MaxRequest)
	if !scan.Scan() {
		return nil, invalidRequest
	}
	return scan.Bytes(), nil
}

func reply(w io.Writer, out Response) error {
	if err := json.NewEncoder(w).Encode(out); err != nil {
		return err
	}
	if out.Code != "OK" {
		return failure(out.Code)
	}
	return nil
}

func exchange(ctx context.Context, in io.Reader, out io.Writer, m *manager) error {
	line, err := readLine(in)
	if err != nil {
		return reply(out, m.errorResult(string(invalidRequest)))
	}
	var req Request
	if err := decodeStrict(bytes.NewReader(line), &req); err != nil {
		return reply(out, m.errorResult(string(invalidRequest)))
	}
	ctx, cancel := context.WithTimeout(ctx, requestTimeout)
	defer cancel()
	return reply(out, m.handle(ctx, req))
}

func (m *manager) errorResult(code string) Response {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.result(code, "ERROR")
}

// Offline executes one request with exclusive access to the stopped writer's store.
func Offline(ctx context.Context, opts Options, in io.Reader, out io.Writer) error {
	openCtx, cancel := context.WithTimeout(ctx, time.Second)
	defer cancel()
	m, err := openManager(openCtx, opts.StateDir, opts.HostDir, "", false, true)
	if err != nil {
		if errors.Is(err, context.DeadlineExceeded) {
			return reply(out, Response{V: Version, Schema: Version, Code: "WRITER_BUSY", Phase: "ERROR"})
		}
		return reply(out, Response{V: Version, Schema: Version, Code: "STORE_UNAVAILABLE", Phase: "ERROR"})
	}
	defer m.store.close()
	return exchange(ctx, in, out, m)
}

func listenPrivate(path string) (*net.UnixListener, error) {
	if !filepath.IsAbs(path) {
		return nil, errors.New("relay manager socket path must be absolute")
	}
	if info, err := os.Lstat(path); err == nil {
		stat, owned := info.Sys().(*syscall.Stat_t)
		if !owned || stat.Uid != uint32(os.Geteuid()) || info.Mode()&os.ModeSocket == 0 || info.Mode().Perm() != 0o600 {
			return nil, errors.New("unsafe relay manager socket path")
		}
		conn, err := net.DialTimeout("unix", path, time.Second)
		if err == nil {
			_ = conn.Close()
			return nil, errors.New("relay manager socket is already serving")
		}
		if !errors.Is(err, syscall.ECONNREFUSED) {
			return nil, err
		}
		if err := os.Remove(path); err != nil {
			return nil, err
		}
	} else if !errors.Is(err, os.ErrNotExist) {
		return nil, err
	}
	// The production CLI sets a restrictive umask before invoking Serve.
	server, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(path, 0o600); err != nil {
		_ = server.Close()
		return nil, err
	}
	return server, nil
}

// Serve starts the single durable relay writer and its private Unix RPC listener.
func Serve(ctx context.Context, opts Options) error {
	if runtime.GOOS != "linux" {
		return errors.New("relay manager requires Linux")
	}
	leaseCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	m, err := openManager(leaseCtx, opts.StateDir, opts.HostDir, opts.Image, opts.Staged, false)
	if err != nil {
		return err
	}
	defer m.store.close()
	server, err := listenPrivate(opts.Socket)
	if err != nil {
		return err
	}
	defer func() { _ = server.Close() }()
	ctx, stop := context.WithCancel(ctx)
	stopListener := context.AfterFunc(ctx, func() { _ = server.Close() })
	defer stopListener()
	var workers sync.WaitGroup
	defer workers.Wait()
	defer stop()
	workers.Go(func() { m.background(ctx) })
	connections := make(chan struct{}, 16)
	for {
		conn, err := server.AcceptUnix()
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return fmt.Errorf("accept relay manager request: %w", err)
		}
		select {
		case connections <- struct{}{}:
		default:
			_ = conn.Close()
			continue
		}
		workers.Go(func() {
			defer func() { <-connections }()
			defer func() { _ = conn.Close() }()
			cancelIO := context.AfterFunc(ctx, func() { _ = conn.Close() })
			defer cancelIO()
			_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
			_ = conn.SetWriteDeadline(time.Now().Add(requestTimeout + 10*time.Second))
			_ = exchange(ctx, conn, conn, m)
		})
	}
}

// RPC forwards one local request to the active relay writer.
func RPC(ctx context.Context, opts Options, in io.Reader, out io.Writer) error {
	line, err := readLine(in)
	if err != nil {
		return reply(out, Response{V: Version, Schema: Version, Code: string(invalidRequest), Phase: "ERROR"})
	}
	info, err := os.Lstat(opts.Socket)
	if err != nil {
		return reply(out, Response{V: Version, Schema: Version, Code: "WRITER_UNAVAILABLE", Phase: "OFFLINE"})
	}
	stat, ok := info.Sys().(*syscall.Stat_t)
	if !ok || stat.Uid != uint32(os.Geteuid()) || info.Mode()&os.ModeSocket == 0 || info.Mode().Perm() != 0o600 {
		return reply(out, Response{V: Version, Schema: Version, Code: "UNSAFE_SOCKET", Phase: "ERROR"})
	}
	dialer := net.Dialer{Timeout: 5 * time.Second}
	conn, err := dialer.DialContext(ctx, "unix", opts.Socket)
	if err != nil {
		return reply(out, Response{V: Version, Schema: Version, Code: "WRITER_UNAVAILABLE", Phase: "OFFLINE"})
	}
	defer func() { _ = conn.Close() }()
	cancelIO := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer cancelIO()
	if err := conn.SetDeadline(time.Now().Add(requestTimeout + 10*time.Second)); err != nil {
		return err
	}
	if _, err := conn.Write(append(line, '\n')); err != nil {
		return err
	}
	reader := bufio.NewReader(io.LimitReader(conn, maxState))
	responseLine, err := reader.ReadBytes('\n')
	if err != nil {
		return reply(out, Response{V: Version, Schema: Version, Code: "RPC_RESULT_UNKNOWN", Phase: recovery})
	}
	var response Response
	if err := decodeStrict(bytes.NewReader(responseLine), &response); err != nil || response.V != Version {
		return reply(out, Response{V: Version, Schema: Version, Code: "RPC_RESULT_UNKNOWN", Phase: recovery})
	}
	return reply(out, response)
}
