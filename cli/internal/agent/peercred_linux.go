//go:build linux

package agent

import (
	"errors"
	"net"

	"golang.org/x/sys/unix"
)

var errPeerUID = errors.New("el cliente del agente no pertenece al mismo usuario")

func checkPeerUID(peer, self uint32) error {
	if peer != self {
		return errPeerUID
	}
	return nil
}

func peerUID(conn *net.UnixConn) (uint32, error) {
	raw, err := conn.SyscallConn()
	if err != nil {
		return 0, err
	}
	var cred *unix.Ucred
	var sockErr error
	if err := raw.Control(func(fd uintptr) {
		cred, sockErr = unix.GetsockoptUcred(int(fd), unix.SOL_SOCKET, unix.SO_PEERCRED)
	}); err != nil {
		return 0, err
	}
	if sockErr != nil {
		return 0, sockErr
	}
	if cred == nil {
		return 0, errors.New("sin credenciales del cliente")
	}
	return cred.Uid, nil
}
