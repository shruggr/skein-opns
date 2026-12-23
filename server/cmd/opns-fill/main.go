// Command opns-fill: the history fill of tm_opns. It gives a running OpNS instance every mint and every
// move of a name there has been, read from the 1sat.app server (or another serving the same routes), in
// two phases:
//
//  1. Collect the tree, submitting nothing: from the genesis down by the spend index (`/txo/<o>/spend`),
//     together with the transactions the source's own overlay lists (`requestSyncResponse`).
//  2. Submit to `<instance>/overlay/submit`, one at a time, in chain order (block height, then position in
//     the block), following each name from the output the instance's own STEAK says it landed on. Each submission is
//     whole: its BEEF carries the source of every input up to the last one that spends a name (BRC-150).
//
// The order is what makes it right: the topic judges a transaction once, over the coins it holds then, so
// a transaction moving two names must come after both are held.
//
// The state folder holds everything (state.go); a stopped run is run again with the same command. After a
// finished one the same command asks what has been spent since.
package main

import (
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
)

// The exit codes: a refusal is for a person to read; a failed fetch or an unreachable instance is not a
// judgement, and running again goes on.
const (
	exitRefused = 1
	exitUsage   = 2
	exitAgain   = 3
)

func main() { os.Exit(cli(os.Args[1:], os.Stdout, os.Stderr)) }

func cli(args []string, stdout, stderr io.Writer) int {
	fs := flag.NewFlagSet("opns-fill", flag.ContinueOnError)
	fs.SetOutput(stderr)
	instance := fs.String("instance", "", "the OpNS instance's root URL (required)")
	folder := fs.String("state", "", "the state folder, made when missing (required)")
	src := fs.String("source", "https://api.1sat.app/1sat", "the server the history is read from")
	fetch := fs.Int("fetch", 1, "parallel requests to the source while collecting (submissions are always one at a time)")
	limit := fs.Int("limit", 0, "stop after this many submissions (0: all)")
	dry := fs.Bool("dry-run", false, "collect and print the counts; submit nothing")
	if err := fs.Parse(args); err != nil {
		if errors.Is(err, flag.ErrHelp) {
			return 0
		}
		return exitUsage
	}
	if *instance == "" || *folder == "" || fs.NArg() > 0 || *fetch < 1 || *limit < 0 {
		fmt.Fprintln(stderr, "opns-fill: -instance and -state are required, -fetch is at least 1, -limit not negative")
		fs.Usage()
		return exitUsage
	}
	st, err := openState(*folder, strings.TrimRight(*instance, "/"), strings.TrimRight(*src, "/"))
	if err != nil {
		fmt.Fprintln(stderr, "opns-fill:", err)
		return exitUsage
	}
	defer st.close()
	f := &fill{state: st, source: newSource(st.run.Source, *fetch), instance: newInstance(st.run.Instance),
		genesis: genesisTxid, fetch: *fetch, out: stdout}
	err = f.run(*limit, *dry)
	if err == nil {
		return 0
	}
	fmt.Fprintln(stderr, "opns-fill:", err)
	var r *refusal
	if errors.As(err, &r) {
		return exitRefused
	}
	return exitAgain
}
