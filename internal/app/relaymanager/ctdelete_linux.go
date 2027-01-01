package relaymanager

import (
	"context"
	"encoding/binary"
	"errors"
	"net/netip"
	"strconv"

	"golang.org/x/sys/unix"
)

// The conntrack CLI exposes the ID in dumps but has no ID delete filter.
// Send one CT_DELETE with both tuples, zone and CTA_ID. The kernel checks the
// original tuple and ID atomically, even if an old connection has expired.
func kernelDelete(ctx context.Context, f flow) error {
	if err := ctx.Err(); err != nil {
		return err
	}
	msg, err := deleteMessage(f)
	if err != nil {
		return err
	}
	fd, err := unix.Socket(unix.AF_NETLINK, unix.SOCK_RAW|unix.SOCK_CLOEXEC, unix.NETLINK_NETFILTER)
	if err != nil {
		return err
	}
	defer func() { _ = unix.Close(fd) }()
	timeout := unix.Timeval{Sec: 2}
	if err := unix.SetsockoptTimeval(fd, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &timeout); err != nil {
		return err
	}
	if err := unix.Sendto(fd, msg, 0, &unix.SockaddrNetlink{Family: unix.AF_NETLINK}); err != nil {
		return err
	}
	var reply [256]byte
	n, from, err := unix.Recvfrom(fd, reply[:], 0)
	if err != nil {
		return err
	}
	sender, ok := from.(*unix.SockaddrNetlink)
	if !ok || sender.Pid != 0 || n < 20 || binary.NativeEndian.Uint16(reply[4:]) != unix.NLMSG_ERROR ||
		binary.NativeEndian.Uint32(reply[8:]) != 1 {
		return tupleUnverified
	}
	code := int32(binary.NativeEndian.Uint32(reply[16:]))
	if code == 0 || errors.Is(unix.Errno(-code), unix.ENOENT) {
		return nil
	}
	return tupleUnverified
}

func attribute(kind uint16, value []byte) []byte {
	size := len(value) + 4
	data := make([]byte, (size+3)&^3)
	binary.NativeEndian.PutUint16(data, uint16(size))
	binary.NativeEndian.PutUint16(data[2:], kind)
	copy(data[4:], value)
	return data
}

func tupleAttribute(kind uint16, tuple [4]string) ([]byte, error) {
	var addresses, ports []byte
	for i, raw := range tuple[:2] {
		addr, err := netip.ParseAddr(raw)
		if err != nil || !addr.Is4() {
			return nil, tupleUnverified
		}
		ip := addr.As4()
		addresses = append(addresses, attribute(uint16(i+1), ip[:])...)
	}
	ports = attribute(1, []byte{unix.IPPROTO_UDP})
	for i, raw := range tuple[2:] {
		port, err := parsePort(raw)
		if err != nil {
			return nil, err
		}
		ports = append(ports, attribute(uint16(i+2), binary.BigEndian.AppendUint16(nil, port))...)
	}
	ip := attribute(unix.NLA_F_NESTED|1, addresses)
	protocol := attribute(unix.NLA_F_NESTED|2, ports)
	return attribute(unix.NLA_F_NESTED|kind, append(ip, protocol...)), nil
}

func deleteMessage(f flow) ([]byte, error) {
	id, err := strconv.ParseUint(f.id, 10, 32)
	if err != nil {
		return nil, tupleUnverified
	}
	zone, err := strconv.ParseUint(f.zone, 10, 16)
	if err != nil {
		return nil, tupleUnverified
	}
	original, err := tupleAttribute(1, f.original)
	if err != nil {
		return nil, err
	}
	reply, err := tupleAttribute(2, f.reply)
	if err != nil {
		return nil, err
	}
	// Linux UAPI nfnetlink_conntrack.h, NFNL_SUBSYS_CTNETLINK / IPCTNL_MSG_CT_DELETE.
	msg := make([]byte, 20)
	binary.NativeEndian.PutUint16(msg[4:], 1<<8|2)
	binary.NativeEndian.PutUint16(msg[6:], unix.NLM_F_REQUEST|unix.NLM_F_ACK)
	binary.NativeEndian.PutUint32(msg[8:], 1)
	msg[16] = unix.AF_INET
	msg = append(msg, original...)
	msg = append(msg, reply...)
	msg = append(msg, attribute(12, binary.BigEndian.AppendUint32(nil, uint32(id)))...)
	msg = append(msg, attribute(18, binary.BigEndian.AppendUint16(nil, uint16(zone)))...)
	binary.NativeEndian.PutUint32(msg, uint32(len(msg)))
	return msg, nil
}
