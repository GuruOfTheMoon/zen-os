-- Chapter list for one series: grouped by chapter number (one row per chapter,
-- multiple scanlator versions collapsed), newest/oldest sort, tap to read and
-- hold to toggle read state. Read state is queued locally and pushed to
-- Suwayomi in one updateChapters batch per group.
local _ = require("gettext")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local Menu = require("ui/widget/menu")
local Notification = require("ui/widget/notification")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local StandalonePage = require("modules/filebrowser/patches/standalone_page")
local Client = require("modules/manga/api/client")
local queries = require("modules/manga/api/queries")
local models = require("modules/manga/api/models")
local Library = require("modules/manga/store/library")
local Progress = require("modules/manga/store/progress")
local DownloadsManager = require("modules/manga/downloads/manager")
local sync = require("modules/manga/sync")
local errors = require("modules/manga/ui/errors")
local loading = require("modules/manga/ui/loading")
local chapters_model = require("modules/manga/ui/chapters_model")
local reader_model = require("modules/manga/ui/reader_model")
local ChapterRow = require("modules/manga/ui/widgets/chapter_row")
local icons = require("common/inline_icon_map")
local logger = require("common/zen_logger").new("manga_chapters")

local Screen = Device.screen
local M = {}

local active_screen
local opening = false

local function trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
end

local function notify_progress()
    local ok, book_source = pcall(require, "modules/manga/book_source")
    if ok and type(book_source) == "table"
            and type(book_source.notify_progress) == "function" then
        pcall(book_source.notify_progress)
    end
end

local function record_read(manga)
    local ok, book_source = pcall(require, "modules/manga/book_source")
    if ok and type(book_source) == "table"
            and type(book_source.record_read) == "function" then
        local ok_read, row = pcall(book_source.record_read, manga)
        if ok_read and type(row) == "table" then return row end
    end
end

local function show_error_retry(err, retry, cancel)
    UIManager:show(ConfirmBox:new{
        text = errors.message(err),
        ok_text = _("Retry"),
        cancel_text = _("Close"),
        ok_callback = retry,
        cancel_callback = cancel,
    })
end

local function compute_layout(screen)
    local width = screen.inner_dimen and screen.inner_dimen.w or Screen:getWidth()
    local available_h = screen.available_height
        or (Screen:getHeight() - Screen:scaleBySize(120))
    local pad = Screen:scaleBySize(8)
    local gap = Screen:scaleBySize(6)
    local toolbar_h = Screen:scaleBySize(42)
    local footer_h = Screen:scaleBySize(54)
    local row_h = Screen:scaleBySize(64)
    local overhead = pad * 2 + toolbar_h + pad + footer_h
    local usable_h = available_h - overhead
    local rows = math.max(3, math.floor((usable_h + gap) / (row_h + gap)))
    rows = math.min(rows, 14)
    return {
        width = width,
        available_h = available_h,
        pad = pad,
        gap = gap,
        toolbar_h = toolbar_h,
        footer_h = footer_h,
        row_h = row_h,
        rows = rows,
    }
end

local function toolbar_button(screen, text, callback, width, height)
    return Button:new{
        text = text,
        callback = callback,
        show_parent = screen,
        width = width,
        height = height,
        bordersize = Screen:scaleBySize(1),
        padding = Screen:scaleBySize(8),
        margin = 0,
        text_font_size = 17,
        text_font_bold = true,
        avoid_text_truncation = false,
    }
end

-- Re-fetches chapters from the source without touching manga details. Pending
-- read-state pushes are flushed first when pushing is enabled.
local function refresh_chapters(client, manga_id, push_enabled)
    if push_enabled then
        local pending = Progress.pending_pushes()
        if pending and #pending > 0 then
            sync.flush(client)
        end
    end
    local document, variables = queries.fetchMangaAndChapters(manga_id, {
        fetch_manga = false,
        fetch_chapters = true,
    })
    local response, err = client:graphql(document, variables)
    if not response then return nil, err end
    local list = models.chapters_from_response(response)
    if not list then return nil, { kind = "malformed" } end
    return list, nil
end

local function apply_pending(list)
    local pushes = Progress.pending_pushes()
    if pushes and #pushes > 0 then
        chapters_model.apply_pending(list, pushes)
    end
    local positions = Progress.positions_map()
    if positions then
        chapters_model.apply_positions(list, positions)
    end
    return list
end

local function show(opts, initial_chapters)
    local server = opts.server
    local manga = opts.manga
    local manga_id = trim(manga.id or manga.manga_id)
    local source_id = trim(manga.source_id
        or (type(opts.source) == "table" and opts.source.id) or "")
    if source_id == "" then source_id = nil end
    local title = trim(manga.title)
    if title == "" then title = _("Chapters") end

    local client = Client.new(server)
    local screen = Menu:new{
        name = "manga_chapters",
        title = title,
        item_table = {},
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_left_icon = "chevron.left",
    }
    screen.updateItems = function() end
    if screen.page_info_text then screen.page_info_text:setText("") end

    local library_row
    if source_id then
        local ok_row, row = pcall(Library.get_by_manga, source_id, manga_id)
        if ok_row and type(row) == "table" then library_row = row end
    end

    local state = {
        server = server,
        client = client,
        screen = screen,
        manga_id = manga_id,
        source_id = source_id,
        title = title,
        author = trim(manga.author),
        artist = trim(manga.artist),
        description = manga.description,
        status = manga.status,
        genres = manga.genres,
        thumbnail_url = manga.thumbnail_url or manga.thumbnailUrl,
        chapters_total = tonumber(manga.chapters_total),
        chapters = apply_pending(initial_chapters),
        order = "newest",
        page = 1,
        layout = compute_layout(screen),
        library = library_row,
        downloads = {},
        push_enabled = server.push_read_state ~= false,
        closed = false,
        updating = false,
    }
    state.groups = chapters_model.groups(state.chapters, state.order)
    local ok_downloads, download_map = pcall(DownloadsManager.map)
    if ok_downloads and type(download_map) == "table" then
        state.downloads = download_map
    end

    local render, mark_group, open_downloads, handle_download

    local function refresh_downloads()
        local map = DownloadsManager.map()
        if type(map) == "table" then state.downloads = map end
    end

    -- Full detail metadata for the reader's auto-add (Library entry/cover).
    local function reader_manga()
        local total = #state.chapters
        if total <= 0 then total = state.chapters_total end
        return {
            id = state.manga_id,
            source_id = state.source_id,
            title = state.title,
            author = state.author,
            artist = state.artist,
            description = state.description,
            status = state.status,
            genres = state.genres,
            thumbnail_url = state.thumbnail_url,
            chapters_total = total,
        }
    end

    -- Chapter ids are per-server; ignore a stale row for the same numeric id
    -- from a different server or series.
    local function download_row_for(chapter_id)
        local row = state.downloads[tostring(chapter_id)]
        if type(row) ~= "table" then return nil end
        if state.source_id and state.source_id ~= ""
                and type(row.source_id) == "string" and row.source_id ~= ""
                and row.source_id ~= state.source_id then
            return nil
        end
        if state.manga_id and state.manga_id ~= ""
                and type(row.manga_id) == "string" and row.manga_id ~= ""
                and row.manga_id ~= state.manga_id then
            return nil
        end
        return row
    end

    local function refresh()
        if state.closed or state.updating then return end
        state.updating = true
        local ok_run, result, err = pcall(loading.run, _("Refreshing chapters…"), function()
            local list, fetch_err = refresh_chapters(state.client, state.manga_id,
                state.push_enabled)
            if not list then return nil, fetch_err end
            return { chapters = apply_pending(list) }, nil
        end)
        state.updating = false
        if not ok_run then
            logger.warn("could not refresh chapters:", tostring(result))
            result, err = nil, { kind = "malformed" }
        end
        if state.closed then return end
        if not result then
            show_error_retry(err, function() refresh() end)
            return
        end
        -- Update the shared list in place: the detail screen holds the same
        -- reference and refreshes its Read/Continue target when we close.
        local refreshed = result.chapters
        for index = 1, #refreshed do
            state.chapters[index] = refreshed[index]
        end
        for index = #refreshed + 1, #state.chapters do
            state.chapters[index] = nil
        end
        state.groups = chapters_model.groups(state.chapters, state.order)
        render()
    end

    local function open_reader(group)
        if state.closed or state.updating or not group then return end
        local target = reader_model.group_target(group)
        if not target then return end
        local ok, reader_screen = pcall(require, "modules/manga/ui/reader_screen")
        if not (ok and type(reader_screen) == "table"
                and type(reader_screen.open) == "function") then
            UIManager:show(Notification:new{ text = _("Could not open the reader.") })
            return
        end
        local opened = reader_screen.open{
            server = state.server,
            manga = reader_manga(),
            chapters = state.chapters,
            chapter = target.chapter,
            on_close = function()
                if state.closed then return end
                if state.source_id and state.manga_id then
                    local ok_row, row = pcall(Library.get_by_manga,
                        state.source_id, state.manga_id)
                    if ok_row and type(row) == "table" then state.library = row end
                end
                refresh_downloads()
                apply_pending(state.chapters)
                state.groups = chapters_model.groups(state.chapters, state.order)
                render()
            end,
        }
        if not opened then
            UIManager:show(Notification:new{ text = _("Could not open the reader.") })
        end
    end

    open_downloads = function()
        local ok, downloads_screen = pcall(require, "modules/manga/ui/downloads_screen")
        if not (ok and type(downloads_screen) == "table"
                and type(downloads_screen.open) == "function") then
            UIManager:show(Notification:new{ text = _("Could not open Downloads.") })
            return
        end
        downloads_screen.open(state.server, {
            on_close = function()
                if state.closed then return end
                refresh_downloads()
                render()
            end,
        })
    end

    handle_download = function(group)
        if state.closed or not group then return end
        local target = reader_model.group_target(group)
        local chapter = target and target.chapter
        if not chapter then return end
        local row = download_row_for(chapter.id)
        if row and (row.state == "done" or row.state == "queued"
                or row.state == "downloading") then
            open_downloads()
            return
        end
        if row and row.state == "error" then
            local retried, retry_err = DownloadsManager.retry(chapter.id, state.server)
            if retried then
                UIManager:show(Notification:new{ text = _("Retrying download…") })
            else
                UIManager:show(Notification:new{
                    text = tostring(retry_err or _("Could not start the download.")),
                })
            end
            return
        end
        local result, result_err = DownloadsManager.enqueue{
            server = state.server,
            manga = {
                id = state.manga_id,
                source_id = state.source_id,
                title = state.title,
                author = state.author,
            },
            chapter = chapter,
            library_id = state.library and state.library.id or nil,
        }
        if not result then
            UIManager:show(Notification:new{
                text = tostring(result_err or _("Could not start the download.")),
            })
            return
        end
        if result.state == "downloading" then
            UIManager:show(Notification:new{ text = _("Download started") })
        elseif result.state == "done" then
            UIManager:show(Notification:new{ text = _("Already downloaded") })
        elseif result.state == "error" then
            UIManager:show(Notification:new{
                text = result.error or _("Could not start the download."),
            })
        else
            UIManager:show(Notification:new{ text = _("Download queued") })
        end
    end

    mark_group = function(group, is_read)
        if state.closed or state.updating or not group then return end
        state.updating = true
        if not (state.library and state.library.id) and is_read
                and state.source_id and state.manga_id then
            -- Marking chapters read online records the series in the library
            -- (favorite = 0) so it appears in Library/Home/Continue.
            local row = record_read(reader_manga())
            if row then state.library = row end
        end
        if not (state.library and state.library.id)
                and state.source_id and state.manga_id then
            local ok_row, row = pcall(Library.get_by_manga,
                state.source_id, state.manga_id)
            if ok_row and type(row) == "table" then state.library = row end
        end
        local failure, saved_any
        for _i, chapter in ipairs(group.versions) do
            chapter.is_read = is_read
            chapter.last_page_read = 0
            chapter.last_read_offset = nil
            pcall(Progress.clear_position, chapter.id)
            if state.library and state.library.id then
                local ok_set, set_err = Progress.set(state.library.id, chapter.id,
                    0, chapter.page_count, is_read)
                if ok_set then
                    saved_any = true
                elseif not failure then
                    failure = tostring(set_err)
                end
            end
            local ok_push, push_err = Progress.enqueue_push(chapter.id, is_read, 0)
            if not ok_push and not failure then failure = tostring(push_err) end
        end
        if saved_any then notify_progress() end
        state.groups = chapters_model.groups(state.chapters, state.order)
        render()
        local message
        if failure then
            message = _("Could not save the read state: %s"):format(tostring(failure))
        elseif state.push_enabled then
            local ok_run, flushed = pcall(loading.run, _("Updating read state…"), function()
                return { sync.flush(state.client) }
            end)
            if not ok_run then
                logger.warn("could not update read state:", tostring(flushed))
                flushed = nil
            end
            local remaining, flush_err = flushed and flushed[2], flushed and flushed[3]
            if remaining and remaining > 0 then
                message = errors.message(flush_err) .. "\n"
                    .. _("The change will be synced later.")
            elseif flush_err then
                message = _("Some changes could not be synced.")
            else
                message = is_read and _("Marked as read") or _("Marked as unread")
            end
        else
            message = is_read and _("Marked as read") or _("Marked as unread")
        end
        state.updating = false
        if state.closed then return end
        if message then
            UIManager:show(Notification:new{ text = message })
        end
    end

    render = function()
        if state.closed then return end
        local layout = state.layout
        local groups = state.groups
        local total_pages = math.max(1, math.ceil(math.max(#groups, 1) / layout.rows))
        state.page = math.max(1, math.min(state.page, total_pages))

        local content_w = layout.width - layout.pad * 2
        local button_w = math.floor((content_w - layout.gap * 2) / 3)
        -- Button height is the label reference; subtract its padding and border
        -- so the rendered button fits the reserved toolbar height.
        local toolbar_pad = Screen:scaleBySize(8)
        local toolbar_border = Screen:scaleBySize(1)
        local toolbar_h = math.max(Screen:scaleBySize(20),
            layout.toolbar_h - 2 * (toolbar_pad + toolbar_border))
        local sort_button = toolbar_button(screen,
            icons.sort .. "  " .. (state.order == "oldest" and _("Sort: Oldest") or _("Sort: Newest")),
            function()
                if state.closed or state.updating then return end
                state.order = state.order == "newest" and "oldest" or "newest"
                state.groups = chapters_model.groups(state.chapters, state.order)
                state.page = 1
                render()
            end,
            button_w, toolbar_h)
        local refresh_button = toolbar_button(screen, icons.refresh .. "  " .. _("Refresh"),
            function() refresh() end, button_w, toolbar_h)
        local downloads_button = toolbar_button(screen,
            icons.download .. "  " .. _("Downloads"),
            function() open_downloads() end, button_w, toolbar_h)
        local toolbar = CenterContainer:new{
            dimen = Geom:new{ w = layout.width, h = layout.toolbar_h },
            HorizontalGroup:new{
                sort_button,
                HorizontalSpan:new{ width = layout.gap },
                refresh_button,
                HorizontalSpan:new{ width = layout.gap },
                downloads_button,
            },
        }

        local body = VerticalGroup:new{
            VerticalSpan:new{ width = layout.pad },
            toolbar,
            VerticalSpan:new{ width = layout.pad },
        }

        if #groups == 0 then
            local message = TextWidget:new{
                text = _("No chapters found for this series."),
                face = Font:getFace("infofont", 20),
                max_width = content_w,
                padding = 0,
            }
            body[#body + 1] = CenterContainer:new{
                dimen = Geom:new{
                    w = layout.width,
                    h = math.max(1, layout.available_h - layout.toolbar_h
                        - layout.pad * 3),
                },
                message,
            }
            body[#body + 1] = VerticalSpan:new{ width = layout.pad }
            StandalonePage.mount_body(screen, body)
            UIManager:setDirty(screen, "ui")
            return
        end

        local first = (state.page - 1) * layout.rows + 1
        local last = math.min(first + layout.rows - 1, #groups)
        local rows = {}
        for index = first, last do
            local group = groups[index]
            local target = reader_model.group_target(group)
            local download_row = target and download_row_for(target.chapter.id) or nil
            rows[#rows + 1] = ChapterRow:new{
                width = layout.width,
                height = layout.row_h,
                title = group.title,
                meta = group.meta,
                marker = group.marker,
                read = group.read,
                download = download_row,
                group = group,
                on_tap = function(selected) open_reader(selected) end,
                on_hold = function(selected)
                    if state.closed or state.updating then return end
                    mark_group(selected, not selected.read)
                end,
                on_download = function(selected) handle_download(selected) end,
            }
            if index < last then
                rows[#rows + 1] = VerticalSpan:new{ width = layout.gap }
            end
        end
        local list = VerticalGroup:new(rows)
        local used_h = layout.pad * 2 + layout.toolbar_h + layout.pad + layout.footer_h
            + list:getSize().h
        local spare = math.max(0, layout.available_h - used_h)

        local page_text = tostring(state.page) .. " / " .. tostring(total_pages)
        local prev_button = Button:new{
            text = _("Previous"),
            enabled = state.page > 1,
            callback = function() screen:onPrevPage() end,
            show_parent = screen,
            bordersize = 0,
            padding = Screen:scaleBySize(8),
            max_width = math.floor(layout.width / 3),
        }
        local next_button = Button:new{
            text = _("Next"),
            enabled = state.page < total_pages,
            callback = function() screen:onNextPage() end,
            show_parent = screen,
            bordersize = 0,
            padding = Screen:scaleBySize(8),
            max_width = math.floor(layout.width / 3),
        }
        local footer = CenterContainer:new{
            dimen = Geom:new{ w = layout.width, h = layout.footer_h },
            HorizontalGroup:new{
                prev_button,
                HorizontalSpan:new{ width = Screen:scaleBySize(16) },
                TextWidget:new{
                    text = page_text,
                    face = Font:getFace("smallinfofont", 16),
                    padding = 0,
                },
                HorizontalSpan:new{ width = Screen:scaleBySize(16) },
                next_button,
            },
        }

        body[#body + 1] = list
        body[#body + 1] = VerticalSpan:new{ width = spare }
        body[#body + 1] = footer
        body[#body + 1] = VerticalSpan:new{ width = layout.pad }
        StandalonePage.mount_body(screen, body)
        UIManager:setDirty(screen, "ui")
    end

    function screen:onNextPage()
        if state.closed or state.updating then return true end
        local total_pages = math.max(1, math.ceil(#state.groups / state.layout.rows))
        if state.page < total_pages then
            state.page = state.page + 1
            render()
        end
        return true
    end

    function screen:onPrevPage()
        if state.closed or state.updating or state.page <= 1 then return true end
        state.page = state.page - 1
        render()
        return true
    end

    function screen:onLeftButtonTap()
        return self:onClose()
    end

    local function cleanup()
        state.closed = true
        if state.unsubscribe then
            state.unsubscribe()
            state.unsubscribe = nil
        end
        if active_screen == screen then active_screen = nil end
    end
    screen.close_callback = function()
        cleanup()
        if type(opts.on_close) == "function" then
            pcall(opts.on_close)
        end
    end
    screen.onCloseWidget = function(self, ...)
        cleanup()
        return Menu.onCloseWidget(self, ...)
    end

    state.unsubscribe = DownloadsManager.subscribe(function()
        if state.closed then return end
        refresh_downloads()
        local stack = UIManager._window_stack
        if type(stack) == "table" then
            for index = #stack, 1, -1 do
                local widget = stack[index] and stack[index].widget
                if widget == screen then break end
                if widget and widget.covers_fullscreen then return end
            end
        end
        render()
    end)
    active_screen = screen
    UIManager:show(screen)
    render()
    return true
end

function M.open(opts)
    if type(opts) ~= "table" then return false end
    local server = opts.server
    local manga = opts.manga
    if type(server) ~= "table" or type(manga) ~= "table" then return false end
    local manga_id = trim(manga.id or manga.manga_id)
    if manga_id == "" then return false end
    if active_screen or opening then return true end
    if type(opts.chapters) == "table" then
        return show(opts, opts.chapters)
    end
    opening = true
    local client = Client.new(server)
    local push_enabled = server.push_read_state ~= false
    local ok_run, result, err = pcall(loading.run, _("Loading chapters…"), function()
        local list, fetch_err = refresh_chapters(client, manga_id, push_enabled)
        if not list then return nil, fetch_err end
        return { chapters = apply_pending(list) }, nil
    end)
    opening = false
    if not ok_run then
        logger.warn("could not load chapters:", tostring(result))
        result, err = nil, { kind = "malformed" }
    end
    if not result then
        show_error_retry(err, function() M.open(opts) end, function()
            if type(opts.on_close) == "function" then pcall(opts.on_close) end
        end)
        return true
    end
    return show(opts, result.chapters)
end

return M
