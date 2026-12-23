package main

// The tool against a stand-in source and a stand-in instance (httptest): a made-up tree of transactions,
// each with a BUMP of its own, the source's routes over it, and the topic's rule in short (a mint admits
// 0, 1, 2; a name goes where the test says). The answers' forms are the recorded ones (testdata/SOURCE).

import (
	"bytes"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"

	"github.com/bsv-blockchain/go-sdk/chainhash"
	"github.com/bsv-blockchain/go-sdk/overlay"
	"github.com/bsv-blockchain/go-sdk/script"
	"github.com/bsv-blockchain/go-sdk/transaction"
)

type coinAt struct {
	tx   *transaction.Transaction
	vout uint32
}

func (c coinAt) String() string { return outpoint(c.tx.TxID().String(), c.vout) }

type world struct {
	t       *testing.T
	mu      sync.Mutex
	n       uint32
	genesis *transaction.Transaction
	txs     map[string]*transaction.Transaction
	spends  map[string]string // the index: outpoint → spender
	list    []string
	fail    map[string]int // a source path → the status it answers

	// the instance
	held    map[string]string                          // outpoint → "mine" or "name"
	lands   map[string]uint32                          // a name's coin spent → where it lands (absent: burned)
	refuse  map[string]int                             // txid → a status
	taken   map[string]*overlay.AdmittanceInstructions // txid → its STEAK
	posts   []string                                   // every POST's subject, in order
	carried map[string][]string                        // txid → what its last BEEF held beside it, sorted
	valid   map[string]bool                            // txid → whether that BEEF verified (not when two of its made-up blocks share a height)
	src, in *httptest.Server
}

func newWorld(t *testing.T) *world {
	w := &world{t: t, txs: map[string]*transaction.Transaction{}, spends: map[string]string{}, fail: map[string]int{},
		held: map[string]string{}, lands: map[string]uint32{}, refuse: map[string]int{},
		taken: map[string]*overlay.AdmittanceInstructions{}, carried: map[string][]string{}, valid: map[string]bool{}}
	w.src = httptest.NewServer(http.HandlerFunc(w.serveSource))
	w.in = httptest.NewServer(http.HandlerFunc(w.serveInstance))
	t.Cleanup(w.src.Close)
	t.Cleanup(w.in.Close)
	w.genesis = w.tx(100, 0, 1)
	return w
}

// tx: a transaction of outs 1-satoshi outputs spending coins (a made-up one when none), at pos in the block
// of height (0: unmined), known to the index.
func (w *world) tx(height uint32, pos uint64, outs int, coins ...coinAt) *transaction.Transaction {
	w.t.Helper()
	w.n++
	tx := transaction.NewTransaction()
	if len(coins) == 0 {
		var h chainhash.Hash
		binary.LittleEndian.PutUint32(h[:], w.n)
		tx.AddInput(&transaction.TransactionInput{SourceTXID: &h, UnlockingScript: &script.Script{}, SequenceNumber: 0xffffffff})
	}
	for _, c := range coins {
		tx.AddInput(&transaction.TransactionInput{SourceTXID: c.tx.TxID(), SourceTxOutIndex: c.vout, SourceTransaction: c.tx,
			UnlockingScript: &script.Script{}, SequenceNumber: 0xffffffff})
	}
	for range outs {
		tx.AddOutput(&transaction.TransactionOutput{Satoshis: 1, LockingScript: script.NewFromBytes([]byte{0x51})})
	}
	tx.LockTime = w.n
	id := tx.TxID()
	if height > 0 {
		yes, other := true, chainhash.DoubleHashH(id[:])
		row := []*transaction.PathElement{{Offset: pos, Hash: id, Txid: &yes}, {Offset: pos ^ 1, Hash: &other}}
		slices.SortFunc(row, func(a, b *transaction.PathElement) int { return int(a.Offset) - int(b.Offset) })
		path := [][]*transaction.PathElement{row}
		for up := pos >> 1; up > 0; up >>= 1 {
			path = append(path, []*transaction.PathElement{{Offset: up ^ 1, Hash: &other}})
		}
		tx.MerklePath = transaction.NewMerklePath(height, path)
	}
	w.txs[id.String()] = tx
	for _, c := range coins {
		w.spends[c.String()] = id.String()
	}
	return tx
}

func (w *world) mint(height uint32, pos uint64, from coinAt) *transaction.Transaction {
	return w.tx(height, pos, 3, from)
}

func (w *world) serveSource(rw http.ResponseWriter, r *http.Request) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if st := w.fail[r.URL.Path]; st != 0 {
		http.Error(rw, "made to fail", st)
		return
	}
	parts := strings.Split(strings.Trim(r.URL.Path, "/"), "/")
	switch {
	case r.Method == "POST" && r.URL.Path == "/opns/overlay/requestSyncResponse":
		if b, _ := io.ReadAll(r.Body); r.Header.Get("X-BSV-Topic") != "tm_opns" || string(b) != `{"version":1,"since":0,"limit":0}` {
			w.t.Errorf("the list was asked with %q %s", r.Header.Get("X-BSV-Topic"), b)
		}
		type row struct {
			OutputIndex uint32  `json:"outputIndex"`
			Score       float64 `json:"score"`
			Txid        string  `json:"txid"`
		}
		rows := []row{}
		for _, t := range w.list {
			rows = append(rows, row{1, 1, t}, row{2, 1, t})
		}
		json.NewEncoder(rw).Encode(map[string]any{"UTXOList": rows, "since": 0})
	case len(parts) == 2 && parts[0] == "beef":
		tx := w.txs[parts[1]]
		if tx == nil {
			rw.WriteHeader(404)
			io.WriteString(rw, `{"error":"not found"}`)
			return
		}
		b, err := tx.AtomicBEEF(true)
		if err != nil {
			w.t.Errorf("the BEEF of %s: %v", parts[1], err)
		}
		rw.Write(b)
	case len(parts) == 3 && parts[0] == "txo" && parts[2] == "spend":
		if sp := w.spends[strings.Replace(parts[1], "_", ".", 1)]; sp != "" {
			fmt.Fprintf(rw, `{"spendTxid":%q}`, sp)
			return
		}
		io.WriteString(rw, `{"spendTxid":null}`)
	default:
		w.t.Errorf("asked of the source: %s %s", r.Method, r.URL.Path)
		rw.WriteHeader(404)
	}
}

func (w *world) serveInstance(rw http.ResponseWriter, r *http.Request) {
	w.mu.Lock()
	defer w.mu.Unlock()
	raw, _ := io.ReadAll(r.Body)
	b, tx, id, err := transaction.ParseBeef(raw)
	if r.URL.Path != "/overlay/submit" || r.Header.Get("x-topics") != `["tm_opns"]` || err != nil || tx == nil {
		w.t.Errorf("the instance got %s %q: %v", r.URL.Path, r.Header.Get("x-topics"), err)
		rw.WriteHeader(400)
		return
	}
	t := id.String()
	w.posts = append(w.posts, t)
	w.carried[t], w.valid[t] = nil, b.IsValid(false)
	for h := range b.Transactions {
		if h != *id {
			w.carried[t] = append(w.carried[t], h.String())
		}
	}
	slices.Sort(w.carried[t])
	if st := w.refuse[t]; st != 0 {
		rw.WriteHeader(st)
		io.WriteString(rw, `{"status":"error","message":"made to refuse"}`)
		return
	}
	// Stricter than the instance, which also reads what it holds: every source BRC-150 asks for is in the BEEF.
	var lacking []string
	for i, in := range tx.Inputs {
		if w.held[outpoint(in.SourceTXID.String(), in.SourceTxOutIndex)] != "name" {
			continue
		}
		for _, before := range tx.Inputs[:i+1] {
			if p := before.SourceTXID.String(); b.FindTransaction(p) == nil && !slices.Contains(lacking, p) {
				lacking = append(lacking, p)
			}
		}
	}
	if len(lacking) > 0 {
		rw.WriteHeader(422)
		fmt.Fprintf(rw, `{"status":"error","code":"ERR_NOT_ADMITTED","description":%q}`,
			"Unknown: tm_opns: MissingParents: "+strings.Join(lacking, ","))
		return
	}
	a := w.taken[t]
	if a == nil {
		a = &overlay.AdmittanceInstructions{OutputsToAdmit: []uint32{}, CoinsToRetain: []uint32{}, CoinsRemoved: []uint32{}}
		if t == w.genesis.TxID().String() {
			a.OutputsToAdmit = []uint32{0}
			w.held[t+".0"] = "mine"
		}
		for i, in := range tx.Inputs {
			o := outpoint(in.SourceTXID.String(), in.SourceTxOutIndex)
			switch w.held[o] {
			case "mine":
				a.CoinsToRetain = append(a.CoinsToRetain, uint32(i))
				a.OutputsToAdmit = append(a.OutputsToAdmit, 0, 1, 2)
				w.held[t+".0"], w.held[t+".1"], w.held[t+".2"] = "mine", "mine", "name"
			case "name":
				a.CoinsRemoved = append(a.CoinsRemoved, uint32(i))
				if v, ok := w.lands[o]; ok {
					a.OutputsToAdmit = append(a.OutputsToAdmit, v)
					w.held[outpoint(t, v)] = "name"
				}
			}
			delete(w.held, o)
		}
		if len(a.OutputsToAdmit)+len(a.CoinsRemoved) > 0 {
			w.taken[t] = a
		}
	}
	json.NewEncoder(rw).Encode(overlay.Steak{"tm_opns": a})
}

// fill: the tool run once over the state folder dir; what it returned and printed.
func (w *world) fill(dir string, limit int, dry bool) (error, string) {
	w.t.Helper()
	st, err := openState(dir, w.in.URL, w.src.URL)
	if err != nil {
		w.t.Fatal(err)
	}
	defer st.close()
	var out bytes.Buffer
	f := &fill{state: st, source: newSource(w.src.URL, 3), instance: newInstance(w.in.URL),
		genesis: w.genesis.TxID().String(), fetch: 3, out: &out}
	return f.run(limit, dry), out.String()
}

func (w *world) filled(dir string) string {
	w.t.Helper()
	err, out := w.fill(dir, 0, false)
	if err != nil {
		w.t.Fatalf("%v\n%s", err, out)
	}
	return out
}

func (w *world) posted(want ...*transaction.Transaction) {
	w.t.Helper()
	ids := []string{}
	for _, tx := range want {
		ids = append(ids, tx.TxID().String())
	}
	if !slices.Equal(w.posts, ids) {
		w.t.Fatalf("submitted\n%s\nwant\n%s", strings.Join(w.posts, "\n"), strings.Join(ids, "\n"))
	}
	w.posts = nil
}

func refused(t *testing.T, err error, tx *transaction.Transaction) *refusal {
	t.Helper()
	r, ok := err.(*refusal)
	if !ok || r.txid != tx.TxID().String() {
		t.Fatalf("not refused at %s: %v", tx.TxID(), err)
	}
	return r
}

func TestRecordedAnswers(t *testing.T) {
	read := func(name string) []byte {
		b, err := os.ReadFile(filepath.Join("testdata", name))
		if err != nil {
			t.Fatal(err)
		}
		return b
	}
	list, err := listed(read("list.json"))
	if err != nil || len(list) != 5 || list[0] != "935e2a477bda8709874c548fda2d504d490891ccfa5f8443705a8b6a3f403fda" {
		t.Fatalf("the list: %v %v", list, err)
	}
	_, g, at, err := readBeef(read("genesis.beef"), genesisTxid)
	if err != nil || at.height == nil || g.Outputs[0].Satoshis != 1 {
		t.Fatalf("the genesis: %v %+v", err, at)
	}
	_, m, at, err := readBeef(read("935e2a47.beef"), list[0])
	if err != nil || at.height == nil || m.Inputs[0].SourceTXID.String() != genesisTxid {
		t.Fatalf("the first mint: %v %+v", err, at)
	}
	if _, _, _, err := readBeef(read("935e2a47.beef"), genesisTxid); err == nil {
		t.Fatal("another transaction's BEEF was taken")
	}
}

// The list lacks a mint (found by its mine's spend) and holds one the index does not lead to (joined by its
// input 0, through one nobody names); chain order: heights, then positions; a transfer followed on by the
// STEAK, a burn among them; -dry-run and -limit; nothing submitted twice; the catch-up.
func TestTreeAndOrder(t *testing.T) {
	w := newWorld(t)
	a := w.mint(101, 7, coinAt{w.genesis, 0})
	b := w.mint(103, 5, coinAt{a, 0})
	c := w.mint(103, 2, coinAt{a, 1})
	hidden := w.mint(104, 1, coinAt{b, 1})
	below := w.mint(105, 1, coinAt{hidden, 0})
	delete(w.spends, coinAt{b, 1}.String())
	move := w.tx(104, 9, 2, coinAt{a, 2})
	w.lands[coinAt{a, 2}.String()] = 1
	again := w.tx(106, 0, 1, coinAt{move, 1}) // burned
	stray := w.tx(90, 0, 1)
	w.list = []string{a.TxID().String(), below.TxID().String(), stray.TxID().String()}

	dir := t.TempDir()
	err, out := w.fill(dir, 0, true)
	if err != nil {
		t.Fatal(err)
	}
	w.posted()
	for _, want := range []string{"the genesis and 5 mints", "1 transfers found so far", "3 mints of the tree are not among them", "1 listed are not joined", "to submit: 7"} {
		if !strings.Contains(out, want) {
			t.Fatalf("no %q in\n%s", want, out)
		}
	}
	if err, _ := w.fill(dir, 3, false); err != nil {
		t.Fatal(err)
	}
	w.posted(w.genesis, a, c)
	if out := w.filled(dir); !strings.Contains(out, "1 of them burns") || !strings.Contains(out, "submitted: 8; to submit: 0") {
		t.Fatal(out)
	}
	w.posted(b, hidden, move, below, again)
	if left, _ := os.ReadDir(filepath.Join(dir, "beef")); len(left) != 1 { // the stray's
		t.Fatalf("BEEFs left: %v", left)
	}

	w.filled(dir)
	w.posted()
	late := w.mint(107, 0, coinAt{c, 0})
	moved := w.tx(107, 1, 1, coinAt{b, 2})
	w.lands[coinAt{b, 2}.String()] = 0
	w.filled(dir)
	w.posted(late, moved)

	if _, err := openState(dir, "http://other", w.src.URL); err == nil {
		t.Fatal("another instance's folder was taken")
	}
}

// One transaction moves two names, one of them minted later than the other: after both. An index that does
// not know the second in time: the loss is told.
func TestTwoNamesMovedTogether(t *testing.T) {
	build := func(t *testing.T) (*world, *transaction.Transaction, *transaction.Transaction, *transaction.Transaction, *transaction.Transaction) {
		w := newWorld(t)
		a := w.mint(101, 0, coinAt{w.genesis, 0})
		one := w.tx(102, 0, 1, coinAt{a, 2})
		b := w.mint(103, 3, coinAt{a, 0})
		both := w.tx(103, 4, 2, coinAt{one, 0}, coinAt{b, 2})
		w.lands[coinAt{a, 2}.String()], w.lands[coinAt{one, 0}.String()], w.lands[coinAt{b, 2}.String()] = 0, 0, 1
		return w, a, one, b, both
	}
	t.Run("in order", func(t *testing.T) {
		w, a, one, b, both := build(t)
		w.filled(t.TempDir())
		w.posted(w.genesis, a, one, b, both)
	})
	t.Run("one not held", func(t *testing.T) {
		w, _, one, _, both := build(t)
		// The instance forgets the first name before the move.
		w.lands[coinAt{w.txs[one.Inputs[0].SourceTXID.String()], 2}.String()] = 0
		dir := t.TempDir()
		if err, _ := w.fill(dir, 4, false); err != nil {
			t.Fatal(err)
		}
		delete(w.held, coinAt{one, 0}.String())
		err, _ := w.fill(dir, 0, false)
		if r := refused(t, err, both); !strings.Contains(r.why, "did not hold") {
			t.Fatal(r)
		}
	})
	t.Run("the index late", func(t *testing.T) {
		w, _, _, b, both := build(t)
		delete(w.spends, coinAt{b, 2}.String())
		dir := t.TempDir()
		w.filled(dir)
		// As if it had been taken without the second name.
		f := filepath.Join(dir, "submitted.jsonl")
		s, _ := os.ReadFile(f)
		os.WriteFile(f, bytes.Replace(s, []byte(`"coinsRemoved":[0,1]`), []byte(`"coinsRemoved":[0]`), 1), 0o644)
		w.spends[coinAt{b, 2}.String()] = both.TxID().String()
		err, _ := w.fill(dir, 0, false)
		refused(t, err, both)
	})
}

// Unmined transactions go last, an ancestor before its descendant, whatever their txids.
func TestUnminedLast(t *testing.T) {
	w := newWorld(t)
	a := w.mint(101, 0, coinAt{w.genesis, 0})
	u1 := w.mint(0, 0, coinAt{a, 0})
	u2 := w.mint(0, 0, coinAt{u1, 0})
	u3 := w.mint(0, 0, coinAt{u2, 0})
	b := w.mint(500, 0, coinAt{a, 1})
	w.filled(t.TempDir())
	w.posted(w.genesis, a, b, u1, u2, u3)
}

// No bytes of a transaction: recorded, what hangs from it (listed or not) left out, everything else
// submitted; a transfer without bytes likewise.
func TestMissingBytes(t *testing.T) {
	w := newWorld(t)
	a := w.mint(101, 0, coinAt{w.genesis, 0})
	gone := w.mint(102, 0, coinAt{a, 0})
	under := w.mint(103, 0, coinAt{gone, 0})
	b := w.mint(104, 0, coinAt{a, 1})
	lost := w.tx(105, 0, 1, coinAt{b, 2})
	w.list = []string{under.TxID().String()}
	delete(w.txs, gone.TxID().String())
	delete(w.txs, lost.TxID().String())
	out := w.filled(t.TempDir())
	w.posted(w.genesis, a, b)
	for _, tx := range []*transaction.Transaction{gone, lost} {
		if !strings.Contains(out, "no bytes: "+tx.TxID().String()) {
			t.Fatalf("%s not told:\n%s", tx.TxID(), out)
		}
	}
}

// Any other failed fetch: the collection goes on and nothing is submitted; run again, it is whole.
func TestFailedFetch(t *testing.T) {
	w := newWorld(t)
	a := w.mint(101, 0, coinAt{w.genesis, 0})
	b := w.mint(102, 0, coinAt{a, 0})
	c := w.mint(103, 0, coinAt{a, 1})
	w.fail["/beef/"+b.TxID().String()] = 500
	w.fail["/txo/"+c.TxID().String()+"_1/spend"] = 502
	dir := t.TempDir()
	err, out := w.fill(dir, 0, false)
	if err == nil || !strings.Contains(err.Error(), "2 fetches failed") {
		t.Fatalf("%v\n%s", err, out)
	}
	w.posted()
	clear(w.fail)
	if out := w.filled(dir); strings.Contains(out, "problem") {
		t.Fatal(out)
	}
	w.posted(w.genesis, a, b, c)
}

func (w *world) carries(tx *transaction.Transaction, want ...*transaction.Transaction) {
	w.t.Helper()
	var ids []string
	for _, s := range want {
		ids = append(ids, s.TxID().String())
	}
	slices.Sort(ids)
	if got := w.carried[tx.TxID().String()]; !slices.Equal(got, ids) {
		w.t.Fatalf("%s carried\n%s\nwant\n%s", tx.TxID(), strings.Join(got, "\n"), strings.Join(ids, "\n"))
	}
	if !w.valid[tx.TxID().String()] {
		w.t.Fatalf("the BEEF of %s does not verify", tx.TxID())
	}
}

// A move carries the source of every input up to and including the name's, and none after it; a mint carries
// nothing. Asked for a parent all the same, the tool does not send again: the run stops.
func TestSourcesCarried(t *testing.T) {
	build := func() (*world, *transaction.Transaction, *transaction.Transaction, *transaction.Transaction) {
		w := newWorld(t)
		a := w.mint(101, 0, coinAt{w.genesis, 0})
		fund, change := w.tx(99, 0, 1), w.tx(99, 2, 1)
		move := w.tx(102, 0, 2, coinAt{fund, 0}, coinAt{a, 2}, coinAt{change, 0})
		w.lands[coinAt{a, 2}.String()] = 1
		return w, a, fund, move
	}
	w, a, fund, move := build()
	w.filled(t.TempDir())
	w.posted(w.genesis, a, move)
	w.carries(a)
	w.carries(move, fund, a)

	w, a, _, move = build()
	w.refuse[move.TxID().String()] = 422
	err, _ := w.fill(t.TempDir(), 0, false)
	if r := refused(t, err, move); r.status != 422 {
		t.Fatal(r)
	}
	w.posted(w.genesis, a, move)
}

// The shape of 32e874ad… (mainnet, height 877120): names, two of them later moves found while submitting,
// spent together behind 42 coins the topic does not follow. Submitted once, with all 42 sources and the
// names' own.
func TestManySourcesCarried(t *testing.T) {
	w := newWorld(t)
	a := w.mint(101, 0, coinAt{w.genesis, 0})
	b := w.mint(102, 0, coinAt{a, 0})
	c := w.mint(103, 0, coinAt{a, 1})
	a1, b1 := w.tx(104, 0, 1, coinAt{a, 2}), w.tx(105, 0, 1, coinAt{b, 2})
	a2 := w.tx(106, 0, 1, coinAt{a1, 0})
	var coins []coinAt
	var sources []*transaction.Transaction
	for i := range uint32(42) {
		p := w.tx(1+i, 0, 1)
		coins, sources = append(coins, coinAt{p, 0}), append(sources, p)
	}
	names := []coinAt{{a2, 0}, {b1, 0}, {c, 2}}
	coins = append(append(coins, names...), coinAt{w.tx(91, 0, 1), 0}) // and a funding input
	all := w.tx(107, 0, 45, coins...)
	after := w.tx(108, 0, 1, coinAt{all, 43})
	for _, o := range []coinAt{{a, 2}, {b, 2}, {a1, 0}, {all, 43}} {
		w.lands[o.String()] = 0
	}
	for i, o := range names {
		w.lands[o.String()] = uint32(42 + i)
	}
	out := w.filled(t.TempDir())
	w.posted(w.genesis, a, b, c, a1, b1, a2, all, after)
	w.carries(all, append(sources, a2, b1, c)...)
	if strings.Contains(out, "problem") {
		t.Fatal(out)
	}
	if got := w.taken[all.TxID().String()]; !slices.Equal(got.CoinsRemoved, []uint32{42, 43, 44}) {
		t.Fatalf("the names moved: %+v", got)
	}
}

// A source that must be carried and has no bytes: that transaction is not submitted, it and what follows it
// are left out and told, the rest goes in; run again with the source there, they go in too. Any other failed
// fetch of it stops the run.
func TestParentWithoutBytes(t *testing.T) {
	w := newWorld(t)
	a := w.mint(101, 0, coinAt{w.genesis, 0})
	fund := w.tx(99, 0, 1)
	move := w.tx(102, 0, 2, coinAt{fund, 0}, coinAt{a, 2})
	on := w.tx(103, 0, 1, coinAt{move, 1})
	b := w.mint(104, 0, coinAt{a, 0})
	w.lands[coinAt{a, 2}.String()], w.lands[coinAt{move, 1}.String()] = 1, 0
	id := fund.TxID().String()
	dir := t.TempDir()
	w.fail["/beef/"+id] = 502
	if err, _ := w.fill(dir, 0, false); err == nil || !strings.Contains(err.Error(), move.TxID().String()+" was not submitted: its parent: ") {
		t.Fatal(err)
	}
	w.posted(w.genesis, a)
	clear(w.fail)
	delete(w.txs, id)
	if out := w.filled(dir); !strings.Contains(out, "problem: "+move.TxID().String()+" at parent: 404 no bytes of its parent "+id) {
		t.Fatal(out)
	}
	w.posted(b)
	w.txs[id] = fund
	w.filled(dir)
	w.posted(move, on)
}

// A refusal stops the run, and so does a 200 that took nothing; run again, the same one is first.
func TestRefusalStops(t *testing.T) {
	w := newWorld(t)
	a := w.mint(101, 0, coinAt{w.genesis, 0})
	b := w.mint(102, 0, coinAt{a, 0})
	c := w.mint(103, 0, coinAt{a, 1})
	w.refuse[b.TxID().String()] = 409
	dir := t.TempDir()
	err, out := w.fill(dir, 0, false)
	if r := refused(t, err, b); r.status != 409 || !strings.Contains(r.body, "made to refuse") || !strings.Contains(out, "submitted 2 ") {
		t.Fatalf("%v\n%s", r, out)
	}
	w.posted(w.genesis, a, b)

	clear(w.refuse)
	delete(w.held, coinAt{a, 0}.String())
	err, _ = w.fill(dir, 0, false)
	if r := refused(t, err, b); r.status != 200 || r.why != "not taken" {
		t.Fatal(r)
	}
	w.posted(b)
	w.held[coinAt{a, 0}.String()] = "mine"
	if out := w.filled(dir); strings.Contains(out[strings.LastIndex(out, "submitted: "):], "problem") { // settled at the end
		t.Fatal(out)
	}
	w.posted(b, c)
}

// A stop at any point: a torn last line dropped, a submission recorded and not followed on followed when run
// again, one answered and not recorded sent again.
func TestStoppedAndResumed(t *testing.T) {
	w := newWorld(t)
	a := w.mint(101, 0, coinAt{w.genesis, 0})
	m1 := w.tx(102, 0, 1, coinAt{a, 2})
	m2 := w.tx(103, 0, 1, coinAt{m1, 0})
	w.lands[coinAt{a, 2}.String()], w.lands[coinAt{m1, 0}.String()] = 0, 0
	dir := t.TempDir()
	w.fail["/txo/"+m1.TxID().String()+"_0/spend"] = 502
	if err, _ := w.fill(dir, 0, false); err == nil {
		t.Fatal("a failed follow went unnoticed")
	}
	w.posted(w.genesis, a, m1)
	clear(w.fail)
	f, _ := os.OpenFile(filepath.Join(dir, "submitted.jsonl"), os.O_APPEND|os.O_WRONLY, 0)
	io.WriteString(f, `{"txid":"torn`)
	f.Close()
	w.filled(dir)
	w.posted(m2)
}

func TestFlags(t *testing.T) {
	var out, errs bytes.Buffer
	for _, args := range [][]string{{}, {"-instance", "http://x"}, {"-instance", "http://x", "-state", t.TempDir(), "-fetch", "0"}, {"-nope"}} {
		if code := cli(args, &out, &errs); code != exitUsage {
			t.Fatalf("%v: %d", args, code)
		}
	}
}
