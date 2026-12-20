-- modules/manga/downloads/manager.lua
-- Download queue: persists rows, runs one job per child process (up to two)
-- so page downloads and CBZ packing never block the UI thread, polls status
-- files, and keeps the chapter list / downloads screen updated.
local json = require("json")
local lfs = require("libs/libkoreader-lfs")
local _ = require("gettext")

local Cbz = require("modules/manga/cache/cbz")
local chapters_model = require("modules/manga/ui/chapters_model")
local errors = require("modules/manga/ui/errors")
local Job = require("modules/manga/downloads/job")
local Naming = require("modules/manga/downloads/naming")
local Paths = require("modules/manga/downloads/paths")
local Store = require("modules/manga/store/downloads")
local logger = require("common/zen_logger").new("manga_downloads")

local M = {}

local MAX_ACTIVE = 2
local POLL_INTERVAL = 0.4

local function trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
end

local function get_config()
    local plugin = rawget(_G, "__ZEN_UI_PLUGIN")
    if type(plugin) == "table" and type(plugin.config) == "table" then
        return plugin.config
    end
    local ok, manager = pcall(require, "config/manager")
    if ok and type(manager) == "table" and type(manager.get) == "function" then
        local ok_get, config = pcall(manager.get)
        if ok_get then return config end
    end
end

local function error_message(err)
    if type(err) == "table" then
        if err.kind then return errors.message(err) end
        if type(err.message) == "string" and err.message ~= "" then return err.message end
    end
    if type(err) == "string" and err ~= "" then return err end
    return _("Download failed.")
end

local default_hooks = {
    spawn = function(fn)
        local ffiutil = require("ffi/util")
        return ffiutil.runInSubProcess(fn)
    end,
    is_done = function(pid)
        local ffiutil = require("ffi/util")
        return ffiutil.isSubProcessDone(pid)
    end,
    terminate = function(pid)
        local ffiutil = require("ffi/util")
        return ffiutil.terminateSubProcess(pid)
    end,
    reap = function(pid)
        local ffiutil = require("ffi/util")
        return ffiutil.isSubProcessDone(pid, true)
    end,
    schedule = function(delay, fn)
        local UIManager = require("ui/uimanager")
        UIManager:scheduleIn(delay, fn)
    end,
    prevent_standby = function()
        local UIManager = require("ui/uimanager")
        if type(UIManager.preventStandby) == "function" then UIManager:preventStandby() end
    end,
    allow_standby = function()
        local UIManager = require("ui/uimanager")
        if type(UIManager.allowStandby) == "function" then UIManager:allowStandby() end
    end,
    now = os.time,
}

local function hooks()
    return M._hooks or default_hooks
end

local function fresh_state()
    return {
        started = false,
        active = {},
        pending = {},
        pending_by_id = {},
        reserved = {},
        listeners = {},
        timer_scheduled = false,
        generation = 0,
        last_server = nil,
        standby_held = false,
    }
end

local state = fresh_state()

local start_next
local schedule_poll

local function notify()
    local listeners = {}
    for index, fn in ipairs(state.listeners) do listeners[index] = fn end
    for _i, fn in ipairs(listeners) do pcall(fn) end
end

local function read_status(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local data = file:read("*a")
    file:close()
    if type(data) ~= "string" or data == "" then return nil end
    local ok, decoded = pcall(json.decode, data)
    if ok and type(decoded) == "table" then return decoded end
end

local function write_status(path, payload)
    local temporary = path .. ".tmp"
    local file = io.open(temporary, "wb")
    if not file then return end
    file:write(json.encode(payload))
    file:close()
    os.rename(temporary, path)
end

local function release_reservation(path)
    if path then state.reserved[path] = nil end
end

local function active_count()
    local count = 0
    for _ in pairs(state.active) do count = count + 1 end
    return count
end

local function update_standby()
    local should_hold = active_count() > 0 or #state.pending > 0
    if state.standby_held == should_hold then return end
    local h = hooks()
    if should_hold then
        if type(h.prevent_standby) == "function" then pcall(h.prevent_standby) end
        state.standby_held = true
    else
        if type(h.allow_standby) == "function" then pcall(h.allow_standby) end
        state.standby_held = false
    end
end

local function remove_pending(chapter_id)
    for index = #state.pending, 1, -1 do
        if state.pending[index].meta.chapter_id == chapter_id then
            table.remove(state.pending, index)
        end
    end
    state.pending_by_id[chapter_id] = nil
end

local function reserve_destination(candidate, chapter_id)
    local function in_use(path)
        if state.reserved[path] then return true end
        return lfs.attributes(path, "mode") ~= nil
    end
    if not in_use(candidate) then
        state.reserved[candidate] = chapter_id
        return candidate
    end
    local base = candidate:match("^(.*)%.cbz$") or candidate
    local suffix_id = Naming.sanitize(tostring(chapter_id), 24)
    if suffix_id == "" then suffix_id = "copy" end
    local suffix = " [" .. suffix_id .. "]"
    local alternative = base .. suffix .. ".cbz"
    local counter = 2
    while in_use(alternative) do
        alternative = base .. suffix .. " (" .. tostring(counter) .. ").cbz"
        counter = counter + 1
    end
    state.reserved[alternative] = chapter_id
    return alternative
end

-- On Linux, have the kernel kill the child when the parent (KOReader) dies so
-- it cannot finish a CBZ or keep downloading behind a recovered queue row.
local function arm_parent_death_signal(parent_pid)
    if not parent_pid then return true end
    local ok_ffi, ffi = pcall(require, "ffi")
    if not ok_ffi or type(ffi) ~= "table" or ffi.os ~= "Linux" then return true end
    -- Unit tests execute the child closure in-process; do not arm prctl there.
    if tonumber(ffi.C.getpid()) == parent_pid then return true end
    pcall(ffi.cdef, [[
int prctl(int option, unsigned long arg2, unsigned long arg3, unsigned long arg4, unsigned long arg5);
    ]])
    local ok_call = pcall(function() ffi.C.prctl(1, 9, 0, 0, 0) end) -- PR_SET_PDEATHSIG, SIGKILL
    if not ok_call then return true end
    if tonumber(ffi.C.getppid()) ~= parent_pid then return false end
    return true
end

local function mark_error(chapter_id, message)
    local ok, err = Store.set_error(chapter_id, message)
    if not ok then logger.warn("could not mark download error:", tostring(err)) end
end

-- Best-effort refresh of the main Library/Home after a CBZ is added or
-- removed, so the book appears without restarting KOReader.
local function refresh_library(path, history_changed)
    if type(path) ~= "string" or path == "" then return end
    local dir = path:match("^(.*)/[^/]+$")
    local home = package.loaded["modules/filebrowser/patches/home_page"]
    if type(home) == "table" and type(home.invalidateBookCache) == "function" then
        pcall(home.invalidateBookCache, path, history_changed == true)
    end
    local db_bookinfo = package.loaded["common/db_bookinfo"]
    if type(db_bookinfo) == "table" and type(db_bookinfo.invalidate) == "function" then
        pcall(db_bookinfo.invalidate)
    end
    local fm = package.loaded["apps/filemanager/filemanager"]
    local chooser = type(fm) == "table" and fm.instance and fm.instance.file_chooser or nil
    if not chooser or not dir then return end
    if type(chooser._zen_invalidate_item_table_path) == "function" then
        pcall(chooser._zen_invalidate_item_table_path, chooser, dir)
        local parent = dir:match("^(.*)/[^/]+$")
        if parent then
            pcall(chooser._zen_invalidate_item_table_path, chooser, parent)
        end
    end
    local parent = dir:match("^(.*)/[^/]+$")
    if type(chooser.refreshPath) == "function"
            and (chooser.path == dir or (parent and chooser.path == parent)) then
        pcall(chooser.refreshPath, chooser)
    end
end

local function forget_book_artifacts(path)
    if type(path) ~= "string" or path == "" then return end
    local bim = package.loaded["bookinfomanager"]
        or package.loaded["apps/filemanager/filemanagerbookinfo"]
    if type(bim) == "table" and type(bim.deleteBookInfo) == "function" then
        pcall(bim.deleteBookInfo, bim, path)
    end
    local docsettings = package.loaded["docsettings"]
    if type(docsettings) == "table" and type(docsettings.open) == "function" then
        local ok, settings = pcall(docsettings.open, docsettings, path)
        if ok and settings and type(settings.purge) == "function" then
            pcall(settings.purge, settings)
        end
    end
end

-- Builds a row's metadata from the chapter/manga screens, or accepts an
-- already-normalized meta table (used by retry).
local function meta_from_opts(opts)
    if type(opts.meta) == "table" then
        return {
            chapter_id = opts.meta.chapter_id,
            library_id = opts.meta.library_id,
            source_id = opts.meta.source_id,
            manga_id = opts.meta.manga_id,
            series_title = opts.meta.series_title,
            chapter_title = opts.meta.chapter_title,
            chapter_number = opts.meta.chapter_number,
            scanlator = opts.meta.scanlator,
            author = opts.meta.author,
            language = opts.meta.language,
        }
    end
    local chapter = type(opts.chapter) == "table" and opts.chapter or {}
    local manga = type(opts.manga) == "table" and opts.manga or {}
    local server = type(opts.server) == "table" and opts.server or {}
    local language = trim(manga.language or opts.language or "")
    if language == "" and (server.language == "en" or server.language == "de") then
        language = server.language
    end
    local source_id = trim(chapter.source_id or opts.source_id
        or manga.source_id or manga.sourceId or "")
    local manga_id = trim(chapter.manga_id or opts.manga_id
        or manga.id or manga.manga_id or "")
    local library_id = opts.library_id
    if library_id == nil and source_id ~= "" and manga_id ~= "" then
        local ok_lib, library = pcall(require, "modules/manga/store/library")
        if ok_lib and type(library) == "table" then
            local ok_row, row = pcall(library.get_by_manga, source_id, manga_id)
            if ok_row and type(row) == "table" then library_id = row.id end
        end
    end
    return {
        chapter_id = trim(chapter.id or opts.chapter_id or ""),
        library_id = library_id,
        source_id = source_id,
        manga_id = manga_id,
        series_title = trim(manga.title or opts.series_title or ""),
        chapter_title = trim(opts.chapter_title or chapters_model.title(chapter)),
        chapter_number = tonumber(chapter.chapter_number),
        scanlator = trim(chapter.scanlator),
        author = trim(manga.author),
        language = language,
    }
end

local function start_job(job)
    local meta = job.meta
    local chapter_id = meta.chapter_id
    local function fail(message)
        Paths.cleanup(chapter_id)
        mark_error(chapter_id, message)
        return false
    end

    local config = get_config()
    local directory = Paths.download_dir(config)
    if not directory then
        return fail(_("Could not find the library folder for downloads."))
    end
    local ok_dir, create_err = Paths.ensure_dir(directory)
    if not ok_dir then
        logger.warn("could not create downloads folder:", directory, tostring(create_err))
        return fail(_("Could not create the downloads folder."))
    end
    local candidate = directory .. "/" .. Naming.filename(meta)
    local destination = reserve_destination(candidate, chapter_id)
    local comment = json.encode({
        source_id = tostring(meta.source_id or ""),
        manga_id = tostring(meta.manga_id or ""),
        chapter_id = tostring(chapter_id),
    })
    local comic_info = Cbz.comic_info({
        series = meta.series_title,
        title = meta.chapter_title,
        number = meta.chapter_number,
        writer = meta.author,
        language = meta.language,
    })

    local ok_mark, mark_err = Store.mark_downloading(chapter_id)
    if not ok_mark then
        release_reservation(destination)
        return fail(tostring(mark_err))
    end
    Paths.cleanup(chapter_id)
    local ok_cache = Paths.ensure_dir(Paths.cache_root())
    if not ok_cache then
        release_reservation(destination)
        return fail(_("Could not create the download cache folder."))
    end
    local temp_dir = Paths.temp_dir(chapter_id)
    local status_path = Paths.status_path(chapter_id)
    local parent_pid
    pcall(function()
        local ffi = require("ffi")
        parent_pid = tonumber(ffi.C.getpid())
    end)
    local job_opts = {
        server = job.server,
        chapter_id = chapter_id,
        destination = destination,
        comment = comment,
        comic_info = comic_info,
        temp_dir = temp_dir,
        parent_pid = parent_pid,
    }
    local child = function()
        if not arm_parent_death_signal(job_opts.parent_pid) then
            write_status(status_path, {
                state = "error", error = _("The download was interrupted."),
            })
            return
        end
        write_status(status_path, {
            state = "downloading", percent = 0, page = 0, pages = 0,
        })
        local ok_run, result, err = pcall(Job.run, job_opts, function(progress)
            write_status(status_path, progress)
        end)
        if not ok_run then
            write_status(status_path, {
                state = "error", error = _("Download failed."),
            })
        elseif result then
            write_status(status_path, {
                state = "done",
                percent = 100,
                path = result.path,
                bytes = result.bytes,
                pages = result.page_count,
            })
        else
            write_status(status_path, { state = "error", error = error_message(err) })
        end
    end
    local pid, spawn_err = hooks().spawn(child)
    if not pid then
        logger.warn("could not start download subprocess:", tostring(spawn_err))
        release_reservation(destination)
        return fail(_("Could not start the download."))
    end
    state.active[chapter_id] = {
        chapter_id = chapter_id,
        pid = pid,
        destination = destination,
        status_path = status_path,
        temp_dir = temp_dir,
        meta = meta,
        last_percent = -1,
        last_pages = nil,
    }
    return true
end

start_next = function()
    local started_any = false
    while true do
        if active_count() >= MAX_ACTIVE or #state.pending == 0 then break end
        local job = table.remove(state.pending, 1)
        state.pending_by_id[job.meta.chapter_id] = nil
        if start_job(job) then started_any = true end
    end
    if active_count() > 0 or #state.pending > 0 then schedule_poll() end
    update_standby()
    return started_any
end

schedule_poll = function()
    if state.timer_scheduled then return end
    state.timer_scheduled = true
    local generation = state.generation
    hooks().schedule(POLL_INTERVAL, function()
        state.timer_scheduled = false
        if generation ~= state.generation then return end
        M._tick()
    end)
end

local function finish_job(job, status)
    local chapter_id = job.chapter_id
    state.active[chapter_id] = nil
    release_reservation(job.destination)
    local path = (type(status) == "table" and type(status.path) == "string")
        and status.path or job.destination
    local attrs = lfs.attributes(path)
    local succeeded = type(status) == "table" and status.state == "done" and attrs ~= nil
    if type(status) == "table" and status.state == "done" and attrs then
        local ok, err = Store.set_done(chapter_id, path, attrs.size,
            tonumber(status.pages), hooks().now())
        if not ok then logger.warn("could not mark download done:", tostring(err)) end
        if ok then refresh_library(path, false) end
    elseif type(status) == "table" and status.state == "error" then
        mark_error(chapter_id, status.error or _("Download failed."))
    elseif type(status) == "table" and status.state == "done" then
        mark_error(chapter_id, _("The downloaded file is missing."))
    else
        mark_error(chapter_id, _("The download was interrupted."))
    end
    if not succeeded and Paths.is_cbz_path(job.destination) then
        -- A child killed mid-pack or after renaming the CBZ but before
        -- reporting done must not leave a book/partial file without a row.
        for _i, candidate in ipairs({ job.destination, job.destination .. ".part" }) do
            if lfs.attributes(candidate, "mode") == "file" then
                os.remove(candidate)
                if candidate == job.destination then forget_book_artifacts(candidate) end
            end
        end
    end
    Paths.cleanup(chapter_id)
end

function M._tick()
    if not state.started then return end
    local h = hooks()
    local changed = false
    local finished = {}
    for chapter_id, job in pairs(state.active) do
        local done = h.is_done(job.pid)
        local status = read_status(job.status_path)
        if done then
            -- The child writes its terminal status before exiting; re-read
            -- after reaping so a progress write racing the exit cannot hide it.
            status = read_status(job.status_path) or status
        elseif type(status) == "table" and status.state == "downloading" then
            local percent = math.max(0, math.min(100,
                math.floor(tonumber(status.percent) or 0)))
            local pages = tonumber(status.pages)
            if pages and pages <= 0 then pages = nil end
            if pages ~= job.last_pages or percent ~= job.last_percent then
                job.last_percent = percent
                job.last_pages = pages
                Store.set_progress(chapter_id, percent, pages)
                changed = true
            end
        end
        if done then
            finished[#finished + 1] = { job = job, status = status }
        end
    end
    for _i, item in ipairs(finished) do
        finish_job(item.job, item.status)
        changed = true
    end
    if #finished > 0 then
        if start_next() then changed = true end
    end
    if active_count() > 0 or #state.pending > 0 then schedule_poll() end
    update_standby()
    if changed then notify() end
end

local function recover()
    local rows = Store.list()
    if rows then
        for _i, row in ipairs(rows) do
            if row.state == "queued" or row.state == "downloading" then
                Store.set_error(row.chapter_id, _("The download was interrupted."))
            elseif row.state == "done" then
                if type(row.path) ~= "string" or lfs.attributes(row.path, "mode") ~= "file" then
                    Store.set_error(row.chapter_id, _("The downloaded file is missing."))
                end
            end
        end
    else
        logger.warn("could not read download queue:", tostring(rows))
    end
    -- No jobs from this process are running yet, so any page/status files are
    -- leftovers from a previous session.
    Paths.cleanup_all()
end

function M.ensure_started()
    if state.started then return end
    state.started = true
    recover()
end

function M._reset()
    if state.standby_held then
        local h = hooks()
        if type(h.allow_standby) == "function" then pcall(h.allow_standby) end
    end
    state.generation = state.generation + 1
    local keep_hooks = M._hooks
    state = fresh_state()
    M._hooks = keep_hooks
end

function M.subscribe(fn)
    M.ensure_started()
    if type(fn) ~= "function" then return function() end end
    state.listeners[#state.listeners + 1] = fn
    return function()
        for index = #state.listeners, 1, -1 do
            if state.listeners[index] == fn then table.remove(state.listeners, index) end
        end
    end
end

function M.map()
    M.ensure_started()
    local rows = M.list()
    if not rows then return nil end
    local map = {}
    for _i, row in ipairs(rows) do
        map[tostring(row.chapter_id)] = row
    end
    return map
end

function M.list()
    M.ensure_started()
    local rows, err = Store.list()
    if not rows then return nil, err end
    -- The user can delete a CBZ from the main Library at any time; mark such
    -- rows failed so the chapter list offers a re-download instead of opening
    -- a missing file (or silently falling back online).
    for _i, row in ipairs(rows) do
        if row.state == "done"
                and (type(row.path) ~= "string" or lfs.attributes(row.path, "mode") ~= "file") then
            local message = _("The downloaded file is missing.")
            Store.set_error(row.chapter_id, message)
            row.state = "error"
            row.error = message
            row.finished_at = nil
        end
    end
    return rows
end

function M.get(chapter_id)
    M.ensure_started()
    return Store.get(chapter_id)
end

-- Adds a chapter to the download queue. opts: server, manga, chapter,
-- library_id, optional meta. Returns row, queued (false when already done or
-- already active).
function M.enqueue(opts)
    M.ensure_started()
    if type(opts) ~= "table" then return nil, "download options are required" end
    if type(opts.server) ~= "table" or trim(opts.server.base_url) == "" then
        return nil, _("The manga server is not configured.")
    end
    local meta = meta_from_opts(opts)
    if trim(meta.chapter_id) == "" then return nil, _("This chapter has no id.") end
    if state.active[meta.chapter_id] or state.pending_by_id[meta.chapter_id] then
        return Store.get(meta.chapter_id), false
    end
    local row, queued = Store.queue(meta)
    if not row then return nil, queued end
    state.last_server = opts.server
    if not queued then return row, false end
    state.pending[#state.pending + 1] = {
        meta = meta,
        server = opts.server,
        row = row,
    }
    state.pending_by_id[meta.chapter_id] = true
    start_next()
    notify()
    return Store.get(meta.chapter_id) or row, true
end

function M.retry(chapter_id, server)
    M.ensure_started()
    local id = tostring(chapter_id or "")
    if id == "" then return nil, _("This chapter has no id.") end
    local row, err = Store.get(id)
    if not row then return nil, err or _("Download not found.") end
    if state.active[id] or state.pending_by_id[id] then return row, false end
    if row.state == "done" then
        if type(row.path) == "string" and lfs.attributes(row.path, "mode") == "file" then
            return row, false
        end
        Store.set_error(id, _("The downloaded file is missing."))
    end
    server = server or state.last_server
    if type(server) ~= "table" or trim(server.base_url) == "" then
        return nil, _("The manga server is not configured.")
    end
    local meta = {
        chapter_id = row.chapter_id,
        library_id = row.library_id,
        source_id = row.source_id,
        manga_id = row.manga_id,
        series_title = row.series_title,
        chapter_title = row.chapter_title,
        chapter_number = row.chapter_number,
        scanlator = row.scanlator,
        author = row.author,
        language = row.language,
    }
    return M.enqueue({ server = server, meta = meta })
end

-- Cancels an active/queued download or deletes a finished one (including its
-- CBZ in the library folder), then removes the queue row.
function M.remove(chapter_id)
    M.ensure_started()
    local id = tostring(chapter_id or "")
    if id == "" then return nil, _("This chapter has no id.") end
    local row, err = Store.get(id)
    if err then return nil, err end
    local active = state.active[id]
    if active then
        pcall(hooks().terminate, active.pid)
        pcall(hooks().reap, active.pid)
        state.active[id] = nil
        release_reservation(active.destination)
    end
    remove_pending(id)
    local paths = {}
    -- Only a finished row owns its CBZ; an error row's remembered path may be
    -- a user file that reappeared after an SD-card remount, so never delete it
    -- when the user is only removing the failed list entry.
    if row and row.state == "done" and Paths.is_cbz_path(row.path) then
        paths[#paths + 1] = row.path
    end
    if active and Paths.is_cbz_path(active.destination) then
        paths[#paths + 1] = active.destination
    end
    for _i, path in ipairs(paths) do
        local removed = false
        for _j, candidate in ipairs({ path, path .. ".part" }) do
            if lfs.attributes(candidate, "mode") == "file" then
                os.remove(candidate)
                if candidate == path then
                    forget_book_artifacts(candidate)
                    removed = true
                end
            end
        end
        if removed then
            refresh_library(path, true)
        end
    end
    if row then
        local ok, remove_err = Store.remove(id)
        if not ok then return nil, remove_err end
    end
    Paths.cleanup(id)
    start_next()
    notify()
    return true
end

-- Test-only access to the queue state.
function M._snapshot()
    return {
        active = active_count(),
        pending = #state.pending,
        reserved = state.reserved,
    }
end

M.MAX_ACTIVE = MAX_ACTIVE

return M
