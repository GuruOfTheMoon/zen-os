# ZenOS Manga Tab — Implementation Plan

**Status:** Delivered — M0–M7 complete, plus the 2026-12-20 follow-up (Fit page default, 2-row browse grid on 1072×1448, online/in-progress series in Library/Home/Continue, server AVIF cover proxy) — server live-validated for M0–M7; Manga tab, browse + filters/sort/search, series detail, grouped chapter list, favorites library, read-state push, paged RTL reader, long-strip reader, per-series reader settings, download queue + CBZ library export + offline reading, settings/cache limits, per-source preferences, DE translations, docs and smoke/golden capture implemented
**Target:** Kindle Basic (11th gen, 2024) — 6", 1072×1448 e-ink, touch-only
**Backend:** self-hosted Suwayomi-Server, reached over the LAN
**Deliverable:** a new **Manga** navbar tab that opens an online manga browser with browse → search → detail → read → favorite → download → read offline, modelled on Usagi

---

## 1. TL;DR

- Add **`modules/manga/`**: a full-screen browser (source picker → browse grid → series detail → chapter list → reader) plus a local favorites library.
- Talk to a **self-hosted Suwayomi-Server** over its GraphQL API (`POST /api/graphql`) and its page-image endpoints. Suwayomi runs real Mihon/Tachiyomi (Keiyoushi) extensions server-side, so the source set — including the sources in the screenshots (Atsumaru, MangaFire) — matches Usagi without us reimplementing extension hosting.
- **Replace the Continue tab with Manga** in the navbar defaults, migrating only untouched default layouts.
- **Local SQLite** favorites/progress; read state is pushed back to Suwayomi (`updateChapter`) so the web UI stays in sync.
- Reader: **paged RTL** first, **long-strip** second.
- Offline: download pages → **CBZ into the manga library folder**, so KOReader's library, progress, and stats pick them up (milestone 6).

## 2. Locked decisions (from the interview)

| Topic | Decision |
|---|---|
| Content backend | Self-hosted proxy/server; **Suwayomi-Server** recommended below |
| v1 scope | Browse, search, series detail, online reading, local favorites |
| Reader modes | Paged RTL + long-strip vertical |
| Library | Local SQLite favorites + reading status; push read state to server |
| Tab placement | **Manga replaces Continue** in the navbar defaults |
| Entry screen | **Source picker list first** |
| Browse filters | Full dynamic per-source filter chips + sort + search |
| Offline | CBZ in the manga library (later milestone) |
| Languages | English first, German second (i18n through the repo's `.po` flow) |
| Devices | Kindle Basic 11 (2024) first; resolution-agnostic layout |
| Verification | No live server yet → recorded fixtures + mock server |

## 3. Which server? — recommendation

**Suwayomi-Server.** It is the only option that gives feature parity with Usagi's source model:

| Option | Sources | Fits this project? |
|---|---|---|
| **Suwayomi-Server** | Mihon/Tachiyomi (Keiyoushi) extensions, incl. Atsumaru, MangaFire, Comick | **Yes** — GraphQL browse/search/filters/chapters/pages, server-side downloads, auth modes, OPDS |
| Komga / Kavita | Only files you already own | No — no online sources |
| Kaizoku | Suwayomi-like, Kobo-focused, smaller API | Possible, but Suwayomi is the better-supported base |
| Custom proxy | Whatever we build | No reason to reimplement extension hosting |

Setup for you (server side, one-time):

1. Run Suwayomi (Docker image `ghcr.io/suwayomi/suwayomi-server:stable`, or the JVM jar — needs Java 21). Put it on an always-on box on your LAN.
2. Open its web UI, install the **Keiyoushi** extension repo, then install the sources you want (Atsumaru, MangaFire, …).
3. In `server.conf`, set `server.authMode` to `none` or `basic_auth` for v1 (`simple_login`/JWT is deferred). Keep it LAN-only, or reach it over Tailscale.
4. Send me `base_url` once it's up; until then I build against fixtures.

> ZenOS never bundles, hosts, or vouches for sources; extensions are third-party and installed on *your* server.

## 4. Scope

### In scope (v1 = milestones M0–M6)
Source picker, populate/latest browse grid, per-source filters + sort, search, series detail, chapter list, favorites library, paged RTL reader, long-strip reader, progress + read-state sync, download queue, CBZ library export + offline reading, settings section, tests.

### Later (M7)
Per-source preference (e.g. language), source update feeds, NSFW gating, optional library mirror, extension management; final settings polish, DE translations, performance pass, docs and golden screenshots.

_M7 delivered:_ per-source browse preferences (filter overrides + sort saved/restored per source, validated against current filter definitions), settings polish (preload count, cover/page cache limits, push read state, clear cover cache), page-cache reuse in download jobs, DE translations, `docs/manga.md`, and Manga smoke/golden capture. Per-source language override, source update feeds, a fuller NSFW model, library mirror and extension management remain future work.

### Non-goals (explicitly not built)
Hosting extensions on the Kindle, accounts/trackers (MAL/AniList), Suwayomi's own library UI, comments, notifications.

## 5. Architecture

```
navbar "manga" tab ──► modules/manga/init.lua ──► UI screens
                                                   │
                     ┌─────────────────────────────┼──────────────────────────┐
                     ▼                             ▼                          ▼
              api/client.lua                store/*.lua                 cache/*.lua
           (GraphQL over HTTPS,         (manga.sqlite3 via           (covers, page temp,
            auth headers, retries)       common/db_connection)        CBZ writer)
                     │                             │                          │
                     └──────────► Suwayomi-Server ─┴──► library folder (M6) ◄──┘
```

Reuse (already in the tree, verified):
- [`modules/filebrowser/metadata/http.lua`](../../modules/filebrowser/metadata/http.lua) — TLS + CA bundle, timeouts, byte caps, header support → base for the transport.
- `rapidjson` for JSON, `socket.http`/`ssl.https` for transport, `lua-ljsqlite3` for storage.
- [`common/ui/`](../../common/ui) widgets (`zen_tab_bar`, `pill`, `zen_dialog`, `zen_menu_picker`, refresh helpers) and [`common/cover_render_cache.lua`](../../common/cover_render_cache.lua).
- [`modules/filebrowser/patches/standalone_page.lua`](../../modules/filebrowser/patches/standalone_page.lua) for a full-screen page that behaves with gestures/back.
- `common/credential_file.lua` for the server password (file mode 0600).

### New module layout

```
modules/manga/
  init.lua                  entry point: open(), isConfigured(), openSettings()
  api/client.lua            transport, auth, error mapping (offline/unauthorized/server/malformed)
  api/queries.lua           GraphQL documents + variable builders
  api/models.lua            response normalization (numbers, genres, thumbnails)
  store/db.lua              schema + migrations for manga.sqlite3
  store/library.lua         favorites CRUD, counters
  store/progress.lua        page progress, read state, push queue
  store/sources.lua         cached source list, last source, filter state
  cache/covers.lua          cover download + on-disk/buffer cache
  cache/pages.lua           page fetch, temp dir, LRU eviction
  cache/cbz.lua             stored CBZ writer/reader + ComicInfo + zip comment
  cache/page_source.lua     online/offline page access for the reader
  downloads/naming.lua      safe CBZ filenames
  downloads/paths.lua       library download destination + temp/status files
  downloads/job.lua         one chapter download + CBZ pack job
  downloads/manager.lua     child-process queue, status polls, recovery
  store/downloads.lua       manga_downloads CRUD
  ui/sources_screen.lua
  ui/browse_screen.lua
  ui/detail_screen.lua
  ui/chapters_screen.lua
  ui/reader_screen.lua
  ui/library_screen.lua
  ui/downloads_screen.lua
  ui/widgets/               manga_cell, chip_row, sort_chip, cover, toolbar, empty_state, spinner
modules/settings/sections/manga_settings.lua
```

### Patches to existing files
- `modules/filebrowser/patches/navbar.lua` — `onTabManga`: new `"online"` action; icon already exists (`tab_manga.svg`).
- `modules/settings/sections/library_settings/navbar_settings.lua` — third destination option ("Online manga") next to Rakuyomi/folder.
- `config/defaults.lua` — navbar defaults + new `manga` settings block.
- `config/manager.lua` — one-time migration (see §7).
- `modules/settings/zen_settings.lua` — register the Manga settings section.
- `locales/*.po` — new strings via the existing `translation_utils.py` flow.

## 6. Suwayomi API map (live-verified on v2.4.2373)

Transport: `POST {base}/api/graphql` with `{"query": …, "variables": {…}}`; `Authorization: Basic …` when basic auth is on. Page images are **relative** URLs that must be prefixed with `base` and sent the same auth header. Unauthenticated image requests answer **404**, not 401 — treat 404-on-image as "auth/expired".

| Need | Operation |
|---|---|
| Source list | `query { sources { nodes { id name lang displayName iconUrl supportsLatest isConfigurable isNsfw } } }` |
| Per-source filters | `query { source(id: …) { filters { … } } }` → union of `HeaderFilter`, `SeparatorFilter`, `SelectFilter{name,values,default}`, `TextFilter{name,default}`, `CheckBoxFilter{name,default}`, `TriStateFilter{name,default}`, `SortFilter{name,values,default{index,ascending}}`, `GroupFilter{name,filters{…}}`. Alias each variant's `default` field (`selectDefault`, `textDefault`, …) or GraphQL rejects the document as conflicting. Trees can nest 3 levels (`Tags → letter → leaves`) and are large (~6k Atsumaru, ~9k Comick entries). |
| Browse / search | `mutation { fetchSourceManga(input: { source, type: POPULAR|LATEST|SEARCH, page, query, filters }) { mangas { id title thumbnailUrl author artist status genre inLibrary } hasNextPage } }` |
| Apply filters | `filters: [{position: Int!, selectState: Int, textState: String, checkBoxState: Boolean, triState: TriState, sortState: {index, ascending}, groupChange: {…}}]` — position is the **0-based** index in the source's filter list; nested changes wrap `{position, groupChange={position, …}}`. **Only `SEARCH` applies filters** (see note below). |
| Series details + chapters | `mutation { fetchMangaAndChapters(input: { id, fetchManga: true, fetchChapters: true }) { manga { … initialized unreadCount hasDuplicateChapters source { id name lang } chapters { totalCount } } chapters { … } } }` — **`manga(id)` is cache-only** (browse-only mangas come back uninitialized with null author/description); `fetchChapters`/`fetchManga` are deprecated. Both flags are `Boolean!`. |
| Chapters | Top-level `chapters` list from the mutation above: `id url name chapterNumber scanlator uploadDate sourceOrder pageCount isRead lastPageRead isBookmarked isDownloaded`. **No `user` sub-object in this version**, `pageCount = -1` until pages are fetched once, `chapterNumber` is a non-null `Float`, `uploadDate` is epoch **milliseconds as a string**, sourceOrder is oldest-first. |
| Page URLs | `mutation { fetchChapterPages(input: { chapterId }) { pages chapter { id pageCount isRead lastPageRead lastReadAt } } }` → `pages = ["/api/v1/manga/{mangaId}/chapter/{index}/page/{n}"]`; omit `format` (echoed into the URL but **does not convert** unless a converter is configured server-side). Calling this mutation resolves `pageCount`, which is why progress is pushed only after pages are fetched. |
| Page image | `GET {base}{pageUrl}` with the basic-auth header. Content type follows the source/post-processing: MangaFire = progressive `image/jpeg`, Atsumaru pages = JPEG via `serveConversions` (some slices arrive as `image/webp`); raw AVIF is rejected by the client (KOReader has no AVIF decoder). |
| Cover image | `GET {base}/api/v1/manga/{id}/thumbnail` with auth (same AVIF caveat per source) |
| Read state | `mutation { updateChapter(input: { id, patch: { isRead, lastPageRead } }) { chapter { … } } }` — verified round trip. `mutation { updateChapters(input: { ids: [Int!]!, patch }) { chapters { … } } }` batches versions; unknown ids are silently skipped, response order is id-ascending. `lastPageRead` is the **0-based** page index (coerced to `pageCount`), `lastReadAt` is epoch seconds as a string, and `lastPageRead` is ignored while `pageCount == -1`; `isRead` never derives from progress. |

Introspection is partially locked down: `__Type.fields` is rejected ("not asking for introspection in good faith"), input fields/enums/union members are readable, and requests are capped at 500 fields. Record findings in `spec/fixtures/suwayomi/` rather than relying on full introspection.

### 6.0 Filter/search behaviour verified live (2026-12-20)

- In v2.4.2373 `fetchSourceManga` applies `filters` only for `type: SEARCH`; `POPULAR` and `LATEST` silently ignore them. The client therefore uses `POPULAR`/`LATEST` only while no filter/sort/search is active, and `SEARCH` (with `query: ""` for filter-only browsing) otherwise.
- Filter positions are 0-based in `source(id){filters}` order. `filters_model` keeps 1-based Lua paths for UI navigation and subtracts 1 at serialization.
- A `SelectFilter` sort control (Atsumaru "Sort By", MangaFire "Sort by") is treated as sort, not as an active filter chip; `SortFilter` (Comick, updated MangaFire) adds an ascending toggle.
- Extensions must be current: MangaFire **1.6.41** returned HTTP 404 for popular/latest/search; **1.6.44** works. Atsumaru **1.6.30** has the expanded Genres/Tags filter tree. Comick 1.6.9 `SEARCH` still requires FlareSolverr (`Cloudflare bypass currently disabled`).

### 6.1 M0 live validation results (2026-12-12)

Verified against `https://suwayomi.guruofthemoon.com` (v2.4.2373, Keiyoushi store, extensions MangaFire 1.6.41, Atsumaru 1.6.29, Comick 1.6.9):

- `sources` → 9 sources (MangaFire ×6 languages, Atsumaru en, Comick all, Local source).
- Atsumaru `POPULAR` page 1 → 40 manga; MangaFire → 50; `SEARCH "one piece"` → 50; `hasNextPage` works.
- `fetchChapters(mangaId=1)` → 1210 chapters, many duplicate chapter numbers per scanlator group (needs grouping in the chapter list).
- `fetchChapterPages(chapterId=1)` → 242 pages, `pageCount: 242`; `pageCount` on the chapter was `-1` beforehand.
- Page and cover downloads with basic auth → 200; MangaFire = JPEG, **Atsumaru = AVIF** (~30 KB/page).
- `updateChapter` read-state round trip → confirmed.
- Keiyoushi store: `addExtensionStore` accepts the `.pb` index; the catalogue only populates after `mutation { fetchExtensions(input: {}) { … } }` (1730 entries). The legacy `index.min.json` stays a 2-entry stub.
- Cloudflare's Browser Integrity Check rejects non-curl TLS fingerprints (`error code: 1010`) — needs a per-hostname Configuration Rule so the Kindle client is not blocked.

Fixtures: `spec/fixtures/suwayomi/{inputs.json,chapters_manga1.json,pages_chapter1.json}`; probe tool: `spec/tools/suwayomi_gql.py`.

### 6.2 M3 live validation results (2026-12-20)

- `manga(id)` is cache-only: an uninitialized browse-only manga returns `initialized:false`, `status:"UNKNOWN"`, null author/artist/description, 0 chapters. `fetchMangaAndChapters` hydrates both details and chapters in one round trip (deprecated `fetchChapters` does not hydrate details).
- `fetchMangaAndChapters` returns `{ manga, chapters }`; `manga.source { id name lang }` exists and `altTitles` does not.
- Duplicates are normal: Atsumaru manga 1 has 1367 chapters for 152 chapter numbers (up to 9 scanlator versions); MangaFire 482 has 463 for 232. Group rows by numeric `chapterNumber`; prefer `official`, then newest upload. `hasDuplicateChapters` is a hint.
- `updateChapters` with `{isRead:true, lastPageRead:0}` marked both versions of Overgeared Ch. 0 in one request; `{isRead:true}` alone preserves `lastPageRead`; an unknown id in a batch is skipped without error.
- All M3 read-state probes were restored; Suwayomi library stayed empty.

### 6.3 M4 live validation results (2026-12-20)

- `fetchChapterPages(input:{chapterId})` (no `format`) returns `{ pages, chapter { id pageCount isRead lastPageRead lastReadAt }, syncConflict }`; it resolves `pageCount` (e.g. Overgeared official Ch. 0 → 85 pages; Atsumaru Ch. 1 → 18 pages) and returns the possibly KOSync-updated chapter.
- Page responses: MangaFire = progressive JPEG (e.g. 940×1843); Atsumaru after `serveConversions` = JPEG or WebP, including long-strip slices (800×9271). `RenderImage` decodes both; raw AVIF is still rejected client-side.
- `lastPageRead` is the current 0-based page; after reading to page 2/85 the server stored `lastPageRead: 1`, `isRead: false`; at the last page the reader sends `{isRead: true, lastPageRead: pageCount-1}` and the chapter becomes read. `lastReadAt` updates even when marking unread and is used to pick the newest in-progress chapter for Continue.
- `fetchMangaAndChapters` now also requests `lastReadAt`; `lastReadAt` is a string in JSON and normalizes to epoch seconds.

### 6.4 M5 live validation results (2026-12-20)

- Atsumaru Ch. 1 ("The Former Pastor's Otherworldly Life") caches 18 long strips of 800×14749–15328 WebP; rendered at fit-width (1272 px) with native-row-aligned tiles. Screenshot vs source page: MAE 0.25 at display offset 3000 and 0.86 at page 1 offset 628.
- Fast drags emit pan events then a `swipe` (no `pan_release`); slow drags emit pan then `pan_release`. Both paths update the scroll position, page/offset, and pending read-state queue.
- Exact resume: closing at page 0 offset 3000 shows detail `Continue` (via the local position overlay), and reopening resumes at the same offset. `manga_reader_positions` stores exact offsets for non-favorites too.
- Mode switch: paged page 2/18 → strip 2/18 and back to paged 2/18; LTR swaps tap zones; Fit page fits the tall image inside the screen; HUD Reset clears the per-series override and returns to paged defaults.
- End of chapter: seeded last-page position; reaching the bottom shows `End of chapter` (Next chapter opens Ch. 2) or, with Auto-advance on, opens Ch. 2 directly.

### 6.5 M6 live validation results (2026-12-20)

- Atsumaru “The Former Pastor’s Otherworldly Life” Ch. 9 (125 pages, 800×1500 JPEG slices) downloaded through the child-process queue: progress 5→96% then done; CBZ 15.5 MB, 126 entries (125 stored pages + `ComicInfo.xml`), flat JSON zip comment `{"source_id":"2327480808438768017","manga_id":"190","chapter_id":"5697"}`, stored compression method 0 on every entry, zip integrity OK.
- Ch. 2 (13 pages) and Ch. 1 (18 pages) downloaded concurrently (`MAX_ACTIVE=2`); queue rows showed independent progress and completed paths. Active Ch. 8 was cancelled from the Downloads screen; row removed and no CBZ left behind. Deleting a finished row removed its CBZ, sidecar and returned the empty state.
- Main Library: `<library>/Manga` shows in the Library root with `1 Book`; the CBZ appears as `Chapter 9` with author, series `#9 – The Former Pastor’s Otherworldly Life`, 125 pages and a page-1 cover; tapping opens KOReader’s standard CBZ reader and renders page 1.
- Offline Manga reader with the server URL pointed at an unreachable host and `push_read_state=false`: Manga Sources used the cached source list, the Downloads row opened the queue, and the downloaded chapter opened in strip mode (`Chapter 9`, `1 / 125`) with no network. Scroll offset 900 screenshot vs scaled CBZ page 1 MAE **0.33**; position `page=0 offset=900` and a pending push were saved locally. Paged mode also opened offline (1/125 → page 2/125, position `page=1 offset=0`), and hold → Delete removed the last CBZ + sidecar.
- Multi-chapter offline: Downloads opened Ch. 1 (1/18) offline; HUD `Next` loaded Ch. 2 (1/13) from its CBZ with `Next` disabled at the end and `Prev` enabled.
- Server read state remained `isRead=false`, `lastPageRead=0` for 5697/3667/3674/8153; only `lastReadAt` timestamps changed (fetch/download behavior, as in M4/M5).
- Parent-kill recovery: killing the emulator at 10% of a 125-page download also killed the forked child (no orphan CBZ); the next launch marked the row “interrupted” and cleared temp/status files, after which Ch. 2 downloaded normally with `PR_SET_PDEATHSIG` armed.

### 6.6 M7 live validation results (2026-12-20)

- Manga settings opened from the source-picker gear: all 19 items across 3 pages; push-read-state toggle, preload submenu (Off/1/2/3), cover limit (20/40/80/160 MB), page limit (100/200/400/800 MB), and Clear cover cache confirmation/empty-state all work. Saved config read back `preload_pages=0`, `cover_max_mb=20`, `page_max_mb=100`, `push_read_state=true`.
- Preload: with default 2, opening Overgeared Ch. 0 cached 3 pages; after setting Off in the same session it cached exactly 1 page and the HUD opened `Overgeared · Ch. 0 1 / 85`. Strip prefetch remains separate.
- Per-source preferences: MangaFire (EN) with Status `Finished` and sort `Title` saved `filters_json={"12.2":true}` and `sort={"19":{"index":3,"ascending":false}}`. Closing/reopening and an app restart restored `Filters (1)`, `Title`, the `Finished` chip and `Clear`; Clear saved empty strings and returned to Popular.
- Server read flags for chapter 5005 remained `isRead=false`, `lastPageRead=0`; no new read progress was pushed (only the pre-existing `lastReadAt` timestamp).
- Manga smoke test (mock server, 800×600 offscreen emulator) passes: source picker → Mock Source → browse → Mock Series One detail → chapters → Ch. 4 reader; screenshots match the committed goldens under `spec/goldens/v2026.07/linux-800x600`.

## 7. Tab integration

Defaults change (`config/defaults.lua`):
```lua
show_tabs = { manga = true, continue = false, … }
tab_order = { "books", "authors", "series", "languages", "home", "manga", "favorites" }
manga_action = "online",   -- "online" | "rakuyomi" | "folder"
manga_server = { base_url = "", auth_mode = "none", username = "", language = "en", push_read_state = true },
```

Migration (one-time, `config/manager.lua`): if the stored `tab_order` is **exactly the old default** (`books, authors, series, languages, home, continue, favorites`) and `continue` was never toggled off, swap `continue → manga` and mark `_meta.manga_tab_swap = 1`. Users who customized their navbar keep their layout; the only change they see is the new tab being *available* with the "Online manga" action. Default tab stays `home`.

Disabled state: if `manga_server.base_url` is empty, tapping Manga shows an empty state with "Set up server" → Zen Settings › Manga.

## 8. Screens (Usagi parity)

### 8.1 Source picker (entry)
Grid/list of installed sources with icon, name, language badge, NSFW tag. Header actions: search sources, filter by language (EN/DE/all), favorites shortcut, settings. Last-used source is highlighted and pinned first. Empty state: "No sources — install extensions on your Suwayomi server."

### 8.2 Browse grid (screenshot 1)
- 3-column cover grid, 2-line ellipsised title under each cover (matches screenshot).
- Header row: back, source name (large), source switcher, search, refresh.
- Chip row: **Genres** (opens filter sheet), then active filters as chips (Revenge, Chinese Novels, …), `+` for more; a sort chip ("Aktualisiert" → Updated/Popular/New).
- Populate (Popular) / Latest toggle from `supportsLatest`.
- Infinite scroll: `hasNextPage` → next page on scroll-end; page size 20-ish; skeleton placeholders while loading; explicit "retry" on failure (e-ink: no spinners that repaint constantly — a single status line).
- Long-press a cover: quick actions (add to favorites, open in browser? no — open detail).

### 8.3 Series detail (screenshot 2)
Cover + title + author; alternative titles where the source provides them (Suwayomi has none → hide). Card with rows: Source, Author, Artist, Status, Chapters ("6 chapters (26 m)" from chapter count + last upload), and a favorite button ("Add to favorites" / "In favorites") in the same slot Usagi uses. Description with "More/Less" expander. Genre chips. Bottom action bar: chapter list, "Read"/"Continue" (jumps to first unread or last page), dropdown (start from first chapter, mark all read, refresh chapters).

_M3 delivered:_ cover, author/artist/status/source/chapter count, 7 genres + `+N`, description excerpt with **More** opening a TextViewer, favorite toggle, and `Chapters (N)`.

_M4 delivered:_ adds a **Read / Continue** button in the header info column (first unread vs newest in-progress group; refreshes when returning from chapters or the reader). Mark-all-read and refresh-from-detail remain future polish.

### 8.4 Chapter list
Rows: `Ch. <number>` + name, scanlator, date, read ✓ / in-progress dot, download state (M6). Sort newest/oldest. Tap opens the reader; long-press → mark read/unread, download.

_M3 delivered:_ grouped rows (one per `chapterNumber`, primary = official → newest upload → source order → id), scanlator · date · `N versions`, ✓ / • marker, newest/oldest sort, Refresh, page-based Previous/Next.

_M4 delivered:_ tap opens the reader at the in-progress version of the group (or the primary version from page 0); hold still toggles read/unread for all versions in one batch. No version picker yet.

_M6 delivered:_ each row's meta line shows its download state (`↓`, `Queued`, `Starting…`, `NN%`, `Downloaded`, `Failed`) at the right; tapping that zone queues/retries the version the row would open, or opens Downloads when the row is active/done. The toolbar gains a third `Downloads` button; hold still toggles read/unread. Rows refresh live as the queue progresses.

### 8.5 Reader
- **Paged RTL** (default): fit-width, vertical pan for tall pages, tap zones (left = next in RTL, right = previous, middle = HUD), HUD with chapter/page, chapter jump, brightness? no — keep it minimal.
- **Long strip**: continuous vertical scroll with lazy slicing of tall images, page counter, resume at exact offset.
- End of chapter → next chapter prompt or auto-advance (setting).
- Progress saved per page (debounced), pushed to server; offline queue retried on next connection.
- Preload: next 2 pages (paged) or next slice window (strip); free blitbuffers eagerly.
- Per-series settings: direction (RTL/LTR), fit mode, reading mode.

_M4 delivered:_ paged RTL reader: fit-width pages with vertical panning for tall pages (very tall pages capped at 10 screens; M5 adds slicing), tap zones (left = next in RTL, right = previous, middle = HUD), HUD with series/chapter, `page / count`, Prev/Next chapter and Chapters, resume at the saved page, end-of-chapter Next/Stay prompt (or Close on the last chapter), per-page progress queued and flushed on close, and next-two-page disk prefetch. Long-strip continuous scrolling, the mode/direction settings and per-series overrides arrive with M5.

_M5 delivered:_ long-strip continuous scrolling with native-row-aligned sliced rendering (fit-width, native page LRU + tile pruning, 16 MP native guard), exact display-offset resume stored locally for every chapter and shown as in-progress/Continue even on page 0, end-of-chapter prompt or auto-advance at the bottom, a HUD gear menu for per-series mode/direction/fit/auto-advance with Reset, global defaults in Zen Settings › Manga, and paged/horizontal mode switching that preserves the chapter and page. Fit mode is paged-only; strip is always fit-width.

_Follow-up (2026-12-20):_ paged mode now defaults to **Fit page** (whole page visible; 1400×2100 → 965×1448 on the Kindle), with Fit width still selectable; per-series overrides are unchanged.

### 8.6 Favorites library
Local grid reusing library cover tiles: title, unread count badge, source badge, "continue" marker. Sort: recently read / recently added / title. Reachable from the source picker header.

_M3 delivered:_ 3-column grid (2 rows when they fit, else 1) with cover + title + source label and an empty state, reachable from the source picker's `Favorites` footer button; opens detail and refreshes on return. Unread/continue badges and alternate sorts remain future polish.

_Follow-up (2026-12-20):_ the browse grid now fits **2 rows × 3 columns** on the 1072×1448 Kindle (6 items; cell 294×441, chips 266×399) via `modules/manga/ui/grid_layout.lua`; 800×600 keeps the legacy 1-row layout so its golden is unchanged.

### 8.7 Settings (Zen Settings › Manga)
Server URL, auth mode + user/password (+ "Test connection"), language preference, NSFW visibility, default reading mode/direction, preload count, cover cache size, page cache size, downloads folder (M6), push read state on/off, "clear caches".

_M5 delivered:_ global defaults for reading mode, direction, Fit mode and auto-advance; per-series overrides live in the HUD gear menu.

_M6 delivered:_ `Downloads folder` (empty = `<library>/Manga`; shown when set) and `Clear page cache` (removes cached page extractions, never CBZs). Preload count, cover cache size and a page-cache size limit remain for M7 polish.

_M7 delivered:_ 19 items: `Preload pages (paged)` (Off/1/2/3, default 2), `Cover cache limit` (20/40/80/160 MB, default 40), `Page cache limit` (100/200/400/800 MB, default 200), `Push read state`, and `Clear cover cache` alongside `Clear page cache`. Limits apply and prune immediately when changed; cache hits refresh LRU times; the open chapter and newest cover are never evicted.

### 8.8 Regular Library, Home and Continue integration

_Follow-up (2026-12-20):_ a built-in `modules/manga/book_source.lua` registers with `common/book_sources.lua`, so favorites and in-progress/read series appear as virtual books in the normal **Library › Manga** folder, in **Home's recent/featured row**, and in the **Continue** tab. Series are auto-added with `manga_library.favorite = 0` when read; unfavoriting a read series keeps it in Library/Continue, unfavoriting an unread series deletes it, and the long-press menu offers Open series / Remove from history / Remove from library. Paths are stable ID-based virtual `.cbz` entries (no file on disk); covers reuse the Manga cover cache. The server-side AVIF cover proxy is in [suwayomi-setup.md](suwayomi-setup.md) §3c.

## 9. Data model (`manga.sqlite3`, under the settings dir)

```sql
CREATE TABLE manga_library (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  source_id    TEXT NOT NULL,          -- Suwayomi source id
  manga_id     TEXT NOT NULL,          -- Suwayomi manga id
  title        TEXT NOT NULL,
  author       TEXT, artist TEXT,
  description  TEXT,
  status       TEXT,
  genres       TEXT,                   -- JSON array
  cover_path   TEXT,
  thumbnail_url TEXT,
  added_at     INTEGER NOT NULL,
  last_chapter_id TEXT, last_read_at INTEGER,
  chapters_total INTEGER, chapters_read INTEGER,
  favorite     INTEGER NOT NULL DEFAULT 1, -- 1 = favorite, 0 = read/in-progress only
  UNIQUE(source_id, manga_id)
);
CREATE TABLE manga_progress (
  library_id INTEGER NOT NULL REFERENCES manga_library(id) ON DELETE CASCADE,
  chapter_id TEXT NOT NULL,
  page INTEGER DEFAULT 0,
  page_count INTEGER,
  completed INTEGER DEFAULT 0,
  read_at INTEGER,
  PRIMARY KEY(library_id, chapter_id)
);
CREATE TABLE manga_pending_push (      -- read-state queue, flushed when online
  chapter_id TEXT PRIMARY KEY, is_read INTEGER, page INTEGER, queued_at INTEGER
);
CREATE TABLE manga_reader_positions (  -- exact local resume position (M5)
  chapter_id TEXT PRIMARY KEY, page INTEGER, offset INTEGER,
  page_count INTEGER, at_end INTEGER, read_at INTEGER
);
CREATE TABLE manga_reader_settings (   -- per-series reader overrides (M5)
  source_id TEXT NOT NULL, manga_id TEXT NOT NULL,
  mode TEXT, direction TEXT, fit TEXT, auto_advance INTEGER,
  updated_at INTEGER NOT NULL, PRIMARY KEY(source_id, manga_id)
);
CREATE TABLE manga_downloads (         -- M6
  chapter_id TEXT PRIMARY KEY, library_id INTEGER,
  source_id TEXT, manga_id TEXT, series_title TEXT, chapter_title TEXT,
  chapter_number REAL, scanlator TEXT, author TEXT, language TEXT,
  state TEXT, percent INTEGER, path TEXT, bytes INTEGER, error TEXT,
  page_count INTEGER, created_at INTEGER, updated_at INTEGER, finished_at INTEGER
);
CREATE TABLE manga_sources (           -- cache + last used + saved filters
  source_id TEXT PRIMARY KEY, name TEXT, lang TEXT, icon_url TEXT,
  supports_latest INTEGER, last_used_at INTEGER, filters_json TEXT, sort TEXT
);
```

Suwayomi ids are server-instance ids: if the server DB is reset, ids change. Favorites also store `source_id` + title + `realUrl` so a "re-link" flow can re-resolve them (documented limitation in v1).

## 10. Reading pipeline & offline (M6)

1. `fetchChapterPages` → relative URLs.
2. Download pages sequentially (bounded queue, 2 concurrent) into a temp dir keyed by chapter id.
3. Paged reader renders from temp files; reuse across `next`/`back`.
4. "Download" writes a **CBZ (stored, no compression)** into the manga library folder with a zip comment carrying `{source_id, manga_id, chapter_id}` — the pattern ZenOS already understands for Rakuyomi chapter files ([`rakuyomi.lua`](../../modules/filebrowser/patches/rakuyomi.lua)).
5. Library then shows the CBZ as a normal book → existing progress, stats, and "recent" integration; reader can open it offline through the same custom viewer (with optional "open in KOReader").
6. Eviction: temp pages LRU 200 MB cap; CBZ kept until user deletes; "clear cache" in settings.

_M6 delivered:_ a chapter download runs in a forked child (up to two concurrent via `ffi/util.runInSubProcess`), writing JSON status files the parent polls every 0.4 s; the child arms Linux `PR_SET_PDEATHSIG` so parent exit/crash kills it, and the parent re-reads terminal status after reaping so a progress write cannot race the final `done`. Pages land in md5-keyed `cache/zen-manga-downloads/<hash>/` and are packed into a stored CBZ with `ComicInfo.xml` and the flat-origin zip comment, written `.part` then renamed into `<library>/Manga` (configurable in Manga settings). The `manga_downloads` row carries source/manga/chapter/series/author/page-count metadata so a failed or interrupted job can be retried after a restart; `preventStandby` is held while jobs are active/pending. Finished CBZs appear in the main Library (`<home>/Manga` by default) and open there in KOReader's standard CBZ reader. In the Manga tab, the reader prefers a finished CBZ row whose source/series matches, lazily extracts its entries through `cache/page_source.lua` into the page cache, and falls back to the server when no valid archive exists; downloaded chapters still support strip/paged modes, HUD next/prev among downloaded chapters, local positions and pending read-state pushes. Deleting a download removes the CBZ, its KOReader sidecar/metadata row and the queue row (error rows never delete a remembered path); per-entry extraction is bounded by the existing 12 MB download cap, a 32 MB archive-entry guard and the page cache. Known limits: the CBZ marker matches Rakuyomi's origin format (a Rakuyomi plugin install can cross-wire these books), `<home>/Manga` is nested under the Library root, a server/series mismatch on the same chapter id can leave the old CBZ as an untracked book, and the child-process path has not been run on real Kindle hardware yet.

_M7 delivered:_ download jobs copy pages already present in the page cache into the CBZ temp dir instead of re-downloading them (falling back to a download if the copy fails). Page cache hits refresh mtime, the page cache has a configurable global LRU cap across servers (default 200 MB), and the cover cache has a configurable LRU cap (default 40 MB). The M6 "downloads re-fetch pages" limit is addressed; the queue still does not auto-resume after a restart.

## 11. Kindle Basic 2024 performance plan

- **Memory:** decode pages at screen width; one page buffer + one prefetch buffer max; slice tall strips; cover cache LRU capped (≈40 MB); never hold a full chapter of blitbuffers.
- **Network:** 15 s connect / 30 s total, 12 MB response cap per image; retries with backoff; LAN http by default, https supported with the bundled CA; self-signed certs need an explicit "trust this server" opt-in (warned).
- **E-ink:** partial refresh for page turns, full refresh every N pages (existing `common/ui/refresh`); no spinners — status text on a stable row; grid pages repaint once per page.
- **Blocking calls:** UI shows a status line during GraphQL calls; page downloads run with streaming + progress; CBZ jobs in a subprocess so the UI never freezes for minutes.
- **Startup:** never hit the network on Home/navbar render; source list comes from SQLite cache and refreshes in the background when the Manga tab opens.

_M7 delivered:_ configurable paged preload (Off–3, default 2), cover cache LRU cap (default 40 MB) and global page cache LRU cap (default 200 MB, open chapter kept), download jobs copy cached pages instead of re-fetching, and strip decoding/LRU limits from M5 are unchanged.

## 12. i18n

All new strings through `_()` / `N_()`, then `translation_utils.py` to update `locales/*.po` — German first (device language), English source strings. Existing locale files (de) get the new entries; untranslated keys fall back to English.

_M7 delivered:_ the 212 missing msgids (Manga + 7 pre-existing UI strings) were added to all 24 catalogs in sorted order; `en.po` is filled, `de.po` is translated (0 untranslated), other locales are empty and fall back to English. `test_translation_utils.py` passes and placeholders were checked.

## 13. Testing

1. **Unit (pure Lua, offline):** query building, filter serialization round-trip, response normalization, pagination merge, RTL page order, progress math, CBZ writer (zip structure + comment), DB schema migrations, pending-push queue.
2. **Fixtures:** introspection dump + recorded/handcrafted GraphQL responses in `spec/fixtures/suwayomi/`; a small `mock_suwayomi` HTTP stub (Python, like the existing spec tooling) serving JSON + generated page images, so screens work against a fake server without Suwayomi installed.
3. **Golden screenshots** through `./spec/run smoke` for source picker, browse grid, detail, chapter list, reader HUD.
4. **Manual matrix on device:** Wi-Fi off/on, wrong credentials, server down mid-chapter, 300-page chapter, 20000 px webtoon strip, rotation, 200 MB cache pressure, restart with pending read-state pushes.
5. **CI:** luacheck clean (`./luacheck.sh`), unit suite wired into `spec/run`.

_M7 delivered:_ Manga specs are 167; full Lua suite 3509 passed (only the known `stats_day_start_spec` AUR SQLite ABI red); `test_emulator_manga_smoke.py` runs against `spec/python/mock_suwayomi.py` and feeds five Manga screens into the golden update/compare path (`manga-sources`, `manga-browse`, `manga-detail`, `manga-chapters`, `manga-reader`). The fixture smoke test now expects the Manga defaults (Manga settings page, 800×600 paging, visible-page covers). Linux golden images are committed under `spec/goldens/v2026.07/linux-800x600` from the pinned-runtime `Generate Linux Goldens` workflow.

## 14. Milestones

| # | Deliverable | Acceptance | Est. |
|---|---|---|---|
| M0 | Server setup doc, schema introspection, transport + fixtures + mock server, DB scaffold | `client.lua` can list sources against the mock; unit tests green | 0.5–1 d |
| M1 | Tab defaults + migration, entry screen, source picker, browse grid with covers + pagination | Real server: tap Manga → pick source → 3-col grid loads, covers cached, page 2 loads | 1–2 d |
| M2 | Filters sheet, sort, search | Chips match source filter definitions; multi-select genres applied; search returns results | 1–2 d |
| M3 | Detail screen, chapter list, local favorites + read-state push | Favorite a series → appears in library; marking read updates Suwayomi | 1–2 d |
| M4 | Paged RTL reader, progress, next chapter | Read a chapter end-to-end on device; resume at exact page | 2 d |
| M5 | Long-strip reader + per-series reader settings | 20000 px strip scrolls smoothly at fit-width | 1–2 d |
| M6 | Downloads → CBZ → library, queue UI, offline reading | Downloaded chapter appears as a book in the library and opens offline | 2–3 d |
| M7 | Settings section, DE translations, perf pass, docs, goldens | All above green; `docs/manga.md` written | 1 d |

Ship M1–M4 as a usable preview ("read online, favorite locally"); M5–M6 complete the parity story.

_Delivered 2026-12-20:_ M1–M6 are complete on `manga-tab` (see §6.1–§6.5 and the delivery notes under §8/§10). M7 (settings polish, DE translations, perf pass, docs, goldens) is next.

_Delivered 2026-12-20:_ M7 is complete on `manga-tab` (see §6.6 and the M7 notes under §4/§8/§10/§12): settings/cache limits, per-source preferences, download page-cache reuse, DE translations, `docs/manga.md`, and Manga smoke/golden capture. The Linux golden PNGs are committed; the Kindle was updated to the M5–M7 build on 2026-12-20, with real-hardware validation for M5–M7 still open.

## 15. Risks & mitigations

| Risk | Mitigation |
|---|---|
| Suwayomi GraphQL changes between versions | Pin a tested version in docs; introspection fixture test fails loudly on drift |
| Kindle TLS/self-signed certs, old CA bundle | Bundled CA + explicit per-server trust toggle; default to LAN http |
| Extension fails / Cloudflare blocks server-side | Surface the source error verbatim; never retry-loop; per-source health check on the picker |
| **AVIF pages (Atsumaru)** cannot be decoded by KOReader | Detect `image/avif`; either add a small AVIF→JPEG conversion service for Suwayomi's `downloadConversions` HTTP post-process, or mark those sources unsupported in v1 and prefer JPEG sources |
| Huge webtoon images exhaust RAM and crash KOReader | Slice rendering, width cap, LRU, hard byte caps, fuzz test with oversized fixtures |
| Server DB reset invalidates stored ids | Store title/url for re-link flow; document limitation |
| Basic-auth header needed on image URLs | Same auth header on page/cover GETs; unit test with auth-enabled mock |
| Blocks in UI thread during long chapters | Streaming with progress, subprocess for CBZ, cancellation |
| Changing navbar defaults annoys existing users | Migrate only untouched layouts; setting to restore Continue; document in changelog |
| Upstream review of a big feature | Isolate in `modules/manga/`, keep patches to navbar/defaults/settings minimal |

## 16. Open items (defaults assumed unless you say otherwise)

1. **Server host** — any always-on LAN box; plan assumes `http://<lan-ip>:4567`. Say if it'll be https/Tailscale so I test that path more.
2. **Auth for v1** — `none` + `basic_auth` only; `simple_login` (JWT) deferred.
3. **Download milestone** — M6 after the reader, as listed.
4. **Favorites independence** — ZenOS favorites do not appear in Suwayomi's library; only read state is pushed. Say if you want the mirror too.
5. **NSFW sources** — hidden by default, toggle in settings.
6. **AVIF sources (Atsumaru)** — decision needed: add a converter service, or ship v1 with JPEG sources only (MangaFire/Comick) and list AVIF sources as unsupported.
7. **Cloudflare Browser Integrity Check** — add a Configuration Rule for `suwayomi.<domain>` turning BIC off, so a non-browser TLS client (KOReader) is not served `error code: 1010`.

## 17. What I need to start

Nothing blocking. I can begin M0 immediately (fixtures + client + mock server) and M1–M2 while you set up Suwayomi; once you send the URL, M3/M4 get validated against the real thing instead of fixtures.
