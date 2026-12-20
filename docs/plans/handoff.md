# ZenOS Manga Tab — Session Handoff

_Last updated: 2026-12-20_

This file is the entry point for continuing the Manga tab work in a new session.
Read it first, then the detailed plan in [manga-tab.md](manga-tab.md).

## State at a glance

- **Repo:** fork `GuruOfTheMoon/zen-os` (origin), upstream `xZenLabs/zen-os`
- **Branch:** `manga-tab` (pushed to origin; based on `main` @ `16b162c`)
- **Plan:** [manga-tab.md](manga-tab.md) — decisions, architecture, milestones M0–M7, risks
- **Server setup guide:** [suwayomi-setup.md](suwayomi-setup.md)
- **M0, M1 and M2 are finished** (backend live-validated; Manga tab, source picker, browse grid, filters, sort, search, settings section and tests implemented). **M3 is next.**
- M1/M2 changes are in the working tree (uncommitted); `.env` and `.secrets/` stay gitignored.

## The server (already set up and running)

| Item | Value |
|---|---|
| Base URL | `https://suwayomi.guruofthemoon.com` |
| Auth | HTTP basic, user `zenos` |
| Password | **not in git** — local: `.secrets/suwayomi.env` (gitignored, mode 600); server: `/opt/suwayomi/secrets/suwayomi_password` |
| Server | Ubuntu 26.04, Suwayomi v2.4.2373 via Docker Compose at `/opt/suwayomi/compose.yml` |
| Exposure | loopback `127.0.0.1:4567` + Cloudflare Tunnel (no open ports, no SSH access for the agent) |
| Extensions | MangaFire 1.6.44, Atsumaru 1.6.30, Comick (Unoriginal) 1.6.9 (updated 2026-12-20 via GraphQL; see setup §4b) |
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
- Filters: `source(id){filters{...}}` returns a union (Header/Separator/Select/Text/CheckBox/TriState/Sort/Group); changes go in `filters: [{position, selectState, textState, checkBoxState, triState, sortState, groupChange}]`. `SelectFilter{name,values,default}` — no `state` field. Positions are **0-based** in the source filter list; nested groups serialize as `{position, groupChange={position, ...}}`.
- **Filters only work with `type: SEARCH`.** In Suwayomi v2.4.2373 `POPULAR` and `LATEST` ignore `filters` completely. Use `SEARCH` with `query: ""` for filtered/sorted browsing and with the search text for search. `query` and `filters` are optional; omit empty filter lists (LuaJSON would encode `{}` as an object).
- `source(id){filters{...}}` must alias the conflicting `default` field (`selectDefault`, `textDefault`, `checkDefault`, `triDefault`, `sortDefault`). Filter trees can be large (Atsumaru ~6.3k entries, Comick ~9.4k) and nest three filter levels deep (`Tags → letter → leaves`).
- Chapters: **no `user` sub-object** in this version; fields `isRead`, `lastPageRead`, `isBookmarked`, `isDownloaded` are top-level. `pageCount = -1` until pages are fetched once.
- Pages: `fetchChapterPages` returns relative URLs `/api/v1/manga/{mangaId}/chapter/{index}/page/{n}` (prefix `base`).
- Read state: `updateChapter(input:{id, patch:{isRead, lastPageRead}})` — round-trip verified.
- Store catalogue only populates after `mutation { fetchExtensions(input:{}) {...} }`.

## Pitfalls learned the hard way

1. **AVIF:** Atsumaru serves pages *and covers* as `image/avif`; KOReader has no AVIF decoder. MangaFire/Comick serve JPEG. **Decided and deployed (2026-12-20): option a — the official `suwayomi-converter` service.** `deploy/suwayomi-bootstrap.sh` starts it and sets `serveConversions` for pages; page responses are verified `image/jpeg` via HTTPS. **Covers remain AVIF** because Suwayomi's thumbnail endpoint bypasses `serveConversions`; they need a reverse proxy or a client-side placeholder.
2. **Cloudflare Browser Integrity Check** rejects requests with no/undescriptive User-Agent (`error code: 1010`). Live test (2026-12-20): default Python UA → 1010, `ZenOS/0.1 (KOReader)` → 200. A per-hostname Configuration Rule turning BIC off for `suwayomi.guruofthemoon.com` is deployed; default-UA requests now return 200. Still make the ZenOS client send a descriptive User-Agent.
3. **Secret file permissions:** the compose secret must be mode 644 (dir 755) so container uid 1000 can read it; otherwise the entrypoint silently gets an empty password.
4. **Dockerised cloudflared** cannot reach a loopback-bound port — the working tunnel is the host `cloudflared` systemd service pointing at `http://localhost:4567`. A second docker tunnel (`schulsync-cloudflared-1`) exists for another service; don't mix them up.
5. **Cloudflare/User-Agent gotcha** — Python requests failed BIC with a default UA before the BIC-off rule; after the rule and/or with `User-Agent: ZenOS/0.1 (KOReader)` they return 200. `spec/tools/suwayomi_gql.py` still shells out to curl and sends that UA deliberately.
6. **Introspection is restricted** (`__Type.fields` rejected, 500-field cap). Use input-field/enum/union introspection + fixtures, not full schema dumps.
7. Unauthenticated image requests return **404** (not 401) — treat 404-on-image as auth-expired.
8. Chapters can be very noisy (manga 1 → 1210 chapters, duplicated chapter numbers across scanlators) — group in the chapter UI.
9. Compose `up -d` does not recreate for a changed secret; use `--force-recreate`.
10. Bootstrap script was fixed for 3/4/9: [deploy/suwayomi-bootstrap.sh](../../deploy/suwayomi-bootstrap.sh).
11. **Comick search/filter needs FlareSolverr.** With `flareSolverrEnabled=false` (current server) Comick `SEARCH` fails with `Cloudflare bypass currently disabled`; `POPULAR` works. ZenOS maps that message to an actionable hint. Fix server-side by adding FlareSolverr and enabling it (setup §4) — no client change can bypass it.
12. **Old MangaFire 1.6.41 returned HTTP 404** for popular/latest/search; updating to 1.6.44 fixed it. Keep extensions updated (setup §4b).
13. **Emulator on this host:** `/usr/bin/hwdetect` makes KOReader mis-detect as a Kobo; the verification runs used a temporary staged runtime with that probe disabled (the staged runtime also needs a writable `fonts/` directory so the bundled ZenOS fonts can be installed). No repo change; real Kindle hardware is unaffected.

## Resolved before M1 (2026-12-20)

- **AVIF converter** — option a deployed; pages verified JPEG. Atsumaru covers still need a proxy/placeholder.
- **Cloudflare BIC** — Configuration Rule deployed for `suwayomi.guruofthemoon.com`; verified with a default-UA Python request.
- **Password rotation** — done; the local `.secrets/suwayomi.env` was updated with the new password.

## M1 delivered (2026-12-20)

- Tab defaults + one-time `manga_tab_swap` migration, `manga_action = "online"`, `Zen Settings › Manga` with server URL, username, password credential file, auth mode, language, NSFW toggle and Test connection.
- New `modules/manga/`: API client/queries/models, SQLite stores (schema, sources cache, library, progress/pending pushes), cover cache, source picker and 3-column browse grid with page-based pagination.
- Verified live in the KOReader emulator: Manga tab → source picker lists Atsumaru (EN), Comick (ALL), MangaFire (EN); selecting Comick loads the cover grid, caches WebP covers and turns pages; Test connection reports the Suwayomi version.
- `modules/manga.lua` is a required shim: KOReader's plugin loader adds `?.lua` but not `?/init.lua` to `package.path`.
- M1 uses page-based Previous/Next navigation (3 columns, rows that fit the screen) rather than the plan's infinite scroll. API page 2 is fetched when the next grid page needs it.
- Atsumaru covers are AVIF and are deliberately rejected by the cover cache; they show placeholders until the server-side proxy exists.
- Tests: `./luacheck.sh` clean (370 files); `./spec/run lua` 3403 passed, 1 known error (`stats_day_start_spec` under the AUR v2026.07.1 runtime); package-check passes.

## M2 delivered (2026-12-20)

- **Filters sheet** (`modules/manga/ui/filter_screen.lua`) generated from `source(id){filters}`: Header/Separator/Select/Text/CheckBox/TriState/Sort/Group; nested groups use a navigation stack (Tags → letter → tag); tri-state cycles Ignore → Include → Exclude; select uses a picker; text uses an input dialog; Reset filters; edits are applied when the sheet closes (X or back arrow).
- **Sort chip** (`modules/manga/ui/sort_screen.lua`): `SortFilter` values + "Reverse order" toggle; falls back to a `SelectFilter` whose name contains "sort" (Atsumaru's "Sort By").
- **Search** from the toolbar via `zen_dialog`; `SEARCH` returns results with active filters/sort preserved; query shown in the title and as an active chip; Clear resets query + filters + sort.
- **Browse toolbar**: Search, Filters (count), Sort (current value), and Mode Popular/Latest (or Clear when anything is active). Active filter chips are shown under the toolbar; matching source filter definitions. Page-based pagination (Previous/Next) remains; API page 2 loads on demand.
- **Request semantics**: no active filters/sort/query → `POPULAR`/`LATEST`; otherwise `SEARCH` with `query` (possibly empty) and 0-based nested `FilterChangeInput`s. Empty result, failure retry and cancel-to-last-good states are handled; duplicate manga ids are removed when pages merge.
- **Fixes made while validating live:**
  - Updated server extensions via GraphQL: MangaFire 1.6.41 → **1.6.44** (fixed all-404), Atsumaru 1.6.29 → **1.6.30**. Comick stays 1.6.9 (already current).
  - GraphQL errors are sanitized to their first line (no Java stack trace); Comick's "Cloudflare bypass currently disabled" becomes an actionable hint.
  - A `SelectFilter` sort control is excluded from the active-filter count/chips (Atsumaru showed a stray "Title" filter chip before the fix).
- **Tests**: `spec/lua/unit/manga_filters_spec.lua` (9 tests) covers defaults, nested group serialization, sort/select/reverse, active entries, copy/compare/reset; `manga_api_spec.lua` covers filter queries, normalization (incl. unsupported placeholders for position alignment), search/filter variables and error sanitizing; `manga_ui_spec.lua` covers the Cloudflare hint.
- **Live emulator verified**: MangaFire filters (tristate genre multi-select, checkbox, text, select picker, reset), sort (Title, reverse order), search ("naruto"), Popular/Latest toggle, pagination; Atsumaru filters/sort and nested tag group (`Tags → 0-9 → 1-Koma`); Comick error + Close restores the last good grid. Screenshots in `spec/.cache/m2-run/` (ignored, temporary).
- **Test status (2026-12-20)**: `./luacheck.sh` 0 warnings / 0 errors (373 files); `./spec/run package-check` passes; all Manga specs pass. Full `./spec/run lua`: 3419 passed, plus two pre-existing/environmental reds outside M2 — `stats_day_start_spec` (AUR runtime SQLite mismatch) and `home_page_cache_spec`'s parking test when the host is above ~75% memory use (passes in isolation; MemoryPolicy correctly refuses to park under pressure). Do not chase these as M2 regressions.
- **Known limits / not done:** per-source filter/sort persistence (`manga_sources.filters_json/sort` still unused) — choices last for the browse session; Comick search/filter blocked by disabled FlareSolverr; Atsumaru covers stay AVIF/placeholders; page-based pagination rather than infinite scroll.

## Next: M3

Detail screen, chapter list, local favorites and read-state push (plan §8.3/§8.4/§8.6/§14). Browse still opens a placeholder detail message; M3 builds the real screen and library.

Reference files: fixtures in `spec/fixtures/suwayomi/` (`inputs.json`, `chapters_manga1.json`, `pages_chapter1.json`, `source_filters.json`), probe `spec/tools/suwayomi_gql.py`.

## Working agreements / notes for the next session

- Do **not** commit `.secrets/` (already gitignored).
- Branch is `manga-tab`; keep `main` clean for upstream sync.
- No shell access to the server; everything goes through the HTTPS API.
- Local test runtime: `.env` points `KOREADER_DIR` at the AUR runtime overlay under `spec/.cache/koreader/aur-runtime` (Busted rocks + kodev shim). `./spec/run lua` works with it.
- To sync the fork: `git fetch upstream && git checkout main && git merge --ff-only upstream/main && git push origin main`; then rebase `manga-tab`.

## Repro/verification commands used so far

```bash
# health / sources
set -a; . .secrets/suwayomi.env; set +a
printf '%s' '{ sources { nodes { name lang } } }' | ./spec/tools/suwayomi_gql.py

# browse a source (Atsumaru en id: 2327480808438768017, MangaFire en: 6084907896154116083)
# see plan §6 for exact mutations and the probe for how to call them

# update installed extensions (run after fetchExtensions; see setup §4b)
printf '%s' '{"query":"mutation { updateExtension(input:{id:\"eu.kanade.tachiyomi.extension.all.mangafire\", patch:{update:true}}) { extension { pkgName versionName } } }"}' | ./spec/tools/suwayomi_gql.py
```
