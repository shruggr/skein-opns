# skein-opns

The OpNS host as one program: the skein host (skein's `gohost/host`) with the stock `skein run` flags and one
service beside its front, skein-messagebox's live channel (`server/live`, Socket.IO at `/socket.io/`: what
the stock message-box client gets new deliveries from), wired as the 1sat accounts host wires it. The OpNS
instance runs six apps from one image (`../image`, assembled as `../deploy/README.md` says): the chain app
(skein-chain), the overlay app (skein-overlay), the OpNS app `opns` (this repository: the topic manager
`tm_opns`, the lookup service `ls_opns`), the signer app (skein-signer), the app `handles` (this repository:
a name's registration) and the messagebox app (skein-messagebox).

```
skein-opns run [-home DIR] [-network N] [-listen ADDR] [-headers URL] [-arc URL -arc-events URL] [-image NAME=FOLDER …] [flags]
skein-opns version
```

`run` takes the stock `skein run` flags, registered from skein's `gohost/hostflags` as the stock binary
registers them (`skein-opns run -h` lists them). The home defaults to `SKEIN_HOME`, else `~/.skein-opns`; a
deployment names its network's folder under it (`-home ~/.skein-opns/mainnet`). `-headers` names the
chaintracks service the chain's headers come from; `-arc` and `-arc-events` the Arcade every transaction
the chain holds unproven is sent to and its status stream. No libp2p unless `-p2p-listen` is given.

There is no `create`: the instance is made by signed requests to the HOST INSTANCE (skein
`docs/HOST.md`, "Making instances"), which a new home's first `run` boots as `host`, beside the chain
instance `chain`. Both are born unclaimed: the first signed caller of each one's `/kernel/claim` is its
root.

## Standing it up, in order

1. `skein-opns run -home H -network N -image opns=<image> …`: the first run makes the home (`store/`,
   `master.key`), its chain on network `N` (`main`, `test` or `regtest`: a new home must name it; later
   runs may leave it out) and the two instances. The image folder is read only when the instance is
   made.
2. With your wallet (for example `1sat authfetch`), claim both instances, `POST
   http://host.localhost:<port>/kernel/claim` and `POST http://chain.localhost:<port>/kernel/claim` (body
   dag-cbor `{}`, hex `a0`), then `POST http://host.localhost:<port>/host/create` with `{"handle":
   "opns", "image": "opns"}`.
3. Register the topic and the lookup with the overlay: `POST http://opns.localhost:<port>/overlay/register`
   and `/overlay/registerLookup`, signed by the same wallet (`../deploy/README.md` gives the bodies).

**Root.** Your wallet's key is root of `host` and `chain` (by the claims) and of `opns` (by the create).
Claim both before the host can be reached by anyone else (`run` listens on 127.0.0.1 by default).

## Build and test

The module takes skein's `gohost` and skein-messagebox's `server` by local `replace` lines
(`../../wt-skein-next/gohost`, `../../wt-skein-messagebox-next/server`): nothing of skein next is published.

```sh
go build ./...                                   # CGO_ENABLED=0 builds
go vet ./...
SKEIN_OVERLAY_DIR=<skein-overlay> SKEIN_SIGNER_DIR=<skein-signer> SKEIN_MESSAGEBOX_DIR=<skein-messagebox> \
  go test -count=1 -timeout 20m ./...
```

`TestBinaryOpNS` builds the binary and stands an OpNS host up as `../deploy/README.md` tells an operator,
against a stand-in chaintracks service and a stand-in Arcade (skein's `gohost/testsupport`): the image
assembled, both instances claimed, the instance created, the creator root (a second claim and another
key's registration refused), the topic and the lookup registered; the mainnet genesis and the first mint
(this repository's `src/fixtures/opns`, their parents proven by test blocks the follower takes) admitted,
the mint broadcast, the lookup's reads answered (name, mine, the bulk spender), the outpoint route
`GET /opns/output/<outpoint>` answered (the origin's `{name, origin}`, a mine's 404); a restart and the
reads again; the facts counted in the home.

`TestBinaryHandles` stands the same host up and walks a registration with a name whose test key it holds
(`../src/fixtures/handles`): every refusal; the certificate and its revocation outpoint verified and
decrypted by go-sdk; the same request again; a message accepted, listed and pushed over the live channel, one
to a key not hosted refused; an edited profile, a transfer to another owner, a rejected publish, each with
what `resolve` answers; a restart; the facts counted in the home.

Both need `SKEIN_OVERLAY_DIR` (a skein-overlay folder), `SKEIN_SIGNER_DIR` (a skein-signer folder) and
`SKEIN_MESSAGEBOX_DIR` (a skein-messagebox folder with `zig-out/dist/messagebox`) (one unset: skipped), and this
repository's `zig-out/dist/opns` and `zig-out/dist/handles` (`zig build dist`). The chain app is `SKEIN_CHAIN_DIR` when set, else skein's
committed copy.

`TestBinaryFill` stands the same host up and runs the built `opns-fill` against it: seven of the mainnet
mints and two made-up moves (one behind a funding input, one of two names together), read from a stand-in
source; a limited run, the rest, a run with nothing to do; each name answered where it is now. `cmd/opns-fill`
has its own tests over a stand-in source and instance.

## The history fill: `opns-fill`

`cmd/opns-fill` gives a RUNNING instance every mint and every move of a name there has been, over HTTP: it
starts no host and needs no key.

```
opns-fill -instance URL -state DIR [-source https://api.1sat.app/1sat] [-fetch 1] [-limit N] [-dry-run]
```

1. It collects the tree from the source into the state folder: down from the genesis by each output's
   spender, and the transactions the source's own overlay lists. Nothing is submitted. `-dry-run` stops
   here with the counts; `-fetch` is how many requests are in flight.
2. It submits one transaction at a time in chain order (height, then position in the block; the unmined
   last), reads each STEAK, and follows each name from the output it landed on. `-limit N` stops after N.

- The same command resumes a stopped run. After a finished one it asks what has been spent since and
  submits that. A folder belongs to one instance and source; losing it costs time only (a repeated
  submission answers the same STEAK).
- Exit codes: 0 done (or the limit reached); 1 the instance refused a transaction, or did not take all of
  it: the transaction and the answer are printed and in `problems.jsonl`, and nothing after it was sent; 3 a
  fetch failed or the instance could not be reached: run it again; 2 the command line.
- A transaction the source has no bytes of (404) is listed as `no bytes` and what hangs from it is left out.
  So is a transaction the instance asks a parent's values for (422 `MissingParents`) that the source has no bytes of (`parent`);
  the parents it has are carried in the BEEF, sent again until the instance has them all.
- A BEEF still unproven when it is submitted is broadcast by the instance, as any submission is.
