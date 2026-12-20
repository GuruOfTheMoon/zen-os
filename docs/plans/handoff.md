# ZenOS Manga Tab — Session Handoff

_Last updated: 2026-12-20_

This file is the entry point for continuing the Manga tab work in a new session.
Read it first, then the detailed plan in [manga-tab.md](manga-tab.md).

## State at a glance

- **Repo:** fork `GuruOfTheMoon/zen-os` (origin), upstream `xZenLabs/zen-os`
- **Branch:** `manga-tab` (pushed to origin; based on `main` @ `16b162c`)
- **Plan:** [manga-tab.md](manga-tab.md) — decisions, architecture, milestones M0–M7, risks
- **Server setup guide:** [suwayomi-setup.md](suwayomi-setup.md)
- **M0 is finished** (backend set up + API validated live). **No ZenOS code has been written yet** — M1 is next.
- Working tree is clean except for deliberate new files; no ZenOS source files modified yet.

## The server (already set up and running)

| Item | Value |
|---|---|
| Base URL | `https://suwayomi.guruofthemoon.com` |
| Auth | HTTP basic, user `zenos` |
| Password | **not in git** — local: `.secrets/suwayomi.env` (gitignored, mode 600); server: `/opt/suwayomi/secrets/suwayomi_password` |
| Server | Ubuntu 26.04, Suwayomi v2.4.2373 via Docker Compose at `/opt/suwayomi/compose.yml` |
| Exposure | loopback `127.0.0.1:4567` + Cloudflare Tunnel (no open ports, no SSH access for the agent) |
| Extensions | MangaFire 1.6.41, Atsumaru 1.6.29, Comick (Unoriginal) 1.6.9 |
| Extension store | Keiyoushi `https://raw.githubusercontent.com/keiyoushi/extensions/repo/index.pb` |

Load the credentials for any local command:

```bash
cd /home/guru/Projekte/ZenOS+
export BASE_URL=https://suwayomi.guruofthemoon.com AUTH_USER=zenos   # optional; probe reads env
set -a; . .secrets/suwayomi.env; set +a
echo '{ sources { nodes { id name lang } } }' | ./spec/tools/suwayomi_gql.py
```

The probe uses **curl** deliberately (see pitfalls). If the password must be
rotated: change it in the secret file on the server (`/opt/suwayomi/secrets/suwayomi_password`,
mode 644, dir 755), `docker compose up -d --force-recreate`, update `.secrets/suwayomi.env`.
The current password was visible in terminal output during setup — rotation is recommended
before this goes anywhere real.

## Locked decisions (from the interview)

- Backend: self-hosted Suwayomi (Mihon/Keiyoushi extensions server-side), ZenOS is a client over its GraphQL API.
- v1 scope: browse, search, series detail, online reading, local favorites.
- Reader: paged RTL (manga) + long-strip (webtoons).
- Library: local SQLite favorites/progress; **read state pushed to the server** (`updateChapter`).
- Navbar: **Manga replaces Continue** in the defaults (migrate only untouched layouts).
- Entry screen: source picker first (not last-used source).
- Browse: full dynamic per-source filter chips + sort + search.
- Offline (later milestone M6): pages → CBZ into the manga library.
- Languages: English first, German second (i18n via `locales/*.po`).
- Target device: Kindle Basic 11 (2024), 6", touch-only.
- Tests: fixtures/mocks (no live server needed for unit tests).

## Verified API facts (details in plan §6 / §6.1)

- `POST {base}/api/graphql`, basic auth on every request including images.
- Browse is a **mutation**: `fetchSourceManga(input:{source, type: POPULAR|LATEST|SEARCH, page, query, filters})`.
- Filters: `source(id){filters{...}}` returns a union (Header/Separator/Select/Text/CheckBox/TriState/Sort/Group); changes go in `filters: [{position, selectState, textState, checkBoxState, triState, sortState, groupChange}]`. `SelectFilter{name,values,default}` — no `state` field.
- Chapters: **no `user` sub-object** in this version; fields `isRead`, `lastPageRead`, `isBookmarked`, `isDownloaded` are top-level. `pageCount = -1` until pages are fetched once.
- Pages: `fetchChapterPages` returns relative URLs `/api/v1/manga/{mangaId}/chapter/{index}/page/{n}` (prefix `base`).
- Read state: `updateChapter(input:{id, patch:{isRead, lastPageRead}})` — round-trip verified.
- Store catalogue only populates after `mutation { fetchExtensions(input:{}) {...} }`.

## Pitfalls learned the hard way

1. **AVIF:** Atsumaru serves pages *and covers* as `image/avif`; KOReader has no AVIF decoder. MangaFire/Comick serve JPEG. Suwayomi has per-mime serve conversions (`userConfig.serveConversions`, including a remote HTTP post-process hook) — a small converter service would fix it. **Open decision.**
2. **Cloudflare Browser Integrity Check** rejects non-curl TLS fingerprints (`error code: 1010`). A per-hostname Configuration Rule turning BIC off is needed for the Kindle. **Open action.**
3. **Secret file permissions:** the compose secret must be mode 644 (dir 755) so container uid 1000 can read it; otherwise the entrypoint silently gets an empty password.
4. **Dockerised cloudflared** cannot reach a loopback-bound port — the working tunnel is the host `cloudflared` systemd service pointing at `http://localhost:4567`. A second docker tunnel (`schulsync-cloudflared-1`) exists for another service; don't mix them up.
5. **Cloudflare blocks Python TLS fingerprints** — `spec/tools/suwayomi_gql.py` shells out to curl.
6. **Introspection is restricted** (`__Type.fields` rejected, 500-field cap). Use input-field/enum/union introspection + fixtures, not full schema dumps.
7. Unauthenticated image requests return **404** (not 401) — treat 404-on-image as auth-expired.
8. Chapters can be very noisy (manga 1 → 1210 chapters, duplicated chapter numbers across scanlators) — group in the chapter UI.
9. Compose `up -d` does not recreate for a changed secret; use `--force-recreate`.
10. Bootstrap script was fixed for 3/4/9: [deploy/suwayomi-bootstrap.sh](../../deploy/suwayomi-bootstrap.sh).

## Open decisions before/while building M1

1. **AVIF converter** — add a small conversion service (recommended; also enables Atsumaru covers), or ship v1 with JPEG sources only and mark Atsumaru unsupported.
2. **Cloudflare BIC** — add the Configuration Rule for `suwayomi.guruofthemoon.com`.
3. **Password rotation** — recommended; update `.secrets/suwayomi.env` afterwards.

## Next: M1 task list (from the plan's milestone table)

1. `config/defaults.lua`: `show_tabs.manga = true`, `show_tabs.continue = false`, `tab_order` swaps `continue → manga`, new `manga = { server = {...}, reader = {...} }`.
2. `config/manager.lua`: one-time migration only when `tab_order` equals the old default exactly; marker `_meta.manga_tab_swap`.
3. `modules/filebrowser/patches/navbar.lua`: `manga_action = "online"` branch in `onTabManga` → `require("modules/manga").open()`; keep rakuyomi/folder options.
4. New `modules/manga/`:
   - `api/client.lua` (reuse `modules/filebrowser/metadata/http.lua` transport; auth header; timeouts; map 401/404/offline),
   - `api/queries.lua` + `api/models.lua`,
   - `store/db.lua` + `store/library.lua` + `store/progress.lua` + `store/sources.lua`,
   - `ui/sources_screen.lua`, `ui/browse_screen.lua`, `ui/widgets/*`,
   - `init.lua` with `open()`, `isConfigured()`, `openSettings()`.
5. Settings section `Zen Settings › Manga`: base URL, user/password (via `common/credential_file.lua`), language, NSFW toggle, "Test connection".
6. Tests: unit tests for query/variable building + fixture mapping; `luacheck` clean.
7. Manual check on device/emulator: Manga tab → source picker → grid with 3 columns, covers (auth), pagination, error/empty states.

Reference files: fixtures in `spec/fixtures/suwayomi/` (`inputs.json`, `chapters_manga1.json`, `pages_chapter1.json`), probe `spec/tools/suwayomi_gql.py`.

## Working agreements / notes for the next session

- Do **not** commit `.secrets/` (already gitignored).
- Branch is `manga-tab`; keep `main` clean for upstream sync.
- No shell access to the server; everything goes through the HTTPS API.
- `./luacheck.sh` exists; the KOReader test runtime is not provisioned (`spec/.cache/koreader` empty) — `spec/run` will need `spec/provision-koreader.sh` first.
- To sync the fork: `git fetch upstream && git checkout main && git merge --ff-only upstream/main && git push origin main`; then rebase `manga-tab`.

## Repro/verification commands used so far

```bash
# health / sources
set -a; . .secrets/suwayomi.env; set +a
printf '%s' '{ sources { nodes { name lang } } }' | ./spec/tools/suwayomi_gql.py

# browse a source (Atsumaru en id: 2327480808438768017, MangaFire en: 6084907896154116083)
# see plan §6 for exact mutations and the probe for how to call them
```
