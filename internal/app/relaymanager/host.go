package relaymanager

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"io/fs"
	"os"
	"strconv"
	"strings"
	"syscall"
)

func (m *manager) hostRoot() (*os.Root, error) {
	info, err := os.Lstat(m.hostDir)
	if err != nil || !privateFile(info, 0o700, true) {
		return nil, hostUnverified
	}
	return os.OpenRoot(m.hostDir)
}

func realDirectory(root *os.Root, path string) bool {
	info, err := root.Lstat(path)
	return err == nil && privateFile(info, 0o700, true)
}

func guard(root *os.Root, id string) bool {
	path := id + "/compose.next.yaml"
	if !realDirectory(root, id) || !realDirectory(root, path) {
		return false
	}
	dir, err := root.Open(path)
	if err != nil {
		return false
	}
	defer func() { _ = dir.Close() }()
	list, err := dir.ReadDir(1)
	return len(list) == 0 && errors.Is(err, io.EOF)
}

func absent(root *os.Root, path string) bool {
	_, err := root.Lstat(path)
	return errors.Is(err, fs.ErrNotExist)
}

func (m *manager) guards(e Entry, migration bool) error {
	root, err := m.hostRoot()
	if err != nil {
		return hostUnverified
	}
	defer func() { _ = root.Close() }()
	if !guard(root, e.ID) || !guard(root, e.Token) {
		return hostUnverified
	}
	if !absent(root, e.Token+"/compose.yaml") || !absent(root, e.Token+"/runtime") {
		return foreignOwner
	}
	if !migration && !legacyAbsent(root, e.ID) {
		return foreignOwner
	}
	return reservedByLegacy(root, e.ID, e.ListenPort)
}

func legacyAbsent(root *os.Root, id string) bool {
	if !absent(root, id+"/compose.yaml") {
		return false
	}
	runtime := id + "/runtime"
	if absent(root, runtime) {
		return true
	}
	return realDirectory(root, runtime) && absent(root, runtime+"/mapping") && absent(root, runtime+"/mapping.next")
}

func privateRead(root *os.Root, path string, limit int64) ([]byte, error) {
	f, err := root.OpenFile(path, os.O_RDONLY|syscall.O_NOFOLLOW|syscall.O_NONBLOCK, 0)
	if err != nil {
		return nil, err
	}
	defer func() { _ = f.Close() }()
	info, err := f.Stat()
	if err != nil || !privateFile(info, 0o600, false) || info.Size() > limit {
		return nil, hostUnverified
	}
	return io.ReadAll(io.LimitReader(f, limit+1))
}

func (m *manager) legacyFiles(id string, expected *Legacy, running bool) error {
	return m.checkLegacyFiles(id, expected, running, false)
}

func (m *manager) checkLegacyFiles(id string, expected *Legacy, running, mayBeIncomplete bool) error {
	root, err := m.hostRoot()
	if err != nil {
		return hostUnverified
	}
	defer func() { _ = root.Close() }()
	if !realDirectory(root, id) {
		return hostUnverified
	}
	if mayBeIncomplete && legacyAbsent(root, id) {
		return nil
	}
	if !running {
		if !legacyAbsent(root, id) {
			return foreignOwner
		}
		return nil
	}
	payload, err := privateRead(root, id+"/compose.yaml", 128<<10)
	if err != nil {
		return hostUnverified
	}
	sum := sha256.Sum256(payload)
	if hex.EncodeToString(sum[:]) != expected.ComposeHash {
		return stalePlan
	}
	runtime := id + "/runtime"
	if !realDirectory(root, runtime) || !absent(root, runtime+"/mapping.next") {
		return hostUnverified
	}
	if mayBeIncomplete && absent(root, runtime+"/mapping") {
		return nil
	}
	payload, err = privateRead(root, runtime+"/mapping", 256)
	if err != nil {
		return hostUnverified
	}
	actual, err := parseMapping(payload)
	if err != nil {
		return err
	}
	actual.Interface = expected.Mapping.Interface
	if actual != expected.Mapping {
		return stalePlan
	}
	return nil
}

func parseMapping(payload []byte) (Mapping, error) {
	fields := strings.Fields(string(payload))
	if len(fields) != 4 || !ipv4(fields[0]) || !ipv4(fields[2]) || fields[0] == fields[2] ||
		strings.TrimSuffix(string(payload), "\n") != strings.Join(fields, " ") {
		return Mapping{}, hostUnverified
	}
	listen, err := parsePort(fields[1])
	if err != nil {
		return Mapping{}, err
	}
	port, err := parsePort(fields[3])
	if err != nil {
		return Mapping{}, err
	}
	return Mapping{LocalIP: fields[0], TargetIP: fields[2], ListenPort: listen, TargetPort: port}, nil
}

func parsePort(raw string) (uint16, error) {
	port, err := strconv.ParseUint(raw, 10, 16)
	if err != nil || port == 0 || strconv.FormatUint(port, 10) != raw {
		return 0, hostUnverified
	}
	return uint16(port), nil
}

func legacyCommand(payload []byte, id string) (uint16, string, error) {
	var args []string
	for line := range strings.SplitSeq(string(payload), "\n") {
		line = strings.TrimSpace(line)
		if !strings.HasPrefix(line, "command:") {
			continue
		}
		if args != nil || json.Unmarshal([]byte(strings.TrimPrefix(line, "command:")), &args) != nil ||
			len(args) != 8 || args[0] != "relay" || args[1] != "serve" || args[2] != id {
			return 0, "", hostUnverified
		}
	}
	if len(args) != 8 {
		return 0, "", hostUnverified
	}
	port, err := parsePort(args[3])
	target := args[4] + ":" + args[5]
	if _, _, targetErr := parseTarget(target); err != nil || targetErr != nil {
		return 0, "", hostUnverified
	}
	return port, target, nil
}

func (m *manager) legacyReservations(id string, port uint16) error {
	root, err := m.hostRoot()
	if err != nil {
		return hostUnverified
	}
	defer func() { _ = root.Close() }()
	return reservedByLegacy(root, id, port)
}

// A stopped legacy relay can still purge its saved tuple. The Compose
// selection and both mapping files independently reserve their ingress.
func reservedByLegacy(root *os.Root, exclude string, port uint16) error {
	dir, err := root.Open(".")
	if err != nil {
		return hostUnverified
	}
	defer func() { _ = dir.Close() }()
	for {
		names, err := dir.Readdirnames(128)
		for _, id := range names {
			if !validID(id) || id == exclude {
				continue
			}
			if !realDirectory(root, id) {
				return hostUnverified
			}
			if err := inspectLegacyPort(root, id, port); err != nil {
				return err
			}
		}
		if errors.Is(err, io.EOF) {
			return nil
		}
		if err != nil {
			return hostUnverified
		}
	}
}

func inspectLegacyPort(root *os.Root, id string, port uint16) error {
	for _, name := range []string{"compose.yaml", "compose.next.yaml"} {
		path := id + "/" + name
		if absent(root, path) || (name == "compose.next.yaml" && guard(root, id)) {
			continue
		}
		data, err := privateRead(root, path, 128<<10)
		if err != nil {
			return hostUnverified
		}
		listen, _, err := legacyCommand(data, id)
		if err != nil {
			return err
		}
		if listen == port {
			return conflict
		}
	}
	runtime := id + "/runtime"
	if absent(root, runtime) {
		return nil
	}
	if !realDirectory(root, runtime) {
		return hostUnverified
	}
	for _, name := range []string{"mapping", "mapping.next"} {
		path := runtime + "/" + name
		if absent(root, path) {
			continue
		}
		data, err := privateRead(root, path, 256)
		if err != nil {
			return hostUnverified
		}
		mapping, err := parseMapping(data)
		if err != nil {
			return err
		}
		if mapping.ListenPort == port {
			return conflict
		}
	}
	return nil
}

// A writer resumed before cleanup may have changed DNS since the preflight.
// The Compose bytes still bind the requested host and both UDP ports.
func (m *manager) resumedLegacy(e Entry) (Mapping, error) {
	root, err := m.hostRoot()
	if err != nil {
		return Mapping{}, hostUnverified
	}
	defer func() { _ = root.Close() }()
	data, err := privateRead(root, e.ID+"/compose.yaml", 128<<10)
	if err != nil {
		return Mapping{}, hostUnverified
	}
	sum := sha256.Sum256(data)
	listen, target, err := legacyCommand(data, e.ID)
	if err != nil || hex.EncodeToString(sum[:]) != e.Legacy.ComposeHash || listen != e.ListenPort || target != e.Target {
		return Mapping{}, stalePlan
	}
	runtime := e.ID + "/runtime"
	if !realDirectory(root, runtime) || !absent(root, runtime+"/mapping.next") {
		return Mapping{}, hostUnverified
	}
	data, err = privateRead(root, runtime+"/mapping", 256)
	if err != nil {
		return Mapping{}, hostUnverified
	}
	mapping, err := parseMapping(data)
	host, port, targetErr := parseTarget(e.Target)
	if err != nil || targetErr != nil || mapping.ListenPort != listen || mapping.TargetPort != port ||
		(ipv4(host) && mapping.TargetIP != host) {
		return Mapping{}, stalePlan
	}
	return mapping, nil
}
