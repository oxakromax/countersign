//go:build !linux

package agent

import (
	"errors"
	"net"
)

var errPeerUID = errors.New("el cliente del agente no pertenece al mismo usuario")

func checkPeerUID(peer, self uint32) error {
	if peer != self {
		return errPeerUID
	}
	return nil
}

func peerUID(*net.UnixConn) (uint32, error) {
	return 0, errors.New("SO_PEERCRED no está disponible en esta plataforma")
}
