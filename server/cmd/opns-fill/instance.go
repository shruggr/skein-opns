package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"regexp"
	"slices"
	"strings"

	"github.com/bsv-blockchain/go-sdk/overlay"
	"github.com/bsv-blockchain/go-sdk/transaction"
)

// instance: the running OpNS instance.
type instance struct {
	root   string
	client *http.Client
}

func newInstance(root string) *instance { return &instance{root: root, client: &http.Client{}} }

// refusal: what stops the run: the instance refused a transaction, or its STEAK is not what the
// transaction must get.
type refusal struct {
	txid   string
	status int
	body   string
	why    string
}

func (r *refusal) Error() string {
	return fmt.Sprintf("%s: %s; the instance answered %d %s", r.txid, r.why, r.status, r.body)
}

// post: a BEEF to the instance's /overlay/submit: the status and the body as they are. (go-sdk's
// facilitator does this request but drops a refusal's body, which is what a stopped run must show.)
func (in *instance) post(beef []byte) (int, string, error) {
	req, err := http.NewRequest(http.MethodPost, in.root+"/overlay/submit", bytes.NewReader(beef))
	if err != nil {
		return 0, "", err
	}
	req.Header.Set("content-type", "application/octet-stream")
	req.Header.Set("x-topics", `["`+topicName+`"]`)
	resp, err := in.client.Do(req)
	if err != nil {
		return 0, "", err
	}
	defer resp.Body.Close()
	b, err := io.ReadAll(resp.Body)
	return resp.StatusCode, string(b), err
}

var missingParents = regexp.MustCompile(`MissingParents: ([0-9a-f]{64}(?:,[0-9a-f]{64})*)`)

// submit: raw (txid's BEEF) sent; refused for want of the inputs' values (422 MissingParents), sent once
// more with the parents it names, which parent fetches. The last answer.
func (in *instance) submit(txid string, raw []byte, parent func(string) ([]byte, error)) (int, string, error) {
	status, body, err := in.post(raw)
	if err != nil || status != http.StatusUnprocessableEntity {
		return status, body, err
	}
	m := missingParents.FindStringSubmatch(body)
	if m == nil {
		return status, body, nil
	}
	b, _, _, err := readBeef(raw, txid)
	if err != nil {
		return 0, "", err
	}
	for _, p := range strings.Split(m[1], ",") {
		pr, err := parent(p)
		if err != nil {
			return 0, "", fmt.Errorf("%s's parent: %w", txid, err)
		}
		pb, _, _, err := readBeef(pr, p)
		if err != nil {
			return 0, "", fmt.Errorf("%s's parent %s: %w", txid, p, err)
		}
		if err := b.MergeBeef(pb); err != nil {
			return 0, "", fmt.Errorf("%s with its parent %s: %w", txid, p, err)
		}
	}
	// Bytes, not AtomicBytes: that drops a proven subject's parents.
	merged, err := b.Bytes()
	if err != nil {
		return 0, "", err
	}
	return in.post(merged)
}

// steakOf: the topic's part of a STEAK; nil when the answer is not one, or the topic took nothing.
func steakOf(status int, body string) *overlay.AdmittanceInstructions {
	if status != http.StatusOK {
		return nil
	}
	var s overlay.Steak
	if json.Unmarshal([]byte(body), &s) != nil {
		return nil
	}
	a := s[topicName]
	if a == nil || len(a.OutputsToAdmit)+len(a.CoinsToRetain)+len(a.CoinsRemoved) == 0 {
		return nil
	}
	return a
}

// judge: what is wrong with the STEAK of tx, "" when nothing: a mint admits its outputs 0, 1, 2 and
// retains its mine (the genesis: admits output 0); and every followed output tx spends (reached) was held,
// so that it is retained or removed. One that was not is a name lost: the topic is not asked again.
func judge(a *overlay.AdmittanceInstructions, mint, genesis bool, tx *transaction.Transaction, reached []string) string {
	switch {
	case a == nil:
		return "not taken"
	case genesis:
		if !slices.Contains(a.OutputsToAdmit, 0) {
			return "the genesis's output 0 is not admitted"
		}
	case mint:
		for v := range uint32(3) {
			if !slices.Contains(a.OutputsToAdmit, v) {
				return fmt.Sprintf("a mint, and its output %d is not admitted", v)
			}
		}
		if len(a.CoinsToRetain) == 0 {
			return "a mint, and no mine is retained"
		}
	}
	for _, o := range reached {
		i := slices.IndexFunc(tx.Inputs, func(in *transaction.TransactionInput) bool {
			return outpoint(in.SourceTXID.String(), in.SourceTxOutIndex) == o
		})
		if i < 0 {
			return "the spend index says it spends " + o + ", which it does not"
		}
		if !slices.Contains(a.CoinsRemoved, uint32(i)) && !slices.Contains(a.CoinsToRetain, uint32(i)) {
			return fmt.Sprintf("it spends %s (input %d), which the instance did not hold", o, i)
		}
	}
	return ""
}

func outpoint(txid string, vout uint32) string { return fmt.Sprintf("%s.%d", txid, vout) }
