package cli

import (
	"crypto/ecdsa"
	"crypto/sha256"
	"encoding/json"
	"path/filepath"
	"testing"
	"time"

	"github.com/oxakromax/countersign/cli/internal/protocol"
)

// verifyProof hace lo que haría un verificador externo: solo conoce el buzón y
// la clave pública del celular.
func verifyProof(t *testing.T, fx *testFixture, out string) (protocol.Request, protocol.ResponseBody) {
	t.Helper()
	var proof approvalProof
	if err := json.Unmarshal([]byte(out), &proof); err != nil {
		t.Fatalf("stdout no es un comprobante: %q (%v)", out, err)
	}
	p, err1 := protocol.UnB64(proof.Request)
	body, err2 := protocol.UnB64(proof.Response.Body)
	sig, err3 := protocol.UnB64(proof.Response.Sig)
	if err1 != nil || err2 != nil || err3 != nil || proof.Response.Alg != protocol.AlgES256 {
		t.Fatalf("comprobante mal formado: %+v", proof)
	}
	var req protocol.Request
	var res protocol.ResponseBody
	if json.Unmarshal(p, &req) != nil || json.Unmarshal(body, &res) != nil {
		t.Fatal("JSON inválido en el comprobante")
	}
	hash := sha256.Sum256(protocol.LP([]byte("vistobueno/v1/request"), []byte(fx.mailbox), []byte(req.ID), p))
	digest := sha256.Sum256(protocol.LP([]byte("vistobueno/v1/response"), []byte(fx.mailbox), []byte(req.ID), hash[:], body))
	if !ecdsa.VerifyASN1(&fx.phoneKey.PublicKey, digest[:], sig) {
		t.Fatal("la firma no corresponde a la solicitud del comprobante")
	}
	if res.RequestHash != protocol.B64(hash[:]) || res.ID != req.ID || res.Decision != protocol.Approve {
		t.Fatalf("respuesta inesperada: %+v", res)
	}
	return req, res
}

func TestAprobarComprobante(t *testing.T) {
	fx := newFixture(t)
	local := newFakeLocal()
	deps := defaultTestDeps()
	deps.Local = local
	witness := filepath.Join(t.TempDir(), "witness")
	reason := "root por 30m, pedido por bash ← claude <&>"
	done, _, _ := startCLI(t, []string{"aprobar", "--comprobante", "--motivo", reason, "--", "touch", witness}, &mockTerminal{}, deps)
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	_, res := approvePending(t, fx, env, nil)
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitOK {
		t.Fatalf("código %d, err=%q", out.code, out.err)
	}
	req, _ := verifyProof(t, fx, out.out)
	if req.Reason != reason || len(req.Command) != 2 || req.Command[0] != resolvedPath(t, "touch") || req.Command[1] != witness {
		t.Fatalf("solicitud inesperada: %+v", req)
	}
	assertNoFile(t, witness)
	if n := local.calls.Load(); n != 0 {
		t.Fatalf("se ofreció aprobar en el escritorio %d veces", n)
	}
	if !fx.fake.WaitForRequestDeleted(fx.mailbox, env.ID, 2*time.Second) {
		t.Fatal("solicitud no borrada")
	}
}

func TestAprobarComprobanteRechazado(t *testing.T) {
	fx := newFixture(t)
	done, _, _ := startCLI(t, []string{"aprobar", "--comprobante", "--motivo", "x"}, &mockTerminal{}, defaultTestDeps())
	env, err := fx.fake.WaitForPendingRequest(fx.mailbox, 3*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	_, res := denyPending(t, fx, env)
	if err := fx.fake.PhonePutResponse(fx.phone, fx.mailbox, env.ID, res); err != nil {
		t.Fatal(err)
	}
	out := awaitResult(t, done, 5*time.Second)
	if out.code != ExitDenied || out.out != "" {
		t.Fatalf("código %d, stdout=%q", out.code, out.out)
	}
}

func TestComprobanteSoloEnAprobar(t *testing.T) {
	newFixture(t)
	for _, args := range [][]string{
		{"pedir", "--comprobante", "--motivo", "x", "--env", "T", "--", "true"},
		{"preguntar", "--comprobante", "--motivo", "x", "--texto", "T"},
		{"aprobar", "--comprobante=si", "--motivo", "x"},
	} {
		if out := runCLI(t, args, &mockTerminal{}, defaultTestDeps()); out.code != ExitUsage {
			t.Fatalf("%v: código %d, quiero %d", args, out.code, ExitUsage)
		}
	}
}
