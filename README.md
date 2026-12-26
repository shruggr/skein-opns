# skein-opns

OpNS on skein next. The app `handles` (0.1.1, `handles/`) registers a name as a handle of the site. The app
`opns` (0.7.0) is a topic manager and a lookup service that skein-overlay's
overlay app runs, and the page that reads them, for the one mainnet OpNS tree (genesis
`58b7558ea379f24266c7e2f5fe321992ad9a724fd7a87423ba412677179ccb25_0`): the mint tree, and every name
it mints followed from its mint forward.

LOCAL ONLY on `next`: no remote; skein-overlay is a path dependency (`../wt-skein-overlay-next`).

## The app `opns`

An instance installs the chain app, the overlay app (unchanged) and this app. Root registers the
programs with the overlay as `<app>.<program>`:

```
/overlay/register        {topic: tm_opns, program: opns.topic}
/overlay/registerLookup  {service: ls_opns, program: opns.lookup}
```

- **`topic`** (`tm_opns`, `src/topic.zig`, with `src/rule.zig`). It admits the genesis's output 0.
  A held coin is a MINE when it is the genesis output, or output 0 or 1 of a transaction the topic
  took as a mint (its own admit fact retains a coin); every other held coin is a NAME, whatever its
  script. For a transaction that spends a mine it admits outputs 0, 1, 2 (the mine restated, the
  child mine, the name) and retains the mine. For each name it spends it counts the name's satoshi
  forward (BRC-159, `src/ordinal.zig`): landing on a 1-satoshi output admits that output; landing
  anywhere else admits nothing and the name is burned (in a mint, landing on output 0, 1 or 2 too).
  Name coins are never retained. A count that needs an input value it cannot read (not in the BEEF,
  no `chain/tx` held) is refused with MissingParents naming exactly those sources; send the
  transaction again with them carried raw in its BEEF. The covenant and its proof of work are checked
  by the chain app's check `chain.beef`. The topic states no facts.
- **`lookup`** (`ls_opns`, `src/lookup.zig`). It states its own facts, each `{txid: 32 bytes (internal
  order), vout}` (`opns/output` adds `name`); `<txid hex>` is display order:
  - `opns/name/<name>`: the name's origin (the mint's output 2), stated once;
  - `opns/origin/<txid hex>.<vout>`: for an origin, the outpoint the name is in, one version per
    landing (the origin itself first);
  - `opns/output/<txid hex>.<vout>`: for each outpoint a name is in, its origin and the name,
    `{txid, vout, name: text}` (at a mint the minted name; at a transfer carried forward from the
    spent outpoint's own fact);
  - `opns/listed/<name>`: an outpoint the name landed in whose script is an OrdLock v2 listing
    (`src/ordlock.zig`); nothing is stated when a listing ends (it is live while unspent in the topic);
  - `opns/mine/<prefix>`: the mine's outpoint as it stands now (`opns/mine` for the root);
  - `opns/market/fee/<txid hex>.<vout>` (`src/market.zig`), another shape, `{satoshis, listing: "<txid
    hex>.<vout>"}`: an output, of a transaction that moved a name, paying the marketplace fee key of
    `listing`, the outpoint the name was spent from (below, "The marketplace fee").

  It states them only when an output of `tm_opns` is admitted, and writes nothing on a spend or a
  rollback. A version counts when the overlay's `overlay/admit/tm_opns/<txid>` of its transaction is
  stated and not the zero hash. A name's current output is the newest counting version of its
  origin's `opns/origin`; it is burned when that output has a live spender in the topic
  (`overlay/spent/tm_opns/<outpoint>`) and no newer counting version.
- **The reads**, through `POST /overlay/lookup {service: "ls_opns", query}`:
  - `{type: "name", name}`: the output the name is in now (no context), or none (never mined, or
    burned);
  - `{type: "mine", name}`: if the name is mined, its origin (index 2); otherwise the mine of its
    longest standing prefix (index 0 or 1), its context the prefix; otherwise none;
  - `{type: "listed", before?, limit?}`: the live listings (a listing output in the topic with no
    live spender there: a purchase or a cancel spends it), newest first (by the version of the
    `opns/listed` fact naming it), each with context dag-cbor `{name, version: {tick, i}}` (that
    fact's version); `before` (`{tick, i}`) the last row's version, for the next page; `limit` the
    most rows (none given: all);
  - `{type: "spender", outpoints: ["<txid hex>.<vout>", …]}`: one output per asked outpoint that a
    counting transaction of the topic spends (its `overlay/spent/tm_opns/<outpoint>` names a
    transaction whose admit is live, and the instance holds its `chain/tx`), in the order asked: that
    spender, `outputIndex` the index of its INPUT spending the outpoint, no context (for an OrdLock v2
    purchase also the seller's payout output). The caller matches an output to its outpoint by the
    BEEF's last transaction (the spender): its `inputs[outputIndex]` is the outpoint. An unspent
    outpoint, or one whose spender was rolled back, has no output; any topic coin is answered, not
    only listings. `outpoints` missing or not a list, or an element not text `<64 hex>.<u32>`:
    BadQuery. For a site's one bulk look at a user's listings (purchase or cancel).

  The overlay adds each output's BEEF.

  And one read of the app's own, `GET /opns/output/<txid hex>.<vout>` (the page program's read
  `output`, role anyone): 200 `{"name", "origin": "<txid hex>.<vout>"}` from that outpoint's
  `opns/output` while its transaction is admitted in the topic (not rolled back). An outpoint the name
  has LEFT (spent, the name moved on or burned) still answers: the fact is never removed. 404
  `{"status": "error", "message": "no name at <outpoint>"}` for an outpoint no name was in (a
  funding output, a mine, a burner's output), a rolled-back landing, or a path that names no
  outpoint. CORS is the host's (every answer of its front carries it).
- **`page`** (`src/page.zig`). The marketplace fee's rate (a request and a read: below), and two reads: `output`, the outpoint route above (row `{kind: read, path:
  /opns/output/, prefix: true, role: anyone, handler: opns.page.output}`; the work is
  `lookup.zig`'s `outputAnswer`), and `get`, the 1sat.name page: a read serving the files of the app's install under
  `www` with skein-sdk's `files.serve` (index, ETag, 301 for a directory without its `/`, 404; no
  fallback). The app's row is `{kind: read, path: /opns, prefix: true, role: anyone, handler:
  opns.page.get, root: www}`; the image puts the page at the instance's root with the same row at `/`.
  The page is 1sat-name's `frontend` built (`bun run build`: relative base, hash routes), copied into
  `www` of the install (`deploy/README.md` step 3); the overlay's exact rows win over the root row.
- **`profile`** (`src/profile.zig`, with `src/bind.zig`, the published profile's reader and check). One
  function for another app of the instance to call, `opns.profile.published {outpoint: "<txid hex>.<vout>"}`: null
  when no name output admitted in the topic is there (never submitted, no name, rolled back); else `{name,
  profile}`, `profile` the published `{identity: 33 bytes, domain, name?, avatar?}` checked against the coin the
  name's satoshi came from, or null (a mint's output, a plain transfer, a profile that fails the check). It
  writes nothing and says nothing of where the name is now.
- **The marketplace fee** (`src/market.zig`): what a buyer pays this instance beside the price, in the purchase.
  - The rate: `POST /opns/market/rate {"rate": <basis points>}` (JSON, signed by root; 500 is 5%, 0 ends the
    fee) states `opns/market/rate` `{rate}` and answers `{"rate": n}`; a body with no whole number, zero or
    above, is 400. `GET /opns/market`, anyone: `{"rate": n}`, 0 when never set.
  - Where it is paid: the P2PKH of the listing's FEE KEY, the instance's identity key's child (BRC-42) under
    `[1, "opns market fee"]`, key ID the listing's outpoint `<txid hex>.<vout>`, counterparty `anyone`. The page
    derives the public key; only the instance's key has the private one.
  - What was paid: the lookup states each such output when the name's landing is admitted, whatever the amount.
    It does not read the rate and refuses nothing.
- `src/contract.zig`: the tree's constants (genesis, difficulty, contract prefix) and the decoder.
- `src/fixtures/opns/`: 33 mainnet transactions (see its `SOURCE`); `src/fixtures/ordlock/`: the
  OrdLock v2 listing vector; `src/fixtures/handles/`: a mint paid to a published test key (its `SOURCE`).

## The app `handles`

The owner publishes the name's profile on chain (its identity key and the site's domain, signed), submits the
transaction to the overlay, and one unsigned request has the instance host the key and certify the handle.
It installs beside `opns` and the signer app.

- **`POST /handles/register {outpoint: "<txid hex>.<vout>"}`**, anyone. The output must be a name's, admitted
  (404 `ERR_NOT_ADMITTED`), where the name is now (409 `ERR_NOT_CURRENT`), with a valid profile (422
  `ERR_NO_PROFILE`) for this site's domain, whatever the case (422 `ERR_OTHER_DOMAIN`); a body that names no
  outpoint is 400 `ERR_INVALID_REGISTRATION`. Asked by the check and again in each of the two steps. The answer,
  200 `{certificate, keyringForSubject}`: the BRC-169 handle certificate, the instance's identity key its
  certifier, the published key its subject, the published output its revocation outpoint; the fields encrypted
  for the subject. One certificate per output: asked again, the same answer, nothing stated.
- **Its facts**, stated together in the last step:
  - `handles/key/<key hex>`: THE KEY (33 bytes; the type `bin/key.wasm`, `handles/src/key.zig`) while it is
    hosted, ZEROS (the zero hash) when it is not, as `chain/tx/<txid>` is the transaction or zeros. A reader
    takes zeros as not hosted. Nothing states zeros yet. The messagebox reads it.
  - `handles/cert/<name>`: the certificate as anyone reads it (the fields plain). It names the key.
- **`handles.resolve`** (the image's row `/.well-known/metanet-handles/resolve?handle=`, BRC-169 5.2): of the
  certificates stated for the name over time, newest first, the one whose revocation outpoint is where the
  name is now: 200; 410 `handle-revoked` when none is (the name moved, and its new output is not registered);
  404 `handle-not-found` when none was ever stated; 400 `malformed-handle`. When a later owner's registered
  publish is rolled back, the earlier owner's certificate answers again by itself.
- **`handles.manifest`** (the image's row `/manifest.json`): the page's manifest with `metanet.trust` (the
  certifier) and `metanet.handles` (`version`, `resolve`, `messagebox`, and `domain`, which the page reads).
- **`config.handles`**: `domain` (required, no default), `origin`, `messagebox`, `name`, `note`, `icon`.
- The certificate's making (`handles/src/issue.zig`) and the resolver's query reading are copied from
  skein-onboard.

## The host

`server/` is the OpNS host, the binary `skein-opns`: skein's host with the stock `skein run` flags and
the messagebox's live channel (`server/README.md`). `image/` is the template of its one image, the names instance `opns`'s: skein's default
rows, installing `apps/chain`, `apps/overlay`, `apps/opns`, `apps/signer`, `apps/handles` and
`apps/messagebox`, and three rows of its own: the page at `/`, the manifest and the resolver. `deploy/README.md` assembles the image,
starts the binary (a new home's first start makes the names instance, the only one it runs), and claims and
registers it. The public front (TLS, the host name) is the
operator's.

## Build

Zig 0.16.0 (`mise.toml`).

```
zig build bin    # bin/{topic,lookup,page,profile}.wasm, handles/bin/{handles,key}.wasm (committed; reproducible)
zig build test   # the native tests over the fixtures
zig build dist   # zig-out/dist/{opns,handles}/: etc/app.json and bin/*.wasm, the install folders
```

The host: `cd server && go build -o skein-opns ./cmd/skein-opns` (`server/README.md`: its test).

The Go host's end-to-end test (skein `gohost/host`, `TestOverlayOpNS`) runs it with `SKEIN_OPNS_DIR`
naming this folder and `SKEIN_OVERLAY_DIR` naming skein-overlay's.
