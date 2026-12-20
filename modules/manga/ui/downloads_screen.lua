-- Download queue screen: live progress for active jobs, finished CBZs that
-- open offline in the Manga reader, and retry/remove actions.
local _ = require("gettext")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local Notification = require("ui/widget/notification")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local lfs = require("libs/libkoreader-lfs")

local StandalonePage = require("modules/filebrowser/patches/standalone_page")
local DownloadsManager = require("modules/manga/downloads/manager")
local Progress = require("modules/manga/store/progress")
local chapters_model = require("modules/manga/ui/chapters_model")
local ChapterRow = require("modules/manga/ui/widgets/chapter_row")

local Screen = Device.screen
local M = {}

local active_screen
local opening = false

local function trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
end

local function format_bytes(bytes)
    local value = tonumber(bytes) or 0
    if value >= 1024 * 1024 then
        return string.format("%.1f MB", value / (1024 * 1024))
    end
    if value >= 1024 then
        return string.format("%.0f KB", value / 1024)
    end
    return tostring(math.floor(value)) .. " B"
end

local function compute_layout(screen)
    local width = screen.inner_dimen and screen.inner_dimen.w or Screen:getWidth()
    local available_h = screen.available_height
        or (Screen:getHeight() - Screen:scaleBySize(120))
    local pad = Screen:scaleBySize(8)
    local gap = Screen:scaleBySize(6)
    local row_h = Screen:scaleBySize(66)
    local footer_h = Screen:scaleBySize(54)
    local hint_h = Screen:scaleBySize(28)
    local usable_h = available_h - pad * 2 - hint_h - pad - footer_h
    local rows = math.max(3, math.floor((usable_h + gap) / (row_h + gap)))
    rows = math.min(rows, 12)
    return {
        width = width,
        available_h = available_h,
        pad = pad,
        gap = gap,
        row_h = row_h,
        footer_h = footer_h,
        hint_h = hint_h,
        rows = rows,
    }
end

local function row_status(row)
    if row.state == "done" then
        local parts = { _("Downloaded") }
        if row.bytes then parts[#parts + 1] = format_bytes(row.bytes) end
        return table.concat(parts, " · "), "✓"
    elseif row.state == "queued" then
        return _("Queued"), "…"
    elseif row.state == "downloading" then
        local percent = tonumber(row.percent) or 0
        if percent > 0 then
            return _("Downloading %d%%"):format(math.floor(percent)), "•"
        end
        return _("Starting…"), "•"
    end
    local error_text = trim(row.error)
    return error_text ~= "" and (_("Failed: %s"):format(error_text)) or _("Failed"), "!"
end

local function row_title(row)
    local title = trim(row.chapter_title)
    if title == "" then return _("Chapter") end
    return title
end

local function downloaded_chapters_for(row, rows)
    local chapters = {}
    local source_id = tostring(row.source_id or "")
    local manga_id = tostring(row.manga_id or "")
    for _i, item in ipairs(rows) do
        if item.state == "done" and tostring(item.source_id or "") == source_id
                and tostring(item.manga_id or "") == manga_id then
            chapters[#chapters + 1] = {
                id = item.chapter_id,
                name = item.chapter_title,
                chapter_number = item.chapter_number,
                scanlator = item.scanlator,
                page_count = item.page_count,
                is_read = false,
                last_page_read = 0,
            }
        end
    end
    local pending_by_id = {}
    local pushes = Progress.pending_pushes()
    if pushes and #pushes > 0 then
        chapters_model.apply_pending(chapters, pushes)
        for _i, push in ipairs(pushes) do
            pending_by_id[tostring(push.chapter_id)] = push
        end
    end
    local positions = Progress.positions_map()
    if positions then
        chapters_model.apply_positions(chapters, positions)
        for _i, chapter in ipairs(chapters) do
            local pos = positions[tostring(chapter.id)]
            local pending = pending_by_id[tostring(chapter.id)]
            if pos and pos.at_end and not (pending and pending.is_read == false) then
                chapter.is_read = true
            end
        end
    end
    return chapters
end

function M.open(server, opts)
    if active_screen or opening then return true end
    if type(server) ~= "table" then return false end
    opts = type(opts) == "table" and opts or {}
    local initial_items, load_err = DownloadsManager.list()
    if not initial_items then
        UIManager:show(InfoMessage:new{
            text = _("Could not load downloads: %s"):format(tostring(load_err)),
        })
        return true
    end

    local screen = Menu:new{
        name = "manga_downloads",
        title = _("Downloads"),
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
        screen = screen,
        items = initial_items,
        page = 1,
        layout = compute_layout(screen),
        closed = false,
        unsubscribe = nil,
    }

    local render, activate, confirm_remove

    local function refresh()
        if state.closed then return end
        local list, err = DownloadsManager.list()
        if list then
            state.items = list
        elseif err then
            UIManager:show(Notification:new{
                text = _("Could not refresh downloads: %s"):format(tostring(err)),
            })
        end
        render()
    end

    local function open_chapter(row)
        if state.closed then return end
        local chapters = downloaded_chapters_for(row, state.items)
        if #chapters == 0 then
            UIManager:show(Notification:new{ text = _("The downloaded file is missing.") })
            return
        end
        local ok, reader_screen = pcall(require, "modules/manga/ui/reader_screen")
        if not (ok and type(reader_screen) == "table"
                and type(reader_screen.open) == "function") then
            UIManager:show(Notification:new{ text = _("Could not open the reader.") })
            return
        end
        local opened = reader_screen.open{
            server = state.server,
            manga = {
                id = row.manga_id,
                source_id = row.source_id,
                title = row.series_title,
                author = row.author,
            },
            chapters = chapters,
            chapter_id = row.chapter_id,
            on_close = function()
                if state.closed then return end
                refresh()
            end,
        }
        if not opened then
            UIManager:show(Notification:new{ text = _("Could not open the reader.") })
        end
    end

    activate = function(row)
        if state.closed or type(row) ~= "table" then return end
        if row.state == "done" then
            if type(row.path) ~= "string" or lfs.attributes(row.path, "mode") ~= "file" then
                local retried, retry_err = DownloadsManager.retry(row.chapter_id, state.server)
                if retried then
                    UIManager:show(Notification:new{ text = _("File missing — re-downloading…") })
                else
                    UIManager:show(Notification:new{
                        text = tostring(retry_err or _("Could not start the download.")),
                    })
                end
                return
            end
            open_chapter(row)
        elseif row.state == "error" then
            local retried, retry_err = DownloadsManager.retry(row.chapter_id, state.server)
            if retried then
                UIManager:show(Notification:new{ text = _("Retrying download…") })
            else
                UIManager:show(Notification:new{
                    text = tostring(retry_err or _("Could not start the download.")),
                })
            end
        elseif row.state == "queued" then
            UIManager:show(Notification:new{ text = _("Queued — hold to cancel.") })
        else
            UIManager:show(Notification:new{ text = _("Downloading — hold to cancel.") })
        end
    end

    confirm_remove = function(row)
        if state.closed or type(row) ~= "table" then return end
        local is_done = row.state == "done"
        local is_active = row.state == "downloading" or row.state == "queued"
        local text, ok_text
        if is_done then
            text = _("Delete this downloaded chapter? The CBZ file is removed from the library.")
            ok_text = _("Delete")
        elseif is_active then
            text = _("Cancel this download?")
            ok_text = _("Cancel download")
        else
            text = _("Remove this failed download from the list?")
            ok_text = _("Remove")
        end
        UIManager:show(ConfirmBox:new{
            text = text,
            ok_text = ok_text,
            cancel_text = _("Keep"),
            ok_callback = function()
                local ok, err = DownloadsManager.remove(row.chapter_id)
                if not ok then
                    UIManager:show(InfoMessage:new{
                        text = _("Could not remove the download: %s"):format(tostring(err)),
                    })
                elseif is_done then
                    UIManager:show(Notification:new{ text = _("Download deleted") })
                elseif is_active then
                    UIManager:show(Notification:new{ text = _("Download cancelled") })
                else
                    UIManager:show(Notification:new{ text = _("Download removed") })
                end
                refresh()
            end,
        })
    end

    render = function()
        if state.closed then return end
        local layout = state.layout
        local items = state.items
        local total_pages = math.max(1, math.ceil(math.max(#items, 1) / layout.rows))
        state.page = math.max(1, math.min(state.page, total_pages))
        local content_w = layout.width - layout.pad * 2

        local body = VerticalGroup:new{ VerticalSpan:new{ width = layout.pad } }
        if #items == 0 then
            local message = TextBoxWidget:new{
                text = _("No downloads yet.") .. "\n\n"
                    .. _("Open a series, go to its chapter list and tap the download icon next to a chapter. Downloaded chapters are saved as CBZ books in your library and can be read offline."),
                face = Font:getFace("infofont", 20),
                width = math.max(1, layout.width - layout.pad * 4),
                alignment = "center",
            }
            body[#body + 1] = CenterContainer:new{
                dimen = Geom:new{
                    w = layout.width,
                    h = math.max(1, layout.available_h - layout.pad * 2),
                },
                message,
            }
            body[#body + 1] = VerticalSpan:new{ width = layout.pad }
            StandalonePage.mount_body(screen, body)
            UIManager:setDirty(screen, "ui")
            return
        end

        local hint = TextBoxWidget:new{
            text = _("Tap to read offline · Hold to delete"),
            face = Font:getFace("smallinfofont", 14),
            width = content_w,
            alignment = "center",
        }
        body[#body + 1] = CenterContainer:new{
            dimen = Geom:new{ w = layout.width, h = layout.hint_h },
            hint,
        }
        body[#body + 1] = VerticalSpan:new{ width = layout.pad }

        local first = (state.page - 1) * layout.rows + 1
        local last = math.min(first + layout.rows - 1, #items)
        local rows = {}
        for index = first, last do
            local row = items[index]
            local status_text, marker = row_status(row)
            local series = trim(row.series_title)
            local meta = series ~= "" and (status_text .. " · " .. series) or status_text
            rows[#rows + 1] = ChapterRow:new{
                width = layout.width,
                height = layout.row_h,
                title = row_title(row),
                meta = meta,
                marker = marker,
                read = false,
                group = row,
                on_tap = function(selected) activate(selected) end,
                on_hold = function(selected) confirm_remove(selected) end,
            }
            if index < last then
                rows[#rows + 1] = VerticalSpan:new{ width = layout.gap }
            end
        end
        local list = VerticalGroup:new(rows)
        local used_h = layout.pad * 2 + layout.hint_h + layout.pad + layout.footer_h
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
        if state.closed then return true end
        local total_pages = math.max(1, math.ceil(#state.items / state.layout.rows))
        if state.page < total_pages then
            state.page = state.page + 1
            render()
        end
        return true
    end

    function screen:onPrevPage()
        if state.closed or state.page <= 1 then return true end
        state.page = state.page - 1
        render()
        return true
    end

    function screen:onLeftButtonTap()
        return self:onClose()
    end

    local function cleanup()
        if state.closed then return end
        state.closed = true
        if state.unsubscribe then
            state.unsubscribe()
            state.unsubscribe = nil
        end
        if active_screen == screen then active_screen = nil end
    end
    screen.close_callback = function()
        cleanup()
        if type(opts.on_close) == "function" then pcall(opts.on_close) end
    end
    screen.onCloseWidget = function(self, ...)
        cleanup()
        return Menu.onCloseWidget(self, ...)
    end

    active_screen = screen
    state.unsubscribe = DownloadsManager.subscribe(function()
        if state.closed then return end
        local stack = UIManager._window_stack
        if type(stack) == "table" then
            for index = #stack, 1, -1 do
                local widget = stack[index] and stack[index].widget
                if widget == screen then break end
                if widget and widget.covers_fullscreen then return end
            end
        end
        refresh()
    end)
    UIManager:show(screen)
    render()
    return true
end

return M
