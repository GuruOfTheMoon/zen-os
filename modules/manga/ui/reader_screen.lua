-- Paged RTL reader for one series. Pages are fetched per chapter, cached on
-- disk, rendered fit-width with vertical panning for tall pages, and read
-- progress is queued per page (flushed when the reader closes).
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

local Client = require("modules/manga/api/client")
local models = require("modules/manga/api/models")
local pages = require("modules/manga/cache/pages")
local queries = require("modules/manga/api/queries")
local Library = require("modules/manga/store/library")
local Progress = require("modules/manga/store/progress")
local sync = require("modules/manga/sync")
local chapters_model = require("modules/manga/ui/chapters_model")
local errors = require("modules/manga/ui/errors")
local loading = require("modules/manga/ui/loading")
local reader_model = require("modules/manga/ui/reader_model")
local icons = require("common/inline_icon_map")
local logger = require("common/zen_logger").new("manga_reader")

local Screen = Device.screen
local M = {}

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

local function decode_page_image(path, max_w, max_h)
    local ok_render, original = pcall(RenderImage.renderImageFile, RenderImage, path, false)
    if not ok_render or not original then
        return nil, { kind = "malformed", message = "could not decode page image" }
    end
    local orig_w, orig_h = original:getWidth(), original:getHeight()
    if orig_w <= 0 or orig_h <= 0 then
        original:free()
        return nil, { kind = "malformed", message = "empty page image" }
    end
    -- Fit width for legible manga pages; very tall pages are capped in height
    -- (shortcut: they are scaled, not sliced; M5 adds long-strip slicing).
    local target_w, target_h = reader_model.page_dimensions(orig_w, orig_h, max_w, max_h)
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

local function load_chapter(client, server, chapter, max_w, max_h)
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
    local page_count = #payload.pages
    chapter.page_count = page_count
    local page = reader_model.resume_page(chapter, page_count)
    pcall(pages.prune, server, chapter.id)
    local path, download_err = pages.get(client, server, chapter.id, payload.pages[page + 1])
    if not path then return nil, download_err end
    local widget, decode_err = decode_page_image(path, max_w, max_h)
    if not widget then return nil, decode_err end
    return {
        chapter = chapter,
        pages = payload.pages,
        page_count = page_count,
        page = page,
        image_widget = widget,
    }
end

local function show(opts, client, groups, group_index, initial)
    local server = opts.server
    local manga = opts.manga
    local chapters = opts.chapters
    local width, height = Screen:getWidth(), Screen:getHeight()

    local source_id = trim(manga.source_id
        or (type(opts.source) == "table" and opts.source.id) or "")
    local manga_id = trim(manga.id or manga.manga_id)
    local library_row
    if source_id ~= "" and manga_id ~= "" then
        local ok_row, row = pcall(Library.get_by_manga, source_id, manga_id)
        if ok_row and type(row) == "table" then library_row = row end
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
        page_count = initial.page_count,
        page = initial.page,
        image_widget = initial.image_widget,
        library = library_row,
        push_enabled = server.push_read_state ~= false,
        hud_visible = true,
        hud_top_h = 0,
        hud_bottom_h = 0,
        page_turns = 0,
        preload_fn = nil,
        preloading = false,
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
    screen[1] = state.image_widget

    local function cancel_preload()
        if state.preload_fn then
            UIManager:unschedule(state.preload_fn)
            state.preload_fn = nil
        end
    end

    local function schedule_preload()
        cancel_preload()
        if state.closed or state.closing then return end
        -- shortcut: prefetch runs on the UI thread; a slow link can stall taps
        -- for the next page download. Move it to a worker if that shows up.
        state.preload_fn = function()
            state.preload_fn = nil
            if state.closed or state.closing or state.preloading then return end
            state.preloading = true
            local chapter = state.chapter
            for offset = 1, 2 do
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

    local function record_progress(page)
        local chapter = state.chapter
        local count = state.page_count
        local progress = reader_model.progress_after(chapter, page, count)
        chapter.last_page_read = progress.page
        chapter.is_read = progress.is_read
        chapter.last_read_at = os.time()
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
        return progress
    end

    local update_hud
    local open_group
    local show_page
    local next_page
    local prev_page
    local show_end_prompt

    close_reader = function(action)
        if state.closed or state.closing then return true end
        state.closing = true
        cancel_preload()
        local kept
        if state.push_enabled then
            local pending = Progress.pending_pushes()
            if pending and #pending > 0 then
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
        local page_text = TextWidget:new{
            text = tostring(state.page + 1) .. " / " .. tostring(state.page_count),
            face = Font:getFace("infofont", 15),
            padding = 0,
        }
        local inner_w = width - 2 * (bar_pad + border)
        local title_w = math.max(Screen:scaleBySize(80),
            inner_w - close_btn:getSize().w - page_text:getSize().w - 2 * gap)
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
                cancel_callback = function() state.prompt_open = false end,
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
                cancel_callback = function() state.prompt_open = false end,
            }
        end
        state.prompt_open = true
        UIManager:show(prompt)
    end

    next_page = function()
        if state.closed or state.closing then return end
        if state.page < state.page_count - 1 then
            show_page(state.page + 1)
        else
            record_progress(state.page)
            show_end_prompt()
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
        local url = state.pages[target + 1]
        if not url then return end
        local chapter = state.chapter
        local ok_run, result, err = pcall(loading.run, _("Loading page…"), function()
            local path, download_err = pages.get(state.client, state.server,
                chapter.id, url)
            if not path then return nil, download_err end
            local widget, decode_err = decode_page_image(path, width, height)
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
        local group = state.groups[index]
        if not group then return end
        local target = reader_model.group_target(group)
        if not target then return end
        local chapter = target.chapter
        local ok_run, result, err = pcall(loading.run, _("Loading chapter…"), function()
            return load_chapter(state.client, state.server, chapter, width, height)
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
            if result.image_widget then result.image_widget:free() end
            return
        end
        local old = state.image_widget
        state.chapter = chapter
        state.group_index = index
        state.pages = result.pages
        state.page_count = result.page_count
        state.page = result.page
        state.image_widget = result.image_widget
        screen[1] = result.image_widget
        if old then old:free() end
        state.page_turns = 0
        update_hud()
        cancel_preload()
        UIManager:setDirty(screen, "full", nil, true)
        schedule_preload()
    end

    function screen:onTap(_, ges)
        if state.closed or state.closing then return true end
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
        local action = reader_model.tap_action(zone, true)
        if action == "hud" then
            set_hud_visible(not state.hud_visible)
            UIManager:setDirty(screen, "ui", nil, true)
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
        pan_dy = (ges and ges.relative and ges.relative.y) or 0
        return true
    end

    function screen:onPanRelease(_, _ges)
        if state.closed or state.closing then return true end
        local dy = pan_dy
        pan_dy = 0
        if math.abs(dy) >= 1 and state.image_widget then
            state.image_widget:panBy(0, -dy)
        end
        return true
    end

    function screen:onSwipe(_, ges)
        if state.closed or state.closing or not state.image_widget then return true end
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
        cancel_preload()
        if active_screen == screen then active_screen = nil end
        state.image_widget = nil
        if not state.notified then
            state.notified = true
            if type(opts.on_close) == "function" then pcall(opts.on_close) end
        end
    end

    active_screen = screen
    update_hud()
    UIManager:show(screen)
    -- Resuming at a saved page (or opening a one-page chapter) is progress too:
    -- it keeps Continue ordered and lets a single-page chapter become read.
    if state.page > 0 or state.page_count <= 1 then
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

    local width, height = Screen:getWidth(), Screen:getHeight()
    local ok_run, result, err = pcall(loading.run, _("Loading chapter…"), function()
        return load_chapter(client, server, chapter, width, height)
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
    result.chapter = chapter
    local ok_show, shown = pcall(show, opts, client, groups, group_index, result)
    if not ok_show then
        logger.warn("could not open reader:", tostring(shown))
        if active_screen then active_screen = nil end
        UIManager:show(Notification:new{ text = _("Could not open the reader.") })
        if type(opts.on_close) == "function" then pcall(opts.on_close) end
        return true
    end
    return shown
end

return M
