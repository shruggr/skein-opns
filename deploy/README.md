# Standing an OpNS host up

The OpNS host is one binary, `skein-opns` (`../server`), running one instance, the names instance `opns`,
made from one image assembled from this
repository's template `../image/etc`:

- `routes.json`: skein's default kernel rows (`images/default/etc/routes.json`): root's kernel operations
  (door `kernel.brc104`), the claim row, and the session handshake row (`POST /.well-known/auth`, role
  `anyone`, `kernel.session`).
- `apps.json`: six installs, folders INSIDE the image: `apps/chain` (the chain app, skein-chain),
  `apps/overlay` (the overlay app, skein-overlay), `apps/opns` (this repository's app), `apps/signer` (the
  signer app, skein-signer: the instance's key work), `apps/handles` (this repository's second app: a
  name's registration) and `apps/messagebox` (skein-messagebox). The chain app comes first: the
  overlay's submit row names its check `chain.beef`. Three rows of the image's own: the page at the
  instance's root, `{kind: read, path: /, prefix: true, role: anyone, handler: opns.page.get, root: www}`
  (every exact row wins over it), `/manifest.json` (`handles.manifest`: the page's own manifest with
  `metanet.trust` and `metanet.handles` set) and `/.well-known/metanet-handles/resolve` (`handles.resolve`).
- No `etc/config.json`: the image grants nothing, and no `root`.

The values below are mainnet's on the operator's server. `P` is the listen port (`8082` below), `I` the
image folder, `H` the home.

## 1. Build (on a build machine)

The repositories take each other by local paths: skein's `next` at `../wt-skein-next`, skein-sdk's at
`../wt-skein-sdk-next`, skein-overlay's at `../wt-skein-overlay-next`, skein-chain's at
`../wt-skein-chain-next`, skein-messagebox's (the binary's live channel, and the app) at
`../wt-skein-messagebox-next`, all beside this repository.

1. The apps, each its repository's install folder (`zig-out/dist/<app>`):
   ```sh
   (cd <skein-chain>   && zig build dist)    # zig-out/dist/chain
   (cd <skein-overlay> && zig build dist)    # zig-out/dist/overlay
   (cd <skein-messagebox> && zig build dist) # zig-out/dist/messagebox (0.4.1 or later: it reads zeros)
   zig build dist                            # here: zig-out/dist/opns and zig-out/dist/handles
   ```
   The page, 1sat-name's `frontend` (Bun), built to its `dist/`:
   ```sh
   (cd <1sat-name>/frontend && bun install --frozen-lockfile && bun run build)
   ```
2. The binary, static:
   ```sh
   cd server && CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -o skein-opns ./cmd/skein-opns
   ./skein-opns version
   ```
3. The image `I`, `D` the domain the site registers handles for (the part after `@`):
   ```sh
   cp -r image I
   mkdir -p I/apps
   cp -r <skein-chain>/zig-out/dist/chain     I/apps/chain
   cp -r <skein-overlay>/zig-out/dist/overlay I/apps/overlay
   cp -r zig-out/dist/opns                    I/apps/opns
   cp -r zig-out/dist/handles                 I/apps/handles
   cp -r <skein-messagebox>/zig-out/dist/messagebox I/apps/messagebox
   mkdir I/apps/signer && cp -r <skein-signer>/etc <skein-signer>/bin I/apps/signer/
   jq --arg d "$D" '.config.handles.domain = $d' zig-out/dist/handles/etc/app.json > I/apps/handles/etc/app.json
   jq '.config.messagebox.hosted = "handles/key"' <skein-messagebox>/zig-out/dist/messagebox/etc/app.json \
     > I/apps/messagebox/etc/app.json
   mkdir -p I/apps/opns/www && cp -r <1sat-name>/frontend/dist/. I/apps/opns/www/
   ```
   The signer app has no dist step: its repository's `etc/` and `bin/` are the app. No file of the app
   repositories is edited: the two configurations are written into the image's copies. The copies are real
   files (the host refuses symbolic links inside an image). Nothing key-derived is written.
   - `config.handles.domain` is required: without it a registration, a resolution and the manifest answer
     an error (500). Others resolve `name@D` through `https://D/manifest.json`, so `D` must reach this
     instance (step 9). Optional beside it: `origin` (the instance's public URL, default `https://D`),
     `messagebox` (default `<origin>/messagebox`), and `name`, `note`, `icon` for the manifest's
     `metanet.trust`.
   - `config.messagebox.hosted`: the fact whose presence hosts a key, `handles/key/<key hex>`: the key itself
     while it is hosted, zeros when it is not.

## 2. On the server

4. Copy the binary and `I` next to each other: `~/skein-opns/skein-opns`, `~/skein-opns/image`.
5. The home needs nothing before the first start. The first start makes `H` (`store/`, and `master.key`,
   mode 0600: every instance's key is derived from it; back it up as a wallet, never copy it anywhere
   else), the chain on network `main`, and the names instance `opns` from the image, unclaimed. Start it
   (by hand the first time, or with the unit in section 3):
   ```sh
   ~/skein-opns/skein-opns run -home ~/.skein-opns/mainnet -network main -listen 127.0.0.1:8082 \
     -headers http://127.0.0.1:3011 -arc https://arcade.1sat.app -arc-events https://arcade.1sat.app \
     -image opns=$HOME/skein-opns/image
   ```
   - `-image opns=<folder>`: the names instance's image. A home that has no names instance yet is not
     started without it; it is not read once the instance is made.
   - `-headers`: a chaintracks service, the URL under which its `/v2/...` paths are served. The follower
     fills the chain's headers from block 0, then follows the tip; it logs `headers: filled … tip=<height>`.
   - `-arc` and `-arc-events`: the Arcade every transaction the chain holds unproven is sent to, and its
     status stream; they go together. The callback token is derived from `master.key` (`-arc-token`
     names one instead).
   - No `-p2p-*` flag: no libp2p.
6. Claim the names instance with the operator's wallet, on the box, before anything in front points at the
   host (the first claimant is its root). With 1sat-sdk's CLI wallet (the claim's body is
   dag-cbor `{}`, hex `a0`):
   ```sh
   1sat authfetch POST http://opns.localhost:8082/kernel/claim --body-hex a0
   ```
   The answer is 200, dag-cbor `{done: {root: <the wallet's key>}}` (printed as hex). Any later claim is
   refused. The wallet's key is root of `opns`. A client
   names an instance by its host name (`<handle>.localhost`): the wallet's client shakes hands at the
   URL's origin.
   The instance is born trusting this host's broadcaster to tell it of rejected transactions. One made
   before the host did that needs the grant of skein's `docs/HOST.md`, "The broadcaster's key".
7. Register the topic manager and the lookup service with the overlay, with the same wallet. The bodies
   are dag-cbor `{topic: "tm_opns", program: "opns.topic"}` and `{service: "ls_opns", program:
   "opns.lookup"}`:
   ```sh
   1sat authfetch POST http://opns.localhost:8082/overlay/register \
     --body-hex a265746f70696367746d5f6f706e736770726f6772616d6a6f706e732e746f706963
   1sat authfetch POST http://opns.localhost:8082/overlay/registerLookup \
     --body-hex a26770726f6772616d6b6f706e732e6c6f6f6b75706773657276696365676c735f6f706e73
   ```
   Each answer is 200, dag-cbor `{fn, result: {…, active: true}}`. A registration is a fact of the
   instance: it is made once, and a restart keeps it. These two are all that is registered by hand: the
   signer, handles and messagebox apps need none (their rows and the handles app's approval at the signer
   come with the install). A claim makes no registration.
8. Check it:
   ```sh
   curl -s http://127.0.0.1:8082/@opns/overlay/listTopicManagers
   curl -s -X POST -H 'content-type: application/json' http://127.0.0.1:8082/@opns/overlay/lookup \
     -d '{"service":"ls_opns","query":{"type":"mine","name":"b"}}'
   curl -s http://127.0.0.1:8082/@opns/
   curl -s http://127.0.0.1:8082/@opns/manifest.json
   curl -s 'http://127.0.0.1:8082/@opns/.well-known/metanet-handles/resolve?handle=nobody'
   ```
   The fourth's `metanet.handles.domain` is `D` and its `metanet.trust.publicKey` the instance's identity key
   (`identity` in `/@opns/.well-known/skein`), the certifier. The fifth answers 404 `handle-not-found`. The
   first lists `tm_opns`. The third answers the page (its `index.html`). The second answers `{"type":"output-list","outputs":[]}` until the tree is
   populated: the instance holds nothing until the genesis and the mints are submitted to
   `POST /overlay/submit` (header `x-topics: tm_opns`, body a BEEF).
   The whole history is given to it by `opns-fill` (`server/README.md`, "The history fill").

   **The marketplace fee** is 0 until root sets it, in basis points of a listing's price (500 is 5%), with the
   same wallet:
   ```sh
   1sat authfetch POST http://opns.localhost:8082/opns/market/rate --body '{"rate":500}'
   curl -s http://127.0.0.1:8082/@opns/opns/market
   ```
   Both answer `{"rate":500}`. `{"rate":0}` ends the fee. The page asks each buyer to pay it to a key of the
   instance's own (`README.md`, "The marketplace fee").
9. The front is the operator's: TLS for the public host name to `127.0.0.1:8082`, the `Host` header kept.
    A host name whose first label is `opns` reaches the instance; another name needs
    `-host-name <name>=opns` on the run (so `-host-name D=opns` when `D` itself points here). A path `/@<handle>/…` names any instance whatever the host name.
    The messagebox's live channel is Socket.IO at `/socket.io/` on the same listener, long-polling first,
    then a WebSocket: the front must pass the upgrade and not time out an idle socket.

### A home made before this

A home with a `host` instance, `opns` created through it, is started with the same line and needs no claim:
`opns` runs as it was, with the root it has. `host` is not run; its data stays in the store.

### An instance made from an earlier image

A new image changes nothing in an instance by itself. Start the new binary on the same home, then `skein
update -new <new image> -old <the image before>` (skein's `docs/APPS.md`) writes the requests that bring the
instance to it, which root sends. Its overlay registrations stand.

### A registration by hand

With 1sat-sdk's CLI wallet holding the name; `R` is the instance's root URL (on the box
`http://opns.localhost:8082`), `D` the configured domain:

```sh
1sat opns lookup                                                                # the name's id
1sat opns register --id <id> --domain D --opns-overlay R --yes --json           # → txid; overlay.admitted [0]
curl -s -X POST R/handles/register -H 'content-type: application/json' \
     -d '{"outpoint":"<txid>.0"}' > answer.json                                  # 200
1sat wallet acquire-certificate "$(jq -c '{acquisitionProtocol:"direct", type:.certificate.type,
     serialNumber:.certificate.serialNumber, certifier:.certificate.certifier,
     revocationOutpoint:.certificate.revocationOutpoint, fields:.certificate.fields,
     signature:.certificate.signature, keyringRevealer:"certifier",
     keyringForSubject:.keyringForSubject}' answer.json)"
1sat wallet list-certificates --types 'XgCFdUfxEcI+3xtDjsIuSAjMl5EwzCUjsQc45ds1lC8=' --json
curl -s 'R/.well-known/metanet-handles/resolve?handle=<name>'                    # 200
1sat opns deregister --id <the new id> --opns-overlay R --yes                   # then resolve: 410
```

- `curl`, not `1sat authfetch`: the row takes no session, so its answer is unsigned.
- Look the id up again before `deregister` (each publish moves the name).
- A refusal says why: 400 (no outpoint in the body), 404 (submit the transaction to the overlay first), 409
  (the name has moved on), 422 (no valid profile there, or one for another domain).
- **The identical request runs once.** The kernel names a request's thread by its content, so the same bytes
  again get the first answer, whatever it was, and nothing runs. A refusal of the CHECK starts no thread and
  is asked afresh.

## 3. A systemd user unit

`~/.config/systemd/user/skein-opns.service`:

```ini
[Unit]
Description=skein-opns: the OpNS overlay host (mainnet)
After=network-online.target

[Service]
Type=simple
ExecStart=%h/skein-opns/skein-opns run -home %h/.skein-opns/mainnet -network main -listen 127.0.0.1:8082 -headers http://127.0.0.1:3011 -arc https://arcade.1sat.app -arc-events https://arcade.1sat.app -image opns=%h/skein-opns/image
Restart=on-failure
TimeoutStopSec=30

[Install]
WantedBy=default.target
```

`systemctl --user daemon-reload && systemctl --user enable --now skein-opns`. `-network main` names a new
home's network; on a home with a chain it must be that chain's (it is). The binary stops cleanly on
SIGTERM (a second signal exits at once).

`server/cmd/skein-opns` `TestBinaryOpNS` and `TestBinaryHandles` stand a host up the same way (the image assembled as in step 3,
the claim, the two registration bodies above) against a stand-in chaintracks service and a
stand-in Arcade. The first proves the genesis and the first mint admitted, the mint broadcast, both reads and
the page served at the root (a stand-in `www`); the second a name's registration, its certificate, its messages
and what `resolve` answers as the name moves.
