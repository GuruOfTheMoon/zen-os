-- Paged RTL reader for one series. Pages are fetched per chapter, cached on
-- disk and rendered fit-page by default (whole page visible; Fit width keeps
-- vertical panning for tall pages). Read progress is queued per page and
-- flushed when the reader closes.
local _ = require("gettext")
local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local Notification = require("ui/widget/notification")
local OverlapGroup = require("ui/widget/overlapgroup")
local RenderImage = require("ui/renderimage")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local Widget = require("ui/widget/widget")
local lfs = require("libs/libkoreader-lfs")
local time = require("ui/time")

local Client = require("modules/manga/api/client")
local models = require("modules/manga/api/models")
local pages = require("modules/manga/cache/pages")
local PageSource = require("modules/manga/cache/page_source")
local queries = require("modules/manga/api/queries")
local Library = require("modules/manga/store/library")
local Downloads = require("modules/manga/store/downloads")
local Progress = require("modules/manga/store/progress")
local ReaderSettings = require("modules/manga/store/reader_settings")
local ReaderOptions = require("modules/manga/reader_options")
local MangaConfig = require("modules/manga/config")
local sync = require("modules/manga/sync")
local chapters_model = require("modules/manga/ui/chapters_model")
local errors = require("modules/manga/ui/errors")
local loading = require("modules/manga/ui/loading")
local reader_model = require("modules/manga/ui/reader_model")
local reader_settings_screen = require("modules/manga/ui/reader_settings_screen")
local StripView = require("modules/manga/ui/strip_view")
local icons = require("common/inline_icon_map")
local logger = require("common/zen_logger").new("manga_reader")

local Screen = Device.screen
local M = {}

local StripWidget = Widget:extend{}

function StripWidget:paintTo(bb, x, y)
    if self.view then self.view:paint(bb, x, y) end
end

local function make_strip_widget(view, width, height)
    return StripWidget:new{
        dimen = Geom:new{ x = 0, y = 0, w = width, h = height },
        view = view,
    }
end

local active_screen
local opening = false

local function trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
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

local function fetch_chapter_pages(client, chapter)
    local document, variables = queries.fetchChapterPages(chapter.id)
    local data, err = client:graphql(document, variables)
    if not data then return nil, err end
    local payload = models.chapter_pages_from_response(data)
    if not payload then return nil, { kind = "malformed" } end
    if #payload.pages == 0 then return nil, { kind = "no_pages" } end
    return payload
end

local function global_reader_defaults()
    local plugin = rawget(_G, "__ZEN_UI_PLUGIN")
    local config = type(plugin) == "table" and plugin.config or nil
    if type(config) ~= "table" then
        local ok, manager = pcall(require, "config/manager")
        if ok and type(manager) == "table" and type(manager.get) == "function" then
            local ok_get, loaded = pcall(manager.get)
            if ok_get then config = loaded end
        end
    end
    return ReaderOptions.from_config(config)
end

local function source_id_for(manga, source)
    return trim(manga and (manga.source_id or manga.sourceId)
        or (type(source) == "table" and source.id) or "")
end

local function manga_id_for(manga)
    return trim(manga and (manga.id or manga.manga_id) or "")
end

local function book_source_module()
    local ok, module = pcall(require, "modules/manga/book_source")
    if ok and type(module) == "table" then return module end
end

local function notify_progress()
    local book_source = book_source_module()
    if book_source and type(book_source.notify_progress) == "function" then
        pcall(book_source.notify_progress)
    end
end

local function resolve_reader_settings(manga, source)
    local defaults = global_reader_defaults()
    local source_id = source_id_for(manga, source)
    local manga_id = manga_id_for(manga)
    if source_id == "" or manga_id == "" then
        return ReaderOptions.merge(defaults, nil), defaults
    end
    local override, err = ReaderSettings.get(source_id, manga_id)
    if err then
        logger.warn("could not read per-series reader settings:", tostring(err))
        override = nil
    end
    return ReaderOptions.merge(defaults, override), defaults
end

-- A finished CBZ row whose file is still present opens from disk, so reading
-- works offline and does not depend on the server being reachable.
local function downloaded_cbz(chapter_id, source_id, manga_id)
    if chapter_id == nil then return nil end
    local ok, row = pcall(Downloads.get, tostring(chapter_id))
    if not ok or type(row) ~= "table" then return nil end
    if row.state ~= "done" or type(row.path) ~= "string" or row.path == "" then
        return nil
    end
    -- Suwayomi chapter ids are per-server; never serve another server's file.
    if type(source_id) == "string" and source_id ~= ""
            and type(row.source_id) == "string" and row.source_id ~= ""
            and row.source_id ~= source_id then
        return nil
    end
    if type(manga_id) == "string" and manga_id ~= ""
            and type(row.manga_id) == "string" and row.manga_id ~= ""
            and row.manga_id ~= manga_id then
        return nil
    end
    if lfs.attributes(row.path, "mode") ~= "file" then return nil end
    return row.path
end

local function decode_page_image(path, max_w, max_h, fit)
    local ok_render, original = pcall(RenderImage.renderImageFile, RenderImage, path, false)
    if not ok_render or not original then
        return nil, { kind = "malformed", message = "could not decode page image" }
    end
    local orig_w, orig_h = original:getWidth(), original:getHeight()
    if orig_w <= 0 or orig_h <= 0 then
        original:free()
        return nil, { kind = "malformed", message = "empty page image" }
    end
    -- Paged mode still caps extreme tall pages; long-strip mode slices them.
    local target_w, target_h = reader_model.page_dimensions(orig_w, orig_h, max_w, max_h, fit)
    if not target_w then
        original:free()
        return nil, { kind = "malformed", message = "invalid page dimensions" }
    end
    local ok_scale, scaled = pcall(RenderImage.scaleBlitBuffer, RenderImage,
        original, target_w, target_h, false)
    if not ok_scale or not scaled then
        original:free()
        return nil, { kind = "malformed", message = "could not scale page image" }
    end
    if scaled ~= original then original:free() end
    return ImageWidget:new{
        image = scaled,
        image_disposable = true,
        width = max_w,
        height = max_h,
        scale_factor = 1,
        center_x_ratio = 0.5,
        center_y_ratio = target_h > max_h and 0 or 0.5,
    }
end

-- Fetches a chapter's page list and merges server/pending/local state.
local function prepare_chapter(client, server, chapter, scope)
    local source
    local cbz_path = downloaded_cbz(chapter.id,
        scope and scope.source_id or nil, scope and scope.manga_id or nil)
    if cbz_path then
        local ok_src, offline_source = pcall(PageSource.cbz, cbz_path, server, chapter.id)
        if ok_src and offline_source then
            source = offline_source
        else
            logger.warn("could not open downloaded chapter archive:", tostring(offline_source))
        end
    end
    if not source then
        local payload, err = fetch_chapter_pages(client, chapter)
        if not payload then return nil, err end
        local server_chapter = payload.chapter
        if type(server_chapter) == "table" then
            if server_chapter.page_count then chapter.page_count = server_chapter.page_count end
            chapter.is_read = server_chapter.is_read == true
            chapter.last_page_read = server_chapter.last_page_read or 0
            if (server_chapter.last_read_at or 0) > (chapter.last_read_at or 0) then
                chapter.last_read_at = server_chapter.last_read_at
            end
        end
        -- Local changes not pushed yet must win over the refreshed server state.
        local pushes = Progress.pending_pushes()
        if pushes and #pushes > 0 then
            chapters_model.apply_pending({ chapter }, pushes)
        end
        source = PageSource.online(client, server, chapter.id, payload.pages)
    end
    local page_count = source:count()
    if page_count <= 0 then return nil, { kind = "no_pages" } end
    chapter.page_count = page_count
    local position
    local ok_pos, loaded_position = pcall(Progress.get_position, chapter.id)
    if ok_pos and type(loaded_position) == "table" then position = loaded_position end
    local resume = reader_model.resume_position(chapter, page_count, position)
    pcall(pages.prune_all, server, chapter.id)
    return {
        pages = source.kind == "online" and source.pages or nil,
        page_count = page_count,
        page = resume.page,
        offset = resume.offset,
        page_source = source,
        offline = source:is_offline(),
    }
end

local function load_paged_widget(chapter, page_source, page, max_w, max_h, fit)
    if not page_source then
        return nil, { kind = "malformed", message = "missing page source" }
    end
    local path, download_err = page_source:get(page + 1)
    if not path then return nil, download_err end
    local widget, decode_err = decode_page_image(path, max_w, max_h, fit)
    if not widget then return nil, decode_err end
    return widget
end

local function load_initial(client, server, chapter, prepared, mode, max_w, max_h, fit)
    local page = reader_model.clamp_page(prepared.page, prepared.page_count)
    if mode == "strip" then
        local view = StripView.new{
            chapter = chapter,
            page_source = prepared.page_source,
            page_count = prepared.page_count,
            width = max_w,
            height = max_h,
        }
        local ok, open_err = view:open(page, prepared.offset)
        if not ok then
            view:free()
            return nil, open_err
        end
        local pos = view:position()
        return {
            chapter = chapter,
            pages = prepared.pages,
            page_count = prepared.page_count,
            page = pos and pos.page or page,
            offset = pos and pos.offset or 0,
            at_end = pos and pos.at_end or false,
            strip_view = view,
            page_source = prepared.page_source,
            offline = prepared.offline == true,
        }
    end
    local widget, widget_err = load_paged_widget(chapter, prepared.page_source,
        page, max_w, max_h, fit)
    if not widget then return nil, widget_err end
    return {
        chapter = chapter,
        pages = prepared.pages,
        page_count = prepared.page_count,
        page = page,
        offset = 0,
        at_end = prepared.page_count > 0 and page >= prepared.page_count - 1,
        image_widget = widget,
        page_source = prepared.page_source,
        offline = prepared.offline == true,
    }
end

local function show(opts, client, groups, group_index, initial, settings, defaults)
    local server = opts.server
    local manga = opts.manga
    local chapters = opts.chapters
    local width, height = Screen:getWidth(), Screen:getHeight()

    local source_id = source_id_for(manga, opts.source)
    local manga_id = manga_id_for(manga)
    local library_row
    if source_id ~= "" and manga_id ~= "" then
        -- Reading a series online adds it to the local library (favorite = 0)
        -- so it appears in the regular Library, Home recent and Continue.
        local book_source = book_source_module()
        if book_source and type(book_source.record_read) == "function" then
            local ok_read, row = pcall(book_source.record_read, {
                source_id = source_id,
                manga_id = manga_id,
                title = trim(manga.title),
                author = trim(manga.author),
                artist = trim(manga.artist),
                description = manga.description,
                status = manga.status,
                genres = manga.genres,
                thumbnail_url = manga.thumbnail_url or manga.thumbnailUrl,
                chapters_total = tonumber(manga.chapters_total),
            })
            if ok_read and type(row) == "table" then library_row = row end
        end
        if not library_row then
            local ok_row, row = pcall(Library.get_by_manga, source_id, manga_id)
            if ok_row and type(row) == "table" then library_row = row end
        end
    end

    local state = {
        server = server,
        client = client,
        manga = manga,
        chapters = chapters,
        groups = groups,
        group_index = group_index,
        chapter = initial.chapter,
        pages = initial.pages,
        page_source = initial.page_source,
        offline = initial.offline == true,
        page_count = initial.page_count,
        page = initial.page,
        offset = initial.offset or 0,
        at_end = initial.at_end == true,
        mode = settings.mode,
        settings = settings,
        defaults = defaults,
        image_widget = initial.image_widget,
        strip = initial.strip_view,
        strip_dirty = false,
        source_id = source_id,
        manga_id = manga_id,
        library = library_row,
        push_enabled = server.push_read_state ~= false,
        hud_visible = true,
        hud_top_h = 0,
        hud_bottom_h = 0,
        page_turns = 0,
        preload_pages = MangaConfig.preload_pages(),
        preload_fn = nil,
        preloading = false,
        position_timer = nil,
        last_recorded_page = initial.page,
        last_recorded_offset = initial.offset or 0,
        last_recorded_at_end = initial.at_end == true,
        end_prompted = false,
        auto_advance_pending = false,
        strip_pan = nil,
        prompt_open = false,
        closed = false,
        closing = false,
        notified = false,
    }

    local range = Geom:new{ x = 0, y = 0, w = width, h = height }
    local screen = InputContainer:new{
        name = "manga_reader",
        covers_fullscreen = true,
        dimen = Geom:new{ x = 0, y = 0, w = width, h = height },
        ges_events = {
            Tap = { GestureRange:new{ ges = "tap", range = range } },
            Pan = { GestureRange:new{ ges = "pan", range = range } },
            PanRelease = { GestureRange:new{ ges = "pan_release", range = range } },
            Swipe = { GestureRange:new{ ges = "swipe", range = range } },
        },
        key_events = Device:hasKeys()
            and { Close = { { Device.input.group.Back }, event = "ReaderClose" } } or nil,
    }
    if state.mode == "strip" then
        screen[1] = make_strip_widget(state.strip, width, height)
    else
        screen[1] = state.image_widget
    end

    local function cancel_preload()
        if state.preload_fn then
            UIManager:unschedule(state.preload_fn)
            state.preload_fn = nil
        end
    end

    local function schedule_preload()
        cancel_preload()
        if state.closed or state.closing then return end
        if state.mode == "strip" then
            state.preload_fn = function()
                state.preload_fn = nil
                if state.closed or state.closing or state.preloading or not state.strip then
                    return
                end
                state.preloading = true
                local ok_call, loaded, load_err = pcall(state.strip.preload_next, state.strip)
                state.preloading = false
                if not ok_call then
                    logger.warn("could not preload next strip page:", tostring(loaded))
                elseif load_err then
                    logger.warn("could not preload next strip page:", tostring(load_err))
                end
            end
            UIManager:scheduleIn(0.35, state.preload_fn)
            return
        end
        if state.offline or not state.pages then return end
        local preload_count = tonumber(state.preload_pages) or 0
        if preload_count <= 0 then return end
        -- shortcut: prefetch runs on the UI thread; a slow link can stall taps
        -- for the next page download. Move it to a worker if that shows up.
        state.preload_fn = function()
            state.preload_fn = nil
            if state.closed or state.closing or state.preloading then return end
            state.preloading = true
            local chapter = state.chapter
            for offset = 1, preload_count do
                local index = state.page + offset
                if index > state.page_count then break end
                local url = state.pages[index + 1]
                if url and not pages.cached_path(state.server, chapter.id, url) then
                    pcall(pages.get, state.client, state.server, chapter.id, url)
                end
            end
            state.preloading = false
        end
        UIManager:scheduleIn(1.5, state.preload_fn)
    end

    local close_reader

    local function record_progress(page, offset, at_end)
        local chapter = state.chapter
        local count = state.page_count
        local progress
        if at_end == nil then
            progress = reader_model.progress_after(chapter, page, count)
        else
            page = reader_model.clamp_page(page, count)
            local was_read = chapter.is_read == true
            local read = was_read or at_end == true
            progress = {
                page = page,
                is_read = read,
                completed = read,
                at_end = at_end == true,
            }
        end
        chapter.last_page_read = progress.page
        chapter.is_read = progress.is_read
        chapter.last_read_at = os.time()
        local ok_pos, pos_err = Progress.set_position(chapter.id, progress.page,
            offset or 0, count, progress.at_end)
        if not ok_pos then
            logger.warn("could not save reader position:", tostring(pos_err))
        end
        if state.library and state.library.id then
            local ok_set, set_err = Progress.set(state.library.id, chapter.id,
                progress.page, count, progress.completed)
            if not ok_set then
                logger.warn("could not save local progress:", tostring(set_err))
            end
        end
        local ok_push, push_err = Progress.enqueue_push(chapter.id,
            progress.is_read, progress.page)
        if not ok_push then
            logger.warn("could not queue progress push:", tostring(push_err))
        end
        state.page = progress.page
        state.offset = offset or 0
        state.at_end = progress.at_end
        state.last_recorded_page = progress.page
        state.last_recorded_offset = offset or 0
        state.last_recorded_at_end = progress.at_end
        return progress
    end

    local function cancel_position_timer()
        if state.position_timer then
            UIManager:unschedule(state.position_timer)
            state.position_timer = nil
        end
    end

    local function flush_strip_position()
        cancel_position_timer()
        if state.mode == "strip" and state.strip_dirty and not state.closed then
            record_progress(state.page, state.offset, state.at_end)
            state.strip_dirty = false
        end
    end

    local function schedule_position_flush()
        if state.mode ~= "strip" or state.closed or state.closing then return end
        cancel_position_timer()
        state.position_timer = function()
            state.position_timer = nil
            if state.closed or state.closing or state.mode ~= "strip" then return end
            if state.strip_dirty then
                record_progress(state.page, state.offset, state.at_end)
                state.strip_dirty = false
            end
        end
        UIManager:scheduleIn(0.7, state.position_timer)
    end

    local update_hud
    local open_group
    local show_page
    local next_page
    local prev_page
    local show_end_prompt
    local handle_end
    local open_reader_settings
    local switch_mode
    local reload_paged_fit
    local apply_reader_settings
    local strip_scroll_to_desired
    local strip_sync_progress

    close_reader = function(action)
        if state.closed or state.closing then return true end
        state.closing = true
        UIManager.currently_scrolling = false
        state.strip_pan = nil
        state.strip_last_repaint = nil
        cancel_preload()
        flush_strip_position()
        local kept
        if state.push_enabled then
            local pending = Progress.pending_pushes()
            if pending and #pending > 0 then
                local online = true
                if type(state.client.isOnline) == "function" then
                    local ok_online, connected = pcall(state.client.isOnline, state.client)
                    if ok_online and connected == false then online = false end
                end
                if not online then
                    kept = #pending
                else
                    local ok_run, result = pcall(loading.run, _("Saving progress…"), function()
                        local pushed, remaining, flush_err = sync.flush(state.client)
                        return { pushed = pushed, remaining = remaining, err = flush_err }
                    end)
                    if not ok_run then
                        logger.warn("progress flush failed:", tostring(result))
                        kept = #pending
                    elseif result and (result.remaining or 0) > 0 then
                        kept = result.remaining
                    end
                end
            end
        end
        if state.closed then return true end
        UIManager:close(screen)
        if kept then
            UIManager:show(Notification:new{
                text = _("Progress saved locally; sync will retry later."),
            })
        end
        if action == "chapters" and type(opts.on_chapters) == "function" then
            pcall(opts.on_chapters)
        end
        return true
    end

    update_hud = function()
        if state.closed then return end
        local old = screen[2]
        screen[2] = nil
        if old then old:free() end
        if not state.hud_visible then
            state.hud_top_h, state.hud_bottom_h = 0, 0
            return
        end
        local group = state.groups[state.group_index]
        local chapter_title = group and group.title or ""
        local series_title = trim(manga.title)
        local title_text = chapter_title
        if series_title ~= "" and chapter_title ~= "" then
            title_text = series_title .. " · " .. chapter_title
        elseif series_title ~= "" then
            title_text = series_title
        end
        local bar_pad = Screen:scaleBySize(7)
        local border = Screen:scaleBySize(1)
        local gap = Screen:scaleBySize(8)
        local button_h = Screen:scaleBySize(32)
        local button_pad = Screen:scaleBySize(6)
        local button_border = Screen:scaleBySize(1)
        local function bar_button(label, callback, button_width, enabled)
            return Button:new{
                text = label,
                callback = callback,
                enabled = enabled ~= false,
                show_parent = screen,
                width = button_width,
                height = button_h,
                bordersize = button_border,
                padding = button_pad,
                margin = 0,
                text_font_size = 16,
                text_font_bold = true,
                avoid_text_truncation = false,
            }
        end
        local close_btn = bar_button(icons.arrow_left,
            function() close_reader() end, Screen:scaleBySize(40))
        local settings_btn = bar_button(icons.settings, function()
            open_reader_settings()
        end, Screen:scaleBySize(40))
        local page_text = TextWidget:new{
            text = tostring(state.page + 1) .. " / " .. tostring(state.page_count),
            face = Font:getFace("infofont", 15),
            padding = 0,
        }
        local inner_w = width - 2 * (bar_pad + border)
        local title_w = math.max(Screen:scaleBySize(80),
            inner_w - close_btn:getSize().w - settings_btn:getSize().w
                - page_text:getSize().w - 3 * gap)
        local title_widget = TextWidget:new{
            text = title_text,
            face = Font:getFace("cfont", 17),
            max_width = title_w,
            truncate_with_ellipsis = true,
            padding = 0,
        }
        local top_bar = FrameContainer:new{
            width = width,
            padding = bar_pad,
            bordersize = border,
            background = Blitbuffer.COLOR_WHITE,
            HorizontalGroup:new{
                align = "center",
                close_btn,
                HorizontalSpan:new{ width = gap },
                title_widget,
                HorizontalSpan:new{ width = gap },
                page_text,
                HorizontalSpan:new{ width = gap },
                settings_btn,
            },
        }
        local button_w = math.floor((inner_w - 2 * gap) / 3)
        local prev_btn = bar_button(icons.arrow_left .. "  " .. _("Prev"), function()
            if state.group_index > 1 then open_group(state.group_index - 1) end
        end, button_w, state.group_index > 1)
        local chapters_btn = bar_button(_("Chapters"), function()
            close_reader("chapters")
        end, button_w)
        local next_btn = bar_button(_("Next") .. "  " .. icons.arrow_right, function()
            if state.group_index < #state.groups then open_group(state.group_index + 1) end
        end, button_w, state.group_index < #state.groups)
        local bottom_bar = FrameContainer:new{
            width = width,
            padding = bar_pad,
            bordersize = border,
            background = Blitbuffer.COLOR_WHITE,
            HorizontalGroup:new{
                align = "center",
                prev_btn,
                HorizontalSpan:new{ width = gap },
                chapters_btn,
                HorizontalSpan:new{ width = gap },
                next_btn,
            },
        }
        local top_h = top_bar:getSize().h
        local bottom_h = bottom_bar:getSize().h
        top_bar.overlap_offset = { 0, 0 }
        bottom_bar.overlap_offset = { 0, height - bottom_h }
        screen[2] = OverlapGroup:new{
            dimen = Geom:new{ x = 0, y = 0, w = width, h = height },
            allow_mirroring = false,
            top_bar,
            bottom_bar,
        }
        state.hud_top_h = top_h
        state.hud_bottom_h = bottom_h
    end

    local function set_hud_visible(visible)
        state.hud_visible = visible == true
        update_hud()
    end

    show_end_prompt = function()
        if state.prompt_open or state.closed or state.closing then return end
        local next_index = reader_model.adjacent_group(state.groups, state.group_index, 1)
        local prompt
        if next_index then
            prompt = ConfirmBox:new{
                text = _("End of chapter"),
                ok_text = _("Next chapter"),
                cancel_text = _("Stay"),
                ok_callback = function()
                    state.prompt_open = false
                    UIManager:nextTick(function()
                        if state.closed or state.closing then return end
                        open_group(next_index)
                    end)
                end,
                cancel_callback = function()
                    state.prompt_open = false
                    state.end_prompted = false
                end,
            }
        else
            prompt = ConfirmBox:new{
                text = _("End of chapter — this is the last chapter."),
                ok_text = _("Close"),
                cancel_text = _("Stay"),
                ok_callback = function()
                    state.prompt_open = false
                    UIManager:nextTick(function()
                        if state.closed or state.closing then return end
                        close_reader()
                    end)
                end,
                cancel_callback = function()
                    state.prompt_open = false
                    state.end_prompted = false
                end,
            }
        end
        state.prompt_open = true
        UIManager:show(prompt)
    end

    handle_end = function()
        if state.prompt_open or state.closed or state.closing then return "none" end
        local next_index = reader_model.adjacent_group(state.groups, state.group_index, 1)
        if state.settings.auto_advance and next_index then
            if state.auto_advance_pending then return "advance" end
            state.auto_advance_pending = true
            UIManager:nextTick(function()
                state.auto_advance_pending = false
                if state.closed or state.closing then return end
                open_group(next_index)
            end)
            return "advance"
        end
        show_end_prompt()
        return "prompt"
    end

    next_page = function()
        if state.closed or state.closing then return end
        if state.page < state.page_count - 1 then
            show_page(state.page + 1)
        else
            record_progress(state.page)
            handle_end()
        end
    end

    prev_page = function()
        if state.closed or state.closing then return end
        if state.page > 0 then show_page(state.page - 1) end
    end

    show_page = function(new_page)
        if state.closed or state.closing then return end
        local target = reader_model.clamp_page(new_page, state.page_count)
        if target == state.page then return end
        if not state.page_source then return end
        local ok_run, result, err = pcall(loading.run, _("Loading page…"), function()
            local path, download_err = state.page_source:get(target + 1)
            if not path then return nil, download_err end
            local widget, decode_err = decode_page_image(path, width, height,
                state.settings.fit)
            if not widget then return nil, decode_err end
            return { widget = widget }, nil
        end)
        if not ok_run then
            logger.warn("could not load page:", tostring(result))
            result, err = nil, { kind = "malformed" }
        end
        if not result then
            show_error_retry(err, function() show_page(target) end)
            return
        end
        if state.closed or state.closing then
            if result.widget then result.widget:free() end
            return
        end
        local had_hud = state.hud_visible
        local old = state.image_widget
        state.image_widget = result.widget
        screen[1] = result.widget
        if old then old:free() end
        state.page = target
        if had_hud then
            state.hud_visible = false
            update_hud()
        end
        record_progress(target)
        cancel_preload()
        state.page_turns = state.page_turns + 1
        local mode = (had_hud or state.page_turns % 6 == 0) and "full" or "partial"
        UIManager:setDirty(screen, mode, nil, true)
        schedule_preload()
    end

    open_group = function(index)
        if state.closed or state.closing then return end
        UIManager.currently_scrolling = false
        state.strip_pan = nil
        state.strip_last_repaint = nil
        local group = state.groups[index]
        if not group then return end
        local target = reader_model.group_target(group)
        if not target then return end
        cancel_preload()
        cancel_position_timer()
        if state.mode == "strip" and state.strip_dirty then
            record_progress(state.page, state.offset, state.at_end)
            state.strip_dirty = false
        end
        local mode = state.mode
        local fit = state.settings.fit
        local chapter = target.chapter
        local ok_run, result, err = pcall(loading.run, _("Loading chapter…"), function()
            local prepared, prep_err = prepare_chapter(state.client, state.server, chapter, {
                source_id = state.source_id, manga_id = state.manga_id,
            })
            if not prepared then return nil, prep_err end
            return load_initial(state.client, state.server, chapter, prepared,
                mode, width, height, fit)
        end)
        if not ok_run then
            logger.warn("could not load chapter:", tostring(result))
            result, err = nil, { kind = "malformed" }
        end
        if not result then
            show_error_retry(err, function() open_group(index) end)
            return
        end
        if state.closed or state.closing then
            if result.strip_view then result.strip_view:free() end
            if result.image_widget then result.image_widget:free() end
            return
        end
        if mode == "strip" then
            if state.image_widget then
                state.image_widget:free()
                state.image_widget = nil
            end
            if state.strip then state.strip:free() end
            state.strip = result.strip_view
            screen[1] = make_strip_widget(state.strip, width, height)
        else
            if state.strip then
                state.strip:free()
                state.strip = nil
            end
            if state.image_widget then state.image_widget:free() end
            state.image_widget = result.image_widget
            screen[1] = result.image_widget
        end
        state.chapter = chapter
        state.group_index = index
        state.pages = result.pages
        state.page_source = result.page_source
        state.offline = result.offline == true
        state.page_count = result.page_count
        state.page = result.page
        state.offset = result.offset or 0
        state.at_end = result.at_end == true
        state.mode = mode
        state.page_turns = 0
        state.strip_dirty = false
        state.end_prompted = false
        state.auto_advance_pending = false
        state.prompt_open = false
        state.last_recorded_page = state.page
        state.last_recorded_offset = state.offset
        state.last_recorded_at_end = state.at_end
        update_hud()
        cancel_preload()
        UIManager:setDirty(screen, "full", nil, true)
        schedule_preload()
    end

    strip_sync_progress = function(user_initiated)
        if not state.strip or state.closed or state.closing then return nil end
        local pos = state.strip:position()
        if not pos then return nil end
        local page_changed = state.last_recorded_page ~= pos.page
        local end_changed = state.last_recorded_at_end ~= pos.at_end
        state.page = pos.page
        state.offset = pos.offset
        state.at_end = pos.at_end
        if page_changed or end_changed then
            record_progress(pos.page, pos.offset, pos.at_end)
            state.strip_dirty = false
            cancel_position_timer()
            if page_changed and state.hud_visible then update_hud() end
        else
            state.strip_dirty = true
            schedule_position_flush()
        end
        if pos.at_end then
            if user_initiated and not state.prompt_open and not state.end_prompted
                    and not state.auto_advance_pending then
                if handle_end() == "prompt" then state.end_prompted = true end
            end
        else
            state.end_prompted = false
        end
        return pos
    end

    strip_scroll_to_desired = function(desired, behavior)
        if state.closed or state.closing or not state.strip then return false end
        behavior = type(behavior) == "table" and behavior or {}
        local strip = state.strip
        local show_loading = behavior.show_loading ~= false
        local function load_edge(method)
            local function attempt()
                local ok, arg = strip[method](strip)
                if ok == nil then return nil, arg end
                return ok, arg
            end
            if show_loading then
                local ran, ok, arg = pcall(loading.run, _("Loading page…"), attempt)
                if not ran then return nil, { kind = "malformed" } end
                if ok == nil then return nil, arg end
                if ok == false then return false end
                return true, arg
            end
            local ran, ok, arg = pcall(attempt)
            if not ran then return nil, { kind = "malformed" } end
            if ok == nil then return nil, arg end
            if ok == false then return false end
            return true, arg
        end

        local edge_err
        while desired < strip.layout.top and strip.layout.first > 0 do
            local ok, err = load_edge("prepend_page")
            if ok == nil then edge_err = err; break end
            if not ok then break end
        end
        if edge_err then
            show_error_retry(edge_err, function()
                strip_scroll_to_desired(desired, behavior)
            end)
            return false
        end

        while strip.layout.last + 1 < state.page_count do
            local max_y = strip.layout.bottom - height
            if max_y < strip.layout.top then max_y = strip.layout.top end
            if desired <= max_y then break end
            local ok, err = load_edge("append_page")
            if ok == nil then edge_err = err; break end
            if not ok then break end
        end
        if edge_err then
            show_error_retry(edge_err, function()
                strip_scroll_to_desired(desired, behavior)
            end)
            return false
        end

        local prior_y = strip.scroll_y
        strip:scroll_to(desired)
        local ok_visible, visible_err = strip:ensure_visible()
        if not ok_visible then
            strip:scroll_to(prior_y)
            show_error_retry(visible_err, function()
                strip_scroll_to_desired(desired, behavior)
            end)
            return false
        end
        strip_sync_progress(behavior.user_initiated ~= false)
        UIManager:setDirty(screen, "partial", nil, true)
        schedule_preload()
        return true
    end

    reload_paged_fit = function(target_fit, target_settings)
        if state.closed or state.closing or state.mode ~= "paged" then return true end
        local target = reader_model.clamp_page(state.page, state.page_count)
        local fit = target_fit or state.settings.fit
        local ok_run, widget, err = pcall(loading.run, _("Loading page…"), function()
            return load_paged_widget(state.chapter, state.page_source,
                target, width, height, fit)
        end)
        if not ok_run then
            logger.warn("could not reload page fit:", tostring(widget))
            widget, err = nil, { kind = "malformed" }
        end
        if not widget then
            show_error_retry(err, function() reload_paged_fit(fit, target_settings) end)
            return false
        end
        if state.closed or state.closing then
            widget:free()
            return true
        end
        local old = state.image_widget
        state.image_widget = widget
        screen[1] = widget
        if old then old:free() end
        if target_settings then state.settings = target_settings end
        state.page = target
        state.offset = 0
        state.at_end = target >= state.page_count - 1
        state.last_recorded_page = target
        state.last_recorded_offset = 0
        state.last_recorded_at_end = state.at_end
        update_hud()
        UIManager:setDirty(screen, "full", nil, true)
        return true
    end

    switch_mode = function(new_mode, target_settings)
        if state.closed or state.closing then return false end
        if new_mode == state.mode then
            if target_settings then state.settings = target_settings end
            return true
        end
        UIManager.currently_scrolling = false
        state.strip_pan = nil
        state.strip_last_repaint = nil
        cancel_preload()
        cancel_position_timer()
        if state.mode == "strip" and state.strip_dirty then
            record_progress(state.page, state.offset, state.at_end)
            state.strip_dirty = false
        end
        local target_page = reader_model.clamp_page(state.page, state.page_count)
        local chapter = state.chapter
        local page_count = state.page_count
        local fit = (target_settings or state.settings).fit
        local ok_run, loaded, err = pcall(loading.run, _("Switching reader…"), function()
            return load_initial(state.client, state.server, chapter, {
                pages = state.page_source and state.page_source.kind == "online"
                    and state.page_source.pages or state.pages,
                page_source = state.page_source,
                page_count = page_count,
                page = target_page,
                offset = 0,
                offline = state.offline,
            }, new_mode, width, height, fit)
        end)
        if not ok_run then
            logger.warn("could not switch reader mode:", tostring(loaded))
            loaded, err = nil, { kind = "malformed" }
        end
        if not loaded then
            show_error_retry(err, function() switch_mode(new_mode, target_settings) end)
            return false
        end
        if state.closed or state.closing then
            if loaded.strip_view then loaded.strip_view:free() end
            if loaded.image_widget then loaded.image_widget:free() end
            return false
        end
        if new_mode == "strip" then
            if state.image_widget then
                state.image_widget:free()
                state.image_widget = nil
            end
            if state.strip then state.strip:free() end
            state.strip = loaded.strip_view
            screen[1] = make_strip_widget(state.strip, width, height)
        else
            if state.strip then
                state.strip:free()
                state.strip = nil
            end
            if state.image_widget then state.image_widget:free() end
            state.image_widget = loaded.image_widget
            screen[1] = loaded.image_widget
        end
        if target_settings then state.settings = target_settings end
        state.page_source = loaded.page_source or state.page_source
        state.offline = loaded.offline == true
        state.pages = loaded.pages
        state.mode = new_mode
        state.page = loaded.page
        state.offset = loaded.offset or 0
        state.at_end = loaded.at_end == true
        state.page_turns = 0
        state.strip_dirty = false
        state.end_prompted = false
        state.auto_advance_pending = false
        state.prompt_open = false
        state.last_recorded_page = state.page
        state.last_recorded_offset = state.offset
        state.last_recorded_at_end = state.at_end
        update_hud()
        UIManager:setDirty(screen, "full", nil, true)
        schedule_preload()
        return true
    end

    apply_reader_settings = function(new_settings)
        if type(new_settings) ~= "table" or state.closed or state.closing then return end
        local old = state.settings
        local resolved = ReaderOptions.merge(ReaderOptions.DEFAULTS, new_settings)
        local same = old.mode == resolved.mode and old.direction == resolved.direction
            and old.fit == resolved.fit and old.auto_advance == resolved.auto_advance
        if same then return end
        if resolved.mode ~= state.mode then
            switch_mode(resolved.mode, resolved)
            return
        end
        if state.mode == "paged" and resolved.fit ~= old.fit then
            reload_paged_fit(resolved.fit, resolved)
            return
        end
        state.settings = resolved
        UIManager:setDirty(screen, "full", nil, true)
    end

    open_reader_settings = function()
        if state.closed or state.closing then return end
        local can_persist = state.source_id ~= "" and state.manga_id ~= ""
        local opened = reader_settings_screen.open{
            settings = state.settings,
            defaults = state.defaults,
            save = function(values)
                if not can_persist then return true end
                local saved, err = ReaderSettings.save(state.source_id, state.manga_id, values)
                return saved, err
            end,
            clear = function()
                if not can_persist then
                    return true
                end
                local cleared, err = ReaderSettings.clear(state.source_id, state.manga_id)
                return cleared, err
            end,
            on_close = function(values)
                apply_reader_settings(values)
                if not state.closed then
                    UIManager:setDirty(screen, "full", nil, true)
                end
            end,
        }
        if not opened then
            UIManager:show(Notification:new{ text = _("Could not open reader settings.") })
        end
    end

    function screen:onTap(_, ges)
        if state.closed or state.closing then return true end
        UIManager.currently_scrolling = false
        local pos = ges and ges.pos or {}
        local x, y = pos.x or 0, pos.y or 0
        -- HUD bars swallow taps on their empty areas so only buttons act there.
        if state.hud_visible
                and (y < state.hud_top_h or y > height - state.hud_bottom_h) then
            return true
        end
        local zone = "middle"
        if x < width / 3 then
            zone = "left"
        elseif x > width * 2 / 3 then
            zone = "right"
        end
        local action = reader_model.tap_action(zone, state.settings.direction ~= "ltr")
        if action == "hud" then
            set_hud_visible(not state.hud_visible)
            UIManager:setDirty(screen, "ui", nil, true)
        elseif state.mode == "strip" then
            if action == "next" or action == "prev" then
                UIManager.currently_scrolling = false
                state.strip_pan = nil
                state.strip_last_repaint = nil
                if state.hud_visible then
                    set_hud_visible(false)
                end
                local delta = math.max(1, math.floor(height * 0.85))
                local desired = state.strip.scroll_y
                    + (action == "next" and delta or -delta)
                strip_scroll_to_desired(desired, { user_initiated = true })
            end
        elseif action == "next" then
            next_page()
        elseif action == "prev" then
            prev_page()
        end
        return true
    end

    local pan_dy = 0
    function screen:onPan(_, ges)
        if state.closed or state.closing then return true end
        if state.mode == "strip" then
            if not state.strip then return true end
            local start = ges and (ges.start_pos or ges.pos) or {}
            if state.hud_visible and start.y
                    and (start.y < state.hud_top_h or start.y > height - state.hud_bottom_h) then
                return true
            end
            local relative_y = (ges and ges.relative and ges.relative.y) or 0
            local pan = state.strip_pan
            if not pan then
                pan = { start_scroll = state.strip.scroll_y, desired = state.strip.scroll_y }
                state.strip_pan = pan
                UIManager.currently_scrolling = true
            end
            pan.desired = pan.start_scroll - relative_y
            local old_y = state.strip.scroll_y
            local new_y = state.strip:scroll_to(pan.desired)
            if new_y ~= old_y then
                if state.hud_visible then
                    state.hud_visible = false
                    update_hud()
                end
                local now = time.now()
                -- E-ink pans are throttled to ~12 Hz; the final position is
                -- always painted on release/swipe.
                if not state.strip_last_repaint
                        or now - state.strip_last_repaint >= time.ms(80) then
                    state.strip_last_repaint = now
                    local ok_visible = state.strip:ensure_visible()
                    if ok_visible then
                        strip_sync_progress(false)
                        UIManager:setDirty(screen, "partial", nil, true)
                    end
                end
            end
            return true
        end
        pan_dy = (ges and ges.relative and ges.relative.y) or 0
        return true
    end

    function screen:onPanRelease(_, _ges)
        if state.closed or state.closing then return true end
        if state.mode == "strip" then
            local pan = state.strip_pan
            state.strip_pan = nil
            UIManager.currently_scrolling = false
            state.strip_last_repaint = nil
            if pan and state.strip then
                strip_scroll_to_desired(pan.desired, { user_initiated = true })
            end
            return true
        end
        local dy = pan_dy
        pan_dy = 0
        if math.abs(dy) >= 1 and state.image_widget then
            state.image_widget:panBy(0, -dy)
        end
        return true
    end

    function screen:onSwipe(_, ges)
        if state.closed or state.closing then return true end
        if state.mode == "strip" then
            local pan = state.strip_pan
            state.strip_pan = nil
            UIManager.currently_scrolling = false
            state.strip_last_repaint = nil
            if not state.strip then return true end
            if pan then
                strip_scroll_to_desired(pan.desired, { user_initiated = true })
            elseif ges and (ges.direction == "north" or ges.direction == "south") then
                local start = ges.start_pos or ges.pos or {}
                if state.hud_visible and start.y
                        and (start.y < state.hud_top_h
                            or start.y > height - state.hud_bottom_h) then
                    return true
                end
                local distance = tonumber(ges.distance) or 0
                local desired = state.strip.scroll_y
                    + (ges.direction == "north" and distance or -distance)
                strip_scroll_to_desired(desired, { user_initiated = true })
            end
            return true
        end
        if not state.image_widget then return true end
        local distance = (ges and ges.distance) or 0
        if ges and ges.direction == "north" then
            state.image_widget:panBy(0, distance)
        elseif ges and ges.direction == "south" then
            state.image_widget:panBy(0, -distance)
        end
        return true
    end

    function screen:onReaderClose()
        return close_reader()
    end

    function screen:onShow()
        UIManager:setDirty(self, "full", nil, true)
        return true
    end

    function screen:paintTo(bb, x, y)
        bb:fill(Blitbuffer.COLOR_WHITE)
        if self[1] then self[1]:paintTo(bb, x, y) end
        if self[2] then self[2]:paintTo(bb, x, y) end
    end

    function screen:onCloseWidget()
        state.closed = true
        state.closing = true
        UIManager.currently_scrolling = false
        state.strip_pan = nil
        state.strip_last_repaint = nil
        cancel_preload()
        cancel_position_timer()
        if active_screen == screen then active_screen = nil end
        if state.strip then
            state.strip:free()
            state.strip = nil
        end
        local widget = state.image_widget
        state.image_widget = nil
        if widget then pcall(widget.free, widget) end
        screen[1] = nil
        if not state.notified then
            state.notified = true
            -- Progress is written as pages turn but announced once on close:
            -- views behind the reader are not visible, and refreshing them on
            -- every page turn would make page turns slow.
            if state.library and state.library.id then notify_progress() end
            if type(opts.on_close) == "function" then pcall(opts.on_close) end
        end
    end

    active_screen = screen
    update_hud()
    UIManager:show(screen)
    -- Resuming at a saved page (or opening a one-page chapter) is progress too:
    -- it keeps Continue ordered and lets a single-page chapter become read.
    -- A long-strip chapter that already fits the viewport is at its bottom.
    if state.mode == "strip" then
        if state.at_end then
            record_progress(state.page, state.offset, true)
        end
    elseif state.page > 0 or state.page_count <= 1 then
        record_progress(state.page)
    end
    schedule_preload()
    return true
end

function M.open(opts)
    if type(opts) ~= "table" then return false end
    local server = opts.server
    local manga = opts.manga
    if type(server) ~= "table" or type(manga) ~= "table" then return false end
    local chapters = opts.chapters
    if type(chapters) ~= "table" then
        if type(opts.chapter) == "table" then
            chapters = { opts.chapter }
        else
            return false
        end
    end
    if active_screen or opening then return true end
    opening = true
    local client = Client.new(server)
    local groups = reader_model.ordered_groups(chapters)
    local group_index, chapter, _group
    if type(opts.chapter) == "table" and opts.chapter.id ~= nil then
        group_index, _group, chapter = reader_model.find_group(groups, opts.chapter.id)
    elseif opts.chapter_id ~= nil then
        group_index, _group, chapter = reader_model.find_group(groups, opts.chapter_id)
    end
    if not chapter then
        local target = reader_model.continue_target(chapters)
        if target then
            group_index, _group, chapter = reader_model.find_group(groups, target.chapter.id)
        end
    end
    if not chapter or not group_index then
        opening = false
        return false
    end

    local settings, defaults = resolve_reader_settings(manga, opts.source)
    local width, height = Screen:getWidth(), Screen:getHeight()
    local ok_run, result, err = pcall(loading.run, _("Loading chapter…"), function()
        local prepared, prep_err = prepare_chapter(client, server, chapter, {
            source_id = source_id_for(manga, opts.source),
            manga_id = manga_id_for(manga),
        })
        if not prepared then return nil, prep_err end
        return load_initial(client, server, chapter, prepared, settings.mode,
            width, height, settings.fit)
    end)
    opening = false
    if not ok_run then
        logger.warn("could not load chapter:", tostring(result))
        result, err = nil, { kind = "malformed" }
    end
    if not result then
        show_error_retry(err, function() M.open(opts) end, function()
            if type(opts.on_close) == "function" then pcall(opts.on_close) end
        end)
        return true
    end
    local ok_show, shown = pcall(show, opts, client, groups, group_index, result,
        settings, defaults)
    if not ok_show then
        logger.warn("could not open reader:", tostring(shown))
        if result.strip_view then result.strip_view:free() end
        if result.image_widget then result.image_widget:free() end
        if active_screen then active_screen = nil end
        UIManager:show(Notification:new{ text = _("Could not open the reader.") })
        if type(opts.on_close) == "function" then pcall(opts.on_close) end
        return true
    end
    return shown
end

return M
