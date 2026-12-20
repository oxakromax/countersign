package cli

import (
	"context"
	"errors"
	"time"

	"github.com/oxakromax/countersign/cli/internal/agent"
	"github.com/oxakromax/countersign/cli/internal/protocol"
)

// AgentClient talks to the local `csign agente` process. A nil AgentClient means no agent.
type AgentClient interface {
	// Lookup returns one value per input, in order, only when every input has Saved != "" and all are
	// remembered for this mailbox with a compatible type. ok=false otherwise. Never returns partial results.
	Lookup(ctx context.Context, mailbox string, inputs []protocol.Input) (values []string, ok bool, err error)
	// Remember stores the values of the inputs with Saved != "" until expires.
	Remember(ctx context.Context, mailbox string, inputs []protocol.Input, values []string, expires time.Time) error
}

// LocalApprover shows the desktop approval window of this PC. It returns an
// error (and shows nothing) when the desktop vault is closed or there is no agent.
type LocalApprover interface {
	ApproveLocal(ctx context.Context, req agent.LocalRequest) (agent.LocalDecision, error)
}

// agentBridge connects to `csign agente` on every call, so a missing agent never
// blocks or breaks a request.
type agentBridge struct{}

func (agentBridge) dial(ctx context.Context) (*agent.Client, error) {
	dctx, cancel := context.WithTimeout(ctx, 2*time.Second)
	defer cancel()
	return agent.Dial(dctx)
}

func (b agentBridge) Lookup(ctx context.Context, mailbox string, inputs []protocol.Input) ([]string, bool, error) {
	c, err := b.dial(ctx)
	if errors.Is(err, agent.ErrNotRunning) {
		return nil, false, nil
	}
	if err != nil {
		return nil, false, err
	}
	return c.Lookup(ctx, mailbox, inputs)
}

func (b agentBridge) Remember(ctx context.Context, mailbox string, inputs []protocol.Input, values []string, expires time.Time) error {
	c, err := b.dial(ctx)
	if err != nil {
		return err
	}
	return c.Remember(ctx, mailbox, inputs, values, expires)
}

func (b agentBridge) ApproveLocal(ctx context.Context, req agent.LocalRequest) (agent.LocalDecision, error) {
	c, err := b.dial(ctx)
	if err != nil {
		return agent.LocalDecision{}, agent.ErrUnavailable
	}
	return c.ApproveLocal(ctx, req)
}

// pairingChanged drops everything the agent remembered from the old pairing.
// Without an agent there is nothing to do.
func (b agentBridge) pairingChanged() {
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	if c, err := b.dial(ctx); err == nil {
		_ = c.Forget(ctx, "")
		_ = c.Sync(ctx)
	}
}

// syncHint tells the agent that the phone left vault changes in the Worker.
// Without an agent, or with the vault closed, it asks for them on unlocking.
func (b agentBridge) syncHint() {
	ctx, cancel := context.WithTimeout(context.Background(), 500*time.Millisecond)
	defer cancel()
	if c, err := b.dial(ctx); err == nil {
		_ = c.Sync(ctx)
	}
}
