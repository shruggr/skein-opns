package main

// THE PROOF of the marketplace fee on the built binary (standUp, opns_test.go): root sets the rate over
// BRC-104 and anyone reads it; the name `sa` (src/fixtures/handles, whose key this test holds) moves with a
// fee output whose key go-sdk derives from the card's identity, then without one; the home holds the one fact.
//
// These move a plain name: go-sdk has no OrdLock template. test.zig has the listing script.
//
// Variables: opns_test.go's.

import (
	"bytes"
	"context"
	"encoding/hex"
	"fmt"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/bsv-blockchain/go-sdk/chainhash"
	ec "github.com/bsv-blockchain/go-sdk/primitives/ec"
	"github.com/bsv-blockchain/go-sdk/script"
	"github.com/bsv-blockchain/go-sdk/transaction"
	"github.com/bsv-blockchain/go-sdk/transaction/template/p2pkh"
	"github.com/bsv-blockchain/go-sdk/wallet"

	"github.com/shruggr/skein/gohost/dagcbor"
	"github.com/shruggr/skein/gohost/host"
	"github.com/shruggr/skein/gohost/store"
	"github.com/shruggr/skein/gohost/testsupport/chaintest"
)

var marketFeeProtocol = wallet.Protocol{SecurityLevel: wallet.SecurityLevelEveryApp, Protocol: "opns market fee"}

// feeKey: the key a fee for listing (<txid>.<vout>) is paid to, at the instance whose identity key is identity:
// what anyone derives.
func feeKey(t *testing.T, identity *ec.PublicKey, listing string) *ec.PublicKey {
	t.Helper()
	anyoneKey, _ := wallet.AnyoneKey()
	k, err := wallet.NewKeyDeriver(anyoneKey).DerivePublicKey(marketFeeProtocol, listing,
		wallet.Counterparty{Type: wallet.CounterpartyTypeOther, Counterparty: identity}, false)
	if err != nil {
		t.Fatal(err)
	}
	return k
}

func lockTo(t *testing.T, k *ec.PublicKey) (string, *script.Script) {
	t.Helper()
	a, err := script.NewAddressFromPublicKey(k, true)
	if err != nil {
		t.Fatal(err)
	}
	s, err := p2pkh.Lock(a)
	if err != nil {
		t.Fatal(err)
	}
	return a.AddressString, s
}

// TestMarketFeeKey: the vector test.zig (bsvz) and the page's tests (@bsv/sdk) check too.
func TestMarketFeeKey(t *testing.T) {
	instanceKey, identity := ec.PrivateKeyFromBytes(bytes.Repeat([]byte{0x11}, 32))
	if got := identity.ToDERHex(); got != "034f355bdcb7cc0af728ef3cceb9615d90684bb5b2ca5f859ab0f0b704075871aa" {
		t.Fatalf("the identity: %s", got)
	}
	k := feeKey(t, identity, mintTxid+".2")
	if got := k.ToDERHex(); got != "023a812f2403a6d5a0b4be45ccb63282b081aae7d58b143434a7a86d6f1a63061d" {
		t.Fatalf("the public key: %s", got)
	}
	address, lock := lockTo(t, k)
	if address != "1LRimYRQbowfEev2FXv1B8XcrSARoBTrns" || lock.String() != "76a914d5173d367daa04390e51962e787df17e05ce7f6288ac" {
		t.Fatalf("the address and script: %s %s", address, lock)
	}
	// The owner's side: the private key of the same key.
	own, err := wallet.NewKeyDeriver(instanceKey).DerivePrivateKey(marketFeeProtocol, mintTxid+".2", anyone)
	if err != nil || !own.PubKey().IsEqual(k) {
		t.Fatalf("the instance's own derivation: %v", err)
	}
}

func TestBinaryMarketFee(t *testing.T) {
	g, f, fund := fixtureTx(t, genesisTxid), fixtureTx(t, fundingTxid), fixtureIn(t, "handles", saFundingTxid)
	// What pays the fee, proven by a block of its own.
	var made chainhash.Hash
	made[0] = 2
	k, _ := ec.PrivateKeyFromBytes(bytes.Repeat([]byte{0x11}, 32)) // the fixture's published test key
	money := moving([]uint64{1000}, &transaction.TransactionInput{SourceTXID: &made})
	money.Outputs[0].LockingScript = p2pkhLock(t, k)
	o := standUp(t, g, f, fund, money)

	// The rate: 0 before any is set; another key's request refused; root's stated; a body with none refused.
	rate := func(want string) {
		t.Helper()
		if st, m := o.get(t, "/opns/market"); st != 200 || len(m) != 1 || fmt.Sprint(m["rate"]) != want {
			t.Fatalf("GET /opns/market: %d %v, want %s", st, m, want)
		}
	}
	rate("0")
	set := []byte(`{"rate":500}`)
	if st, body, plain := plainAnswer(t, goClient(newKey(t), o.addr), o.addr, "POST", instance, "/opns/market/rate", "application/json", set); !plain || st != 403 {
		t.Fatalf("another key sets the rate: %d %s (plain %v)", st, body, plain)
	}
	rate("0")
	rc := goClient(o.root, o.addr)
	if st, body := signed(t, rc, o.addr, "POST", instance, "/opns/market/rate", "application/json", set); st != 200 || body != `{"rate":500}` {
		t.Fatalf("root sets the rate: %d %s\n%s", st, body, o.logs())
	}
	rate("500")
	if st, body := signed(t, rc, o.addr, "POST", instance, "/opns/market/rate", "application/json", []byte(`{"rate":"x"}`)); st != 400 {
		t.Fatalf("a rate that is no number: %d %s", st, body)
	}
	rate("500")

	// The tree down to sa, whose mint is K's.
	m, sa := fixtureTx(t, mintTxid), fixtureIn(t, "handles", saMintTxid)
	m.Inputs[0].SourceTransaction, m.Inputs[1].SourceTransaction = g, f
	sa.Inputs[0].SourceTransaction, sa.Inputs[1].SourceTransaction = m, fund
	for _, tx := range []*transaction.Transaction{g, m, sa} {
		if st, body := submit(t, o.addr, chaintest.BEEF(t, tx)); st != 200 || !strings.Contains(body, `"outputsToAdmit":[0`) {
			t.Fatalf("submitting %s: %d %s\n%s", tx.TxID(), st, body, o.logs())
		}
	}
	mint := coin{sa, 2, p2pkhUnlock(t, k)}

	// The name moved with a fee output: its key from the card's identity and the outpoint it leaves.
	_, card := o.get(t, "/.well-known/skein")
	id, _ := card["identity"].(string)
	identity, err := ec.PublicKeyFromString(id)
	if err != nil {
		t.Fatalf("the card's identity %q: %v", id, err)
	}
	_, feeLock := lockTo(t, feeKey(t, identity, mint.outpoint()))
	paid := transaction.NewTransaction()
	paid.AddInput(&transaction.TransactionInput{SourceTXID: sa.TxID(), SourceTxOutIndex: 2, SourceTransaction: sa, UnlockingScriptTemplate: mint.unlock, SequenceNumber: 0xffffffff})
	paid.AddInput(&transaction.TransactionInput{SourceTXID: money.TxID(), SourceTxOutIndex: 0, SourceTransaction: money, UnlockingScriptTemplate: p2pkhUnlock(t, k), SequenceNumber: 0xffffffff})
	paid.AddOutput(&transaction.TransactionOutput{Satoshis: 1, LockingScript: p2pkhLock(t, k)})
	paid.AddOutput(&transaction.TransactionOutput{Satoshis: 350, LockingScript: feeLock})
	if err := paid.Sign(); err != nil {
		t.Fatal(err)
	}
	bought := coin{paid, 0, p2pkhUnlock(t, k)}
	o.admitted(t, bought)
	// Moved again with no fee: admitted all the same.
	o.admitted(t, coin{bought.move(t, p2pkhLock(t, k)), 0, nil})
	o.stop(t)
	marketFacts(t, o.home, fmt.Sprintf("opns/market/fee/%s.1", paid.TxID()), 350, mint.outpoint())
}

// marketFacts: everything the home holds under opns/market/ (its host stopped): the rate, {rate: 500}, once, and
// the one fee, named fee, {satoshis, listing}.
func marketFacts(t *testing.T, home, fee string, satoshis int, listing string) {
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
		all, err := store.Under(v, "opns/market/")
		if err != nil {
			return err
		}
		got := map[string]string{}
		for _, f := range all {
			b, ok, err := v.Get(f.Record.Bytes())
			if err != nil || !ok {
				return fmt.Errorf("%s: %v %v", f.Name, ok, err)
			}
			got[f.Name] += hex.EncodeToString(b)
		}
		want := map[string]string{
			"opns/market/rate": hex.EncodeToString(dagcbor.MustEncode(map[string]any{"rate": 500})),
			fee:                hex.EncodeToString(dagcbor.MustEncode(map[string]any{"satoshis": satoshis, "listing": listing})),
		}
		if len(all) != 2 || fmt.Sprint(got) != fmt.Sprint(want) {
			t.Errorf("under opns/market/: %d facts %v, want %v", len(all), got, want)
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
}
