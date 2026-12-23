package main

// The history fill (../opns-fill) as its own built binary, against the built skein-opns: the real mints of
// this repository's fixtures and made-up moves of their names, each proven by a regtest block, read from a
// stand-in source (the routes of 1sat-stack the tool asks).

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/bsv-blockchain/go-sdk/chainhash"
	"github.com/bsv-blockchain/go-sdk/script"
	"github.com/bsv-blockchain/go-sdk/transaction"
)

// moving: a transaction spending the outputs named (txid, vout) to outputs of sats. Its scripts prove
// nothing: a proven transaction is taken by its block.
func moving(sats []uint64, from ...*transaction.TransactionInput) *transaction.Transaction {
	tx := transaction.NewTransaction()
	for _, in := range from {
		in.UnlockingScript, in.SequenceNumber = &script.Script{}, 0xffffffff
		tx.AddInput(in)
	}
	for _, s := range sats {
		tx.AddOutput(&transaction.TransactionOutput{Satoshis: s, LockingScript: script.NewFromBytes([]byte{0x51})})
	}
	return tx
}

func spending(tx *transaction.Transaction, vout uint32) *transaction.TransactionInput {
	return &transaction.TransactionInput{SourceTXID: tx.TxID(), SourceTxOutIndex: vout}
}

func TestBinaryFill(t *testing.T) {
	var txs []*transaction.Transaction
	mints := map[string]*transaction.Transaction{}
	for _, id := range []string{
		genesisTxid, mintTxid,
		"29ad92e000dd59450fec92aa7b178e88219af92a88cad56109d3efda6d9a8c8a",
		"613a8a5d61ecea44e9ba73084c4f06512c14ee2c0828b6e9b0944fd97b92f74a",
		"2b17a6c520fbdcb4c6c510824c5d55cfaf0ae5fa630afe560fbefeb9eaf0ee9d",
		"2b00ff123ec2afc07e186b11b6b20d0a74d747383095ec7e68c42e8dcd362c47",
		"2320c9d77f4b726303d5845e1962e945d0af8e8ad70e866799e5fb9ec37bc405",
	} {
		mints[id[:4]] = fixtureTx(t, id)
		txs = append(txs, mints[id[:4]])
	}
	// The name s moved behind a funding input (whose value the topic needs: the tool carries its source, and a
	// refusal would stop it), then together with the name sh.
	var made chainhash.Hash
	made[0] = 1
	fund := moving([]uint64{1000}, &transaction.TransactionInput{SourceTXID: &made})
	first := moving([]uint64{1000, 1}, spending(fund, 0), spending(mints["935e"], 2))
	both := moving([]uint64{1, 1}, spending(first, 1), spending(mints["29ad"], 2))
	txs = append(txs, fund, first, both)
	host := standUp(t, txs...)

	byID, spends := map[string]*transaction.Transaction{}, map[string]string{}
	for _, tx := range txs {
		byID[tx.TxID().String()] = tx
		for _, in := range tx.Inputs {
			spends[fmt.Sprintf("%s_%d", in.SourceTXID, in.SourceTxOutIndex)] = tx.TxID().String()
		}
	}
	src := httptest.NewServer(http.HandlerFunc(func(rw http.ResponseWriter, r *http.Request) {
		parts := strings.Split(strings.Trim(r.URL.Path, "/"), "/")
		switch {
		case r.Method == "POST":
			// All but 613a8a5d, which only its mine's spend tells of.
			io.WriteString(rw, `{"UTXOList":[{"txid":"`+mintTxid+`","outputIndex":2,"score":1}],"since":0}`)
		case parts[0] == "beef" && byID[parts[1]] != nil:
			b, err := byID[parts[1]].AtomicBEEF(true)
			if err != nil {
				t.Error(err)
			}
			rw.Write(b)
		case parts[0] == "txo":
			if sp := spends[parts[1]]; sp != "" {
				fmt.Fprintf(rw, `{"spendTxid":%q}`, sp)
				return
			}
			io.WriteString(rw, `{"spendTxid":null}`)
		default:
			http.Error(rw, `{"error":"not found"}`, 404)
		}
	}))
	defer src.Close()

	bin := filepath.Join(t.TempDir(), "opns-fill")
	if out, err := exec.Command("go", "build", "-o", bin, "../opns-fill").CombinedOutput(); err != nil {
		t.Fatalf("go build: %v\n%s", err, out)
	}
	state := t.TempDir()
	fill := func(more ...string) string {
		t.Helper()
		out, err := exec.Command(bin, append([]string{"-instance", "http://" + host.addr + "/@" + instance,
			"-source", src.URL, "-state", state, "-fetch", "4"}, more...)...).CombinedOutput()
		if err != nil {
			t.Fatalf("opns-fill: %v\n%s\n%s", err, out, host.logs())
		}
		return string(out)
	}
	fill("-dry-run")
	if out := fill("-limit", "7"); !strings.Contains(out, "submitted: 7; to submit:") {
		t.Fatal(out)
	}
	alone, err := first.AtomicBEEF(true)
	if err != nil {
		t.Fatal(err)
	}
	if st, body := submit(t, host.addr, alone); st != 422 || !strings.Contains(body, "MissingParents: "+fund.TxID().String()) {
		t.Fatalf("the move without its funding: %d %s", st, body)
	}
	if out := fill(); !strings.Contains(out, "submitted: 9; to submit: 0") {
		t.Fatal(out)
	}
	if out := fill(); strings.Contains(out, "s each") || !strings.Contains(out, "submitted: 9; to submit: 0") {
		t.Fatalf("a second run submitted:\n%s", out)
	}
	b, err := os.ReadFile(filepath.Join(state, "submitted.jsonl"))
	if err != nil || strings.Count(string(b), "\n") != 9 {
		t.Fatalf("submitted.jsonl: %v\n%s", err, b)
	}

	// Each name where it is now.
	id := both.TxID().String()
	for at, name := range map[string]string{
		id + ".0": "s", id + ".1": "sh",
		mints["613a"].TxID().String() + ".2": "", mints["2b17"].TxID().String() + ".2": "",
		mints["2b00"].TxID().String() + ".2": "", mints["2320"].TxID().String() + ".2": "a",
	} {
		req, _ := http.NewRequest("GET", "http://"+host.addr+"/@"+instance+"/opns/output/"+at, nil)
		st, body := do(t, req)
		var a struct{ Name string }
		json.Unmarshal([]byte(body), &a)
		if st != 200 || a.Name == "" || name != "" && a.Name != name {
			t.Errorf("%s: %d %s, want the name %q", at, st, body, name)
		}
		t.Logf("%s: %s", at, body)
	}
}
