-- Series detail screen: cover, metadata, description, favorite toggle and the
-- entry point to the chapter list. M3 loads details and chapters in one
-- fetchMangaAndChapters call so the chapter list opens without another wait.
local _ = require("gettext")
local Blitbuffer = require("ffi/blitbuffer")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local Notification = require("ui/widget/notification")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local StandalonePage = require("modules/filebrowser/patches/standalone_page")
local Client = require("modules/manga/api/client")
local queries = require("modules/manga/api/queries")
local models = require("modules/manga/api/models")
local Covers = require("modules/manga/cache/covers")
local Library = require("modules/manga/store/library")
local Progress = require("modules/manga/store/progress")
local sync = require("modules/manga/sync")
local chapters_model = require("modules/manga/ui/chapters_model")
local errors = require("modules/manga/ui/errors")
local loading = require("modules/manga/ui/loading")
local reader_model = require("modules/manga/ui/reader_model")
local icons = require("common/inline_icon_map")
local util = require("util")
local logger = require("common/zen_logger").new("manga_detail")

local Screen = Device.screen
local M = {}

local active_screen
local opening = false

local function trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
end

local function notify_changed(source_id, manga_id)
    local ok, book_source = pcall(require, "modules/manga/book_source")
    if ok and type(book_source) == "table"
            and type(book_source.notify_changed) == "function" then
        pcall(book_source.notify_changed, source_id, manga_id)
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

-- Pending read-state marks and exact local reader positions (including
-- page-0 long-strip offsets) both win over the fetched server chapter list.
local function apply_local_chapters(chapters)
    local pushes = Progress.pending_pushes()
    if pushes and #pushes > 0 then
        chapters_model.apply_pending(chapters, pushes)
    end
    local positions = Progress.positions_map()
    if positions then
        chapters_model.apply_positions(chapters, positions)
    end
    return chapters
end

local function merge_source(detail, source)
    local merged = {}
    if type(source) == "table" then
        for key, value in pairs(source) do merged[key] = value end
    end
    local ref = type(detail) == "table" and detail.source or nil
    if type(ref) == "table" then
        for _i, key in ipairs({ "id", "name", "lang", "display_name" }) do
            if type(merged[key]) ~= "string" or merged[key] == "" then
                merged[key] = ref[key]
            end
        end
    end
    if type(detail) == "table" and (type(merged.id) ~= "string" or merged.id == "") then
        merged.id = detail.source_id
    end
    local label = type(merged.display_name) == "string" and merged.display_name or ""
    if label == "" then
        local name = type(merged.name) == "string" and merged.name or ""
        local lang = type(merged.lang) == "string" and merged.lang or ""
        if name ~= "" then
            if lang ~= "" and lang ~= "localsourcelang" then
                label = name .. " (" .. lang:upper() .. ")"
            else
                label = name
            end
        end
    end
    merged.label = label ~= "" and label or nil
    return merged
end

local function status_label(status)
    local value = trim(status):upper()
    if value == "ONGOING" then return _("Ongoing") end
    if value == "COMPLETED" then return _("Completed") end
    if value == "HIATUS" then return _("Hiatus") end
    if value == "CANCELLED" then return _("Cancelled") end
    if value == "PUBLISHING" then return _("Publishing") end
    if value == "" or value == "UNKNOWN" then return nil end
    return trim(status)
end

local function placeholder(width, height)
    return FrameContainer:new{
        width = width,
        height = height,
        padding = 0,
        bordersize = 1,
        background = Blitbuffer.COLOR_LIGHT_GRAY,
        CenterContainer:new{
            dimen = Geom:new{ w = math.max(1, width - 2), h = math.max(1, height - 2) },
            TextWidget:new{
                text = "…",
                face = Font:getFace("smallinfofont", 16),
                padding = 0,
            },
        },
    }
end

local function set_cover(box, path, width, height)
    local old = box[1]
    if old then old:free() end
    box[1] = ImageWidget:new{
        file = path,
        file_do_cache = true,
        width = width,
        height = height,
        scale_factor = 0,
    }
end

local function screen_width(screen)
    return screen.inner_dimen and screen.inner_dimen.w or Screen:getWidth()
end

local function available_height(screen)
    return screen.available_height or (Screen:getHeight() - Screen:scaleBySize(120))
end

local function text_button(screen, text, callback, width, height, enabled)
    return Button:new{
        text = text,
        callback = callback,
        enabled = enabled ~= false,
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

function M.open(opts)
    if type(opts) ~= "table" then return false end
    local server = opts.server
    local manga = opts.manga
    if type(server) ~= "table" or type(manga) ~= "table" then return false end
    local manga_id = trim(manga.manga_id or manga.id)
    if manga_id == "" then return false end
    if active_screen or opening then return true end
    opening = true
    local client = Client.new(server)
    local ok_run, result, err = pcall(loading.run, _("Loading series…"), function()
        if server.push_read_state ~= false then
            local pending = Progress.pending_pushes()
            if pending and #pending > 0 then
                sync.flush(client)
            end
        end
        local document, variables = queries.fetchMangaAndChapters(manga_id)
        local response, request_err = client:graphql(document, variables)
        if not response then return nil, request_err end
        local detail, chapters = models.detail_from_response(response)
        if not detail then return nil, { kind = "malformed" } end
        apply_local_chapters(chapters)
        local cover_path
        if detail.thumbnail_url ~= "" then
            cover_path = Covers.get(client, server, detail.thumbnail_url)
        end
        return { detail = detail, chapters = chapters, cover_path = cover_path }, nil
    end)
    opening = false
    if not ok_run then
        logger.warn("could not load series:", tostring(result))
        result, err = nil, { kind = "malformed" }
    end
    local function cancel()
        if type(opts.on_close) == "function" then pcall(opts.on_close) end
    end
    if not result then
        show_error_retry(err, function() M.open(opts) end, cancel)
        return true
    end

    local detail = result.detail
    local source_id = detail.source_id
        or (type(opts.source) == "table" and opts.source.id) or nil
    local source = merge_source(detail, opts.source)
    local favorite = false
    if source_id then
        local ok_fav, is_favorite = pcall(Library.is_favorite, source_id, detail.id)
        if ok_fav and is_favorite == true then favorite = true end
    end

    local screen = Menu:new{
        name = "manga_detail",
        title = _("Series details"),
        item_table = {},
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_left_icon = "chevron.left",
    }
    screen.updateItems = function() end
    if screen.page_info_text then screen.page_info_text:setText("") end

    local state = {
        server = server,
        client = client,
        screen = screen,
        detail = detail,
        chapters = result.chapters,
        source = source,
        source_id = source_id,
        cover_path = result.cover_path,
        favorite = favorite,
        closed = false,
        busy = false,
    }

    local render, toggle_favorite

    local function set_favorite_label()
        local button = state.favorite_button
        if not button then return end
        local label = state.favorite
            and (icons.fav_remove .. "  " .. _("In favorites"))
            or (icons.fav_add .. "  " .. _("Add to favorites"))
        button:setText(label, state.info_w)
    end

    local function update_read_button()
        local button = state.read_button
        if not button then return end
        local target = state.read_target
        button:setText(icons.reading .. "  " .. (target and target.label or _("Read")),
            state.info_w)
        button.enabled = target ~= nil
    end

    toggle_favorite = function()
        if state.closed or state.busy then return end
        state.busy = true
        if state.favorite then
            -- Unfavoriting a series that is being read keeps its row and
            -- progress (so it stays in the regular Library/Continue); an
            -- unread favorite row is dropped.
            local ok, remove_err = Library.set_favorite(
                state.source_id, state.detail.id, false)
            if not ok then
                state.busy = false
                UIManager:show(InfoMessage:new{
                    text = _("Could not remove the favorite: %s"):format(tostring(remove_err)),
                })
                return
            end
            state.favorite = false
            set_favorite_label()
            notify_changed(state.source_id, state.detail.id)
            UIManager:setDirty(screen, "ui")
            UIManager:show(Notification:new{ text = _("Removed from favorites") })
        else
            local ok, add_err = Library.add({
                source_id = state.source_id,
                manga_id = state.detail.id,
                title = state.detail.title,
                author = state.detail.author,
                artist = state.detail.artist,
                description = state.detail.description,
                status = state.detail.status,
                genres = state.detail.genres,
                thumbnail_url = state.detail.thumbnail_url,
            })
            if not ok then
                state.busy = false
                UIManager:show(InfoMessage:new{
                    text = _("Could not add the favorite: %s"):format(tostring(add_err)),
                })
                return
            end
            state.favorite = true
            set_favorite_label()
            notify_changed(state.source_id, state.detail.id)
            UIManager:setDirty(screen, "ui")
            UIManager:show(Notification:new{ text = _("Added to favorites") })
        end
        state.busy = false
        if type(opts.on_favorite_changed) == "function" then
            pcall(opts.on_favorite_changed, state.favorite)
        end
    end

    local function refresh_read_target()
        if state.closed then return end
        apply_local_chapters(state.chapters)
        state.read_target = reader_model.continue_target(state.chapters)
        update_read_button()
        UIManager:setDirty(screen, "ui")
    end

    local open_chapters
    local function open_reader()
        if state.closed or state.busy then return end
        state.read_target = reader_model.continue_target(state.chapters)
        if not state.read_target then
            UIManager:show(Notification:new{ text = _("No chapters to read.") })
            return
        end
        local ok, reader_screen = pcall(require, "modules/manga/ui/reader_screen")
        if not (ok and type(reader_screen) == "table"
                and type(reader_screen.open) == "function") then
            logger.warn("could not load reader screen", reader_screen)
            UIManager:show(Notification:new{ text = _("Could not open the reader.") })
            return
        end
        local opened = reader_screen.open{
            server = state.server,
            manga = {
                id = state.detail.id,
                source_id = state.source_id,
                title = state.detail.title,
                author = state.detail.author,
                artist = state.detail.artist,
                description = state.detail.description,
                status = state.detail.status,
                genres = state.detail.genres,
                thumbnail_url = state.detail.thumbnail_url,
                chapters_total = state.detail.chapters_total or #state.chapters,
            },
            chapters = state.chapters,
            chapter = state.read_target.chapter,
            on_close = refresh_read_target,
            on_chapters = function() open_chapters() end,
        }
        if not opened then
            UIManager:show(Notification:new{ text = _("Could not open the reader.") })
        end
    end

    open_chapters = function()
        if state.closed then return end
        local ok, chapters_screen = pcall(require, "modules/manga/ui/chapters_screen")
        if not (ok and type(chapters_screen) == "table" and type(chapters_screen.open) == "function") then
            logger.warn("could not load chapters screen", chapters_screen)
            return
        end
        chapters_screen.open{
            server = state.server,
            manga = {
                id = state.detail.id,
                source_id = state.source_id,
                title = state.detail.title,
                author = state.detail.author,
                artist = state.detail.artist,
                description = state.detail.description,
                status = state.detail.status,
                genres = state.detail.genres,
                thumbnail_url = state.detail.thumbnail_url,
                chapters_total = state.detail.chapters_total or #state.chapters,
            },
            source = state.source,
            chapters = state.chapters,
            on_close = refresh_read_target,
        }
    end

    render = function()
        if state.closed then return end
        local width = screen_width(screen)
        local available_h = available_height(screen)
        local pad = Screen:scaleBySize(14)
        local gap = Screen:scaleBySize(14)
        local content_w = math.max(1, width - pad * 2)
        local cover_w = math.max(Screen:scaleBySize(120),
            math.min(math.floor(width * 0.27), Screen:scaleBySize(330)))
        local cover_h = math.floor(cover_w * 3 / 2)
        local info_w = math.max(1, content_w - cover_w - gap)
        state.cover_w, state.cover_h = cover_w, cover_h
        state.info_w = info_w

        local detail_ref = state.detail
        local title = detail_ref.title ~= "" and detail_ref.title
            or (type(manga.title) == "string" and manga.title ~= "" and manga.title)
            or _("Untitled")

        local cover_box = CenterContainer:new{
            dimen = Geom:new{ w = cover_w, h = cover_h },
            placeholder(cover_w, cover_h),
        }
        if state.cover_path then
            set_cover(cover_box, state.cover_path, cover_w, cover_h)
        end

        local info = VerticalGroup:new{ align = "left" }
        local function add_info(widget, space_before)
            if space_before and space_before > 0 and #info > 0 then
                info[#info + 1] = VerticalSpan:new{ width = space_before }
            end
            info[#info + 1] = widget
        end
        local title_face = Font:getFace("cfont", 24)
        local title_widget = TextBoxWidget:new{
            text = title,
            face = title_face,
            bold = true,
            width = info_w,
            alignment = "left",
        }
        -- Very long source titles must not push the action buttons off-screen.
        if title_widget:getAllLineCount() > 4 then
            local line_h = title_widget:getLineHeight()
            title_widget:free()
            title_widget = TextBoxWidget:new{
                text = title,
                face = title_face,
                bold = true,
                width = info_w,
                height = line_h * 4,
                height_overflow_show_ellipsis = true,
                alignment = "left",
            }
        end
        add_info(title_widget)
        local meta_face = Font:getFace("infofont", 16)
        local line_gap = Screen:scaleBySize(3)
        local function meta_line(text)
            return TextWidget:new{
                text = text,
                face = meta_face,
                max_width = info_w,
                truncate_with_ellipsis = true,
                padding = 0,
            }
        end
        if detail_ref.author ~= "" then
            add_info(meta_line(_("Author: %s"):format(detail_ref.author)), gap)
        end
        if detail_ref.artist ~= "" and detail_ref.artist ~= detail_ref.author then
            add_info(meta_line(_("Artist: %s"):format(detail_ref.artist)), line_gap)
        end
        local status = status_label(detail_ref.status)
        if status then
            add_info(meta_line(_("Status: %s"):format(status)), line_gap)
        end
        if state.source.label then
            add_info(meta_line(_("Source: %s"):format(state.source.label)), line_gap)
        end
        local chapter_total = detail_ref.chapters_total or #state.chapters
        if chapter_total and chapter_total > 0 then
            add_info(meta_line(_("Chapters: %d"):format(chapter_total)), line_gap)
        end
        local button_h = Screen:scaleBySize(42)
        -- Button's height is the label reference; its own padding and border add
        -- to the rendered size, so reserve the outer height in the layout math.
        local button_outer_h = button_h
            + 2 * (Screen:scaleBySize(8) + Screen:scaleBySize(1))
        state.favorite_button = nil
        local favorite_button = text_button(screen,
            state.favorite
                and (icons.fav_remove .. "  " .. _("In favorites"))
                or (icons.fav_add .. "  " .. _("Add to favorites")),
            function() toggle_favorite() end, info_w, button_h)
        state.favorite_button = favorite_button
        add_info(favorite_button, gap)
        local target = reader_model.continue_target(state.chapters)
        state.read_target = target
        local read_button = text_button(screen,
            icons.reading .. "  " .. (target and target.label or _("Read")),
            function() open_reader() end, info_w, button_h, target ~= nil)
        state.read_button = read_button
        add_info(read_button, gap)
        local info_h = info:getSize().h
        local header_h = math.max(cover_h, info_h)

        local genres_widget
        if type(detail_ref.genres) == "table" and #detail_ref.genres > 0 then
            local shown = {}
            local max_genres = 7
            for index = 1, math.min(#detail_ref.genres, max_genres) do
                shown[#shown + 1] = detail_ref.genres[index]
            end
            local text = _("Genres: %s"):format(table.concat(shown, " · "))
            if #detail_ref.genres > max_genres then
                text = text .. _("  +%d"):format(#detail_ref.genres - max_genres)
            end
            genres_widget = TextBoxWidget:new{
                text = text,
                face = Font:getFace("infofont", 16),
                width = content_w,
                alignment = "left",
            }
        end
        local genres_h = genres_widget and genres_widget:getSize().h or 0

        local plain = trim(util.htmlToPlainTextIfHtml(detail_ref.description or ""))
        local before_desc = pad + header_h
            + (genres_h > 0 and (gap + genres_h) or 0) + gap
        local desc_h = math.max(0, available_h - before_desc - gap - button_outer_h - pad)
        local desc_widget
        local desc_overflow = false
        if plain == "" then
            desc_widget = TextWidget:new{
                text = _("No description."),
                face = Font:getFace("infofont", 16),
                fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                padding = 0,
            }
            desc_h = desc_widget:getSize().h
        elseif desc_h >= Screen:scaleBySize(48) then
            desc_widget = TextBoxWidget:new{
                text = plain,
                face = Font:getFace("infofont", 17),
                width = content_w,
                height = desc_h,
                height_overflow_show_ellipsis = true,
            }
            desc_overflow = desc_widget:getAllLineCount() > desc_widget:getVisLineCount()
        else
            desc_widget = nil
            desc_h = 0
            desc_overflow = true
        end
        local used = before_desc + (desc_widget and (desc_h + gap) or 0)
            + button_outer_h + pad
        local spare = math.max(0, available_h - used)

        local body = VerticalGroup:new{
            VerticalSpan:new{ width = pad },
            HorizontalGroup:new{
                align = "top",
                cover_box,
                HorizontalSpan:new{ width = gap },
                info,
            },
        }
        if genres_widget then
            body[#body + 1] = VerticalSpan:new{ width = gap }
            body[#body + 1] = genres_widget
        end
        body[#body + 1] = VerticalSpan:new{ width = gap }
        if desc_widget then
            body[#body + 1] = desc_widget
            body[#body + 1] = VerticalSpan:new{ width = gap }
        end
        if spare > 0 then
            body[#body + 1] = VerticalSpan:new{ width = spare }
        end

        local more_button
        if desc_overflow and plain ~= "" then
            more_button = text_button(screen, icons.details .. "  " .. _("More"),
                function()
                    UIManager:show(TextViewer:new{
                        title = title,
                        title_multilines = true,
                        text = plain,
                    })
                end,
                math.floor((content_w - gap) / 2), button_h)
        end
        local chapters_button = text_button(screen,
            chapter_total and chapter_total > 0
                and _("Chapters (%d)"):format(chapter_total) or _("Chapters"),
            function() open_chapters() end,
            more_button and math.floor((content_w - gap) / 2) or content_w,
            button_h)
        local button_row
        if more_button then
            button_row = HorizontalGroup:new{
                more_button,
                HorizontalSpan:new{ width = gap },
                chapters_button,
            }
        else
            button_row = chapters_button
        end
        body[#body + 1] = CenterContainer:new{
            dimen = Geom:new{ w = width, h = button_outer_h },
            button_row,
        }
        body[#body + 1] = VerticalSpan:new{ width = pad }

        StandalonePage.mount_body(screen, body)
        UIManager:setDirty(screen, "ui")
    end

    function screen:onLeftButtonTap()
        return self:onClose()
    end

    local function cleanup()
        state.closed = true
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

    active_screen = screen
    UIManager:show(screen)
    render()
    return true
end

return M
