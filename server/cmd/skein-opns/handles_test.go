package main

// THE PROOF of a registration on the built binary (standUp, opns_test.go: the assembled image, all six
// apps, the chain's script check, the signer; stand-ins for chaintracks, Arcade, the blocks and the page), by
// stock clients: go-sdk's PushDrop template makes the published profile and spends it, go-sdk verifies and
// decrypts the certificate, go-sdk's BRC-104 client and the Go Socket.IO client carry the messages.
//
// The name is `sa`, minted to a key this test holds (src/fixtures/handles, its SOURCE): its mint's covenant and
// scripts run for real. The walk is TestBinaryHandles' steps; the facts are counted in the home after the stop.
//
// Variables: opns_test.go's.

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/url"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/bsv-blockchain/go-message-box-server/pkg/livesocket"
	"github.com/bsv-blockchain/go-message-box-server/pkg/livesocket/livesockettest"
	"github.com/bsv-blockchain/go-sdk/auth"
	"github.com/bsv-blockchain/go-sdk/auth/certificates"
	ec "github.com/bsv-blockchain/go-sdk/primitives/ec"
	"github.com/bsv-blockchain/go-sdk/script"
	"github.com/bsv-blockchain/go-sdk/transaction"
	"github.com/bsv-blockchain/go-sdk/transaction/template/p2pkh"
	"github.com/bsv-blockchain/go-sdk/transaction/template/pushdrop"
	"github.com/bsv-blockchain/go-sdk/wallet"

	"github.com/shruggr/skein-messagebox/server/live"
	"github.com/shruggr/skein/gohost/dagcbor"
	"github.com/shruggr/skein/gohost/host"
	"github.com/shruggr/skein/gohost/store"
	"github.com/shruggr/skein/gohost/testsupport/chaintest"
)

// The name's mint and its funding (src/fixtures/handles), and the name.
const (
	saMintTxid    = "0699905b86b71b6f3ff1ea99476c831af369382b685cd3faa0bdf7d3c5266ebf"
	saFundingTxid = "1338fbe4ee7c615d6b67f5036fe0677fc4267c083e12624b39c7e558b482795c"
	saName        = "sa"
)

// handleType: BRC-169's certificate type (the CLI's --types value in deploy/README.md).
const handleType = "XgCFdUfxEcI+3xtDjsIuSAjMl5EwzCUjsQc45ds1lC8="

// nameProtocol: the published profile's derivation, [1, "opns name"], the counterparty anyone.
var (
	nameProtocol = wallet.Protocol{SecurityLevel: wallet.SecurityLevelEveryApp, Protocol: "opns name"}
	anyone       = wallet.Counterparty{Type: wallet.CounterpartyTypeAnyone}
)

func protoWallet(t *testing.T, k *ec.PrivateKey) *wallet.CompletedProtoWallet {
	t.Helper()
	w, err := wallet.NewCompletedProtoWallet(k)
	if err != nil {
		t.Fatal(err)
	}
	return w
}

func pubHex(k *ec.PrivateKey) string { return k.PubKey().ToDERHex() }

func p2pkhLock(t *testing.T, k *ec.PrivateKey) *script.Script {
	t.Helper()
	a, err := script.NewAddressFromPublicKey(k.PubKey(), true)
	if err != nil {
		t.Fatal(err)
	}
	s, err := p2pkh.Lock(a)
	if err != nil {
		t.Fatal(err)
	}
	return s
}

// coin: the output the name is in, and how its owner spends it.
type coin struct {
	tx     *transaction.Transaction
	vout   uint32
	unlock transaction.UnlockingScriptTemplate
}

func (c coin) outpoint() string { return fmt.Sprintf("%s.%d", c.tx.TxID(), c.vout) }

// move: a transaction spending c to lock, 1 satoshi.
func (c coin) move(t *testing.T, lock *script.Script) *transaction.Transaction {
	t.Helper()
	tx := transaction.NewTransaction()
	tx.AddInput(&transaction.TransactionInput{SourceTXID: c.tx.TxID(), SourceTxOutIndex: c.vout, SourceTransaction: c.tx, UnlockingScriptTemplate: c.unlock, SequenceNumber: 0xffffffff})
	tx.AddOutput(&transaction.TransactionOutput{Satoshis: 1, LockingScript: lock})
	if err := tx.Sign(); err != nil {
		t.Fatal(err)
	}
	return tx
}

// dropUnlock: go-sdk's PushDrop unlocker as the unlocking template go-sdk's transaction takes.
type dropUnlock struct{ u *pushdrop.Unlocker }

func (d dropUnlock) Sign(tx *transaction.Transaction, i uint32) (*script.Script, error) {
	return d.u.Sign(tx, int(i))
}
func (d dropUnlock) EstimateLength(*transaction.Transaction, uint32) uint32 {
	return d.u.EstimateLength()
}

// publish: owner k spends c to the profile {domain: d, name?} (registerOpns' output); the new coin, k's.
func (c coin) publish(t *testing.T, k *ec.PrivateKey, d, display string) coin {
	t.Helper()
	profile := map[string]any{"domain": d}
	if display != "" {
		profile["name"] = display
	}
	pd := &pushdrop.PushDrop{Wallet: protoWallet(t, k)}
	lock, err := pd.Lock(context.Background(), [][]byte{[]byte("identity"), k.PubKey().Compressed(), []byte("profile"), dagcbor.MustEncode(profile)},
		nameProtocol, c.outpoint(), anyone, true, true, pushdrop.LockBefore)
	if err != nil {
		t.Fatal(err)
	}
	return coin{c.move(t, lock), 0, dropUnlock{pd.Unlock(context.Background(), nameProtocol, c.outpoint(), anyone, wallet.SignOutputsAll, false)}}
}

func p2pkhUnlock(t *testing.T, k *ec.PrivateKey) transaction.UnlockingScriptTemplate {
	t.Helper()
	u, err := p2pkh.Unlock(k, nil)
	if err != nil {
		t.Fatal(err)
	}
	return u
}

// admitted: c's transaction submitted; the STEAK admits output 0.
func (o *opnsHost) admitted(t *testing.T, c coin) {
	t.Helper()
	if st, body := submit(t, o.addr, chaintest.BEEF(t, c.tx)); st != 200 || !strings.Contains(body, `"outputsToAdmit":[0]`) {
		t.Fatalf("submitting %s: %d %s\n%s", c.outpoint(), st, body, o.logs())
	}
}

// post: an unsigned POST /handles/register of exactly body: the status and the answer.
func (o *opnsHost) post(t *testing.T, body string) (int, string) {
	t.Helper()
	req, _ := http.NewRequest("POST", "http://"+o.addr+"/@"+instance+"/handles/register", strings.NewReader(body))
	req.Header.Set("content-type", "application/json")
	return do(t, req)
}

func registration(c coin) string { return `{"outpoint":"` + c.outpoint() + `"}` }

func (o *opnsHost) refused(t *testing.T, body string, status int, code string) {
	t.Helper()
	if st, ans := o.post(t, body); st != status || !strings.Contains(ans, `"code":"`+code+`"`) {
		t.Fatalf("registering %s: %d %s, want %d %s", body, st, ans, status, code)
	}
}

// get: an unsigned GET at the instance; the status and the JSON answer.
func (o *opnsHost) get(t *testing.T, path string) (int, map[string]any) {
	t.Helper()
	req, _ := http.NewRequest("GET", "http://"+o.addr+"/@"+instance+path, nil)
	st, body := do(t, req)
	var m map[string]any
	if err := json.Unmarshal([]byte(body), &m); err != nil {
		t.Fatalf("GET %s: %d %s", path, st, body)
	}
	return st, m
}

func (o *opnsHost) resolve(t *testing.T) (int, map[string]any) {
	t.Helper()
	return o.get(t, "/.well-known/metanet-handles/resolve?handle="+url.QueryEscape(saName+"@"+domain))
}

// resolves: sa resolves to k by the certificate of c.
func (o *opnsHost) resolves(t *testing.T, k *ec.PrivateKey, c coin) map[string]any {
	t.Helper()
	st, m := o.resolve(t)
	cert, _ := m["certificate"].(map[string]any)
	if st != 200 || m["identityKey"] != pubHex(k) || cert["revocationOutpoint"] != c.outpoint() || cert["subject"] != pubHex(k) ||
		m["handle"] != saName || m["domain"] != domain || m["messagebox"] != "https://"+domain+"/messagebox" {
		t.Fatalf("resolve: %d %v, want %s at %s", st, m, pubHex(k), c.outpoint())
	}
	return cert
}

func (o *opnsHost) revoked(t *testing.T, when string) {
	t.Helper()
	if st, m := o.resolve(t); st != 410 || fmt.Sprint(m["error"]) == "" || !strings.Contains(fmt.Sprint(m["error"]), "handle-revoked") {
		t.Fatalf("resolve %s: %d %v, want 410", when, st, m)
	}
}

// registered: k registers c: 200, both copies checked, and it resolves; the answer's bytes.
func (o *opnsHost) registered(t *testing.T, identity string, k *ec.PrivateKey, c coin) string {
	t.Helper()
	st, body := o.post(t, registration(c))
	if st != 200 {
		t.Fatalf("registering %s: %d %s\n%s", c.outpoint(), st, body, o.logs())
	}
	var ans map[string]any
	if err := json.Unmarshal([]byte(body), &ans); err != nil {
		t.Fatal(err)
	}
	issuedChecks(t, ans, o.resolves(t, k, c), identity, k, c.outpoint())
	return body
}

// goSDKCertificate: a certificate as the instance answers it as go-sdk's (a copy of 1sat-accounts' server
// test's, as is issuedChecks below, which also checks the type and the revocation outpoint).
func goSDKCertificate(t *testing.T, v any) *certificates.Certificate {
	t.Helper()
	m, _ := v.(map[string]any)
	str := func(k string) string {
		s, ok := m[k].(string)
		if !ok {
			t.Fatalf("certificate: no %s in %v", k, m)
		}
		return s
	}
	subject, err := ec.PublicKeyFromString(str("subject"))
	if err != nil {
		t.Fatal(err)
	}
	certifier, err := ec.PublicKeyFromString(str("certifier"))
	if err != nil {
		t.Fatal(err)
	}
	out, err := transaction.OutpointFromString(str("revocationOutpoint"))
	if err != nil {
		t.Fatal(err)
	}
	sig, err := hex.DecodeString(str("signature"))
	if err != nil {
		t.Fatal(err)
	}
	fields := map[wallet.CertificateFieldNameUnder50Bytes]wallet.StringBase64{}
	fs, _ := m["fields"].(map[string]any)
	for k, x := range fs {
		fields[wallet.CertificateFieldNameUnder50Bytes(k)] = wallet.StringBase64(x.(string))
	}
	return certificates.NewCertificate(wallet.StringBase64(str("type")), wallet.StringBase64(str("serialNumber")), *subject, *certifier, out, fields, sig)
}

func issuedChecks(t *testing.T, ans map[string]any, resolverCopy any, certifier string, k *ec.PrivateKey, outpoint string) {
	t.Helper()
	held, plain := goSDKCertificate(t, ans["certificate"]), goSDKCertificate(t, resolverCopy)
	for name, c := range map[string]*certificates.Certificate{"the holder's copy": held, "the resolver's copy": plain} {
		if err := c.Verify(context.Background()); err != nil {
			t.Fatalf("go-sdk: %s does not verify: %v", name, err)
		}
		if string(c.Type) != handleType || c.RevocationOutpoint.String() != outpoint ||
			hex.EncodeToString(c.Certifier.Compressed()) != certifier || hex.EncodeToString(c.Subject.Compressed()) != pubHex(k) {
			t.Fatalf("%s: type %s, revocation outpoint %s, certifier %x, subject %x", name, c.Type, c.RevocationOutpoint, c.Certifier.Compressed(), c.Subject.Compressed())
		}
	}
	if held.SerialNumber != plain.SerialNumber {
		t.Fatalf("serials: held %s, resolved %s", held.SerialNumber, plain.SerialNumber)
	}
	for f, want := range map[wallet.CertificateFieldNameUnder50Bytes]string{"handle": saName, "domain": domain} {
		if got, err := base64.StdEncoding.DecodeString(string(plain.Fields[f])); err != nil || string(got) != want {
			t.Fatalf("the resolver's %s: %q %v", f, got, err)
		}
	}
	ring := map[wallet.CertificateFieldNameUnder50Bytes]wallet.StringBase64{}
	rs, _ := ans["keyringForSubject"].(map[string]any)
	for f, x := range rs {
		ring[wallet.CertificateFieldNameUnder50Bytes(f)] = wallet.StringBase64(x.(string))
	}
	got, err := certificates.DecryptFields(context.Background(), protoWallet(t, k), ring, held.Fields, wallet.Counterparty{Type: wallet.CounterpartyTypeOther, Counterparty: &held.Certifier}, false, "")
	if err != nil || got["handle"] != saName || got["domain"] != domain {
		t.Fatalf("the subject decrypts %v %v", got, err)
	}
}

// message: from sends text to `to`'s inbox (BRC-33 JSON, signed): the status and the answer.
func (o *opnsHost) message(t *testing.T, from, to *ec.PrivateKey, text string) (int, string) {
	t.Helper()
	return signed(t, goClient(from, o.addr), o.addr, "POST", instance, "/messagebox/sendMessage", "application/json", messageBody(to, text))
}

func messageBody(to *ec.PrivateKey, text string) []byte {
	b, _ := json.Marshal(map[string]any{"message": map[string]any{"recipient": pubHex(to), "messageBox": "inbox", "body": text}})
	return b
}

// notHosted: a message to a key with no messagebox here: 403 (a check's refusal, answered plain).
func (o *opnsHost) notHosted(t *testing.T, from, to *ec.PrivateKey) {
	t.Helper()
	st, body, plain := plainAnswer(t, goClient(from, o.addr), o.addr, "POST", instance, "/messagebox/sendMessage", "application/json", messageBody(to, "to no one"))
	if !plain || st != 403 || !strings.Contains(body, "ERR_ACCOUNT_REQUIRED") {
		t.Fatalf("a message to a key not hosted: %d %s (plain %v)", st, body, plain)
	}
}

func (o *opnsHost) inbox(t *testing.T, k *ec.PrivateKey) string {
	t.Helper()
	st, body := signed(t, goClient(k, o.addr), o.addr, "POST", instance, "/messagebox/listMessages", "application/json", []byte(`{"messageBox":"inbox"}`))
	if st != 200 {
		t.Fatalf("listMessages: %d %s", st, body)
	}
	return body
}

// listener: k's live socket, joined to its inbox (the client of skein-messagebox server/live's own tests);
// pushed waits for one delivery holding text.
type listener struct {
	mu     sync.Mutex
	events []string
}

func (l *listener) waitFor(t *testing.T, parts ...string) {
	t.Helper()
	for end := time.Now().Add(10 * time.Second); ; time.Sleep(20 * time.Millisecond) {
		l.mu.Lock()
		for _, e := range l.events {
			all := true
			for _, p := range parts {
				all = all && strings.Contains(e, p)
			}
			if all {
				l.mu.Unlock()
				return
			}
		}
		l.mu.Unlock()
		if time.Now().After(end) {
			t.Fatalf("the live socket: no event with %q in %q", parts, l.events)
		}
	}
}

func (o *opnsHost) listen(t *testing.T, k *ec.PrivateKey) *listener {
	t.Helper()
	l := &listener{}
	c := livesockettest.NewClient(t, "http://"+o.addr+"/@"+instance+live.Prefix)
	tr := livesocket.NewTransport(c.Emit, func(error) {})
	if err := c.On(livesocket.AuthMessageEvent, tr.Receive); err != nil {
		t.Fatal(err)
	}
	peer := auth.NewPeer(&auth.PeerOptions{Wallet: protoWallet(t, k), Transport: tr})
	peer.ListenForGeneralMessages(func(_ context.Context, _ *ec.PublicKey, payload []byte) error {
		l.mu.Lock()
		l.events = append(l.events, string(payload))
		l.mu.Unlock()
		return nil
	})
	livesockettest.Connect(t, c)
	livesockettest.WaitConnected(t, c)
	emit := func(name string, data any) {
		b, _ := json.Marshal(map[string]any{"eventName": name, "data": data})
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		if err := peer.ToPeer(ctx, b, nil, 10_000); err != nil {
			t.Fatalf("emit %s: %v", name, err)
		}
	}
	emit("authenticated", map[string]any{"identityKey": pubHex(k)})
	l.waitFor(t, "authenticationSuccess")
	emit("joinRoom", pubHex(k)+"-inbox")
	l.waitFor(t, "joinedRoom")
	return l
}

// rejected: the network rejects c's transaction, once it was broadcast.
func (o *opnsHost) rejected(t *testing.T, c coin) {
	t.Helper()
	txid := c.tx.TxID().String()
	for end := time.Now().Add(30 * time.Second); len(o.arc.PostsOf(txid)) == 0; time.Sleep(50 * time.Millisecond) {
		if time.Now().After(end) {
			t.Fatalf("%s was not broadcast\n%s", txid, o.logs())
		}
	}
	o.arc.Reject(txid)
}

// resolveBecomes: wait until resolve answers status (a rejection reaches the instance by itself).
func (o *opnsHost) resolveBecomes(t *testing.T, status int) {
	t.Helper()
	for end := time.Now().Add(30 * time.Second); ; time.Sleep(50 * time.Millisecond) {
		st, m := o.resolve(t)
		if st == status {
			return
		}
		if time.Now().After(end) {
			t.Fatalf("resolve: %d %v, want %d\n%s", st, m, status, o.logs())
		}
	}
}

func TestBinaryHandles(t *testing.T) {
	g, f, fund := fixtureTx(t, genesisTxid), fixtureTx(t, fundingTxid), fixtureIn(t, "handles", saFundingTxid)
	o := standUp(t, g, f, fund)
	k, _ := ec.PrivateKeyFromBytes(bytes.Repeat([]byte{0x11}, 32)) // the fixture's published test key
	l := newKey(t)

	// The tree down to sa, whose mint is K's: the chain runs both covenants.
	m, sa := fixtureTx(t, mintTxid), fixtureIn(t, "handles", saMintTxid)
	m.Inputs[0].SourceTransaction, m.Inputs[1].SourceTransaction = g, f
	sa.Inputs[0].SourceTransaction, sa.Inputs[1].SourceTransaction = m, fund
	for _, tx := range []*transaction.Transaction{g, m, sa} {
		if st, body := submit(t, o.addr, chaintest.BEEF(t, tx)); st != 200 || !strings.Contains(body, `"outputsToAdmit":[0`) {
			t.Fatalf("submitting %s: %d %s\n%s", tx.TxID(), st, body, o.logs())
		}
	}
	mint := coin{sa, 2, p2pkhUnlock(t, k)}

	// The manifest names the certifier, the card's identity key, and keeps the page's permissions.
	_, card := o.get(t, "/.well-known/skein")
	identity, _ := card["identity"].(string)
	st, man := o.get(t, "/manifest.json")
	mt, _ := man["metanet"].(map[string]any)
	trust, _ := mt["trust"].(map[string]any)
	hs, _ := mt["handles"].(map[string]any)
	if len(identity) != 66 || st != 200 || man["name"] != "1Sat.name" || mt["groupPermissions"] == nil || trust["publicKey"] != identity ||
		hs["domain"] != domain || hs["resolve"] != "https://"+domain+"/.well-known/metanet-handles/resolve" {
		t.Fatalf("the manifest: %d %v; the card's identity %q", st, man, identity)
	}

	// Refusals before any registration; none states a fact (counted at the end). K publishes for another
	// domain first, then for this one.
	o.refused(t, `{"outpoint":"x"}`, 400, "ERR_INVALID_REGISTRATION")
	o.refused(t, `{"outpoint":"`+strings.Repeat("ab", 32)+`.0"}`, 404, "ERR_NOT_ADMITTED")
	o.refused(t, registration(mint), 422, "ERR_NO_PROFILE")
	other := mint.publish(t, k, "y.test", "")
	o.admitted(t, other)
	o.refused(t, registration(other), 422, "ERR_OTHER_DOMAIN")
	k1 := other.publish(t, k, "X.test", "Kay") // the domain's case is nothing
	o.admitted(t, k1)
	o.refused(t, registration(other), 409, "ERR_NOT_CURRENT") // the bytes refused 422 above: a check's refusal starts no thread
	o.notHosted(t, l, k)
	if st, _ := o.resolve(t); st != 404 {
		t.Fatalf("resolve before any registration: %d", st)
	}

	// 1. K registers.
	first := o.registered(t, identity, k, k1)
	// 2. The same request again, and one that differs by a space (another thread): the same certificate.
	for _, body := range []string{registration(k1), registration(k1) + " "} {
		if st, ans := o.post(t, body); st != 200 || ans != first {
			t.Fatalf("registering again: %d %s", st, ans)
		}
	}
	// 3. K's messagebox: a message accepted, listed and pushed; L's is not hosted.
	sock := o.listen(t, k)
	if st, body := o.message(t, l, k, "hello K"); st != 200 {
		t.Fatalf("a message to K: %d %s\n%s", st, body, o.logs())
	}
	sock.waitFor(t, "sendMessage-"+pubHex(k)+"-inbox", "hello K", pubHex(l))
	if got := o.inbox(t, k); !strings.Contains(got, "hello K") {
		t.Fatalf("K's inbox: %s", got)
	}
	o.notHosted(t, k, l)
	// 4. K edits the profile: not current until registered; then a new certificate.
	k2 := k1.publish(t, k, domain, "Kay Two")
	o.admitted(t, k2)
	o.revoked(t, "after K's edit")
	if again := o.registered(t, identity, k, k2); again == first {
		t.Fatal("the new output was answered the old certificate")
	}
	// 5. K sends the name to L: not current. L publishes and registers; K's key stays hosted.
	sent := coin{k2.move(t, p2pkhLock(t, l)), 0, p2pkhUnlock(t, l)}
	o.admitted(t, sent)
	o.revoked(t, "after the transfer")
	l1 := sent.publish(t, l, domain, "")
	o.admitted(t, l1)
	o.revoked(t, "before L registers")
	lFirst := o.registered(t, identity, l, l1)
	for _, to := range []*ec.PrivateKey{k, l} {
		if st, body := o.message(t, o.root, to, "after the transfer"); st != 200 {
			t.Fatalf("a message to %s: %d %s", pubHex(to), st, body)
		}
	}
	// 6. L sends the name on to B, who publishes and registers; the network rejects B's publish, then the
	// transfer to B: the name is back at l1, and resolve answers L's certificate again with no new request.
	b := newKey(t)
	toB := coin{l1.move(t, p2pkhLock(t, b)), 0, p2pkhUnlock(t, b)}
	o.admitted(t, toB)
	b1 := toB.publish(t, b, domain, "Bee")
	o.admitted(t, b1)
	o.registered(t, identity, b, b1)
	o.rejected(t, b1)
	o.resolveBecomes(t, 410) // at toB: B holds the name there, with no profile and no certificate
	o.refused(t, registration(b1)+" ", 404, "ERR_NOT_ADMITTED")
	o.rejected(t, toB)
	o.resolveBecomes(t, 200)
	o.resolves(t, l, l1)
	// The registration of l1 again, the same bytes and others: the first answer, nothing stated.
	for _, body := range []string{registration(l1), registration(l1) + " "} {
		if st, ans := o.post(t, body); st != 200 || ans != lFirst {
			t.Fatalf("registering l1 again: %d %s", st, ans)
		}
	}
	o.resolves(t, l, l1)
	// 7. A restart: the same answers.
	o.restart(t)
	o.resolves(t, l, l1)
	if st, body := o.message(t, k, l, "after the restart"); st != 200 {
		t.Fatalf("a message to L after the restart: %d %s", st, body)
	}
	o.stop(t)
	handlesFacts(t, o.home, []*ec.PrivateKey{k, nil, l, b}, []string{k1.outpoint(), k2.outpoint(), l1.outpoint(), b1.outpoint()})
}

// handlesFacts: everything the handles app stated in the home (its host stopped): the certificates of sa naming
// outputs in this order, and each key's one fact, the key itself, in the step of its first certificate (keys: by
// certificate, nil where the key was hosted already).
func handlesFacts(t *testing.T, home string, keys []*ec.PrivateKey, outputs []string) {
	t.Helper()
	h, err := host.Start(context.Background(), host.Config{Home: home, HostInstance: instance, Log: slog.New(slog.NewTextHandler(io.Discard, nil))})
	if err != nil {
		t.Fatal(err)
	}
	defer func() {
		sctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
		defer cancel()
		if err := h.Stop(sctx); err != nil {
			t.Errorf("stop: %v", err)
		}
	}()
	if err := h.Pool().View(context.Background(), instance, func(v store.View) error {
		all, err := store.Under(v, "handles/")
		if err != nil {
			return err
		}
		want := len(outputs)
		for _, key := range keys {
			if key != nil {
				want++
			}
		}
		if len(all) != want {
			t.Errorf("%d facts under handles/, want %d: %v", len(all), want, all)
		}
		certs, err := versionsOf(v, "handles/cert/"+saName)
		if err != nil {
			return err
		}
		if len(certs) != len(outputs) {
			t.Fatalf("handles/cert/%s: %d versions, want %d", saName, len(certs), len(outputs))
		}
		for i, c := range certs {
			b, ok, err := v.Get(c.Record.Bytes())
			if err != nil || !ok {
				return fmt.Errorf("certificate %d: %v %v", i, ok, err)
			}
			if m, err := dagcbor.Map(b); err != nil || m["revocationOutpoint"] != outputs[i] || len(m) != 7 {
				t.Errorf("certificate %d: %v %v, want of %s", i, m, err, outputs[i])
			}
		}
		for i, key := range keys {
			if key == nil {
				continue
			}
			vs, err := versionsOf(v, "handles/key/"+pubHex(key))
			if err != nil || len(vs) != 1 {
				t.Fatalf("handles/key/%s: %d versions, %v", pubHex(key), len(vs), err)
			}
			b, ok, err := v.Get(vs[0].Record.Bytes())
			if err != nil || !ok || !bytes.Equal(b, dagcbor.MustEncode(key.PubKey().Compressed())) || vs[0].Tick != certs[i].Tick {
				t.Errorf("handles/key/%s: %x (%v %v) at tick %d, its certificate's %d", pubHex(key), b, ok, err, vs[0].Tick, certs[i].Tick)
			}
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
}
