package transport

import (
	"context"
	"testing"
	"time"

	"github.com/google/uuid"
)

func newTestConnection(depth int) *connection {
	ctx, cancel := context.WithCancel(context.Background())
	return &connection{
		id: uuid.New(), hostID: "host", role: "client", deviceID: "device",
		outbound: make(chan outboundMessage, depth), ctx: ctx, cancel: cancel,
	}
}

func TestExtendUntilClosesImmediatelyForATokenThatHasAlreadyExpired(t *testing.T) {
	conn := newTestConnection(1)
	defer conn.stopExpiry()
	conn.extendUntil(time.Now().Add(-time.Second))

	// Cancelled before extendUntil returns, so there is nothing to wait for.
	if conn.ctx.Err() == nil {
		t.Fatal("an expired token must not extend a connection")
	}
}
