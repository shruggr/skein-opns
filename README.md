# skein-opns

OpNS on skein next: the app `opns` (0.3.0), a topic manager and a lookup service that skein-overlay's
overlay app runs, for the one mainnet OpNS tree (genesis
`58b7558ea379f24266c7e2f5fe321992ad9a724fd7a87423ba412677179ccb25_0`). It is the base: the mint tree.
Following a name after its mint is not part of it.

LOCAL ONLY on `next`: no remote; skein-overlay is a path dependency (`../wt-skein-overlay-next`).

## The app

An instance installs the chain app, the overlay app (unchanged) and this app. Root registers the
programs with the overlay as `<app>.<program>`:

```
/overlay/register        {topic: tm_opns, program: opns.topic}
/overlay/registerLookup  {service: ls_opns, program: opns.lookup}
```

- **`topic`** (`tm_opns`, `src/topic.zig`). It admits the genesis's output 0. For a transaction that
  spends a mine the topic holds, it admits outputs 0, 1, 2 (the mine restated, the child mine, the
  name) and retains the mine. Anything else has nothing to do with the topic. It reads outputs by
  position and reads no script. The covenant and its proof of work are checked by the chain app's
  check `chain.beef`. The topic states no facts.
- **`lookup`** (`ls_opns`, `src/lookup.zig`). It states its own facts, each `{txid: 32 bytes (internal
  order), vout}`:
  - `opns/name/<name>`: the name's outpoint (the mint's output 2);
  - `opns/mine/<prefix>`: the mine's outpoint as it stands now (`opns/mine` for the root).

  It states them only when an output of `tm_opns` is admitted, and writes nothing on a spend or a
  rollback. A version counts when the overlay's `overlay/admit/tm_opns/<txid>` of its transaction is
  not the zero hash. A read takes the newest version that counts.
- **The reads**, through `POST /overlay/lookup {service: "ls_opns", query}`:
  - `{type: "name", name}`: the name's output, or none;
  - `{type: "mine", name}`: if the name is mined, its output (index 2); otherwise the mine of its
    longest standing prefix (index 0 or 1), its context the prefix; otherwise none.

  The overlay adds each output's BEEF.
- `src/contract.zig`: the tree's constants (genesis, difficulty, contract prefix) and the decoder.
- `src/fixtures/opns/`: 33 mainnet transactions (see its `SOURCE`).

## The host

`server/` is the OpNS host, the binary `skein-opns`: skein's host with the stock `skein run` flags and
nothing of its own (`server/README.md`). `image/` is the template of its one image, `opns`: skein's default
rows, installing `apps/chain`, `apps/overlay` and `apps/opns`. `deploy/README.md` assembles the image,
starts the binary, and makes and registers the instance. The public front (TLS, the host name) is the
operator's.

## Build

Zig 0.16.0 (`mise.toml`).

```
zig build bin    # bin/{topic,lookup}.wasm (committed; reproducible)
zig build test   # the native tests over the fixtures
zig build dist   # zig-out/dist/opns/: etc/app.json and bin/*.wasm, the install folder
```

The host: `cd server && go build -o skein-opns ./cmd/skein-opns` (`server/README.md`: its test).

The Go host's end-to-end test (skein `gohost/host`, `TestOverlayOpNS`) runs it with `SKEIN_OPNS_DIR`
naming this folder and `SKEIN_OVERLAY_DIR` naming skein-overlay's.
