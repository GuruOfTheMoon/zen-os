-- modules/manga/book_source.lua
-- The Manga tab as a ZenOS book source (see common/book_sources.lua).
--
-- A series that is read online gets a stable virtual path under the configured
-- Manga downloads folder, `<source_id>-<manga_id>.cbz` (ids percent-encoded so
-- the file name is safe and reversible). Nothing is written at that path: the
-- path is the book's identity for the regular Library, Home recent/Continue,
-- history, collections and KOReader's metadata, exactly like a file's path.
-- Manga rows live in manga_library: explicit favorites (favorite = 1) and
-- series being read (favorite = 0, last_read_at set).
--
-- Kept free of top-level requires and side effects: common/book_sources.lua
-- loads its built-in sources from any view (and unit tests), so loading this
-- module must never touch the database, the filesystem or the network.

local M = {}

-- Listed in the Library tab and folder covers/counts like files (see
-- common/book_sources.lua).
M.library = true

local COVER_CONCURRENCY = 2
local COVER_RETRY_S = 300
local COVER_UNSUPPORTED_RETRY_S = 1800
local COVER_CACHE_DIR_NAME = "zen-manga-covers"

-- Lazy module lookup: respects specs replacing a module before the call.
local function require_module(name)
    local ok, module = pcall(require, name)
    if ok and type(module) == "table" then return module end
end

local function _(text)
    local ok, gettext = pcall(require, "gettext")
    if ok and type(gettext) == "function" then
        local ok_text, output = pcall(gettext, text)
        if ok_text and type(output) == "string" then return output end
    end
    return text
end

local function mono_now()
    local zen_logger = require_module("common/zen_logger")
    if zen_logger and type(zen_logger.now) == "function" then
        local ok, value = pcall(zen_logger.now)
        if ok and type(value) == "number" then return value end
    end
    return os.time()
end

local function trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
end

local function as_id(value)
    if type(value) == "string" then
        if value == "" then return nil end
        return value
    end
    if type(value) == "number" then return tostring(value) end
    return nil
end

local function normalize_dir(path)
    if type(path) ~= "string" then return nil end
    local normalized = path:match("^%s*(.-)%s*$"):gsub("/+$", "")
    if normalized == "" then
        if path:match("^%s*/+%s*$") then return "/" end
        return nil
    end
    return normalized
end

local function get_config()
    local plugin = rawget(_G, "__ZEN_UI_PLUGIN")
    if type(plugin) == "table" and type(plugin.config) == "table" then
        return plugin.config
    end
    local manager = require_module("config/manager")
    if manager and type(manager.get) == "function" then
        local ok, config = pcall(manager.get)
        if ok and type(config) == "table" then return config end
    end
end

local function server_config()
    local config = get_config()
    local manga = type(config) == "table" and config.manga or nil
    local server = type(manga) == "table" and manga.server or nil
    return type(server) == "table" and server or {}
end

-- The configured Manga downloads folder (default <library>/Manga), normalized
-- without a trailing slash. nil, err when no library folder is available.
function M.download_dir()
    local paths = require_module("modules/manga/downloads/paths")
    if not paths or type(paths.download_dir) ~= "function" then
        return nil, "manga downloads folder unavailable"
    end
    local ok, directory, err = pcall(paths.download_dir, get_config())
    if not ok then return nil, tostring(directory) end
    local normalized = normalize_dir(directory)
    if not normalized then return nil, tostring(err or "manga downloads folder unavailable") end
    return normalized
end

-- Ids are percent-encoded except [A-Za-z0-9_], so "-" only ever separates the
-- two ids and the extension is unambiguous. Typical numeric ids stay readable.
local function encode_id(value)
    return (tostring(value):gsub("[^%w_]", function(character)
        return string.format("%%%02X", string.byte(character))
    end))
end

local function decode_id(value)
    if type(value) ~= "string" or value == "" then return nil end
    local normalized = value:gsub("%%(%x%x)", function(hex)
        return "%" .. hex:upper()
    end)
    local decoded = normalized:gsub("%%(%x%x)", function(hex)
        return string.char(tonumber(hex, 16))
    end)
    -- Re-encoding validates every escape and rejects stray "%" sequences.
    if encode_id(decoded) ~= normalized then return nil end
    if decoded == "" then return nil end
    return decoded
end

local function decode_filename(name)
    if type(name) ~= "string" then return nil end
    local first, second = name:match("^([%w_%%]+)-([%w_%%]+)%.[cC][bB][zZ]$")
    if not first then return nil end
    local source_id = decode_id(first)
    local manga_id = decode_id(second)
    if not source_id or not manga_id then return nil end
    return source_id, manga_id
end

local function join_path(directory, name)
    if directory == "/" then return "/" .. name end
    return directory .. "/" .. name
end

local function file_name(source_id, manga_id)
    return encode_id(source_id) .. "-" .. encode_id(manga_id) .. ".cbz"
end

-- Stable virtual book path for a series, or nil when the folder is unknown.
function M.path_for(source_id, manga_id)
    local sid = as_id(source_id)
    local mid = as_id(manga_id)
    if not sid or not mid then return nil end
    local directory = M.download_dir()
    if not directory then return nil end
    return join_path(directory, file_name(sid, mid))
end

local function same_dir(first, second)
    first = normalize_dir(first)
    second = normalize_dir(second)
    if not first or not second then return false end
    if first == second then return true end
    local ffi_util = require_module("ffi/util")
    if ffi_util and type(ffi_util.realpath) == "function" then
        local ok_a, real_a = pcall(ffi_util.realpath, first)
        local ok_b, real_b = pcall(ffi_util.realpath, second)
        if ok_a and ok_b and real_a and real_b then
            return normalize_dir(real_a) == normalize_dir(real_b)
        end
    end
    return false
end

-- Parses a path owned by this source into source_id, manga_id, canonical path.
-- The file name is checked first so ordinary library books (other extensions,
-- readable downloaded CBZ names) never read the config or the database.
local function parse_path(path)
    if type(path) ~= "string" or path == "" then return nil end
    local folder, name = path:match("^(.*)/([^/]+)$")
    if not folder or not name then return nil end
    local source_id, manga_id = decode_filename(name)
    if not source_id or not manga_id then return nil end
    local directory = M.download_dir()
    if not directory then return nil end
    if folder == "" then folder = "/" end
    if not same_dir(folder, directory) then return nil end
    return source_id, manga_id, join_path(directory, name)
end

local function at_or_above(folder, directory)
    if folder == directory then return true end
    if folder == "/" then return directory:sub(1, 1) == "/" end
    return directory:sub(1, #folder + 1) == folder .. "/"
end

local function database_exists()
    local db = require_module("modules/manga/store/db")
    if not db or type(db.path) ~= "function" then return false end
    local ok, path = pcall(db.path)
    if not ok or type(path) ~= "string" or path == "" then return false end
    local lfs = require_module("libs/libkoreader-lfs")
    return lfs ~= nil and lfs.attributes(path, "mode") == "file"
end

local function get_row(source_id, manga_id)
    if not database_exists() then return nil end
    local Library = require_module("modules/manga/store/library")
    if not Library or type(Library.get_by_manga) ~= "function" then return nil end
    local ok, row = pcall(Library.get_by_manga, source_id, manga_id)
    if ok and type(row) == "table" then return row end
end

-- Every row the regular library shows: favorites plus series being read.
local function visible_rows()
    if not database_exists() then return {} end
    local Library = require_module("modules/manga/store/library")
    if not Library or type(Library.list_all) ~= "function" then return {} end
    local ok, rows = pcall(Library.list_all)
    if ok and type(rows) == "table" then return rows end
    return {}
end

local function ensure_dir(directory)
    if not directory then return false end
    local paths = require_module("modules/manga/downloads/paths")
    if not paths or type(paths.ensure_dir) ~= "function" then return false end
    local ok, created = pcall(paths.ensure_dir, directory)
    return ok and created == true
end

local function join_genres(genres)
    if type(genres) ~= "table" then return nil end
    local list = {}
    for _i, value in ipairs(genres) do
        if type(value) == "string" and value ~= "" then
            list[#list + 1] = value
        elseif type(value) == "number" then
            list[#list + 1] = tostring(value)
        end
    end
    if #list == 0 then return nil end
    return table.concat(list, "\n")
end

local function row_authors(row)
    local author = trim(row.author)
    if author ~= "" then return author end
    local artist = trim(row.artist)
    if artist ~= "" then return artist end
    return nil
end

local function row_info(row)
    return {
        title = row.title,
        authors = row_authors(row),
        keywords = join_genres(row.genres),
        description = row.description,
    }
end

local function row_times(row)
    local added = tonumber(row.added_at) or 0
    local last_read = tonumber(row.last_read_at) or 0
    local modified = added > 0 and added or last_read
    return modified, last_read > 0 and last_read or modified
end

-- ---- covers ---------------------------------------------------------------

local cover_jobs = {}    -- path -> job (queued or waiting for its tick)
local cover_order = {}   -- jobs in FIFO order
local queued_urls = {}   -- failure key -> true while a job for that URL waits
local cover_failed = {}  -- failure key -> { retry_at, kind }
local cover_processing = false
local cover_tick_scheduled = false

local function failure_key(server, url)
    return tostring(type(server) == "table" and server.base_url or "") .. "\0"
        .. tostring(url or "")
end

local function notify_cover_fetched(path)
    local BookSources = require_module("common/book_sources")
    if BookSources and type(BookSources.changed) == "function" then
        pcall(BookSources.changed, { path })
    end
end

local process_cover_queue

local function schedule_tick()
    if cover_tick_scheduled then return end
    local ui_manager = require_module("ui/uimanager")
    if not (ui_manager and type(ui_manager.scheduleIn) == "function") then return end
    cover_tick_scheduled = true
    local function tick()
        cover_tick_scheduled = false
        local ok, err = pcall(process_cover_queue)
        if not ok then
            cover_processing = false
            cover_tick_scheduled = false
            local zen_logger = require_module("common/zen_logger")
            if zen_logger and type(zen_logger.new) == "function" then
                local ok_logger, logger = pcall(zen_logger.new, "manga_book_source")
                if ok_logger and type(logger) == "table"
                        and type(logger.dbg) == "function" then
                    pcall(logger.dbg, "cover tick failed:", tostring(err))
                end
            end
        end
    end
    if not pcall(ui_manager.scheduleIn, ui_manager, 0.05, tick) then
        cover_tick_scheduled = false
    end
end

process_cover_queue = function()
    if cover_processing then return end
    cover_processing = true
    local processed = 0
    while #cover_order > 0 and processed < COVER_CONCURRENCY do
        local job = table.remove(cover_order, 1)
        queued_urls[job.key] = nil
        if cover_jobs[job.path] == job then
            cover_jobs[job.path] = nil
            local now = mono_now()
            local failed = cover_failed[job.key]
            if not (failed and now < (failed.retry_at or 0)) then
                local Covers = require_module("modules/manga/cache/covers")
                local Client = require_module("modules/manga/api/client")
                local fetched, err
                if Covers and type(Covers.get) == "function"
                        and Client and type(Client.new) == "function" then
                    local result = table.pack(pcall(function()
                        local client = Client.new(job.server)
                        return Covers.get(client, job.server, job.url)
                    end))
                    if result[1] and type(result[2]) == "string" and result[2] ~= "" then
                        fetched = result[2]
                    elseif result[1] then
                        err = result[3] or { kind = "malformed" }
                    else
                        err = { kind = "network", message = tostring(result[2]) }
                    end
                else
                    err = { kind = "unavailable" }
                end
                if fetched then
                    cover_failed[job.key] = nil
                    notify_cover_fetched(job.path)
                else
                    local kind = type(err) == "table" and err.kind or nil
                    local retry = COVER_RETRY_S
                    if kind == "unsupported" then retry = COVER_UNSUPPORTED_RETRY_S end
                    cover_failed[job.key] = { retry_at = now + retry, kind = kind }
                end
            end
            processed = processed + 1
        end
    end
    cover_processing = false
    if #cover_order > 0 then schedule_tick() end
end

-- Queues one cover fetch per path/URL. Failed URLs are skipped until their
-- cooldown passes (longer for formats KOReader cannot decode, e.g. AVIF).
local function enqueue_cover(path, url, server)
    if type(path) ~= "string" or path == "" then return end
    url = trim(url)
    if url == "" then return end
    if cover_jobs[path] then return end
    local key = failure_key(server, url)
    if queued_urls[key] then return end
    local failed = cover_failed[key]
    if failed and mono_now() < (failed.retry_at or 0) then return end
    local Covers = require_module("modules/manga/cache/covers")
    local Client = require_module("modules/manga/api/client")
    if not (Covers and type(Covers.get) == "function"
            and Client and type(Client.new) == "function") then
        return
    end
    local job = { path = path, url = url, server = server, key = key }
    cover_jobs[path] = job
    queued_urls[key] = true
    cover_order[#cover_order + 1] = job
    schedule_tick()
end

local function cover_path_for(row, server)
    if type(row.cover_path) == "string" and row.cover_path ~= "" then
        local lfs = require_module("libs/libkoreader-lfs")
        if lfs and lfs.attributes(row.cover_path, "mode") == "file" then
            return row.cover_path
        end
    end
    local url = trim(row.thumbnail_url)
    if url == "" then return nil end
    local Covers = require_module("modules/manga/cache/covers")
    if not Covers or type(Covers.cached_path) ~= "function" then return nil end
    local ok, path = pcall(Covers.cached_path, server, url)
    if ok and type(path) == "string" and path ~= "" then return path end
end

local function covers_state()
    local DataStorage = require_module("datastorage")
    if not DataStorage or type(DataStorage.getDataDir) ~= "function" then return "?" end
    local ok_dir, data_dir = pcall(function() return DataStorage:getDataDir() end)
    if not ok_dir or type(data_dir) ~= "string" or data_dir == "" then return "?" end
    local lfs = require_module("libs/libkoreader-lfs")
    if not lfs then return "?" end
    local attr = lfs.attributes(data_dir .. "/cache/" .. COVER_CACHE_DIR_NAME, "modification")
    return tostring(attr or "none")
end

local function signature_hash(payload)
    local sha2 = require_module("ffi/sha2")
    if sha2 and type(sha2.md5) == "function" then
        local ok, digest = pcall(sha2.md5, payload)
        if ok and type(digest) == "string" then return digest end
    end
    local hash = 5381
    for index = 1, #payload do
        hash = (hash * 33 + payload:byte(index)) % 2147483647
    end
    return tostring(#payload) .. ":" .. tostring(hash)
end

local function rows_signature(rows)
    local parts = {}
    for _i, row in ipairs(rows) do
        parts[#parts + 1] = table.concat({
            tostring(row.id or ""),
            tostring(row.source_id or ""),
            tostring(row.manga_id or ""),
            tostring(row.title or ""),
            tostring(row.author or ""),
            tostring(row.artist or ""),
            tostring(row.description or ""),
            tostring(row.status or ""),
            tostring(row.cover_path or ""),
            tostring(row.thumbnail_url or ""),
            tostring(row.added_at or ""),
            tostring(row.last_read_at or ""),
            tostring(row.chapters_total or ""),
            tostring(row.chapters_read or ""),
            row.favorite == true and "1" or "0",
            type(row.genres) == "table" and table.concat(row.genres, ",") or "",
        }, "\0")
    end
    return signature_hash(#rows .. "\30" .. table.concat(parts, "\30"))
end

-- ---- book source interface -------------------------------------------------

function M.books()
    local rows = visible_rows()
    if #rows == 0 then return {} end
    local directory = M.download_dir()
    if not directory then return {} end
    ensure_dir(directory)
    local books = {}
    for _i, row in ipairs(rows) do
        local source_id = as_id(row.source_id)
        local manga_id = as_id(row.manga_id)
        if source_id and manga_id then
            local modified, access = row_times(row)
            books[#books + 1] = {
                file = join_path(directory, file_name(source_id, manga_id)),
                info = row_info(row),
                attr = {
                    size = 0,
                    modification = modified,
                    access = access,
                    change = modified,
                },
            }
        end
    end
    return books
end

function M.owns(path)
    local source_id, manga_id = parse_path(path)
    if not source_id then return false end
    return get_row(source_id, manga_id) ~= nil
end

function M.listingKey(folder)
    if type(folder) ~= "string" then return nil end
    local directory = M.download_dir()
    if not directory then return nil end
    local normalized = normalize_dir(folder)
    if not normalized or not at_or_above(normalized, directory) then return nil end
    local rows = visible_rows()
    if #rows == 0 then return nil end
    -- The folder must exist before the browser lists its parent: the book
    -- source is first asked for a listing key during that scan.
    ensure_dir(directory)
    return rows_signature(rows) .. "\31" .. covers_state()
end

function M.bookInfo(path, get_cover)
    local source_id, manga_id, full_path = parse_path(path)
    if not source_id then return nil end
    local row = get_row(source_id, manga_id)
    if not row then return nil end
    local server = server_config()
    local directory, filename = full_path:match("^(.*)/([^/]+)$")
    local info = row_info(row)
    info.directory = directory
    info.filename = filename
    info.filesize = 0
    local modified = row_times(row)
    info.filemtime = modified
    info.in_progress = 0
    info.has_meta = "Y"
    -- Truthy so CoverBrowser never runs background extraction for a path
    -- that has no file on disk; our own cover fetch fills it in.
    info.cover_fetched = "Y"
    local cover_path = cover_path_for(row, server)
    if cover_path then
        info.has_cover = "Y"
        if get_cover then
            local RenderImage = require_module("ui/renderimage")
            local cover
            if RenderImage and type(RenderImage.renderImageFile) == "function" then
                local ok_cover, rendered = pcall(RenderImage.renderImageFile,
                    RenderImage, cover_path, false)
                if ok_cover and rendered then cover = rendered end
            end
            local ok_dims, width = pcall(function() return cover and cover:getWidth() end)
            local ok_h, height = pcall(function() return cover and cover:getHeight() end)
            width = ok_dims and tonumber(width) or 0
            height = ok_h and tonumber(height) or 0
            if cover and width > 0 and height > 0 then
                info.cover_bb = cover
                info.cover_w = width
                info.cover_h = height
                info.cover_sizetag = tostring(width) .. "x" .. tostring(height)
            else
                if cover and type(cover.free) == "function" then
                    pcall(cover.free, cover)
                end
                info.has_cover = nil
            end
        end
    else
        local url = trim(row.thumbnail_url)
        if url ~= "" and trim(server.base_url) ~= "" then
            enqueue_cover(full_path, url, server)
        end
    end
    return info
end

function M.history()
    local directory = M.download_dir()
    if not directory then return {} end
    local out = {}
    for _i, row in ipairs(visible_rows()) do
        local time = tonumber(row.last_read_at)
        local source_id = as_id(row.source_id)
        local manga_id = as_id(row.manga_id)
        if time and time > 0 and source_id and manga_id then
            out[#out + 1] = {
                file = join_path(directory, file_name(source_id, manga_id)),
                time = time,
            }
        end
    end
    table.sort(out, function(first, second)
        if first.time ~= second.time then return first.time > second.time end
        return first.file < second.file
    end)
    return out
end

function M.status(path)
    local source_id, manga_id = parse_path(path)
    if not source_id then return nil end
    local row = get_row(source_id, manga_id)
    if not row then return nil end
    local Progress = require_module("modules/manga/store/progress")
    local summary
    if Progress and type(Progress.summary) == "function" then
        local ok, value = pcall(Progress.summary, row.id)
        if ok and type(value) == "table" then summary = value end
    end
    local latest = summary and summary.latest or nil
    local last_read_at = tonumber(row.last_read_at)
        or (latest and tonumber(latest.read_at)) or 0
    if not latest and last_read_at <= 0 then return nil end
    if not latest then return { status = "reading" } end
    local total = tonumber(row.chapters_total) or 0
    local completed = latest.completed == true
    local page_count = tonumber(latest.page_count) or 0
    local page = tonumber(latest.page) or 0
    local chapter_fraction = 0
    if page_count > 0 then
        chapter_fraction = math.max(0, math.min(1, page / page_count))
    elseif completed then
        chapter_fraction = 1
    end
    local percent
    if total > 0 then
        local read_chapters = tonumber(summary and summary.chapters_read) or 0
        if read_chapters < 0 then read_chapters = 0 end
        if completed then
            percent = read_chapters / total
        else
            percent = (read_chapters + chapter_fraction) / total
        end
    else
        percent = completed and math.max(chapter_fraction, 0.99) or chapter_fraction
    end
    percent = math.max(0, math.min(0.99, percent))
    -- A series read online is never claimed complete here: new chapters may
    -- exist, and a chapter marked read does not finish the series.
    return { status = "reading", percent_finished = percent }
end

local function show_info(text)
    local InfoMessage = require_module("ui/widget/infomessage")
    local ui_manager = require_module("ui/uimanager")
    if not (InfoMessage and type(InfoMessage.new) == "function"
            and ui_manager and type(ui_manager.show) == "function") then
        return
    end
    local ok, widget = pcall(InfoMessage.new, InfoMessage, { text = text })
    if ok and widget then pcall(ui_manager.show, ui_manager, widget) end
end

function M.open(path, _ui)
    local source_id, manga_id = parse_path(path)
    if not source_id then return false end
    local row = get_row(source_id, manga_id)
    if not row then return false end
    local server = server_config()
    if trim(server.base_url) == "" then
        local manga = require_module("modules/manga/init")
        if manga and type(manga.open) == "function" then
            local ok, opened = pcall(manga.open)
            if ok and opened ~= false then return true end
        end
        show_info(_(
            "No manga server is configured. Set the Suwayomi server URL in Manga settings."))
        return true
    end
    local detail_screen = require_module("modules/manga/ui/detail_screen")
    if not detail_screen or type(detail_screen.open) ~= "function" then
        show_info(_("Could not open the Manga details."))
        return true
    end
    local source
    local Sources = require_module("modules/manga/store/sources")
    if Sources and type(Sources.get) == "function" then
        local ok, stored = pcall(Sources.get, source_id)
        if ok and type(stored) == "table" then
            source = {
                id = source_id,
                name = stored.name,
                lang = stored.lang,
                display_name = stored.display_name,
            }
        end
    end
    source = source or { id = source_id }
    local ok_open, opened = pcall(detail_screen.open, {
        server = server,
        manga = {
            id = manga_id,
            manga_id = manga_id,
            source_id = source_id,
            title = row.title,
            author = row.author,
            artist = row.artist,
            description = row.description,
            status = row.status,
            genres = row.genres,
            thumbnail_url = row.thumbnail_url,
        },
        source = source,
    })
    if not ok_open then
        local zen_logger = require_module("common/zen_logger")
        if zen_logger and type(zen_logger.new) == "function" then
            local ok_logger, logger = pcall(zen_logger.new, "manga_book_source")
            if ok_logger and type(logger) == "table"
                    and type(logger.warn) == "function" then
                pcall(logger.warn, "could not open detail:", tostring(opened))
            end
        end
        show_info(_("Could not open the Manga details."))
    elseif opened ~= true then
        show_info(_("Could not open the Manga details."))
    end
    return true
end

local function remove_from_library(source_id, manga_id, path, after_change)
    local Library = require_module("modules/manga/store/library")
    local removed = false
    if Library and type(Library.remove) == "function" then
        local ok, result = pcall(Library.remove, source_id, manga_id)
        removed = ok and result == true
    end
    if not removed then return end
    M.notify_changed(source_id, manga_id)
    if type(after_change) == "function" then pcall(after_change, path) end
end

function M.showContextMenu(_menu, item, after_change)
    local path = type(item) == "table" and (item.path or item.file) or nil
    local source_id, manga_id = parse_path(path)
    if not source_id then return false end
    local row = get_row(source_id, manga_id)
    if not row then return false end
    local ButtonDialog = require_module("ui/widget/buttondialog")
    local ui_manager = require_module("ui/uimanager")
    if not (ButtonDialog and type(ButtonDialog.new) == "function"
            and ui_manager and type(ui_manager.show) == "function") then
        return false
    end
    local icons = require_module("common/inline_icon_map") or {}
    local dialog
    local function close_dialog()
        if dialog and type(ui_manager.close) == "function" then
            pcall(ui_manager.close, ui_manager, dialog)
        end
    end
    local buttons = {}
    buttons[#buttons + 1] = {{
        text = (icons.reading or "") .. "  " .. _("Open series"),
        align = "left",
        callback = function()
            close_dialog()
            M.open(path)
        end,
    }}
    if type(item) == "table" and item._zen_is_history then
        local history_path = type(item._zen_history_path) == "string"
            and item._zen_history_path or path
        buttons[#buttons + 1] = {{
            text = (icons.history or "") .. "  " .. _("Remove from history"),
            align = "left",
            callback = function()
                close_dialog()
                local BookSources = require_module("common/book_sources")
                if BookSources and type(BookSources.dismissHistory) == "function" then
                    pcall(BookSources.dismissHistory, history_path)
                end
                if type(after_change) == "function" then pcall(after_change, path) end
            end,
        }}
    end
    buttons[#buttons + 1] = {{
        text = (icons.delete or "") .. "  " .. _("Remove from library"),
        align = "left",
        callback = function()
            close_dialog()
            local ConfirmBox = require_module("ui/widget/confirmbox")
            if not (ConfirmBox and type(ConfirmBox.new) == "function") then return end
            local ok, confirm = pcall(ConfirmBox.new, ConfirmBox, {
                text = _(
                    "Remove this series from the library? Its Manga reading progress will be removed."),
                ok_text = _("Remove"),
                cancel_text = _("Cancel"),
                ok_callback = function()
                    remove_from_library(source_id, manga_id, path, after_change)
                end,
            })
            if ok and confirm then pcall(ui_manager.show, ui_manager, confirm) end
        end,
    }}
    local ok_new, created = pcall(ButtonDialog.new, ButtonDialog, {
        title = row.title,
        title_align = "left",
        buttons = buttons,
    })
    if not ok_new or not created then return false end
    dialog = created
    pcall(ui_manager.show, ui_manager, dialog)
    return true
end

-- ---- notifications and lifecycle -------------------------------------------

-- Tells views that a book was added/changed or its cover arrived. `path`, when
-- known, refreshes the Manga folder and every folder above it. Also creates
-- the downloads folder when there are books to show, so the parent listing
-- picks it up on its next scan.
function M.notify_changed(source_id, manga_id)
    local path
    if source_id ~= nil and manga_id ~= nil then
        local rows = visible_rows()
        if #rows > 0 then ensure_dir(M.download_dir()) end
        path = M.path_for(source_id, manga_id)
    end
    local BookSources = require_module("common/book_sources")
    if BookSources and type(BookSources.changed) == "function" then
        if path then
            pcall(BookSources.changed, { path })
        else
            pcall(BookSources.changed)
        end
    end
end

-- Tells views that reading progress/status/history changed.
function M.notify_progress()
    local BookSources = require_module("common/book_sources")
    if BookSources and type(BookSources.statusChanged) == "function" then
        pcall(BookSources.statusChanged)
    end
end

-- The reader's auto-add/touch: records that a series was opened/read even
-- when it is not a favorite, creates the downloads folder and announces the
-- new/changed book. Returns the stored library row, or nil on failure.
function M.record_read(manga)
    if type(manga) ~= "table" then return nil, "manga must be a table" end
    local Library = require_module("modules/manga/store/library")
    if not Library or type(Library.touch) ~= "function" then
        return nil, "manga library unavailable"
    end
    local ok, row, err = pcall(Library.touch, manga)
    if not ok or type(row) ~= "table" then
        return nil, err or (not ok and tostring(row)) or "could not record reading"
    end
    ensure_dir(M.download_dir())
    local path = M.path_for(row.source_id, row.manga_id)
    local BookSources = require_module("common/book_sources")
    if BookSources and type(BookSources.changed) == "function" then
        if path then
            pcall(BookSources.changed, { path })
        else
            pcall(BookSources.changed)
        end
    end
    return row
end

-- Drops cached cover failure state (e.g. after configuring the cover proxy).
function M.invalidate()
    cover_failed = {}
end

return M
