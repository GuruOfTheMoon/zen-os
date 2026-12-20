# Suwayomi-Server setup for ZenOS (Ubuntu, Cloudflare Tunnel)

Target box: Ubuntu server, x86_64, Docker + compose plugin, no open ports, public
HTTPS hostname via Cloudflare Tunnel, basic-auth on the API.

Verified against Suwayomi **v2.4.2373** (stable, 2026-11-21) and the official
container `ghcr.io/suwayomi/suwayomi-server:stable`.

---

## 0. Ports and exposure model

| Piece | Where | Port |
|---|---|---|
| `suwayomi-cover-proxy` (nginx front proxy) | host, loopback only | `127.0.0.1:4567` |
| `suwayomi-cover-converter` (Python) | compose network only | `5679` (not published) |
| `suwayomi-converter` (official AVIF converter) | compose network only | `5678` (not published) |
| Suwayomi UI + GraphQL (direct; debug/rollback only) | host, loopback only | `127.0.0.1:4568` |
| cloudflared | host service | outbound only |
| Public hostname | Cloudflare edge | 443 (Cloudflare terminates TLS) |

Nothing is published to the internet; `ufw` stays closed except SSH. The tunnel
still targets `http://localhost:4567`, which is now the nginx cover proxy: it
forwards everything to `http://suwayomi:4567` on the compose network and routes
manga thumbnails through the AVIF → JPEG cover converter (§3c). The tunnel makes
`http://localhost:4567` available at `https://<sub>.<domain>` with a
Cloudflare-issued certificate — which KOReader's bundled CA store accepts (good
for the Kindle).

`127.0.0.1:4568` is Suwayomi's old host port, moved off 4567 so nginx can bind
it. It publishes Suwayomi directly for debugging and rollback only; never point
the tunnel at 4568.

## 0b. One-shot bootstrap (API-only access model)

If ZenOS is driven over the API only (no shell access for the agent), deploy the
stack with the script in [`deploy/suwayomi-bootstrap.sh`](../../deploy/suwayomi-bootstrap.sh).
It copies [`cover-proxy.py`](../../deploy/cover-proxy.py) and
[`nginx-cover-proxy.conf`](../../deploy/nginx-cover-proxy.conf) into the install
directory, writes the compose file below to `/opt/suwayomi/compose.yml`,
generates the basic-auth password, starts the stack on loopback, waits for the
API through the cover proxy, configures AVIF page conversion, and prints local
`curl` checks. It is idempotent, keeps an existing password and
`/opt/suwayomi/data` on re-runs, and on re-runs backs up the previous compose
file to `/opt/suwayomi/compose.yml.bak.<timestamp>` before replacing it.

The three files must sit next to each other on the server:

```bash
# from the workstation that has the repo checked out
scp deploy/suwayomi-bootstrap.sh deploy/cover-proxy.py deploy/nginx-cover-proxy.conf \
    <user>@<server>:/tmp/
ssh <user>@<server> 'sudo bash /tmp/suwayomi-bootstrap.sh'
```

**Upgrading an existing bootstrap install to the cover proxy** is the same
three-command re-run: it keeps the password/data, moves Suwayomi's host port from
4567 to 4568, starts the nginx front proxy on 4567 and the cover converter behind
it, and leaves the Cloudflare Tunnel target (`localhost:4567`) unchanged. If you
copy only the bootstrap script, it fails fast and reminds you to copy all three
files.

Add `--rotate-password` to generate a new basic-auth password at the same time
(the script prints the new password; update the workstation's
`.secrets/suwayomi.env` afterwards).

Then do the Cloudflare Tunnel steps in §2 and hand the agent the base URL plus
the printed credentials.

## 1. Docker compose

The bootstrap script in §0b generates this stack under `/opt/suwayomi`; the
manual equivalent is below. Copy the two support files next to the compose file
first:

```bash
# on the homeserver
mkdir -p ~/suwayomi/data
cp /path/to/deploy/cover-proxy.py /path/to/deploy/nginx-cover-proxy.conf ~/suwayomi/
cd ~/suwayomi
id -u   # if this is not 1000, chown the data dir (see below)
```

`~/suwayomi/compose.yml`:

```yaml
services:
  suwayomi:
    image: ghcr.io/suwayomi/suwayomi-server:stable
    container_name: suwayomi
    # The image runs as uid 1000 by default. If the host user isn't 1000, either
    # `sudo chown -R 1000:1000 data` or uncomment:
    # user: "1000:1000"
    environment:
      - TZ=Europe/Berlin
      - AUTH_MODE=basic_auth
      - AUTH_USERNAME=zenos
      - AUTH_PASSWORD_FILE=/run/secrets/suwayomi_password
      - MAX_SOURCES_IN_PARALLEL=4        # gentler on source sites
      - UPDATE_INTERVAL=12               # hours; 0 disables
      - DOWNLOAD_AS_CBZ=false            # ZenOS builds its own CBZ (M6)
      # - FLARESOLVERR_ENABLED=true      # only if a source needs Cloudflare
      # - FLARESOLVERR_URL=http://flaresolverr:8191
      # - JAVA_TOOL_OPTIONS=-Xmx1g       # cap heap if the box is small
    volumes:
      - ./data:/home/suwayomi/.local/share/Tachidesk
    ports:
      - "127.0.0.1:4568:4567"            # direct only; nginx owns 4567
    secrets:
      - suwayomi_password
    restart: unless-stopped

  suwayomi-converter:
    image: ghcr.io/suwayomi/suwayomi-converter:latest
    container_name: suwayomi-converter
    environment:
      - TZ=Europe/Berlin
      - IDLE_TIMEOUT=60
    restart: unless-stopped

  suwayomi-cover-converter:
    image: python:3.12-alpine
    container_name: suwayomi-cover-converter
    command: ["python3", "/app/cover-proxy.py"]
    environment:
      - TZ=Europe/Berlin
      - PYTHONDONTWRITEBYTECODE=1
      - UPSTREAM_URL=http://suwayomi:4567
      # Keep in sync with the serveConversions target in §3b.
      - CONVERTER_URL=http://suwayomi-converter:5678/?out=jpeg&format=(%22quality%22:85)
      - LISTEN_HOST=0.0.0.0
      - LISTEN_PORT=5679
      - UPSTREAM_TIMEOUT=30
      - CONVERT_TIMEOUT=60
    volumes:
      - ./cover-proxy.py:/app/cover-proxy.py:ro
    depends_on:
      - suwayomi
      - suwayomi-converter
    restart: unless-stopped

  suwayomi-cover-proxy:
    image: nginx:1.27-alpine
    container_name: suwayomi-cover-proxy
    environment:
      - TZ=Europe/Berlin
    volumes:
      - ./nginx-cover-proxy.conf:/etc/nginx/conf.d/default.conf:ro
    ports:
      - "127.0.0.1:4567:80"              # Cloudflare Tunnel target (unchanged)
    depends_on:
      - suwayomi
      - suwayomi-cover-converter
    restart: unless-stopped

secrets:
  suwayomi_password:
    file: ./suwayomi_password.txt
```

Create the password secret (long random; used by the Kindle client too):

```bash
openssl rand -base64 24 > ~/suwayomi/suwayomi_password.txt
# 0644, not 0600: compose bind-mounts this file into the container, and the
# server runs as uid 1000. A root-only file makes the entrypoint read an empty
# password (`cat` fails, `export` still succeeds), so basic auth breaks.
chmod 644 ~/suwayomi/suwayomi_password.txt
```

If the host user is not uid 1000:

```bash
sudo chown -R 1000:1000 ~/suwayomi/data
```

Start it:

```bash
cd ~/suwayomi && docker compose up -d && docker compose logs -f suwayomi
```

First start pulls the image and unpacks the bundled Chromium (KCEF), so give it a
minute and expect a few hundred MB in `data/`.

`suwayomi-converter` is the official image used for AVIF → JPEG conversion; see
§3b. `suwayomi-cover-converter` (our stdlib-only Python proxy) and
`suwayomi-cover-proxy` (nginx) convert AVIF covers; see §3c. The bootstrap script
in §0b starts all four services and configures Suwayomi to use the converter.

> **Env vars override the WebUI on every start.** Set them here once; later
> changes you make in the WebUI for those same keys will be reset on restart.

## 2. Cloudflare Tunnel

### Option A — dashboard-managed (recommended, no files)

1. Cloudflare dashboard → **Zero Trust → Networks → Tunnels → Create a tunnel**
   → **Cloudflared** → name it e.g. `homeserver`.
2. Copy the install command for **Debian/Ubuntu** (it looks like
   `sudo cloudflared service install eyJhIjoi…`) and run it on the server.
   It installs cloudflared, registers the service, and starts it.
3. In the tunnel → **Public Hostname → Add**:
   - Subdomain: `suwayomi`
   - Domain: your domain
   - Path: *(empty)*
   - Service type: **HTTP**, URL: `localhost:4567`
4. Save. Cloudflare creates the proxied DNS record automatically.
5. Check: `sudo systemctl status cloudflared` and
   `sudo journalctl -u cloudflared -n 50`.

`localhost:4567` is the nginx cover proxy (§3c); existing tunnels pointing there
need no change when you deploy or roll back the cover proxy. Never point the
tunnel at the direct Suwayomi port `localhost:4568`.

### Option B — CLI-managed

```bash
# install
sudo mkdir -p --mode=0755 /usr/share/keyrings
curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg \
  | sudo tee /usr/share/keyrings/cloudflare-main.gpg >/dev/null
echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" \
  | sudo tee /etc/apt/sources.list.d/cloudflared.list
sudo apt update && sudo apt install -y cloudflared

# create the tunnel (opens a browser URL; on a headless box copy it to your laptop)
cloudflared tunnel login
cloudflared tunnel create suwayomi
cloudflared tunnel route dns suwayomi suwayomi.example.com
```

`/etc/cloudflared/config.yml`:

```yaml
tunnel: <TUNNEL-UUID>
credentials-file: /etc/cloudflared/<TUNNEL-UUID>.json
ingress:
  - hostname: suwayomi.example.com
    service: http://localhost:4567
  - service: http_status:404
```

```bash
sudo mkdir -p /etc/cloudflared
sudo cp ~/.cloudflared/<TUNNEL-UUID>.json /etc/cloudflared/
sudo chmod 600 /etc/cloudflared/<TUNNEL-UUID>.json
sudo cloudflared service install
sudo systemctl status cloudflared
```

The ingress service stays `http://localhost:4567` (nginx cover proxy).

## 3. Verify

```bash
# locally through the cover proxy (basic auth from the secret file; the
# bootstrap keeps it in /opt/suwayomi/secrets/suwayomi_password)
PASS=$(cat ~/suwayomi/suwayomi_password.txt)   # or: sudo cat /opt/suwayomi/secrets/suwayomi_password
curl -sS -u "zenos:$PASS" -X POST http://127.0.0.1:4567/api/graphql \
  -H 'Content-Type: application/json' \
  -d '{"query":"query { sources { nodes { id name lang } } }"}'

# through the tunnel (this is exactly what ZenOS will do)
curl -sS -u "zenos:$PASS" -X POST https://suwayomi.example.com/api/graphql \
  -H 'Content-Type: application/json' \
  -d '{"query":"query { sources { nodes { id name lang } } }"}'

# cover conversion: pick a manga id with an Atsumaru cover (HEAD works too)
curl -sS -o /dev/null -D - -u "zenos:$PASS" \
  http://127.0.0.1:4567/api/v1/manga/190/thumbnail | grep -i '^content-type'
curl -sS -o /dev/null -D - -u "zenos:$PASS" \
  https://suwayomi.example.com/api/v1/manga/190/thumbnail | grep -i '^content-type'
# expected: content-type: image/jpeg

# contrast: the direct debug/rollback port bypasses the cover proxy and still
# returns the original image/avif
curl -sS -o /dev/null -D - -u "zenos:$PASS" \
  http://127.0.0.1:4568/api/v1/manga/190/thumbnail | grep -i '^content-type'
# expected: content-type: image/avif
```

Expected: HTTP 200 and `{"data":{"sources":{"nodes":[…]}}}` (empty `nodes` until
extensions are installed). A 401 means the auth header/password is wrong; a
Cloudflare 403/challenge page means Bot Fight Mode is interfering (§6).

Open `https://suwayomi.example.com` in a browser → basic-auth prompt → WebUI.
See §3c for cover-proxy verification and logs, and §3b for page conversion.

## 3b. AVIF page conversion (Atsumaru)

KOReader has no AVIF decoder, and Atsumaru serves page images as `image/avif`.
Suwayomi can post-process served pages through a remote HTTP converter; the
bootstrap script starts the official `suwayomi-converter` container and points
`serveConversions` at it:

```graphql
mutation {
  setSettings(input: {settings: {serveConversions: [{
    mimeType: "image/avif",
    target: "http://suwayomi-converter:5678/?out=jpeg&format=(%22quality%22:85)",
    callTimeout: "PT60S",
    connectTimeout: "PT10S"
  }]}}) { settings { serveConversions { mimeType target } } }
}
```

`SERVE_CONVERSIONS` is not read from the container environment in
Suwayomi-Server v2.4.2373, so the setting must be written through GraphQL (the
bootstrap does this after the API answers). To apply it to an already-running
server, add the `suwayomi-converter` service from §1, run
`docker compose up -d`, then run the mutation above against
`http://127.0.0.1:4567/api/graphql` (the cover proxy forwards it to Suwayomi).

Verify with an Atsumaru page: the response should now have
`Content-Type: image/jpeg` instead of `image/avif`.

**Cover limitation (solved in §3c):** Suwayomi applies `serveConversions` to page
images, not to `/api/v1/manga/{id}/thumbnail`; Atsumaru covers stay AVIF even
with the converter running. The nginx + Python cover proxy in §3c converts them
to JPEG in front of Suwayomi.

## 3c. Cover conversion (AVIF thumbnails, e.g. Atsumaru)

**Why:** `serveConversions` (§3b) only covers page images
(`/api/v1/manga/{id}/chapter/{ch}/page/{i}`), not
`/api/v1/manga/{id}/thumbnail`. Atsumaru serves covers as `image/avif`, which
KOReader cannot decode. The cover proxy fixes this server-side with no client
changes.

### Architecture

```text
Cloudflare Tunnel -> http://localhost:4567
  suwayomi-cover-proxy (nginx, 127.0.0.1:4567 -> container :80)
    |-- /api/v1/manga/<digits>/thumbnail[?query]
    |     -> suwayomi-cover-converter:5679  (python:3.12-alpine, deploy/cover-proxy.py)
    |          -> GET http://suwayomi:4567<same path+query>
    |             (Authorization, Cookie, User-Agent, conditional headers forwarded)
    |          -> 200 image/avif:
    |             POST multipart field "image" to
    |             http://suwayomi-converter:5678/?out=jpeg&format=(%22quality%22:85)
    |             -> 200 image/jpeg (Content-Type set explicitly; converter
    |                replies application/octet-stream)
    |          -> anything else (401/404/5xx, JPEG covers, ...) relayed unchanged
    `-- everything else -> http://suwayomi:4567 (WebUI, GraphQL, WebSockets,
                           page images, chapter downloads, ...)
Suwayomi direct (debug/rollback only): http://127.0.0.1:4568
```

- nginx binds `127.0.0.1:4567` (the tunnel target, unchanged); Suwayomi moved to
  `127.0.0.1:4568`. The tunnel still targets `localhost:4567`.
- nginx passes `Host`, `X-Forwarded-*` and WebSocket headers.
  `/api/graphql` and `/api/v1/webview` get 3600 s read timeouts so idle
  WebSockets/GraphQL subscriptions stay open; other paths use 100 s; thumbnails
  75 s (cover proxy's converter timeout is 60 s).
- `cover-proxy.py` is stdlib-only and runs in the stock `python:3.12-alpine`
  image (no custom build). It forwards `Authorization`, `Cookie`, `User-Agent`,
  `Accept`, `If-None-Match`, `If-Modified-Since`, `X-Forwarded-*` and the query
  string (`?opds=true` stays intact). It deliberately drops `Accept-Encoding`
  and `Range` so it never tries to convert compressed or partial AVIF.
- Conversion is attempted only for `200 image/avif` with no content-encoding.
  The proxy sets `image/jpeg` explicitly, validates the JPEG SOI magic, keeps
  `Cache-Control`/`Last-Modified`/`Vary`, drops the AVIF `ETag` (it would label
  different bytes), and sets the converted `Content-Length`. `HEAD` returns the
  converted headers/length without a body (it fetches and converts internally).
- Failures fall back to the original response: 401/404/5xx pass through; if the
  converter is unreachable, times out, returns non-200, an empty body
  (`suwayomi-converter` answers 200 + empty body for undecodable input), or
  non-JPEG bytes, the original `image/avif` is returned and a warning is logged.
  The client never gets a 5xx just because conversion failed.
- Upstream/cover bodies are capped at `MAX_IMAGE_BYTES=32 MiB`; nginx
  `client_max_body_size 16m` covers GraphQL/backup payloads.
- Both nginx and the Python service resolve compose names through Docker DNS
  (`resolver 127.0.0.11 valid=10s`), so recreating Suwayomi alone does not pin a
  stale IP forever (allow ~10 s after a partial recreate; the bootstrap
  recreates all services at once).

Only `/api/v1/manga/<id>/thumbnail` (with optional trailing slash) is converted.
Tracker thumbnails (`/api/v1/track/.../thumbnail`), extension icons and OPDS
covers are not; if one of those starts serving AVIF, extend the regex in
`deploy/nginx-cover-proxy.conf` (and `THUMBNAIL_PATH_RE` in `deploy/cover-proxy.py`
if you want only manga covers converted).

### Apply / update on the homeserver

The agent cannot SSH; run these from the repo checkout on your workstation:

```bash
scp deploy/suwayomi-bootstrap.sh deploy/cover-proxy.py deploy/nginx-cover-proxy.conf \
    <user>@<server>:/tmp/
ssh <user>@<server> 'sudo bash /tmp/suwayomi-bootstrap.sh'
```

This is idempotent: existing password and `/opt/suwayomi/data` are kept, the
previous compose file is saved as `/opt/suwayomi/compose.yml.bak.<timestamp>`,
and the Cloudflare Tunnel target stays `http://localhost:4567`. The first run
pulls `python:3.12-alpine` and `nginx:1.27-alpine` (small; no custom image
build). `--rotate-password` still works.

> Status: these files are delivered in the repo and verified locally against a
> mock Suwayomi + the real `suwayomi-converter` + the real nginx image. They are
> **not** live on the homeserver until you run the commands above.
>
> Automated coverage: `spec/.venv/bin/python -m pytest spec/python/tests/test_cover_proxy.py -q`
> (mock upstream + mock converter, no Docker needed).

### Verify covers

```bash
set -a; . .secrets/suwayomi.env; set +a   # or: PASS=$(sudo cat /opt/suwayomi/secrets/suwayomi_password)

# locally, through nginx:
curl -sS -o /dev/null -D - -u "zenos:$PASS" \
  http://127.0.0.1:4567/api/v1/manga/190/thumbnail | grep -i '^content-type'
# through the tunnel:
curl -sS -o /dev/null -D - -u "zenos:$PASS" \
  https://suwayomi.example.com/api/v1/manga/190/thumbnail | grep -i '^content-type'
```

Expected: `content-type: image/jpeg` (`curl -I` / HEAD gives the same headers
with the JPEG `Content-Length`). Watch the converter log while opening a library
page:

```bash
docker logs -f suwayomi-cover-converter
# INFO ... converted cover /api/v1/manga/190/thumbnail: avif 69719 B -> jpeg 78351 B in 16 ms
# WARNING ... cover conversion failed for ...; returning original image/avif ...
docker logs --tail=50 suwayomi-cover-proxy
```

If the tunnel still returns `image/avif` while `127.0.0.1:4567` returns
`image/jpeg`, something cached the old AVIF: purge the URL in Cloudflare
(Caching → Configuration → Purge) or test with a cache-busting query, and clear
any on-device cover cache. If the log shows `returning original image/avif`, the
converter or the path to it is failing; check `docker compose ps` and
`docker logs suwayomi-cover-converter`. The original AVIF is a fallback, not a
crash.

### Rollback

The bootstrap backs up the previous compose file before replacing it. Full
rollback (Suwayomi back on 4567, no proxy, tunnel unchanged, data and password
untouched):

```bash
ssh <user>@<server>
ls -t /opt/suwayomi/compose.yml.bak.* | head -1     # choose the backup to restore
cd /opt/suwayomi
sudo docker compose down --remove-orphans           # removes all four containers
sudo cp compose.yml.bak.<timestamp> compose.yml
sudo docker compose up -d --force-recreate
```

`down` does not delete the bind-mounted `data/` or the password file. After
rollback, `/api/v1/manga/<id>/thumbnail` returns `image/avif` again (covers will
not render in KOReader), while pages stay JPEG because `serveConversions` is
stored in `data/`.

To bypass only the cover proxy while debugging, temporarily point the Cloudflare
Tunnel public hostname at `http://localhost:4568` (direct Suwayomi), then switch
it back to `localhost:4567`.

### Known limits / risks

- **Port migration:** nginx now owns `4567`; Suwayomi is on `4568`. If an old
  container or another process still holds `4567`, nginx exits and the
  bootstrap's health wait times out (`ss -ltnp | grep -E ':4567|:4568'`;
  `docker compose ps`). If `4568` is already taken, re-run with
  `DIRECT_PORT=4569`; keep `PUBLIC_PORT=4567` so the tunnel target still
  matches. In local testing `docker compose up -d --force-recreate` recreated
  Suwayomi (releasing the old port) before starting nginx.
- **Fallback is AVIF:** any converter failure (cold start, timeout, decode error)
  serves the original `image/avif`, which KOReader still cannot display; check
  the warning in `docker logs suwayomi-cover-converter`.
- **Conversion latency / caching:** conversion happens on cache miss (tens of ms
  locally; a cold converter can be slower). Suwayomi's
  `Cache-Control: max-age=86400` is preserved so Cloudflare/clients cache the
  JPEG; the AVIF `ETag` is dropped on converted responses (clients revalidate
  after the cache TTL).
- **Cloudflare / client caches:** an AVIF cached before deployment must be
  purged once (see Verify).
- **Concurrency:** `cover-proxy.py` uses `ThreadingHTTPServer` with no cap on
  concurrent conversions; a library page requests many covers at once. Local
  tests converted concurrent requests fine, but the converter has no queue
  bound.
- **WebSockets:** only `/api/graphql` and `/api/v1/webview` get the long read
  timeout; a future Suwayomi WebSocket path still works but would drop after
  100 s idle unless added to the nginx config.
- **Not converted:** tracker thumbnails, extension icons, OPDS covers, anything
  outside `/api/v1/manga/<id>/thumbnail`.
- **Not live-deployed by the agent:** the homeserver still runs the old stack
  until you re-run the bootstrap.

## 4. Install the Keiyoushi extensions

> ⚠️ The old JSON index (`…/repo/index.min.json`) is now a two-entry stub.
> Use the **protobuf** index — it is the real catalogue (127 KB, ~190 sources):

```
https://raw.githubusercontent.com/keiyoushi/extensions/repo/index.pb
```

In the WebUI:

1. **Settings → Extensions → Extension stores** (or "Browse → Extension repos")
   → add the URL above → refresh.
2. **Extensions** → search and install:
   - `Atsumaru` (if present in the catalogue)
   - `MangaFire`
   - `Comick`, `WeebCentral` — useful extras
   - install the **English** and **German** variants where offered
3. **Sources** → confirm they appear with language badges and that
   *Popular* / *Latest* / *Search* return results.

If a source returns a Cloudflare challenge: enable FlareSolverr (below) and retry.

### Keeping extensions current

Extension fixes matter: on 2026-12-20 MangaFire **1.6.41** returned HTTP 404 for
popular, latest and search; updating to **1.6.44** fixed all three. Atsumaru
**1.6.29 → 1.6.30** brought the expanded Genres/Tags filter tree. Current
installed set: MangaFire 1.6.44, Atsumaru 1.6.30, Comick (Unoriginal) 1.6.9.

Refresh the catalogue, then update installed extensions through the API:

```bash
set -a; . .secrets/suwayomi.env; set +a

# 1. refresh the Keiyoushi store metadata
printf '%s' '{"query":"mutation { fetchExtensions(input:{}) { extensionStores { name } } }"}' \
  | ./spec/tools/suwayomi_gql.py

# 2. update an installed extension by package name
printf '%s' '{"query":"mutation { updateExtension(input:{id:\"eu.kanade.tachiyomi.extension.all.mangafire\", patch:{update:true}}) { extension { pkgName versionName } } }"}' \
  | ./spec/tools/suwayomi_gql.py
```

If `updateExtension` says "update information missing. Refetch the extensions",
run step 1 and retry. Source ids stay stable across extension updates; filter
definitions may change, so reopen the filter sheet after an update.

**Comick search/filter:** Comick's `SEARCH` (including filter-only browsing)
needs Cloudflare bypass. With the current server (`flareSolverrEnabled=false`)
it fails with `Cloudflare bypass currently disabled`; `POPULAR` still works, and
ZenOS shows an actionable hint. Add the FlareSolverr service below and enable it
to use Comick search/filters.

### Optional: FlareSolverr (only when needed)

```yaml
  flaresolverr:
    image: ghcr.io/thephaseless/byparr:latest
    container_name: flaresolverr
    environment:
      - TZ=Europe/Berlin
    restart: unless-stopped
```

then set `FLARESOLVERR_ENABLED=true` and
`FLARESOLVERR_URL=http://flaresolverr:8191` on the suwayomi service and redeploy.

## 5. Server settings worth changing in the WebUI

- **Library update interval**: 12 h is fine; the Kindle doesn't need every chapter.
- **Downloads**: keep server-side downloads off until ZenOS M6 decides otherwise.
- **Backups**: defaults are sensible; they live in `data/backups/`.
- **Categories/Library**: not needed — ZenOS keeps its own favorites (M3); only
  read state is pushed back, so a series will show up in Suwayomi's library only
  if you add it there yourself.

## 6. Cloudflare gotchas (they matter for the Kindle)

| Gotcha | What to do |
|---|---|
| **Cloudflare Access** on this hostname | Don't. The Kindle can't do browser SSO. Keep Access off, or use a Service Token (ZenOS v1 doesn't send `CF-Access-*` headers). |
| **Browser Integrity Check** (error 1010) | First send a descriptive `User-Agent` (e.g. `ZenOS/0.1 (KOReader)`). Live test: a default Python UA got error 1010 while that UA got HTTP 200. If the client cannot set one, add a Configuration Rule for `suwayomi.<domain>` and set Browser Integrity Check to Off. |
| **Bot Fight Mode / Super Bot Fight** | If `/api/graphql` returns a challenge page, disable it for this hostname (Security → WAF → custom rule: skip for `suwayomi.<domain>`). |
| 100 s edge timeout | Only affects single long requests; chapter images are small, the cover converter times out at 60 s, and server-side downloads happen on your box. |
| Cached GETs | Cloudflare caching of cover/page images is fine (and helps over mobile data). The cover proxy keeps `Cache-Control`; after deploying it, purge any previously cached `image/avif` thumbnail once. |
| Origin down | Tunnel returns 502/1033; ZenOS maps that to "server unreachable" and retries. |
| DNS | Keep the record **proxied (orange cloud)** so TLS terminates at Cloudflare. |

## 7. Kindle-side notes

- KOReader's CA bundle trusts Cloudflare edge certs, so no self-signed workarounds
  are needed with the tunnel.
- **Set the Kindle clock correctly** (Wi-Fi sync) — a wrong date breaks TLS.
- ZenOS will store the base URL + basic-auth credentials in its 0600 credential
  file (`common/credential_file.lua`), never in the synced settings JSON.

## 8. What to hand to ZenOS

```
base_url : https://suwayomi.example.com
auth     : basic
username : zenos
password : (the contents of suwayomi_password.txt)
```

Once that works, the M0 fixtures get replaced by the live server for M3/M4
validation, and the plan's remaining unknowns are the exact `FilterChange` input
shape — resolved by an `__schema` introspection against your instance. Cover
proxying is handled server-side by §3c, so the client still just requests
`/api/v1/manga/{id}/thumbnail` and receives `image/jpeg`.

## 9. Troubleshooting quick table

| Symptom | Cause / fix |
|---|---|
| Container restarts in a loop, log mentions permission | `data/` not writable by uid 1000 → `sudo chown -R 1000:1000 data` |
| WebUI loads but no extensions after adding store | You added `index.min.json`; remove it and add `index.pb` |
| `401` on `/api/graphql` despite correct password | Password file has a trailing newline? `AUTH_PASSWORD_FILE` trims it; check `docker compose config` |
| Tunnel 502 | `curl -u ... http://127.0.0.1:4567/api/graphql` locally: `000` → nginx/port 4567 problem; `502` from nginx → Suwayomi still starting or down (`curl http://127.0.0.1:4568` checks it directly); check `docker compose ps` and logs |
| Tunnel works on laptop, Kindle gets TLS error | Kindle date/time wrong, or you used a self-signed cert instead of the tunnel |
| Cover still `image/avif` through the tunnel | Compare `http://127.0.0.1:4567/.../thumbnail` (should be JPEG) with `http://127.0.0.1:4568/...` (AVIF by design). If 4567 is JPEG, purge Cloudflare/on-device cache. If 4567 is AVIF, check `docker logs suwayomi-cover-converter` for the fallback warning and `docker compose ps` for the cover containers |
| Cover conversion warning `returning original image/avif` | Converter unreachable/timed out or input undecodable; original AVIF is served as fallback. Check `docker logs suwayomi-converter`, container health and that `CONVERTER_URL` in compose matches the serveConversions target |
| nginx/cover container exits after deploy | Port conflict on 4567 (`ss -ltnp`, look for :4567/:4568) or config typo; `docker logs suwayomi-cover-proxy`; `docker exec suwayomi-cover-proxy nginx -t` |
| WebUI live updates stop after ~100 s | A WebSocket path is not in the long-timeout locations; check the WS URL in browser devtools and add it to `nginx-cover-proxy.conf` |
| Some sources fail with 403 | Enable FlareSolverr, or drop that source; server-side extension errors are surfaced verbatim to ZenOS |
