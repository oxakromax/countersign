//go:build !linux

package agent

func protectBuffer([]byte) {}
func releaseBuffer([]byte) {}
func zeroBytes(b []byte) {
	for i := range b {
		b[i] = 0
	}
}
