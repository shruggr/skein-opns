package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"

	"github.com/bsv-blockchain/go-sdk/transaction"
)

const topicName = "tm_opns"

// source: the server the history is read from (1sat-stack's routes under its base).
type source struct {
	base   string
	client *http.Client
}

func newSource(base string, parallel int) *source {
	tr := http.DefaultTransport.(*http.Transport).Clone()
	tr.MaxIdleConnsPerHost = parallel
	return &source{base: base, client: &http.Client{Transport: tr}}
}

// answerError: an answer other than the one asked for (status 0: none came).
type answerError struct {
	what   string
	status int
	body   string
}

func (e *answerError) Error() string { return fmt.Sprintf("%s: %d %s", e.what, e.status, e.body) }

func (s *source) do(req *http.Request) ([]byte, error) {
	what := req.Method + " " + req.URL.String()
	resp, err := s.client.Do(req)
	if err != nil {
		return nil, &answerError{what: what, body: err.Error()}
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, &answerError{what: what, body: err.Error()}
	}
	if resp.StatusCode != http.StatusOK {
		return nil, &answerError{what: what, status: resp.StatusCode, body: string(b)}
	}
	return b, nil
}

func (s *source) get(path string) ([]byte, error) {
	req, err := http.NewRequest(http.MethodGet, s.base+path, nil)
	if err != nil {
		return nil, err
	}
	return s.do(req)
}

// list: the answer of the source's overlay to a sync request for everything the topic holds unspent (a
// read, though a POST). Unpaged: outputs of one transaction share a score, and a page could split them.
func (s *source) list() ([]byte, error) {
	req, err := http.NewRequest(http.MethodPost, s.base+"/opns/overlay/requestSyncResponse",
		bytes.NewReader([]byte(`{"version":1,"since":0,"limit":0}`)))
	if err != nil {
		return nil, err
	}
	req.Header.Set("content-type", "application/json")
	req.Header.Set("X-BSV-Topic", topicName)
	return s.do(req)
}

// listed: the distinct txids of a list's answer, in its order.
func listed(answer []byte) ([]string, error) {
	var a struct {
		UTXOList []struct {
			Txid string `json:"txid"`
		}
	}
	if err := json.Unmarshal(answer, &a); err != nil {
		return nil, fmt.Errorf("the overlay's list: %w", err)
	}
	seen := map[string]bool{}
	var out []string
	for _, u := range a.UTXOList {
		if !seen[u.Txid] {
			seen[u.Txid] = true
			out = append(out, u.Txid)
		}
	}
	return out, nil
}

// spend: the transaction spending txid's output vout ("": unspent, as far as the index knows).
func (s *source) spend(txid string, vout uint32) (string, error) {
	path := fmt.Sprintf("/txo/%s_%d/spend", txid, vout)
	b, err := s.get(path)
	if err != nil {
		return "", err
	}
	var a struct {
		SpendTxid *string `json:"spendTxid"`
	}
	if err := json.Unmarshal(b, &a); err != nil {
		return "", &answerError{what: "GET " + path, status: 200, body: string(b)}
	}
	if a.SpendTxid == nil {
		return "", nil
	}
	return *a.SpendTxid, nil
}

// beef: a transaction's BEEF.
func (s *source) beef(txid string) ([]byte, error) { return s.get("/beef/" + txid) }

// place: where a transaction stands in the chain (height nil: unmined).
type place struct {
	height *uint32
	pos    uint64
}

// readBeef: the BEEF, its subject (which must be txid) and the subject's place, by its BUMP.
func readBeef(raw []byte, txid string) (*transaction.Beef, *transaction.Transaction, place, error) {
	b, tx, id, err := transaction.ParseBeef(raw)
	if err != nil {
		return nil, nil, place{}, err
	}
	if tx == nil || id.String() != txid {
		return nil, nil, place{}, fmt.Errorf("the BEEF's subject is not %s", txid)
	}
	b.NewestTxID = id
	if bump := b.FindBumpByHash(id); bump != nil {
		for _, leaf := range bump.Path[0] {
			if leaf.Hash != nil && *leaf.Hash == *id {
				h := bump.BlockHeight
				return b, tx, place{&h, leaf.Offset}, nil
			}
		}
	}
	return b, tx, place{}, nil
}
