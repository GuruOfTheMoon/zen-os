# ZenOS Manga Tab — Session Handoff

_Last updated: 2026-12-20_

This file is the entry point for continuing the Manga tab work in a new session.
Read it first, then the detailed plan in [manga-tab.md](manga-tab.md).

## State at a glance

- **Repo:** fork `GuruOfTheMoon/zen-os` (origin), upstream `xZenLabs/zen-os`
- **Branch:** `manga-tab` (pushed to origin; based on `main` @ `16b162c`)
- **Plan:** [manga-tab.md](manga-tab.md) — decisions, architecture, milestones M0–M7, risks
- **Server setup guide:** [suwayomi-setup.md](suwayomi-setup.md)
- **M0–M5 are finished** (backend live-validated; Manga tab, source picker, browse grid, filters, sort, search, series detail, grouped chapter list, local favorites library, read-state push, paged RTL reader, long-strip reader and per-series reader settings implemented). **M6 (downloads → CBZ → library + offline reading) is next.**
- M1–M5 are committed on `manga-tab` and pushed to origin; `.env` and `.secrets/` stay gitignored.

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
- Series detail + chapters: **`manga(id)` is cache-only** — for a browse-only manga it returns null author/description, `status:"UNKNOWN"`, `initialized:false`, 0 chapters. Use `mutation fetchMangaAndChapters(input:{id, fetchManga:true, fetchChapters:true}) { manga { ... initialized unreadCount hasDuplicateChapters chapters { totalCount } source { id name lang } } chapters { ... } }` to hydrate both in one round trip. Both flags are `Boolean!`; `fetchChapters`/`fetchManga` are deprecated. `chapterNumber` is a non-null `Float` (0.0 and fractions are valid); `uploadDate` is epoch **milliseconds as a string**; sourceOrder is oldest-first.
- Read state: `updateChapter(input:{id, patch:{isRead, lastPageRead}})` — round-trip verified. `updateChapters(input:{ids:[Int!]!, patch})` batches several chapters in one call (marking a grouped chapter = one request); **unknown ids are silently skipped**, response order is id-ascending, and `lastPageRead` is ignored while `pageCount == -1`. All id inputs (`manga`, `fetchChapters.mangaId`, `chapter.id`, `ids`) are `Int`; `sourceId` is `LongString`.
- Pages: `mutation { fetchChapterPages(input:{chapterId}) { pages chapter { id pageCount isRead lastPageRead lastReadAt } } }` returns relative page URLs and the (possibly sync-updated) chapter. Calling it is what resolves `pageCount`; omit `format` (Atsumaru pages arrive as JPEG via `serveConversions`, MangaFire as progressive JPEG, some Atsumaru slices as WebP, all renderable). `lastPageRead` is the **0-based** page index (`lastReadAt` is epoch **seconds** as a string); the server coerces `lastPageRead` to `pageCount`, so mark read with `isRead: true` at the last page.
- Chapters can be very noisy (Atsumaru manga 1: 1367 chapters for 152 chapter numbers, up to 9 scanlator versions each; MangaFire 482: 463 chapters for 232 numbers). M3 groups rows by numeric `chapterNumber`, prefers `official` scanlations then newest upload, and marks all versions of a group in one batch; the count is shown as `N versions`.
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
13. **Emulator on this host:** `/usr/bin/hwdetect` makes KOReader mis-detect as a Kobo; verification uses a staged runtime (`spec/.cache/m3-runtime`, copy of `/usr/lib/koreader` with the Kobo probe line in `frontend/device.lua` disabled and a writable `fonts/` dir). `spec/.cache/m3-run/restage.sh` refreshes the plugin + patched test driver (`ui_texts`, `tap_xy`, `hold_xy`, `type_text`), and `spec/.cache/m3-run/drive_*.py` drive the flows. No repo change; real Kindle hardware is unaffected.
14. **Childless `CenterContainer` crashes `paintTo`.** The M1/M2 browse grid used a bare `CenterContainer` as an empty cell filler, which crashed on any partial last page; empty grid slots must be a sized widget such as `HorizontalSpan`. Fixed in browse and avoided in the library grid.
15. **Browse grid pages cross API-page boundaries.** API pages are 40/50 items while a grid page is only 3–12 items; render shows only loaded items, so `Next` must fill the target grid page (`modules/manga/ui/paging.lua`) before advancing or the unfetched tail is skipped. Regression simulation covers API sizes 10–50.
16. **Busted module isolation + FFI cdefs:** each `describe` spec file gets its `package.loaded` restored afterwards, but FFI `cdef` declarations persist globally. A second spec file that loads real `lua-ljsqlite3/init` after the first one was unloaded fails with `';' expected near '='`. Keep real-SQLite tests in one file (`spec/lua/unit/manga_store_spec.lua` holds the store + sync tests); other specs either mock SQLite or rely on the `expose`-style DB spec that runs earlier.
17. **Reader page sizing:** Paged mode still fits pages to screen width with vertical panning and caps very tall pages at 10 screen heights (`reader_model.MAX_SCREEN_HEIGHTS`; bump only with Kindle memory measurements). Long-strip mode uses native-row-aligned tiles (`strip_model.tile_grid`) and a 16 MP native decode guard (Atsumaru's longest cached strips are ~12.3 MP); do not go back to screen-space slice boundaries — phase drift was measured at mean 10.4 / max 252 vs 0.4 / max 9 for the native-aligned grid.
18. **Reader lifecycle:** the reader is a full-screen `InputContainer` (no `Menu`), so closing is explicit (`close_reader` → flush pending pushes → `UIManager:close` → `onCloseWidget`). Callbacks passed as `on_close` run from `onCloseWidget`; HUD `Chapters` uses `on_chapters` after closing. Hardware Back is bound with `key_events.Close = { {...}, event = "ReaderClose" }` so a poweroff `Close` broadcast does not trigger a network flush. `ui_texts` in the test driver does not list the HUD title/page `TextWidget`s; check screenshots instead.
19. **Page cache:** `cache/pages.lua` stores pages under `DataStorage:getDataDir()/cache/zen-manga-pages/<server-scope>-<chapter>/<md5(url)>.<ext>`; `pages.prune(server, keep_chapter)` evicts least-recently-used chapter dirs over 200 MB before a chapter opens and never evicts the open chapter. Page images may be JPEG, WebP or AVIF; AVIF is rejected with `unsupported` (the server converter turns Atsumaru pages into JPEG/WebP).
20. **Fast drags end in `swipe`, not `pan_release`.** Real gestures emit pan events with `relative` equal to total delta from touch-down; fast drags then emit `swipe` (no `pan_release`), slow drags emit `pan_release`. Live strip scrolling happens in `onPan`, and both `onPanRelease` and `onSwipe` finalize/reset it, otherwise the last steps or edge loads are lost. Pans repaint at ~12 Hz and set `UIManager.currently_scrolling`; reset it on tap/close/open.
21. **HUD buttons need a non-nil `screen[1]`.** KOReader iterates widget children with `ipairs`; leaving `screen[1]` nil in strip mode (HUD at `screen[2]`) made the HUD invisible to event dispatch and the test driver. The strip content is now a `StripWidget` at `screen[1]` and the HUD stays at `screen[2]`.
22. **Local exact positions vs server `lastReadAt`.** A queued push flushed on close can make server `lastReadAt` a few seconds newer than the local position save. `reader_model.resume_position` and `chapters_model.apply_positions` keep the local offset when the page is the same and the timestamps are within 60 s; a newer server page wins. `manga_reader_positions` stores exact offsets for every chapter (not just favorites), and detail/chapters overlay them so a page-0 long-strip offset still shows Continue/in-progress. Marking read/unread clears the position.
23. **Long-strip end semantics:** read state is set when the bottom of the last page is reached (unlike paged mode, which sets it on opening the last page). Auto-advance triggers `open_group(next)` at that moment; with it off the Next chapter / Stay prompt appears. Page-0 offsets are local only — Suwayomi's `lastPageRead` stays the 0-based page index.
24. **Per-series settings:** stored in `manga_reader_settings` keyed by source+manga id; saving pins all four resolved values (mode, direction, fit, auto_advance), and Reset deletes the row so global `Zen Settings › Manga` defaults apply again. `fit` applies to paged mode only (strip is always fit-width); direction maps left/right tap zones in both modes. Mode switches preserve the chapter/page but reset the strip offset to 0.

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

## M3 delivered (2026-12-20)

- **Series detail** (`modules/manga/ui/detail_screen.lua`): cover + left-aligned metadata (author, artist, status, source, chapter count), 7 genres + `+N`, scrollable excerpt with **More** → TextViewer, favorite toggle (`Add to favorites` / `In favorites`), and `Chapters (N)`. Browse covers now open it. Data comes from one `fetchMangaAndChapters(fetchManga=true, fetchChapters=true)` call; the fetched chapter list is passed to the chapter screen.
- **Chapter list** (`modules/manga/ui/chapters_screen.lua`, `chapters_model.lua`, `widgets/chapter_row.lua`): rows grouped by numeric `chapterNumber` (Atsumaru 1367 → 152 rows; MangaFire 693 → 378 rows), primary version = `official` scanlator first, then newest upload, source order, id; meta shows scanlator · date · `N versions`; read ✓ / in-progress • marker; `Sort: Newest/Oldest` and `Refresh`; Previous/Next pages. Tap opens a dialog (`Mark as read/unread`), hold toggles directly; both write local progress for favorites and push via `updateChapters`. Read state is optimistic and unsynced changes are overlaid from the pending queue on reload.
- **Favorites library** (`modules/manga/ui/library_screen.lua`): reachable from the source picker's `Favorites` footer button; cover grid from `manga_library` (cover cache reused, source label under title, 2 rows × 3 columns when the screen fits, 1 row otherwise); empty state; tap opens detail; returning refreshes the grid (removing the favorite there empties it again).
- **Read-state push** (`modules/manga/sync.lua`): queued changes are batched by identical `{isRead, lastPageRead}` patch into `updateChapters`, so marking a grouped chapter reads all versions in one request; transport errors keep the queue, GraphQL rejections drop the batch so it cannot block later pushes, non-numeric ids are dropped. `push_read_state=false` keeps local changes queued without pushing. Pending pushes are flushed when detail or chapters open and after each mark.
- **Audit fixes folded in** (committed M1/M2 bugs): browse grid skips items at API-page boundaries (`paging.lua` fill loop; verified live on MangaFire page 17/18); checkbox filters with `default=true` could not be turned off (`false or nil` in `filters_model`); one-time tab migration could swap a later re-enabled Continue (`config/manager.lua` marks legacy layouts handled even when Continue was hidden); invalid server URL / HTTP 404 now map to `invalid_url` / `not_found` messages instead of "malformed"; existing `manga.sqlite3` files gain missing columns on open (`PRAGMA table_info` + `ALTER TABLE`, tables before indexes); childless `CenterContainer` grid fillers that crashed partial last pages replaced with spans; connection test wrapped in a status message; picker `active_picker` cleared on teardown too.
- **API/fixtures**: `queries.fetchMangaAndChapters`, `queries.updateChapters`; `models.normalize_chapter`, `chapters_from_response`, `detail_from_response`, `normalize_manga_detail` (adds `initialized`, `unread_count`, `has_duplicate_chapters`, `chapters_total`, `source`); new fixtures `manga_detail_{mangafire,atsumaru,uninitialized}.json`, `chapters_sample{,_fractional,_atsumaru}.json`, `update_chapter{,s}.json`, `manga_refresh_comick.json`, `types_m3.json`; `inputs.json` gained `FetchMangaAndChaptersInput`/`UpdateChaptersInput`. Fixtures are payloads only; old fixtures kept for existing tests.
- **Tests**: `manga_api_spec` (detail/chapter models + query builders), `manga_chapters_spec` (grouping, primary choice, fractional/zero numbers, read/pending state, labels/meta), `manga_paging_spec` (API sizes 10–50 × grid sizes 3/12, duplicate-only pages, errors), `manga_filters_spec` (default-true checkbox), `manga_store_spec` (column migration + read-state sync/batching/errors), `manga_config_spec` (migration marker + invalid URL message), `manga_ui_spec` (new error mappings). All Manga unit specs green; `./luacheck.sh` clean.
- **Live emulator verified**: MangaFire detail (cover, metadata, genres, excerpt + More viewer), favorite add/remove, Favorites library empty → populated → detail from library → remove → empty; Overgeared chapter list grouped 693 → 63 pages, sort Newest/Oldest, tap dialog mark read, hold toggle, Refresh; multi-version group (Ch. 0, 2 versions) marked read on the server as one batch and restored; MangaFire browse page 17/18 boundary shows items 49–51 / 52–54; Atsumaru and Comick detail/chapter screens. Server read states and Suwayomi library were restored to clean (no partial reads, library empty). Screenshots in `spec/.cache/m3-run/` (ignored).
- **Known limits / not done:** per-source filter/sort persistence, infinite scroll, library sort modes (`recently added` only), unread badges / `chapters_total`/`chapters_read` counters and per-series `last_read_at` (columns exist, not updated yet), `cover_path` unused (library reuses cached thumbnail URL), version picker (marking a grouped row marks all versions; the reader in M4 will pick the primary/selected version), Atsumaru covers stay AVIF, Comick search still needs FlareSolverr, cover cache has no eviction, pending pushes are only retried on the next detail/chapters open or mark (no background retry).

## M4 delivered (2026-12-20)

- **Paged RTL reader** (`modules/manga/ui/reader_screen.lua`, `reader_model.lua`): full-screen page view fit to width with vertical panning for tall pages; left tap = next page in RTL, right tap = previous, middle tap toggles the HUD; HUD shows series/chapter, `page / count`, Prev/Next chapter and Chapters; hardware Back closes. End of chapter marks the chapter read and prompts Next chapter / Stay (or Close on the last chapter); Prev/Next chapter buttons jump directly.
- **Progress + read state:** each page turn saves local progress for favorites (`Progress.set`) and queues `{isRead, lastPageRead}` (`Progress.enqueue_push`); reaching the last page sets `isRead = true`; read state is sticky while re-reading. Opening at a saved page or opening a one-page chapter also records progress on open (so single-page chapters become read and Continue stays ordered). Pending pushes are flushed when the reader closes (status message; offline keeps the queue and shows a retry-later notification). The reader fetches pages before pushing, so `pageCount` is known. `fetchChapterPages`' returned chapter progress (including KOSync pulls) is merged before computing the resume page; pending local changes win.
- **Resume and Continue:** a chapter resumes at `lastPageRead` unless it is already read (starts at page 0); detail computes Read (first unread) vs Continue (in-progress group with newest `lastReadAt`) and refreshes its label after returning from chapters/reader; chapter row tap opens the reader at an unread in-progress version (even if another version of the group is read) or the primary, and hold still toggles read/unread for the group.
- **Page cache** (`modules/manga/cache/pages.lua`): per-chapter on-disk cache keyed by server scope + URL, AVIF rejected, cache hits refresh the file mtime, next two pages preloaded after a 1.5 s idle timer, LRU chapter eviction over 200 MB (current chapter kept). `covers.image_extension` is now shared.
- **API/fixtures:** `queries.fetchChapterPages`, `models.chapter_pages_from_response`, `normalize_chapter.last_read_at` (query now fetches `lastReadAt`), error kind `no_pages`, fixture `chapter_pages.json`.
- **Live validation (emulator + server, 2026-12-20):** opened Overgeared (MangaFire), read Ch. 0 pages 1→2→1→2, verified RTL taps, HUD show/hide, page counter, vertical pan on Atsumaru long-strip pages, close → detail label changed to `Continue`, server `lastPageRead=1`; reopened via Continue and resumed at page 2/85. Verified end-of-chapter prompt on Atsumaru Ch. 1 from a saved last page, Next chapter opened Ch. 2, server marked Ch. 1 read; chapter row tap opened Ch. 353 at 1/135 and hold toggled it read; HUD Chapters returned to the chapter list; detail refreshed to `Continue`. All test read states were restored; library stayed empty.
- **Audit fixes folded in:** initial resume/one-page progress is recorded on open; a read version no longer hides another version's in-progress page; re-enqueueing refreshes `queued_at` so pending `last_read_at` ordering is not stale; malformed page-list entries fail the payload instead of shifting page indices; page scale failure frees the decoded image; cache hits touch mtime; end-of-chapter Next/Close is deferred a tick so the loading dialog does not stack under the modal prompt; detail/chapters reader-open and loading paths clear their busy flags on unexpected errors.
- **Tests:** `manga_reader_spec.lua` (reading order, Read/Continue target, per-version resume, sticky read state, RTL/LTR tap mapping, next/prev, fit-width/tall cap), `manga_pages_spec.lua` (download/cache, AVIF, offline, pruning, current-chapter keep, server scope, clear), `manga_api_spec` (page query/model, `lastReadAt`), `manga_chapters_spec` (pending `last_read_at`), `manga_ui_spec` (`no_pages`). `book_listing_scans_spec` now classifies `cache/pages.lua` as `not_books`. Manga specs: 118 pass; `./luacheck.sh` clean (383 files); `./spec/run lua`: 3459 passed with only the two known environmental reds (`stats_day_start_spec` AUR SQLite ABI, `home_page_cache_spec` host memory pressure); `./spec/run package-check` OK.
- **Known limits / not done:** only paged RTL is wired (the `manga.reader.mode/direction` config block exists but is unused until M5 per-series settings); no long-strip continuous mode or sliced rendering; no in-reader mark read/unread button (chapters hold still does it); no per-page retry UI beyond a Retry/Close dialog; page cache has no settings control/clear UI yet; pending progress waits for reader close or the next detail/chapters open (no background/connectivity retry); long-strip pages in paged mode need vertical panning and are capped at 10 screens tall. Page decode still happens at native resolution before the cap (the 12 MB compressed cap does not bound decoded pixels; M5 slices before scaling), prefetch and close-flush run on the UI thread with client 15 s/30 s timeouts (close-flush stops at the first transport failure, but a slow-but-working server can delay close across multiple pending chapters), and Continue ordering is second-resolution with device/server clock assumptions.

## M5 delivered (2026-12-20)

- **Long-strip reader** (`modules/manga/ui/strip_view.lua`, `strip_model.lua`, `reader_screen.lua`): continuous vertical drag/scroll with the finger, fit-width, tap left/right = one screen forward/back (direction-aware), middle = HUD; HUD page counter and Prev/Next chapter. Pages are decoded once at native size, shrunk to an LRU of two pages, and rendered as native-row-aligned screen-width tiles (one-tile prefetch margin). A page is flagged read when its bottom is reached; at chapter end the Next/Stay prompt or auto-advance runs. Exact per-page display offsets are saved locally and restored on reopen; page-0 long-strip offsets appear as in-progress/Continue in detail and chapter lists.
- **Per-series reader settings** (`store/reader_settings.lua`, `reader_options.lua`, `ui/reader_settings_screen.lua`): HUD gear opens Reading mode (Paged/Long strip), Reading direction (RTL/LTR), Fit mode (width/page, paged) and Auto-advance (on/off), plus Reset series settings. Overrides are keyed by source+manga id and pin all four resolved values; reset clears the row and falls back to global defaults. `Zen Settings › Manga` now edits the global defaults (`manga.reader.mode/direction/fit/auto_advance`).
- **Paged reader additions:** direction and Fit page (whole image fits the screen, centered) are wired; auto-advance applies at the last page; switching mode from the HUD preserves the chapter and page, and switching back keeps the page (strip offset resets to 0). Long-strip replaces the old 10-screen cap for its own mode; paged mode keeps the cap.
- **Data model:** new `manga_reader_positions` (exact page/offset/page_count/at_end/read_at per chapter, all chapters) and `manga_reader_settings` (per-series overrides). `Progress.set_position/get_position/positions_map/clear_position` added; `chapters_model.apply_positions` overlays them after pending pushes. Marking a chapter read/unread clears its saved position.
- **Progress:** strip moves save local position via a 0.7 s debounce and push on page/end changes; close flushes the latest position/read state and the pending push queue. `handle_end` centralizes end-of-chapter prompting and auto-advance for both modes. The reader settings menu saves each tap and applies on close.
- **Live validation (emulator + server, 2026-12-20):** Atsumaru Ch. 1 (18 pages, 800×14749–15328 WebP) opened in strip, scrolled with both slow drag (`pan+pan_release`) and fast drag (`pan+swipe`), cross-page scroll, and previous-page edge load. Screenshots matched the source page at offset 3000 (MAE 0.25), after a page transition at page 1 offset 628 (MAE 0.86), and after Continue resumed at offset 3000. Verified paged→strip and strip→paged preserving page 2/18, LTR tap back to page 1, Fit page, per-series persistence across reopen, Reset back to paged, end-of-chapter prompt on a seeded last page with Next chapter, and auto-advance directly into Ch. 2. `manga_reader_positions`/pending push rows confirmed; all test read state left the server unread/page 0 (only `lastReadAt` timestamps remain).
- **Audit fixes folded in:** exact-offset resume near a page bottom fills forward from the unclamped offset before clamping (unit-tested in `manga_strip_view_spec`); a strip chapter that already fits the viewport records at-end progress on open so closing without scrolling still marks it read/positions it; native decode cap lowered 32 MP → 16 MP; a fast swipe that starts on a HUD bar no longer scrolls the strip; reader mode/fit changes commit only after the switch/reload succeeds, so a failed load no longer leaves `state.settings.mode` out of sync; unused helpers/state removed; `manga_strip_view_spec.lua` added for resume-near-bottom, short chapter end, oversize rejection/free, and native/tile freeing/pruning.
- **Tests:** `manga_strip_spec.lua` (lazy window growth both directions, clamping, page/offset mapping, short last page, end detection, native-aligned tile grid/contiguity/visible tile lookup), `manga_strip_view_spec.lua` (open near bottom + next page, short chapter at end, oversize decode free, native/tile free + prune), `manga_reader_options_spec.lua` (defaults, config, override precedence, invalid fallbacks), `manga_reader_spec.lua` (fit page, exact-offset resume, clock tolerance, page-0 in-progress group), `manga_chapters_spec.lua` (position overlay/tolerance/read chapter), `manga_store_spec.lua` (new schema tables, positions, settings, invalid input), `manga_config_spec.lua` (global reader preferences). Manga specs: 134 pass; `./luacheck.sh` clean (388 files); `./spec/run lua`: 3475 passed with only the two known environmental reds (`stats_day_start_spec` AUR SQLite ABI, `home_page_cache_spec` host memory pressure); `./spec/run package-check` OK.
- **Known limits / not done:** native decode is still full-image before tiling and the 16 MP guard is checked after decode (probe measured ~89–118 MiB WebP decode peaks for 7–10 MP pages, converted to BB8 on grayscale Kindles); WebP >16383 px cannot decode (Atsumaru cached strips are ≤15328 px); strip fit is always width; rotation is not handled (tile grid is computed for the current screen size); mode switch preserves page, not strip offset; page-0 offsets exist only locally (server `lastPageRead` stays the page index); if a mode switch fails and the user cancels Retry, the saved override still holds the new mode while the current session stays in the old mode; strip prefetch and close-flush still run on the UI thread; no background push retry, cache-clear UI, in-reader mark read/unread, version picker or golden screenshots; real Kindle hardware not yet re-tested with M5 (emulator only).

## Next: M6

Downloads → CBZ → manga library + queue UI + offline reading (plan §10/§14). Pull chapter pages through `cache/pages.lua` / the download client, pack stored (uncompressed) CBZ with a `{source_id, manga_id, chapter_id}` zip comment into the manga library folder (the pattern `rakuyomi.lua` understands), show queue/progress/errors, and let downloaded chapters open offline through the reader. Also consider `manga_downloads` table (already in schema), cache-clear UI and download settings.

Reference files: fixtures in `spec/fixtures/suwayomi/` (`chapter_pages.json`, `manga_refresh_comick.json`, `chapters_sample*.json`, `pages_chapter1.json`, `inputs.json`, `types_m3.json`), probe `spec/tools/suwayomi_gql.py`, emulator drivers and screenshots `spec/.cache/m3-run/` (`m4-*.png`, `m5-*.png`, `drive_m4_*.py`, `drive_m5_*.py`, ignored; `restage.sh` there stages the runtime and patches tap/hold/pan test commands).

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
