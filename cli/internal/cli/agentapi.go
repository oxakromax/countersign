package cli

import (
	"context"
	"time"

	"github.com/oxakromax/vistobueno/cli/internal/protocol"
)

// AgentClient talks to the local `vb agente` process. A nil AgentClient means no agent.
type AgentClient interface {
	// Lookup returns one value per input, in order, only when every input has Saved != "" and all are
	// remembered for this mailbox with a compatible type. ok=false otherwise. Never returns partial results.
	Lookup(ctx context.Context, mailbox string, inputs []protocol.Input) (values []string, ok bool, err error)
	// Remember stores the values of the inputs with Saved != "" until expires.
	Remember(ctx context.Context, mailbox string, inputs []protocol.Input, values []string, expires time.Time) error
}
