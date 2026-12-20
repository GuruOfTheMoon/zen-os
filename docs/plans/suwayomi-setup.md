# Suwayomi-Server setup for ZenOS (Ubuntu, Cloudflare Tunnel)

Target box: Ubuntu server, x86_64, Docker + compose plugin, no open ports, public
HTTPS hostname via Cloudflare Tunnel, basic-auth on the API.

Verified against Suwayomi **v2.4.2373** (stable, 2026-11-21) and the official
container `ghcr.io/suwayomi/suwayomi-server:stable`.

---

## 0. Ports and exposure model

| Piece | Where | Port |
|---|---|---|
| Suwayomi UI + GraphQL | host, loopback only | `127.0.0.1:4567` |
| cloudflared | host service | outbound only |
| Public hostname | Cloudflare edge | 443 (Cloudflare terminates TLS) |

Nothing is published to the internet; `ufw` stays closed except SSH. The tunnel
makes `http://localhost:4567` available at `https://<sub>.<domain>` with a
Cloudflare-issued certificate — which KOReader's bundled CA store accepts (good
for the Kindle).

## 0b. One-shot bootstrap (API-only access model)

If ZenOS is driven over the API only (no shell access for the agent), deploy the
stack with the script in [`deploy/suwayomi-bootstrap.sh`](../../deploy/suwayomi-bootstrap.sh).
It writes the compose file below to `/opt/suwayomi/compose.yml`, generates the
basic-auth password, starts the stack on loopback, and prints the local `curl`
check. It is idempotent and keeps an existing password on re-runs.

```bash
# from the workstation that has the repo checked out
scp deploy/suwayomi-bootstrap.sh <user>@<server>:/tmp/
ssh <user>@<server> 'sudo bash /tmp/suwayomi-bootstrap.sh'
```

Add `--rotate-password` to generate a new basic-auth password at the same time
(the script prints the new password; update the workstation's
`.secrets/suwayomi.env` afterwards).

Then do the Cloudflare Tunnel steps in §2 and hand the agent the base URL plus
the printed credentials.

## 1. Docker compose

```bash
# on the homeserver
mkdir -p ~/suwayomi/data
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
      - "127.0.0.1:4567:4567"            # loopback only: cloudflared connects here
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
§3b. The bootstrap script in §0b starts it and configures Suwayomi to use it.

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

## 3. Verify

```bash
# locally (basic auth from the secret file)
PASS=$(cat ~/suwayomi/suwayomi_password.txt)
curl -sS -u "zenos:$PASS" -X POST http://127.0.0.1:4567/api/graphql \
  -H 'Content-Type: application/json' \
  -d '{"query":"query { sources { nodes { id name lang } } }"}'

# through the tunnel (this is exactly what ZenOS will do)
curl -sS -u "zenos:$PASS" -X POST https://suwayomi.example.com/api/graphql \
  -H 'Content-Type: application/json' \
  -d '{"query":"query { sources { nodes { id name lang } } }"}'
```

Expected: HTTP 200 and `{"data":{"sources":{"nodes":[…]}}}` (empty `nodes` until
extensions are installed). A 401 means the auth header/password is wrong; a
Cloudflare 403/challenge page means Bot Fight Mode is interfering (§6).

Open `https://suwayomi.example.com` in a browser → basic-auth prompt → WebUI.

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
`http://127.0.0.1:4567/api/graphql`.

Verify with an Atsumaru page: the response should now have
`Content-Type: image/jpeg` instead of `image/avif`.

**Cover limitation:** Suwayomi applies `serveConversions` to page images, not to
`/api/v1/manga/{id}/thumbnail`. Atsumaru covers will remain AVIF (and KOReader
cannot decode them) even with the converter running. Cover support needs a
reverse proxy in front of Suwayomi (or a client-side placeholder/fallback);
it is not covered by the converter service alone.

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
| 100 s edge timeout | Only affects single long requests; chapter images are small and server-side downloads happen on your box. |
| Cached GETs | Cloudflare caching of cover/page images is fine (and helps over mobile data). |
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
validation, and the plan's only remaining unknowns are the exact `FilterChange`
input shape and thumbnail proxying — both resolved by an `__schema` introspection
against your instance.

## 9. Troubleshooting quick table

| Symptom | Cause / fix |
|---|---|
| Container restarts in a loop, log mentions permission | `data/` not writable by uid 1000 → `sudo chown -R 1000:1000 data` |
| WebUI loads but no extensions after adding store | You added `index.min.json`; remove it and add `index.pb` |
| `401` on `/api/graphql` despite correct password | Password file has a trailing newline? `AUTH_PASSWORD_FILE` trims it; check `docker compose config` |
| Tunnel 502 | `curl http://127.0.0.1:4567` locally — if that fails, Suwayomi isn't up |
| Tunnel works on laptop, Kindle gets TLS error | Kindle date/time wrong, or you used a self-signed cert instead of the tunnel |
| Some sources fail with 403 | Enable FlareSolverr, or drop that source; server-side extension errors are surfaced verbatim to ZenOS |
