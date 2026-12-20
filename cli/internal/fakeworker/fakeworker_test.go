package fakeworker

import (
	"bytes"
	"encoding/json"
	"io"
	"net/http"
	"testing"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

func TestPairingAPIOrderAndSecondOffer(t *testing.T) {
	f := New("enroll-token-falso")
	defer f.Close()
	mailbox := protocol.NewID()
	pcToken := "pc-token-falso"
	pairToken := "pair-token-falso"
	body, _ := json.Marshal(map[string]string{
		"mailbox": mailbox, "pcTokenHash": protocol.TokenHash(pcToken), "pairTokenHash": protocol.TokenHash(pairToken),
	})
	req, err := http.NewRequest(http.MethodPost, f.URL()+"/v1/mailboxes", bytes.NewReader(body))
	if err != nil {
		t.Fatal(err)
	}
	req.Header.Set("Authorization", "Bearer enroll-token-falso")
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = io.Copy(io.Discard, resp.Body)
	resp.Body.Close()
	if resp.StatusCode != http.StatusCreated {
		t.Fatalf("crear buzón: HTTP %d", resp.StatusCode)
	}

	reveal := protocol.PairReveal{
		SigPub: protocol.B64(make([]byte, 32)),
		EphPub: protocol.B64(make([]byte, 32)),
		Nonce:  protocol.B64(make([]byte, 32)),
		Name:   "pc-falso",
	}
	if status, err := f.PutRevealRaw(pcToken, mailbox, reveal); err != nil || status != http.StatusConflict {
		t.Fatalf("revelación antes de oferta: HTTP %d %v", status, err)
	}
	if _, status, err := f.GetReveal(pairToken, mailbox); err != nil || status != http.StatusNotFound {
		t.Fatalf("GET revelación antes de oferta: HTTP %d %v", status, err)
	}
	confirmStatus, err := f.doRaw(http.MethodPost, "/v1/mailboxes/"+mailbox+"/pairing/confirm", pcToken,
		map[string]string{"phoneTokenHash": protocol.TokenHash("phone-token-falso")}, nil)
	if err != nil || confirmStatus != http.StatusConflict {
		t.Fatalf("confirmar antes de revelar: HTTP %d %v", confirmStatus, err)
	}

	offer := protocol.PairOffer{
		SPKI:   protocol.B64(make([]byte, 65)),
		EphPub: protocol.B64(make([]byte, 32)),
		Name:   "POCO falso",
		MAC:    protocol.B64(make([]byte, 32)),
	}
	if status, err := f.PutOfferRaw(pairToken, mailbox, offer); err != nil || status != http.StatusNoContent {
		t.Fatalf("primera oferta: HTTP %d %v", status, err)
	}
	if status, err := f.PutOfferRaw(pairToken, mailbox, offer); err != nil || status != http.StatusConflict {
		t.Fatalf("segunda oferta: HTTP %d %v", status, err)
	}
	if status, err := f.PutRevealRaw(pcToken, mailbox, reveal); err != nil || status != http.StatusNoContent {
		t.Fatalf("revelar: HTTP %d %v", status, err)
	}
	got, status, err := f.GetReveal(pairToken, mailbox)
	if err != nil || status != http.StatusOK || got != reveal {
		t.Fatalf("GET revelación: HTTP %d %v %+v", status, err, got)
	}
	if status, err := f.doRaw(http.MethodPost, "/v1/mailboxes/"+mailbox+"/pairing/confirm", pcToken,
		map[string]string{"phoneTokenHash": protocol.TokenHash("phone-token-falso")}, nil); err != nil || status != http.StatusNoContent {
		t.Fatalf("confirmar: HTTP %d %v", status, err)
	}
	if _, status, _ := f.GetReveal(pairToken, mailbox); status != http.StatusUnauthorized {
		t.Fatalf("pairToken sigue válido tras confirmar: HTTP %d", status)
	}
}
