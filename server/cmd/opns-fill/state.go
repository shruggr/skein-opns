package main

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"os"
	"path/filepath"
	"sync"

	"github.com/bsv-blockchain/go-sdk/overlay"
)

// The kinds of a transaction, in rising order: one seen as a transfer that proves to be a mint is a mint.
const (
	kindListed   = "listed" // named by the overlay's list and not (yet) joined to the tree: never submitted
	kindTransfer = "transfer"
	kindMint     = "mint"
)

var rank = map[string]int{"": 0, kindListed: 1, kindTransfer: 2, kindMint: 3}

type txRec struct {
	Txid   string  `json:"txid"`
	Kind   string  `json:"kind"`
	Height *uint32 `json:"height"` // null: unmined
	Pos    uint64  `json:"pos"`
}

type spendRec struct {
	Outpoint string  `json:"outpoint"`
	Spend    *string `json:"spend"`
}

type submittedRec struct {
	Txid   string                          `json:"txid"`
	Status int                             `json:"status"`
	Steak  *overlay.AdmittanceInstructions `json:"steak"`
	Ms     int64                           `json:"ms"`
}

type problemRec struct {
	Txid   string `json:"txid"`
	At     string `json:"at"` // beef, spend, conflict, submit, parent, lost
	Vout   uint32 `json:"vout,omitempty"`
	Status int    `json:"status"`
	Body   string `json:"body"`
}

type runRec struct {
	Instance  string `json:"instance"`
	Source    string `json:"source"`
	Collected bool   `json:"collected"`
	Finished  bool   `json:"finished"`
}

// state: the state folder and what it says, in memory.
//
//	list.json        the overlay's list, as answered
//	beef/<txid>      fetched, not yet submitted
//	txs.jsonl        txRec        spends.jsonl    spendRec
//	submitted.jsonl  submittedRec problems.jsonl  problemRec
//	run.json         runRec
//
// The .jsonl files are appended to, a later line of the same key standing; a torn last line is dropped.
type state struct {
	dir   string
	run   runRec
	mu    sync.Mutex
	files map[string]*os.File

	txs       map[string]txRec
	spends    map[string]string   // outpoint → its spender, "" unspent
	reached   map[string][]string // spender → the followed outpoints it spends
	submitted map[string]submittedRec
	problems  []problemRec
}

func openState(dir, instance, source string) (*state, error) {
	if err := os.MkdirAll(filepath.Join(dir, "beef"), 0o755); err != nil {
		return nil, err
	}
	s := &state{dir: dir, files: map[string]*os.File{}, txs: map[string]txRec{}, spends: map[string]string{},
		reached: map[string][]string{}, submitted: map[string]submittedRec{}}
	b, err := os.ReadFile(s.path("run.json"))
	switch {
	case errors.Is(err, fs.ErrNotExist):
		s.run = runRec{Instance: instance, Source: source}
		if err := s.saveRun(); err != nil {
			return nil, err
		}
	case err != nil:
		return nil, err
	default:
		if err := json.Unmarshal(b, &s.run); err != nil {
			return nil, fmt.Errorf("run.json: %w", err)
		}
		if s.run.Instance != instance || s.run.Source != source {
			return nil, fmt.Errorf("%s is the state of a fill of %s from %s: use another folder", dir, s.run.Instance, s.run.Source)
		}
	}
	err = errors.Join(
		load(s, "txs.jsonl", func(r txRec) { s.txs[r.Txid] = r }),
		load(s, "spends.jsonl", func(r spendRec) { s.spends[r.Outpoint] = deref(r.Spend) }),
		load(s, "submitted.jsonl", func(r submittedRec) { s.submitted[r.Txid] = r }),
		load(s, "problems.jsonl", func(r problemRec) { s.problems = append(s.problems, r) }),
	)
	if err != nil {
		s.close()
		return nil, err
	}
	for o, sp := range s.spends {
		if sp != "" {
			s.reached[sp] = append(s.reached[sp], o)
		}
	}
	return s, nil
}

func deref(p *string) string {
	if p == nil {
		return ""
	}
	return *p
}

func (s *state) path(name string) string { return filepath.Join(s.dir, name) }

// load: every whole line of a file to each; the file cut after the last whole line and kept open.
func load[T any](s *state, name string, each func(T)) error {
	b, err := os.ReadFile(s.path(name))
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	whole := bytes.LastIndexByte(b, '\n') + 1
	for n, line := range bytes.Split(b[:whole], []byte("\n")) {
		if len(line) == 0 {
			continue
		}
		var r T
		if err := json.Unmarshal(line, &r); err != nil {
			return fmt.Errorf("%s line %d: %w", name, n+1, err)
		}
		each(r)
	}
	if whole < len(b) {
		if err := os.Truncate(s.path(name), int64(whole)); err != nil {
			return err
		}
	}
	return s.open(name)
}

func (s *state) open(name string) error {
	f, err := os.OpenFile(s.path(name), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	s.files[name] = f
	return nil
}

func (s *state) close() {
	for _, f := range s.files {
		f.Close()
	}
}

func (s *state) append(name string, r any) error {
	b, err := json.Marshal(r)
	if err != nil {
		return err
	}
	_, err = s.files[name].Write(append(b, '\n'))
	return err
}

// replace: a whole file written beside and renamed over.
func (s *state) replace(name string, b []byte) error {
	if err := os.WriteFile(s.path(name)+".new", b, 0o644); err != nil {
		return err
	}
	return os.Rename(s.path(name)+".new", s.path(name))
}

func (s *state) saveRun() error {
	b, err := json.MarshalIndent(s.run, "", "  ")
	if err != nil {
		return err
	}
	return s.replace("run.json", append(b, '\n'))
}

func (s *state) tx(txid string) (txRec, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	r, ok := s.txs[txid]
	return r, ok
}

// putTx: a transaction recorded, or its record raised to a higher kind or given a new place.
func (s *state) putTx(r txRec) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	if old, ok := s.txs[r.Txid]; ok {
		if rank[old.Kind] > rank[r.Kind] {
			r.Kind = old.Kind
		}
		if old.Kind == r.Kind && old.Pos == r.Pos && (old.Height == nil) == (r.Height == nil) &&
			(old.Height == nil || *old.Height == *r.Height) {
			return nil
		}
	}
	s.txs[r.Txid] = r
	return s.append("txs.jsonl", r)
}

func (s *state) spend(o string) (string, bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	sp, ok := s.spends[o]
	return sp, ok
}

func (s *state) putSpend(o, spender string) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.spends[o] = spender
	r := spendRec{Outpoint: o}
	if spender != "" {
		s.reached[spender] = append(s.reached[spender], o)
		r.Spend = &spender
	}
	return s.append("spends.jsonl", r)
}

func (s *state) putSubmitted(r submittedRec) error {
	s.submitted[r.Txid] = r
	if err := s.append("submitted.jsonl", r); err != nil {
		return err
	}
	if err := os.Remove(s.beefPath(r.Txid)); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	return nil
}

func (s *state) putProblem(r problemRec) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, p := range s.problems {
		if p == r {
			return nil
		}
	}
	s.problems = append(s.problems, r)
	return s.append("problems.jsonl", r)
}

// standing: the problems nothing recorded since has settled, the latest of each.
func (s *state) standing() []problemRec {
	type key struct {
		txid, at string
		vout     uint32
	}
	last := map[key]int{}
	for i, p := range s.problems {
		last[key{p.Txid, p.At, p.Vout}] = i
	}
	var out []problemRec
	for i, p := range s.problems {
		if last[key{p.Txid, p.At, p.Vout}] != i {
			continue
		}
		settled := false
		switch p.At {
		case "beef":
			_, settled = s.txs[p.Txid]
		case "spend":
			_, settled = s.spends[outpoint(p.Txid, p.Vout)]
		case "submit", "parent":
			_, settled = s.submitted[p.Txid]
		}
		if !settled {
			out = append(out, p)
		}
	}
	return out
}

func (s *state) beefPath(txid string) string { return filepath.Join(s.dir, "beef", txid) }

func (s *state) putBeef(txid string, b []byte) error {
	return s.replace(filepath.Join("beef", txid), b)
}

// again: a finished fill opened for what has happened since: every output recorded unspent is unknown,
// the list is to be asked for.
func (s *state) again() error {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	for o, sp := range s.spends {
		if sp == "" {
			delete(s.spends, o)
			continue
		}
		if err := enc.Encode(spendRec{o, &sp}); err != nil {
			return err
		}
	}
	s.files["spends.jsonl"].Close()
	if err := s.replace("spends.jsonl", b.Bytes()); err != nil {
		return err
	}
	if err := s.open("spends.jsonl"); err != nil {
		return err
	}
	if err := os.Remove(s.path("list.json")); err != nil && !errors.Is(err, fs.ErrNotExist) {
		return err
	}
	s.run.Collected, s.run.Finished = false, false
	return s.saveRun()
}
