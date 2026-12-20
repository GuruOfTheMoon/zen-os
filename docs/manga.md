---
title: Manga
category: Manga
summary: Browse, read and download manga from your own Suwayomi server
settingsPath: Zen Settings > Manga
order: 52
---

<!-- Documentation current through ZenOS v4.4.1. -->

The built-in **Manga** tab turns ZenOS into a client for your own
[Suwayomi-Server](https://github.com/Suwayomi/Suwayomi-Server). Browse the
sources and extensions you installed on that server, read paged or as a long
strip, keep a local favorites library, and download chapters as CBZ books that
open in the normal Library — online or offline. Series you read online also
appear automatically in the normal **Library** (under **Manga**), in **Home's
recent row**, and in **Continue**, so you can pick them up without opening the
Manga tab first.

ZenOS does not host, bundle, or vouch for any manga source. Suwayomi runs the
Mihon/Keiyoushi extensions on your server; you choose what to install there.

## Before you start

You need a running Suwayomi server with at least one source installed:

- Suwayomi-Server **v2.4.x** is the tested version.
- Install the **Keiyoushi** extension repository, then the sources you want
  (for example Atsumaru, MangaFire, or Comick).
- The server can be reached over your LAN (plain `http://`) or HTTPS. Keep it
  LAN-only or behind a private tunnel; it is not meant to be exposed publicly.
- The server's basic-auth mode is supported. Usernames, passwords, and source
  settings stay on the server; ZenOS stores the optional password locally in a
  private file and never logs it.

If you have not set up a server yet, the repository's
[Suwayomi setup guide](plans/suwayomi-setup.md) and
[`deploy/suwayomi-bootstrap.sh`](https://github.com/xZenLabs/zen-os/blob/dev/deploy/suwayomi-bootstrap.sh)
walk through a Docker + Cloudflare Tunnel installation.

## Connect ZenOS

Open **Manga** from the navbar once. If no server is configured yet, choose
**Set up server**, or open **Zen Settings > Manga** directly.

1. **Server URL** — e.g. `https://suwayomi.example.com` or
   `http://192.168.1.20:4567`.
2. **Username** and **Password** — only needed when the server uses
   **Authentication: Basic auth**.
3. **Server language** — `English`, `German`, or `All languages`. This filters
   which sources are listed, not which chapters a source can fetch.
4. **Show NSFW sources** — hides sources the server marks as NSFW.
5. Tap **Test connection**. A success message shows the server version.

New installations already have the Manga tab enabled (it replaces the old
Continue tab). If you customized your navbar, add **Manga** and set its action
to **Open Online Manga** under **Zen Settings > Interface > Navbar > Tabs**.

## Sources, browsing, and search

Tapping **Manga** opens **Manga Sources**. The most recently opened source is
pinned first. The footer has **Favorites** and **Refresh**; **Downloads** is the
first row and stays reachable even when the server list is offline-cached.

Open a source to get its cover grid:

- **Search** opens the keyboard and searches the source. The query appears in
  the title and as a chip; **Clear** removes it.
- **Filters** opens the source's own filter sheet — genres, tags, status,
  content rating, text fields, and so on. Nested tree filters such as Atsumaru
  tags are supported. Edits apply when the sheet closes.
- **Sort** uses the source's sort options (with a **Reverse order** toggle when
  the source supports it).
- **Mode: Popular / Latest** switches the default feed for sources that
  support latest updates.

Filters and sort are remembered **per source**: leave the grid and come back
later, and the same filters and sort are restored. Search text and the
Popular/Latest choice are session-only. **Clear** resets the query, filters, and
sort for that source.

## Series and chapters

Tap a cover to open **Series details**. You can favorite the series, open the
chapter list, read from the first unread chapter (the button changes to
**Continue** once you have progress), and expand the description with **More**.

The chapter list groups versions of the same chapter number into one row:

- Tap a row to read the primary version; hold it to mark the whole group read
  or unread.
- Meta shows the scanlator, upload date, and `N versions` when applicable.
- **Sort: Newest / Oldest**, **Refresh**, and **Downloads** are in the toolbar.
- A download indicator on the right of a row shows `↓`, `Queued`,
  `Starting…`, `NN%`, `Downloaded`, or `Failed`. Tap it to queue/retry that
  chapter or open Downloads; tap elsewhere on the row to read.

Favorite state and read progress are kept locally. When **Push read state** is
on, changes are batched and sent to the server so Suwayomi's web UI stays in
sync; offline changes queue and are pushed the next time a chapter list or
reader closes online.

## Reading

The reader opens at your saved position, including exact long-strip offsets.

- **Paged**: fit width with vertical panning for tall pages, or **Fit page** to
  see a whole page. **Fit page** is the default so the whole page is visible on
  6" screens; choose **Fit width** if you prefer edge-to-edge pages and
  vertical panning for tall ones. With **Right to left**, tap the left side for
  the next page; with **Left to right**, the right side. The middle toggles
  the HUD; hardware Back closes.
- **Long strip**: drag/scroll vertically, fit width, with lazy sliced
  rendering. Tap the left or right side to move one screen; the middle toggles
  the HUD.
- The HUD shows the series/chapter, page counter, **Prev** / **Chapters** /
  **Next**, and a gear for per-series settings.
- At the end of a chapter, choose **Next chapter** or **Stay** (or **Close** on
  the last chapter). **Auto-advance chapters** skips the prompt.
- The gear menu changes the reading mode, direction, fit mode, auto-advance,
  and **Reset series settings** for the current series only. Global defaults
  live in **Zen Settings > Manga**.

Both downloaded CBZ chapters and online chapters use the same reader. When a
chapter has a finished CBZ whose source/series matches the current server, the
reader opens from the archive and works without a network connection.

## Downloads and offline reading

Tap the download indicator beside a chapter (or use the chapter list's
**Downloads** button) to queue it.

- Up to two chapters download at once; the rest wait in the queue. Progress is
  updated live on the chapter row and in **Downloads**.
- Pages download in a child process so the UI stays responsive. Each chapter is
  packed as a stored (uncompressed) **CBZ** with `ComicInfo.xml` and saved to
  your **Downloads folder** — `<library>/Manga` by default.
- Series you read online (favorites and in-progress series, even without
  downloading) are listed as virtual books in the same **Library › Manga**
  folder. They use the series cover, author, genres and reading progress; tap
  one to open its Manga details and **Continue**. The series also appears in
  Home's recent row and the **Continue** tab while it is the newest thing you
  read.
- Finished CBZs appear in the normal **Library** under the Manga folder and can
  be read there with KOReader's standard CBZ reader. In the Manga tab,
  **Downloads** lists queued, active, failed, and finished chapters; tap a
  finished row to read it offline, hold to cancel/delete.
- Deleting a finished download removes the CBZ from the library folder and the
  queue row. Failed rows can be removed or retried without touching a CBZ that
  was not created by that row.
- If the app is closed mid-download, the child process stops. The next launch
  marks the row **interrupted**; tap it to retry. The queue does not resume by
  itself. **File missing — re-downloading…** appears if a CBZ was moved or
  deleted outside ZenOS.

The CBZ zip comment uses the same origin marker as Rakuyomi chapter files, so
`rakuyomi.lua` can classify them as chapters. If a Rakuyomi plugin is installed
on the same device, those files can also appear in Rakuyomi; this is a known
interaction, not a separate library sync.

## Settings reference

| Setting | What it does |
|---|---|
| Server URL, Username, Password, Authentication | Connection and basic-auth credentials. **Test connection** checks the server and shows its version. |
| Server language | Filters the source picker by language. |
| Show NSFW sources | Hides or shows sources marked NSFW. |
| Push read state | Sends read/unread and page progress to Suwayomi when online; queued changes remain local while off. |
| Reading mode, direction, Fit mode, Auto-advance chapters | Global reader defaults for series without their own override. Fit mode defaults to **Fit page**; **Fit width** keeps vertical panning for tall pages. |
| Preload pages (paged) | How many upcoming pages the paged reader preloads after a page turn: **Off**, **1**, **2** (default), or **3**. Long-strip prefetch is independent. |
| Cover cache limit | Maximum on-disk cover cache size: **20**, **40** (default), **80**, or **160 MB**. Least-recently-used covers are evicted; the newest cover is kept. |
| Page cache limit | Maximum on-disk page cache size across all servers: **100**, **200** (default), **400**, or **800 MB**. The chapter being read and the newest data are kept. |
| Downloads folder | Where CBZ files are saved. Leave empty for `<library>/Manga`. A relative path is resolved under the library; an absolute path is used as-is. |
| Clear page cache | Removes extracted/cached page images. It does not delete downloaded CBZ files. |
| Clear cover cache | Removes cached covers. Covers are fetched again the next time a grid is shown. |

Changing a cache limit applies immediately and prunes the cache to the new
size. The defaults keep the page cache around 200 MB and the cover cache around
40 MB, which leaves room for the reader's image buffers on a 6" e-ink device.

## Troubleshooting

**No sources — install extensions on your Suwayomi server.** The server
returned an empty source list. Install at least one source in Suwayomi's web UI,
then tap **Refresh** (or reopen Manga).

**No sources match the current language/NSFW filters.** Open **Manga settings**
and try **All languages** or enable **Show NSFW sources**.

**Authentication failed.** Check the username/password and the **Authentication**
mode in Manga settings and on the server. Image requests need the same
credentials; a server that returns 404 for images usually means the password is
wrong.

**This source needs Cloudflare bypass…** Some sources (for example Comick
search) need FlareSolverr configured on the Suwayomi server. ZenOS shows the
server's hint instead of retrying forever.

**This series is no longer available / no pages found.** The source or chapter
was removed or moved on the server. Refresh the chapters or pick another
version.

**This image format is not supported by KOReader.** Raw AVIF pages cannot be
decoded by KOReader. Suwayomi normally converts pages to JPEG/WebP; if a source
still sends AVIF, install the server's image conversion/serve conversions
setting or use a JPEG source. Atsumaru covers are AVIF; the server's cover
proxy (installed by re-running `deploy/suwayomi-bootstrap.sh`, see
[Suwayomi setup §3c](plans/suwayomi-setup.md)) converts thumbnail requests to
`image/jpeg`. If covers still show placeholders after the proxy is deployed,
restart KOReader (failed AVIF cover attempts cool down for 30 minutes) or use
**Clear cover cache** in Manga settings. Chapter pages from Atsumaru already
work because Suwayomi's page converter handles them.

**A download stays at "Starting…" or is marked interrupted.** Check that the
device has free space and that the server is reachable. Tap the row to retry.
The queue does not resume after an app restart.

**A downloaded book is missing from the Library.** Open **Downloads** — rows
whose CBZ was moved or deleted are marked **The downloaded file is missing.**
and offer a retry. If you changed **Downloads folder**, earlier downloads are
not moved automatically.

**Suwayomi server was reset.** Suwayomi ids are per server instance. Favorites
and downloads remember the old ids and cannot resolve after a reset; remove
them and add the series again. Read-state pushes queued for old ids will be
dropped when the server rejects them.

**Reading on a different server.** CBZs are matched by source and series id,
so chapters from another server are never served by mistake. A CBZ left from
the old server remains as an untracked book in the library until you delete it.

## Known limits

- Page-based browse pagination, not infinite scroll.
- No version picker: a grouped chapter row uses the primary version (official
  first, then newest upload), and marking a row marks all its versions.
- No extension management in ZenOS; install sources in Suwayomi's web UI.
- No Suwayomi library mirror: favorites and downloads live in ZenOS, while
  only read state is pushed to the server.
- Online series in the regular Library are virtual entries (no file on disk)
  and live under the Manga downloads folder. Changing that folder changes their
  paths. Unfavoriting a read series keeps it in the Library/Continue;
  long-press → **Remove from library** removes the entry and its Manga reading
  progress.
- Atsumaru (AVIF) covers need the server cover proxy from
  `deploy/suwayomi-bootstrap.sh`; without it they fall back to placeholders.
- No background retry for pending read-state pushes or interrupted downloads.
- Long-strip rendering assumes portrait orientation; rotation recalculates
  tiles on reopen. Very tall WebP images over 16383 px cannot be decoded.
- Download jobs are tested on Linux; real Kindle hardware validation for the
  download child process is still on the list.
