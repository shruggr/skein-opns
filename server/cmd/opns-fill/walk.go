package main

import (
	"cmp"
	"container/heap"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"io/fs"
	"net/http"
	"os"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/bsv-blockchain/go-sdk/chainhash"
	"github.com/bsv-blockchain/go-sdk/transaction"
)

// genesisTxid: the OpNS genesis; its output 0 is the root mine.
const genesisTxid = "58b7558ea379f24266c7e2f5fe321992ad9a724fd7a87423ba412677179ccb25"

type fill struct {
	*state
	source   *source
	instance *instance
	genesis  string
	fetch    int
	out      io.Writer

	failed atomic.Int64      // fetches that failed (a missing BEEF is not one)
	gone   sync.Map          // txid → true: the source has no bytes of it (404), asked in this run
	seen   map[string]string // the tree's transactions this collection reached → kind
}

func (f *fill) say(format string, a ...any) { fmt.Fprintf(f.out, format+"\n", a...) }

func (f *fill) run(limit int, dry bool) error {
	if f.state.run.Finished {
		if err := f.again(); err != nil {
			return err
		}
	}
	if !f.state.run.Collected {
		if err := f.collect(); err != nil {
			return err
		}
		if n := f.failed.Load(); n > 0 {
			f.report()
			return fmt.Errorf("%d fetches failed: nothing is submitted before the tree is whole; run again", n)
		}
		f.state.run.Collected = true
		if err := f.saveRun(); err != nil {
			return err
		}
	}
	if err := f.report(); err != nil {
		return err
	}
	if dry {
		return nil
	}
	return f.submitAll(limit)
}

// problem: a failed fetch recorded. A BEEF the source has not (404) ends its branch; anything else makes
// the collection incomplete.
func (f *fill) problem(txid, at string, vout uint32, err error) error {
	p := problemRec{Txid: txid, At: at, Vout: vout, Body: err.Error()}
	var a *answerError
	if errors.As(err, &a) {
		p.Status, p.Body = a.status, a.body
	}
	if at == "beef" && p.Status == http.StatusNotFound {
		f.gone.Store(txid, true)
	} else {
		f.failed.Add(1)
	}
	return f.putProblem(p)
}

// known: the transaction recorded as kind, its BEEF fetched unless it was before. False: the source did not
// give it (recorded). The error is the state folder's.
func (f *fill) known(txid, kind string) (bool, error) {
	if r, ok := f.tx(txid); ok {
		r.Kind = kind
		return true, f.putTx(r)
	}
	if _, ok := f.gone.Load(txid); ok {
		return false, nil
	}
	raw, err := f.source.beef(txid)
	if err != nil {
		return false, f.problem(txid, "beef", 0, err)
	}
	_, _, at, err := readBeef(raw, txid)
	if err != nil {
		return false, f.problem(txid, "beef", 0, err)
	}
	if err := f.putBeef(txid, raw); err != nil {
		return false, err
	}
	return true, f.putTx(txRec{txid, kind, at.height, at.pos})
}

// spender: who spends the output, asked of the source unless recorded. False: no answer (recorded).
func (f *fill) spender(txid string, vout uint32) (string, bool, error) {
	o := outpoint(txid, vout)
	if sp, ok := f.spend(o); ok {
		return sp, true, nil
	}
	sp, err := f.source.spend(txid, vout)
	if err != nil {
		return "", false, f.problem(txid, "spend", vout, err)
	}
	return sp, true, f.putSpend(o, sp)
}

type visit struct{ txid, kind string }

// pool: do over the visits and those each one gives, f.fetch at a time, first come first.
func (f *fill) pool(todo []visit, do func(visit) ([]visit, error)) error {
	type done struct {
		next []visit
		err  error
	}
	results := make(chan done)
	busy := 0
	var failed error
	for {
		for busy < f.fetch && len(todo) > 0 && failed == nil {
			v := todo[0]
			todo = todo[1:]
			busy++
			go func() {
				next, err := do(v)
				results <- done{next, err}
			}()
		}
		if busy == 0 {
			return failed
		}
		d := <-results
		busy--
		if d.err != nil && failed == nil {
			failed = d.err
		}
		todo = append(todo, d.next...)
	}
}

// down: the tree below the mint txid: whoever spends its output 0 or 1 is a mint, whoever spends output 2
// moves the name (followed further by the instance's STEAKs, not here).
func (f *fill) down(txid string) error {
	var mu sync.Mutex
	start := time.Now()
	reach := func(v visit) bool {
		mu.Lock()
		defer mu.Unlock()
		if rank[f.seen[v.txid]] >= rank[v.kind] {
			return false
		}
		f.seen[v.txid] = v.kind
		if n := len(f.seen); n%1000 == 0 {
			f.say("collecting: %d transactions reached, %s", n, time.Since(start).Round(time.Second))
		}
		return true
	}
	first := visit{txid, kindMint}
	if !reach(first) {
		return nil
	}
	return f.pool([]visit{first}, func(v visit) ([]visit, error) {
		ok, err := f.known(v.txid, v.kind)
		if !ok || err != nil || v.kind != kindMint {
			return nil, err
		}
		outs := []uint32{0, 1, 2}
		if v.txid == f.genesis {
			outs = outs[:1]
		}
		var next []visit
		for _, o := range outs {
			sp, ok, err := f.spender(v.txid, o)
			if err != nil {
				return nil, err
			}
			if !ok || sp == "" {
				continue
			}
			n := visit{sp, kindMint}
			if o == 2 {
				n.kind = kindTransfer
			}
			if reach(n) {
				next = append(next, n)
			}
		}
		return next, nil
	})
}

// collect: phase 1. The tree from the genesis; then whatever the overlay's list names that the walk did
// not reach, joined to the tree by its own inputs.
func (f *fill) collect() error {
	start := time.Now()
	f.seen = map[string]string{}
	answer, err := os.ReadFile(f.path("list.json"))
	if errors.Is(err, fs.ErrNotExist) {
		if answer, err = f.source.list(); err == nil {
			if _, err = listed(answer); err == nil {
				err = f.replace("list.json", answer)
			}
		}
	}
	if err != nil {
		return err
	}
	list, err := listed(answer)
	if err != nil {
		return err
	}
	if err := f.down(f.genesis); err != nil {
		return err
	}
	f.say("the walk from the genesis: %d transactions reached, %s", len(f.seen), time.Since(start).Round(time.Second))
	if err := f.up(list); err != nil {
		return err
	}
	f.say("collected in %s", time.Since(start).Round(time.Second))
	return nil
}

// up: the listed transactions the walk did not reach. Input 0 of a mint spends its mine: followed upwards
// to the tree, each is joined there and the walk goes on below it. One that has no bytes, that is no mint,
// or that hangs from such a one, is left out (it stays "listed" in txs.jsonl).
func (f *fill) up(list []string) error {
	pending, dropped := map[string]bool{}, map[string]bool{}
	for _, t := range list {
		if f.seen[t] == "" {
			pending[t] = true
		}
	}
	if len(pending) > 0 {
		f.say("listed by the overlay and not reached by the walk: %d", len(pending))
	}
	for len(pending) > 0 {
		order := make([]string, 0, len(pending))
		for t := range pending {
			order = append(order, t)
		}
		slices.Sort(order)
		var visits []visit
		for _, t := range order {
			visits = append(visits, visit{t, kindListed})
		}
		if err := f.pool(visits, func(v visit) ([]visit, error) {
			_, err := f.known(v.txid, v.kind)
			return nil, err
		}); err != nil {
			return err
		}
		drop := func(t string) { delete(pending, t); dropped[t] = true }
		moved := false
		for _, t := range order {
			if f.seen[t] != "" {
				delete(pending, t)
				moved = true
				continue
			}
			if _, ok := f.tx(t); !ok {
				drop(t)
				moved = true
				continue
			}
			from, vout, mint, err := f.mineOf(t)
			if err != nil {
				return err
			}
			switch {
			case !mint || dropped[from] || f.seen[from] == kindTransfer:
				drop(t)
			case f.seen[from] == kindMint:
				if from == f.genesis && vout != 0 {
					drop(t)
					break
				}
				if _, ok := f.tx(from); !ok { // reached, and no bytes of it
					drop(t)
					break
				}
				delete(pending, t)
				// The transaction itself says it spends that mine; the index said nothing or another.
				o := outpoint(from, vout)
				if sp, ok := f.spend(o); ok && sp != "" {
					if err := f.putProblem(problemRec{Txid: t, At: "conflict", Body: "it spends " + o + ", which the index says " + sp + " spends"}); err != nil {
						return err
					}
					dropped[t] = true
					break
				}
				if err := f.putSpend(o, t); err != nil {
					return err
				}
				if err := f.down(t); err != nil {
					return err
				}
			case pending[from]:
				continue
			default:
				pending[from] = true
			}
			moved = true
		}
		if !moved {
			break
		}
	}
	return nil
}

// mineOf: the output input 0 of a fetched transaction spends, and whether it can be a mint: its outputs 0,
// 1, 2 of 1 satoshi, that input a transaction's output 0 or 1.
func (f *fill) mineOf(txid string) (string, uint32, bool, error) {
	raw, err := os.ReadFile(f.beefPath(txid))
	if errors.Is(err, fs.ErrNotExist) {
		raw, err = f.source.beef(txid)
	}
	if err != nil {
		return "", 0, false, err
	}
	_, tx, _, err := readBeef(raw, txid)
	if err != nil {
		return "", 0, false, err
	}
	if len(tx.Inputs) == 0 || len(tx.Outputs) < 3 {
		return "", 0, false, nil
	}
	for _, o := range tx.Outputs[:3] {
		if o.Satoshis != 1 {
			return "", 0, false, nil
		}
	}
	in := tx.Inputs[0]
	return in.SourceTXID.String(), in.SourceTxOutIndex, in.SourceTxOutIndex < 2, nil
}

// report: the counts, and every problem standing.
func (f *fill) report() error {
	inList := map[string]bool{}
	if b, err := os.ReadFile(f.path("list.json")); err == nil {
		ts, err := listed(b)
		if err != nil {
			return err
		}
		for _, t := range ts {
			inList[t] = true
		}
	}
	var mints, transfers, unlisted, apart, unmined, left int
	for t, r := range f.txs {
		switch r.Kind {
		case kindListed:
			apart++
			continue
		case kindMint:
			mints++
			if !inList[t] && t != f.genesis {
				unlisted++
			}
		case kindTransfer:
			transfers++
		}
		if r.Height == nil {
			unmined++
		}
		if _, ok := f.submitted[t]; !ok {
			left++
		}
	}
	names := mints
	if _, ok := f.txs[f.genesis]; ok {
		names--
	}
	f.say("transactions: the genesis and %d mints (as many names), %d transfers found so far; %d unmined", names, transfers, unmined)
	f.say("the overlay lists %d transactions; %d mints of the tree are not among them; %d listed are not joined to the tree", len(inList), unlisted, apart)
	f.say("submitted: %d; to submit: %d", len(f.submitted), left)
	for _, p := range f.standing() {
		switch {
		case p.At == "beef" && p.Status == http.StatusNotFound:
			f.say("no bytes: %s (its branch ends there)", p.Txid)
		case p.At == "spend":
			f.say("problem: %s at spend: %d %s", outpoint(p.Txid, p.Vout), p.Status, p.Body)
		default:
			f.say("problem: %s at %s: %d %s", p.Txid, p.At, p.Status, p.Body)
		}
	}
	return nil
}

// queue: the transactions to submit, a heap in chain order; the unmined ones last, by txid.
type queue []txRec

func (q queue) Len() int      { return len(q) }
func (q queue) Swap(i, j int) { q[i], q[j] = q[j], q[i] }
func (q *queue) Push(x any)   { *q = append(*q, x.(txRec)) }
func (q *queue) Pop() any {
	old := *q
	x := old[len(old)-1]
	*q = old[:len(old)-1]
	return x
}
func (q queue) Less(i, j int) bool {
	a, b := q[i], q[j]
	if a.Height == nil || b.Height == nil {
		if a.Height == nil && b.Height == nil {
			return a.Txid < b.Txid
		}
		return b.Height == nil
	}
	return cmp.Or(cmp.Compare(*a.Height, *b.Height), cmp.Compare(a.Pos, b.Pos), cmp.Compare(a.Txid, b.Txid)) < 0
}

// next: the transaction to submit now, with its BEEF, taken from the queue. Of unmined ones, one whose BEEF
// (which carries its unmined ancestors) holds no other still queued.
func (f *fill) next(q *queue) (txRec, []byte, *transaction.Beef, *transaction.Transaction, error) {
	read := func(r txRec) ([]byte, *transaction.Beef, *transaction.Transaction, error) {
		raw, err := os.ReadFile(f.beefPath(r.Txid))
		if err != nil {
			return nil, nil, nil, err
		}
		b, tx, _, err := readBeef(raw, r.Txid)
		return raw, b, tx, err
	}
	if (*q)[0].Height != nil {
		r := heap.Pop(q).(txRec)
		raw, b, tx, err := read(r)
		return r, raw, b, tx, err
	}
	for i, r := range *q {
		raw, b, tx, err := read(r)
		if err != nil {
			return r, nil, nil, nil, err
		}
		first := true
		for _, other := range *q {
			id, err := chainhash.NewHashFromHex(other.Txid)
			if err != nil {
				return r, nil, nil, nil, err
			}
			if other.Txid != r.Txid && b.FindTransactionByHash(id) != nil {
				first = false
				break
			}
		}
		if first {
			heap.Remove(q, i)
			return r, raw, b, tx, nil
		}
	}
	return txRec{}, nil, nil, nil, errors.New("the unmined transactions left each hold another as an ancestor")
}

// names: the outputs of a submitted transaction that names landed on, by its STEAK. (A mint's outputs 0 and 1
// are mines.)
func (f *fill) names(txid string) []uint32 {
	s, ok := f.submitted[txid]
	if !ok {
		return nil
	}
	mint := f.txs[txid].Kind == kindMint
	var out []uint32
	for _, v := range s.Steak.OutputsToAdmit {
		if !mint || v >= 2 {
			out = append(out, v)
		}
	}
	return out
}

// noSource: a source the submission must carry that the server has no bytes of: the names cannot be proven.
type noSource struct{ txid string }

func (e *noSource) Error() string { return "no bytes of its parent " + e.txid }

// complete: what is submitted of tx, whose BEEF is raw, read as b. BRC-150, sender rule 4: the BEEF carries
// the source transaction of every input before and including each one that spends a name, so that the name's
// satoshi can be counted (BRC-159); with several names, up to the last of them. Every name tx spends has
// landed by now, the submissions being in chain order. Without one (a mint) it is raw as it is.
func (f *fill) complete(raw []byte, b *transaction.Beef, tx *transaction.Transaction) ([]byte, error) {
	last := -1
	for i, in := range tx.Inputs {
		if slices.Contains(f.names(in.SourceTXID.String()), in.SourceTxOutIndex) {
			last = i
		}
	}
	if last < 0 {
		return raw, nil
	}
	for _, in := range tx.Inputs[:last+1] {
		if b.FindTransactionByHash(in.SourceTXID) != nil {
			continue
		}
		id := in.SourceTXID.String()
		sr, err := f.source.beef(id)
		if a := (*answerError)(nil); errors.As(err, &a) && a.status == http.StatusNotFound {
			return nil, &noSource{id}
		}
		if err != nil {
			return nil, fmt.Errorf("its parent: %w", err)
		}
		sb, _, _, err := readBeef(sr, id)
		if err != nil {
			return nil, fmt.Errorf("its parent %s: %w", id, err)
		}
		if err := b.MergeBeef(sb); err != nil {
			return nil, fmt.Errorf("its parent %s merged: %w", id, err)
		}
	}
	// Bytes, not AtomicBytes: that drops a proven subject's sources.
	return b.Bytes()
}

// submitAll: phase 2.
func (f *fill) submitAll(limit int) error {
	var q queue
	for _, r := range f.txs {
		if _, ok := f.submitted[r.Txid]; ok || r.Kind == kindListed {
			continue
		}
		if r.Height == nil { // it may have been mined since
			var err error
			if r, err = f.refresh(r); err != nil {
				return err
			}
		}
		q = append(q, r)
	}
	heap.Init(&q)
	// What a stop between a submission and its following left open.
	for t := range f.submitted {
		if err := f.whole(t); err != nil {
			return err
		}
		if err := f.follow(t, &q); err != nil {
			return err
		}
	}
	var n, mints, transfers, burned int
	var spent time.Duration
	var last string
	progress := func() {
		if n > 0 {
			f.say("submitted %d (%d mints, %d transfers, %d of them burns), %d left, at %s, %.3f s each",
				n, mints, transfers, burned, q.Len(), last, spent.Seconds()/float64(n))
		}
	}
	for q.Len() > 0 && (limit == 0 || n < limit) {
		r, raw, b, tx, err := f.next(&q)
		if err != nil {
			return err
		}
		send, err := f.complete(raw, b, tx)
		if ns := (*noSource)(nil); errors.As(err, &ns) {
			// Never to be judged: left out, and with it whatever follows its outputs.
			if err := f.putProblem(problemRec{Txid: r.Txid, At: "parent", Status: http.StatusNotFound, Body: ns.Error()}); err != nil {
				return err
			}
			continue
		}
		if err != nil {
			progress()
			return fmt.Errorf("%s was not submitted: %w", r.Txid, err)
		}
		start := time.Now()
		status, body, err := f.instance.post(send)
		if err != nil {
			progress()
			return fmt.Errorf("%s was not submitted: %w", r.Txid, err)
		}
		took := time.Since(start)
		a := steakOf(status, body)
		if why := judge(a, r.Kind == kindMint, r.Txid == f.genesis, tx, f.reached[r.Txid]); why != "" {
			if err := f.putProblem(problemRec{Txid: r.Txid, At: "submit", Status: status, Body: why + ": " + body}); err != nil {
				return err
			}
			progress()
			return &refusal{r.Txid, status, body, why}
		}
		if err := f.putSubmitted(submittedRec{r.Txid, status, a, took.Milliseconds()}); err != nil {
			return err
		}
		n++
		spent += took
		if r.Kind == kindMint {
			mints++
		} else {
			transfers++
			if len(a.OutputsToAdmit) == 0 {
				burned++
			}
		}
		last = "unmined"
		if r.Height != nil {
			last = fmt.Sprintf("height %d", *r.Height)
		}
		if err := f.follow(r.Txid, &q); err != nil {
			progress()
			return err
		}
		if n%100 == 0 {
			progress()
		}
	}
	if n%100 != 0 {
		progress()
	}
	if q.Len() == 0 {
		f.state.run.Finished = true
		if err := f.saveRun(); err != nil {
			return err
		}
	}
	return f.report()
}

// refresh: an unmined transaction's BEEF asked for again, and its place.
func (f *fill) refresh(r txRec) (txRec, error) {
	raw, err := f.source.beef(r.Txid)
	if err != nil {
		return r, err
	}
	_, _, at, err := readBeef(raw, r.Txid)
	if err != nil {
		return r, err
	}
	if err := f.putBeef(r.Txid, raw); err != nil {
		return r, err
	}
	r.Height, r.Pos = at.height, at.pos
	return r, f.putTx(r)
}

// whole: a submitted transaction against what the index has said since. Told late of a second name it moved,
// it went in by the first alone: every followed output it spends must be one its STEAK removed or retained.
func (f *fill) whole(txid string) error {
	s, reached := f.submitted[txid], f.reached[txid]
	if len(reached) <= len(s.Steak.CoinsRemoved)+len(s.Steak.CoinsToRetain) {
		return nil
	}
	why := fmt.Sprintf("it spends %v, and was submitted when the instance did not hold them all", reached)
	b, err := json.Marshal(s.Steak)
	if err != nil {
		return err
	}
	if err := f.putProblem(problemRec{Txid: txid, At: "lost", Status: s.Status, Body: why}); err != nil {
		return err
	}
	return &refusal{txid, s.Status, string(b), why}
}

// follow: the names a submitted transaction's STEAK landed: whoever spends each goes into the queue.
func (f *fill) follow(txid string, q *queue) error {
	for _, v := range f.names(txid) {
		sp, ok, err := f.spender(txid, v)
		if err != nil {
			return err
		}
		if !ok {
			return fmt.Errorf("who spends %s was not answered: run again", outpoint(txid, v))
		}
		if sp == "" {
			continue
		}
		if _, ok := f.submitted[sp]; ok {
			if err := f.whole(sp); err != nil {
				return err
			}
			continue
		}
		if r, ok := f.tx(sp); ok && r.Kind != kindListed { // queued already: by another name, or as a mint
			continue
		}
		before := f.failed.Load()
		ok, err = f.known(sp, kindTransfer)
		if err != nil {
			return err
		}
		if !ok {
			if f.failed.Load() > before {
				return fmt.Errorf("%s was not fetched: run again", sp)
			}
			continue // no bytes: recorded, the name's path ends there
		}
		heap.Push(q, f.txs[sp])
	}
	return nil
}
