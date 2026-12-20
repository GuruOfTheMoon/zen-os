-- Local favorites library: a cover grid over the SQLite manga_library rows.
-- Tapping a cover opens the series detail; removing a favorite there refreshes
-- the grid on return.
local _ = require("gettext")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local lfs = require("libs/libkoreader-lfs")

local StandalonePage = require("modules/filebrowser/patches/standalone_page")
local Client = require("modules/manga/api/client")
local Covers = require("modules/manga/cache/covers")
local Library = require("modules/manga/store/library")
local SourcesStore = require("modules/manga/store/sources")
local detail_screen = require("modules/manga/ui/detail_screen")
local CoverCell = require("modules/manga/ui/widgets/cover_cell")

local Screen = Device.screen
local M = {}

local active_screen

local function compute_layout(screen)
    local width = screen.inner_dimen and screen.inner_dimen.w or Screen:getWidth()
    local available_h = screen.available_height
        or (Screen:getHeight() - Screen:scaleBySize(120))
    local pad = Screen:scaleBySize(8)
    local gap = Screen:scaleBySize(8)
    local columns = 3
    local footer_h = Screen:scaleBySize(54)
    local title_h = Screen:scaleBySize(40)
    local subtitle_h = Screen:scaleBySize(22)
    local extra_h = Screen:scaleBySize(4)
    local usable_h = available_h - pad * 2 - footer_h
    local width_cell = math.floor((width - pad * 2 - gap * (columns - 1)) / columns)
    local rows = 2
    local cell_h_max = math.floor((usable_h - gap) / rows)
    local by_height = math.floor(
        (cell_h_max - title_h - subtitle_h - extra_h) * 2 / 3)
    local cell_w = math.max(Screen:scaleBySize(90), math.min(width_cell, by_height))
    local cover_h = math.floor(cell_w * 3 / 2)
    local cell_h = cover_h + title_h + subtitle_h + extra_h
    if pad * 2 + rows * cell_h + gap * (rows - 1) + footer_h > available_h then
        rows = 1
        cell_w = width_cell
        cover_h = math.floor(cell_w * 3 / 2)
        cell_h = cover_h + title_h + subtitle_h + extra_h
    end
    return {
        width = width,
        available_h = available_h,
        pad = pad,
        gap = gap,
        columns = columns,
        cell_w = cell_w,
        cover_h = cover_h,
        title_h = title_h,
        subtitle_h = subtitle_h,
        cell_h = cell_h,
        rows = rows,
        footer_h = footer_h,
        per_page = columns * rows,
        grid_w = cell_w * columns + gap * (columns - 1),
    }
end

local function toolbar_button(screen, text, callback, max_width, height)
    return Button:new{
        text = text,
        callback = callback,
        show_parent = screen,
        bordersize = 0,
        padding = Screen:scaleBySize(8),
        margin = 0,
        text_font_size = 17,
        text_font_bold = true,
        avoid_text_truncation = false,
        max_width = max_width,
        height = height,
    }
end

local function source_names_by_id()
    local by_id = {}
    local ok, sources = pcall(SourcesStore.list)
    if ok and type(sources) == "table" then
        for _i, source in ipairs(sources) do
            if source.id ~= nil then
                local label = type(source.display_name) == "string" and source.display_name ~= ""
                    and source.display_name
                    or (type(source.name) == "string" and source.name or "")
                if label ~= "" then by_id[tostring(source.id)] = label end
            end
        end
    end
    return by_id
end

local function cover_path_for(server, item)
    if type(item.cover_path) == "string" and item.cover_path ~= ""
            and lfs.attributes(item.cover_path, "mode") == "file" then
        return item.cover_path
    end
    if type(item.thumbnail_url) == "string" and item.thumbnail_url ~= "" then
        return Covers.cached_path(server, item.thumbnail_url)
    end
end

local function cancel_cover_queue(state)
    state.generation = (state.generation or 0) + 1
    state.cover_queue = {}
end

local function process_cover_queue(state, generation)
    if state.closed or state.generation ~= generation then return end
    local queue = state.cover_queue
    local processed = 0
    local changed = false
    while #queue > 0 and processed < 2 do
        local entry = table.remove(queue, 1)
        if not state.failed_covers[entry.url] then
            local path = Covers.get(state.client, state.server, entry.url)
            if path then
                local cell = state.cells[entry.index]
                if cell then
                    cell:setCover(path)
                    changed = true
                end
            else
                state.failed_covers[entry.url] = true
            end
            processed = processed + 1
        end
    end
    if changed then UIManager:setDirty(state.screen, "ui") end
    if #queue > 0 and not state.closed then
        UIManager:scheduleIn(0.01, function() process_cover_queue(state, generation) end)
    end
end

local function start_covers(state)
    cancel_cover_queue(state)
    local list = {}
    for _i, entry in ipairs(state.cover_requests) do
        if not state.failed_covers[entry.url] then
            list[#list + 1] = entry
        end
    end
    state.cover_queue = list
    if #list > 0 then
        local generation = state.generation
        UIManager:scheduleIn(0, function() process_cover_queue(state, generation) end)
    end
end

function M.open(server, opts)
    if active_screen then return true end
    if type(server) ~= "table" then return false end
    opts = type(opts) == "table" and opts or {}
    local items, err = Library.list()
    if not items then
        UIManager:show(InfoMessage:new{
            text = _("Could not load favorites: %s"):format(tostring(err)),
        })
        return true
    end

    local screen = Menu:new{
        name = "manga_library",
        title = _("Favorites"),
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
        client = Client.new(server),
        screen = screen,
        items = items,
        sources_by_id = source_names_by_id(),
        page = 1,
        cells = {},
        cover_requests = {},
        failed_covers = {},
        generation = 0,
        closed = false,
    }

    local render

    local function open_detail(item)
        if state.closed then return end
        local source = state.sources_by_id[tostring(item.source_id)]
        detail_screen.open{
            server = state.server,
            manga = item,
            source = source and { id = item.source_id, display_name = source, name = source } or nil,
            on_close = function()
                if not state.closed then
                    local refreshed, list_err = Library.list()
                    if refreshed then
                        state.items = refreshed
                        state.failed_covers = {}
                        render()
                    elseif list_err then
                        UIManager:show(InfoMessage:new{
                            text = _("Could not load favorites: %s"):format(tostring(list_err)),
                        })
                    end
                end
            end,
        }
    end

    render = function()
        if state.closed then return end
        local layout = compute_layout(screen)
        state.layout = layout
        cancel_cover_queue(state)
        state.cells = {}
        state.cover_requests = {}

        local body = VerticalGroup:new{ VerticalSpan:new{ width = layout.pad } }
        if #state.items == 0 then
            local message = TextBoxWidget:new{
                text = _("No favorites yet.") .. "\n\n"
                    .. _("Open a series from a source and tap Add to favorites."),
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

        local total_pages = math.max(1, math.ceil(#state.items / layout.per_page))
        state.page = math.max(1, math.min(state.page, total_pages))
        local first = (state.page - 1) * layout.per_page + 1
        local last = math.min(first + layout.per_page - 1, #state.items)

        local grid_rows = {}
        for row_index = 1, layout.rows do
            local row = HorizontalGroup:new{}
            local has_cell = false
            for column = 1, layout.columns do
                local index = first + (row_index - 1) * layout.columns + (column - 1)
                local item = index <= last and state.items[index] or nil
                if column > 1 then
                    row[#row + 1] = HorizontalSpan:new{ width = layout.gap }
                end
                if item then
                    has_cell = true
                    local source_label = state.sources_by_id[tostring(item.source_id)] or ""
                    local cell = CoverCell:new{
                        width = layout.cell_w,
                        height = layout.cell_h,
                        cover_width = layout.cell_w,
                        cover_height = layout.cover_h,
                        title_height = layout.title_h,
                        title = item.title or "",
                        subtitle = source_label,
                        show_parent = screen,
                        on_tap = function() open_detail(item) end,
                    }
                    state.cells[index] = cell
                    row[#row + 1] = cell
                    local path = cover_path_for(state.server, item)
                    if path then
                        cell:setCover(path)
                    elseif type(item.thumbnail_url) == "string" and item.thumbnail_url ~= "" then
                        state.cover_requests[#state.cover_requests + 1] = {
                            index = index,
                            url = item.thumbnail_url,
                        }
                    end
                else
                    -- Empty slot: a zero-height span keeps the grid aligned.
                    -- (A childless CenterContainer crashes in paintTo.)
                    row[#row + 1] = HorizontalSpan:new{ width = layout.cell_w }
                end
            end
            if has_cell then
                grid_rows[#grid_rows + 1] = CenterContainer:new{
                    dimen = Geom:new{ w = layout.width, h = layout.cell_h },
                    row,
                }
                if row_index < layout.rows then
                    grid_rows[#grid_rows + 1] = VerticalSpan:new{ width = layout.gap }
                end
            end
        end
        local grid = VerticalGroup:new(grid_rows)

        local page_text = tostring(state.page) .. " / " .. tostring(total_pages)
        local prev_button = toolbar_button(screen, _("Previous"),
            function() screen:onPrevPage() end, math.floor(layout.width / 3), nil)
        local next_button = toolbar_button(screen, _("Next"),
            function() screen:onNextPage() end, math.floor(layout.width / 3), nil)
        prev_button:enableDisable(state.page > 1)
        next_button:enableDisable(state.page < total_pages)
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

        local used_h = layout.pad * 2 + grid:getSize().h + layout.footer_h
        local spare = math.max(0, layout.available_h - used_h)
        body[#body + 1] = grid
        body[#body + 1] = VerticalSpan:new{ width = spare }
        body[#body + 1] = footer
        body[#body + 1] = VerticalSpan:new{ width = layout.pad }
        StandalonePage.mount_body(screen, body)
        start_covers(state)
        UIManager:setDirty(screen, "ui")
    end

    function screen:onNextPage()
        if state.closed then return true end
        local total_pages = math.max(1, math.ceil(#state.items / state.layout.per_page))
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
        state.closed = true
        cancel_cover_queue(state)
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
    UIManager:show(screen)
    render()
    return true
end

return M
