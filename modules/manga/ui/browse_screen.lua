local _ = require("gettext")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local Menu = require("ui/widget/menu")
local Button = require("ui/widget/button")
local CenterContainer = require("ui/widget/container/centercontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")
local Size = require("ui/size")

local StandalonePage = require("modules/filebrowser/patches/standalone_page")
local Client = require("modules/manga/api/client")
local queries = require("modules/manga/api/queries")
local models = require("modules/manga/api/models")
local Covers = require("modules/manga/cache/covers")
local CoverCell = require("modules/manga/ui/widgets/cover_cell")
local filters_model = require("modules/manga/ui/filters_model")
local filter_screen = require("modules/manga/ui/filter_screen")
local sort_screen = require("modules/manga/ui/sort_screen")
local detail_screen = require("modules/manga/ui/detail_screen")
local paging = require("modules/manga/ui/paging")
local errors = require("modules/manga/ui/errors")
local loading = require("modules/manga/ui/loading")
local SourcesStore = require("modules/manga/store/sources")
local icons = require("common/inline_icon_map")
local logger = require("common/zen_logger").new("manga_browse")

local Screen = Device.screen
local M = {}

local active_screen
local opening = false

local function trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
end

local function source_title(source)
    local title = source.display_name
    if type(title) ~= "string" or title == "" then title = source.name end
    return type(title) == "string" and title ~= "" and title or tostring(source.id or _("Manga"))
end

local function show_error(err)
    UIManager:show(InfoMessage:new{ text = errors.message(err) })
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

local function compute_layout(screen, has_chips)
    local width = screen.inner_dimen and screen.inner_dimen.w or Screen:getWidth()
    local available_h = screen.available_height or (Screen:getHeight() - Screen:scaleBySize(120))
    local pad = Screen:scaleBySize(8)
    local gap = Screen:scaleBySize(8)
    local columns = 3
    local cell_w = math.max(1, math.floor((width - pad * 2 - gap * (columns - 1)) / columns))
    local cover_h = math.floor(cell_w * 3 / 2)
    local title_h = Screen:scaleBySize(40)
    local cell_h = cover_h + title_h + Screen:scaleBySize(4)
    local footer_h = Screen:scaleBySize(54)
    local toolbar_h = Screen:scaleBySize(42)
    local chip_h = has_chips and Screen:scaleBySize(38) or 0
    local overhead = pad * 2 + toolbar_h + pad + footer_h
    if has_chips then overhead = overhead + chip_h + pad end
    local usable_h = available_h - overhead
    local rows = math.max(1, math.floor((usable_h + gap) / (cell_h + gap)))
    rows = math.min(rows, 4)
    return {
        width = width,
        available_h = available_h,
        pad = pad,
        gap = gap,
        columns = columns,
        cell_w = cell_w,
        cover_h = cover_h,
        title_h = title_h,
        cell_h = cell_h,
        footer_h = footer_h,
        toolbar_h = toolbar_h,
        chip_h = chip_h,
        rows = rows,
        per_page = columns * rows,
    }
end

local function open_manga_details(manga, source, server)
    detail_screen.open{ server = server, manga = manga, source = source }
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
            local path, err = Covers.get(state.client, state.server, entry.url)
            if path then
                local cell = state.cells[entry.index]
                if cell then
                    cell:setCover(path)
                    changed = true
                end
            elseif err then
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

local function add_unique(items, seen, list)
    for _i, manga in ipairs(list or {}) do
        if manga.id ~= nil and not seen[manga.id] then
            seen[manga.id] = true
            items[#items + 1] = manga
        end
    end
end

local function toolbar_button(screen, text, callback, max_width, height, font_size, bold)
    return Button:new{
        text = text,
        callback = callback,
        show_parent = screen,
        bordersize = Screen:scaleBySize(1),
        padding = Screen:scaleBySize(8),
        margin = 0,
        text_font_size = font_size or 17,
        text_font_bold = bold ~= false,
        max_width = max_width,
        avoid_text_truncation = false,
        height = height or Screen:scaleBySize(38),
    }
end

function M.open(source, server)
    if type(source) ~= "table" or type(server) ~= "table" then return false end
    if active_screen or opening then return true end
    opening = true
    local client = Client.new(server)
    -- Restore saved filters/sort only when a source has some; sources without
    -- saved state skip the extra filter-definition request entirely.
    local saved_row
    local ok_saved, saved_source = pcall(SourcesStore.get, source.id)
    if ok_saved and type(saved_source) == "table" then saved_row = saved_source end
    local has_saved = saved_row and (
        (type(saved_row.filters_json) == "string" and saved_row.filters_json ~= "")
        or (type(saved_row.sort) == "string" and saved_row.sort ~= ""))
    local saved_defs, saved_state
    if has_saved then
        local filters_doc, filter_vars = queries.sourceFilters(source.id)
        local filters_data = loading.run(_("Loading filters…"), function()
            return client:graphql(filters_doc, filter_vars)
        end)
        if filters_data then
            local defs = models.filters_from_response(filters_data)
            if defs then
                saved_defs = defs
                saved_state = filters_model.restore_saved(defs,
                    saved_row.filters_json, saved_row.sort)
            end
        else
            logger.warn("could not load source filters for saved preferences")
        end
    end
    local restored_state = saved_state or filters_model.new_state()
    local initial_type, initial_query, initial_changes = "POPULAR", nil, nil
    if type(saved_defs) == "table"
            and filters_model.has_overrides(restored_state) then
        initial_type = "SEARCH"
        initial_query = ""
        initial_changes = filters_model.changes(saved_defs, restored_state)
    end
    local initial_doc, initial_vars = queries.fetchSourceManga(
        source.id, initial_type, 1, initial_query, initial_changes)
    local data, err = loading.run(_("Loading manga…"), function()
        return client:graphql(initial_doc, initial_vars)
    end)
    opening = false
    if not data then
        show_error_retry(err, function() M.open(source, server) end)
        return true
    end
    local page = models.browse_from_response(data) or { mangas = {}, has_next_page = false }

    local label = source_title(source)
    local screen = Menu:new{
        name = "manga_browse",
        title = label,
        item_table = {},
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_left_icon = "chevron.left",
    }
    screen.updateItems = function() end
    -- The Menu footer belongs to Menu's own page model; our grid pages itself.
    if screen.page_info_text then screen.page_info_text:setText("") end

    local state = {
        source = source,
        server = server,
        client = client,
        screen = screen,
        label = label,
        items = {},
        seen_ids = {},
        page = 1,
        api_page = 1,
        has_next_page = page.has_next_page == true,
        browse_type = "POPULAR",
        query = "",
        filters_defs = saved_defs,
        filter_state = restored_state,
        filters_loading = false,
        last_good = {
            query = "",
            browse_type = "POPULAR",
            filter_state = filters_model.copy_state(restored_state),
        },
        cells = {},
        cover_requests = {},
        failed_covers = {},
        generation = 0,
        closed = false,
    }
    add_unique(state.items, state.seen_ids, page.mangas)

    local render, reload, fetch_next_page
    local open_search, open_filters, open_sort, toggle_mode, clear_all

    local function current_request()
        local filtered = state.query ~= ""
            or (type(state.filters_defs) == "table"
                and filters_model.has_overrides(state.filter_state))
        if filtered then
            local changes = type(state.filters_defs) == "table"
                and filters_model.changes(state.filters_defs, state.filter_state) or nil
            return "SEARCH", state.query, changes
        end
        return state.browse_type, nil, nil
    end

    local function request_page(page_number)
        local manga_type, query, filters = current_request()
        local document, variables = queries.fetchSourceManga(
            state.source.id, manga_type, page_number, query, filters)
        local text = state.query ~= "" and _("Searching…") or _("Loading manga…")
        local response, request_err = loading.run(text, function()
            return state.client:graphql(document, variables)
        end)
        if not response then return nil, request_err end
        local parsed = models.browse_from_response(response)
        if not parsed then return nil, { kind = "malformed" } end
        return parsed
    end

    local function update_title()
        local title = state.query ~= "" and _("Search: %s"):format(state.query) or state.label
        screen.title = title
        if screen.title_bar and type(screen.title_bar.setTitle) == "function" then
            screen.title_bar:setTitle(title, true)
        end
    end

    local function build_chips(layout)
        local chips = {}
        if state.query ~= "" then
            chips[#chips + 1] = {
                label = _("Search: %s"):format(state.query),
                on_tap = open_search,
            }
        end
        local defs = state.filters_defs
        if type(defs) == "table" then
            for _i, entry in ipairs(filters_model.active_entries(defs, state.filter_state, false)) do
                chips[#chips + 1] = {
                    label = entry.label or entry.name or _("Filter"),
                    on_tap = open_filters,
                }
            end
        end
        if #chips == 0 then return nil end
        local visible, overflow = {}, 0
        if #chips > 3 then
            for i = 1, 2 do visible[#visible + 1] = chips[i] end
            overflow = #chips - 2
        else
            visible = chips
        end
        local max_chip_w = math.max(1, math.floor(
            (layout.width - layout.pad * 2 - layout.gap * 2) / 3))
        local row = HorizontalGroup:new{}
        for i, chip in ipairs(visible) do
            if i > 1 then row[#row + 1] = HorizontalSpan:new{ width = layout.gap } end
            row[#row + 1] = toolbar_button(screen, chip.label, chip.on_tap,
                max_chip_w, layout.chip_h, 15, false)
        end
        if overflow > 0 then
            if #visible > 0 then row[#row + 1] = HorizontalSpan:new{ width = layout.gap } end
            row[#row + 1] = toolbar_button(screen, _("+%d more"):format(overflow),
                open_filters, max_chip_w, layout.chip_h, 15, false)
        end
        return CenterContainer:new{
            dimen = Geom:new{ w = layout.width, h = layout.chip_h },
            row,
        }
    end

    local function build_toolbar(layout)
        local active = state.query ~= ""
            or (type(state.filters_defs) == "table"
                and filters_model.has_overrides(state.filter_state))
        local count = 0
        local sort_text = icons.sort .. "  " .. _("Sort")
        if type(state.filters_defs) == "table" then
            count = filters_model.active_count(state.filters_defs, state.filter_state)
            local sort = filters_model.sort_info(state.filters_defs, state.filter_state)
            if sort and sort.overridden then
                sort_text = icons.sort .. "  " .. sort.label
            end
        end
        local filters_text = count > 0 and _("Filters (%d)"):format(count) or _("Filters")
        local specs = {
            { text = icons.search .. "  " .. _("Search"), callback = open_search },
            { text = icons.filter .. "  " .. filters_text, callback = open_filters },
            { text = sort_text, callback = open_sort },
        }
        if active then
            specs[#specs + 1] = {
                text = icons.clear .. "  " .. _("Clear"),
                callback = clear_all,
            }
        elseif state.source.supports_latest then
            specs[#specs + 1] = {
                text = state.browse_type == "LATEST" and _("Mode: Latest") or _("Mode: Popular"),
                callback = toggle_mode,
            }
        end
        local max_w = math.max(1, math.floor(
            (layout.width - layout.pad * 2 - layout.gap * (#specs - 1)) / #specs)
            - Screen:scaleBySize(4))
        local row = HorizontalGroup:new{}
        for i, spec in ipairs(specs) do
            if i > 1 then row[#row + 1] = HorizontalSpan:new{ width = layout.gap } end
            row[#row + 1] = toolbar_button(screen, spec.text, spec.callback,
                max_w, layout.toolbar_h - Screen:scaleBySize(4), 17, true)
        end
        return CenterContainer:new{
            dimen = Geom:new{ w = layout.width, h = layout.toolbar_h },
            row,
        }
    end

    render = function()
        if state.closed then return end
        update_title()
        local defs = state.filters_defs
        local active_entries = type(defs) == "table"
            and filters_model.active_entries(defs, state.filter_state, false) or {}
        local has_chips = state.query ~= "" or #active_entries > 0
        local layout = compute_layout(screen, has_chips)
        state.layout = layout

        local toolbar = build_toolbar(layout)
        local chips = has_chips and build_chips(layout) or nil

        cancel_cover_queue(state)
        state.cells = {}
        state.cover_requests = {}

        local fixed_h = layout.pad * 2 + layout.toolbar_h + layout.pad + layout.footer_h
            + (chips and (layout.chip_h + layout.pad) or 0)
        if #state.items == 0 then
            local is_filtered = state.query ~= "" or (type(defs) == "table"
                and filters_model.has_overrides(state.filter_state))
            local message = is_filtered
                and _("No manga matches the current filters or search.")
                or _("No manga found for this source.")
            local hint = is_filtered
                and _("Change the filters or clear the search to try again.") or nil
            local text = hint and (message .. "\n\n" .. hint) or message
            local message_box = TextBoxWidget:new{
                text = text,
                face = Font:getFace("infofont", 20),
                width = math.max(1, layout.width - layout.pad * 4),
                alignment = "center",
            }
            local body = VerticalGroup:new{
                VerticalSpan:new{ width = layout.pad },
                toolbar,
                VerticalSpan:new{ width = layout.pad },
            }
            if chips then
                body[#body + 1] = chips
                body[#body + 1] = VerticalSpan:new{ width = layout.pad }
            end
            body[#body + 1] = CenterContainer:new{
                dimen = Geom:new{
                    w = layout.width,
                    h = math.max(1, layout.available_h - fixed_h + layout.footer_h),
                },
                message_box,
            }
            body[#body + 1] = VerticalSpan:new{ width = layout.pad }
            StandalonePage.mount_body(screen, body)
            UIManager:setDirty(screen, "ui")
            return
        end

        local first = (state.page - 1) * layout.per_page + 1
        local last = math.min(first + layout.per_page - 1, #state.items)
        local rows = {}
        for row_index = 1, layout.rows do
            local row = HorizontalGroup:new{ HorizontalSpan:new{ width = layout.pad } }
            local has_cell = false
            for column = 1, layout.columns do
                local index = first + (row_index - 1) * layout.columns + (column - 1)
                local manga = index <= last and state.items[index] or nil
                if manga then
                    has_cell = true
                    local cell = CoverCell:new{
                        width = layout.cell_w,
                        height = layout.cell_h,
                        cover_width = layout.cell_w,
                        cover_height = layout.cover_h,
                        title_height = layout.title_h,
                        title = manga.title or "",
                        show_parent = screen,
                        on_tap = function()
                            open_manga_details(manga, state.source, state.server)
                        end,
                    }
                    state.cells[index] = cell
                    row[#row + 1] = cell
                    local url = manga.thumbnail_url
                    if type(url) == "string" and url ~= "" then
                        local cached = Covers.cached_path(state.server, url)
                        if cached then
                            cell:setCover(cached)
                        else
                            state.cover_requests[#state.cover_requests + 1] = {
                                index = index,
                                url = url,
                            }
                        end
                    end
                else
                    -- Empty slot: a zero-height span keeps the grid aligned.
                    -- (A childless CenterContainer crashes in paintTo.)
                    row[#row + 1] = HorizontalSpan:new{ width = layout.cell_w }
                end
                if column < layout.columns then
                    row[#row + 1] = HorizontalSpan:new{ width = layout.gap }
                end
            end
            if has_cell then
                rows[#rows + 1] = row
                if row_index < layout.rows then
                    rows[#rows + 1] = VerticalSpan:new{ width = layout.gap }
                end
            end
        end

        local total_pages = math.max(1, math.ceil(#state.items / layout.per_page))
        local page_text = tostring(state.page) .. " / "
            .. (state.has_next_page and "…" or tostring(total_pages))
        local prev_button = Button:new{
            text = _("Previous"),
            enabled = state.page > 1,
            callback = function() screen:onPrevPage() end,
            show_parent = screen,
            bordersize = 0,
            padding = Size.padding.button,
            max_width = math.floor(layout.width / 3),
        }
        local next_button = Button:new{
            text = _("Next"),
            enabled = state.has_next_page or state.page * layout.per_page < #state.items,
            callback = function() screen:onNextPage() end,
            show_parent = screen,
            bordersize = 0,
            padding = Size.padding.button,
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

        local grid = VerticalGroup:new(rows)
        local spare = math.max(0, layout.available_h - fixed_h - grid:getSize().h)
        local body = VerticalGroup:new{
            VerticalSpan:new{ width = layout.pad },
            toolbar,
            VerticalSpan:new{ width = layout.pad },
        }
        if chips then
            body[#body + 1] = chips
            body[#body + 1] = VerticalSpan:new{ width = layout.pad }
        end
        body[#body + 1] = grid
        body[#body + 1] = VerticalSpan:new{ width = spare }
        body[#body + 1] = footer
        body[#body + 1] = VerticalSpan:new{ width = layout.pad }
        StandalonePage.mount_body(screen, body)
        start_covers(state)
        UIManager:setDirty(screen, "ui")
    end

    reload = function()
        if state.closed then return false end
        local page_data, request_err = request_page(1)
        if not page_data then
            show_error_retry(request_err, function() reload() end, function()
                if state.closed then return end
                state.query = state.last_good.query
                state.browse_type = state.last_good.browse_type
                state.filter_state = filters_model.copy_state(state.last_good.filter_state)
                render()
            end)
            return false
        end
        state.items = {}
        state.seen_ids = {}
        add_unique(state.items, state.seen_ids, page_data.mangas)
        state.has_next_page = page_data.has_next_page == true
        state.page = 1
        state.api_page = 1
        state.last_good = {
            query = state.query,
            browse_type = state.browse_type,
            filter_state = filters_model.copy_state(state.filter_state),
        }
        if type(state.filters_defs) == "table" then
            local filters_json, sort_json = filters_model.encode_for_storage(
                state.filters_defs, state.filter_state)
            local ok_call, saved, save_err = pcall(SourcesStore.save_preferences,
                state.source.id, filters_json, sort_json)
            if not ok_call or saved == nil then
                logger.warn("could not save source preferences:", tostring(save_err or saved))
            end
        end
        -- Fill the first grid page when the source returns fewer items than fit
        -- (or the layout changes because of chips); the unfetched tail would
        -- otherwise be skipped on Next.
        local first_page_needed = compute_layout(screen, false).per_page
        local fill_ok, fill_err = paging.fill(first_page_needed,
            function() return #state.items end,
            function() return state.has_next_page end,
            function() return fetch_next_page() end)
        if not fill_ok then show_error(fill_err) end
        render()
        return true
    end

    local function load_filters(callback)
        if type(state.filters_defs) == "table" then
            callback(true)
            return
        end
        if state.filters_loading then return end
        state.filters_loading = true
        local document, variables = queries.sourceFilters(state.source.id)
        local response, request_err = loading.run(_("Loading filters…"), function()
            return state.client:graphql(document, variables)
        end)
        state.filters_loading = false
        if not response then
            show_error_retry(request_err, function() load_filters(callback) end)
            callback(false)
            return
        end
        local defs = models.filters_from_response(response)
        if not defs then
            show_error({ kind = "malformed" })
            callback(false)
            return
        end
        state.filters_defs = defs
        callback(true)
    end

    open_search = function()
        if state.closed then return end
        local createZenDialog = require("common/ui/zen_dialog")
        local dialog
        dialog = createZenDialog{
            title = _("Search %s"):format(state.label),
            input = state.query,
            input_hint = _("Title, author, …"),
            button_text = _("Search"),
            button_callback = function(dlg)
                local text = trim(dlg:getInputText())
                UIManager:close(dlg)
                if text == state.query and text == "" then return end
                UIManager:nextTick(function()
                    if state.closed then return end
                    state.query = text
                    reload()
                end)
            end,
        }
        UIManager:show(dialog)
        if type(dialog.onShowKeyboard) == "function" then dialog:onShowKeyboard() end
    end

    open_filters = function()
        if state.closed then return end
        load_filters(function(ok)
            if not ok or state.closed then return end
            if #state.filters_defs == 0 then
                UIManager:show(InfoMessage:new{ text = _("This source has no filters.") })
                return
            end
            filter_screen.open{
                source = state.source,
                defs = state.filters_defs,
                state = state.filter_state,
                on_apply = function(new_state)
                    if state.closed then return end
                    if filters_model.states_equal(state.filter_state, new_state) then return end
                    state.filter_state = new_state
                    reload()
                end,
            }
        end)
    end

    open_sort = function()
        if state.closed then return end
        load_filters(function(ok)
            if not ok or state.closed then return end
            if not filters_model.sort_info(state.filters_defs, state.filter_state) then
                UIManager:show(InfoMessage:new{ text = _("This source has no sort options.") })
                return
            end
            sort_screen.open{
                source = state.source,
                defs = state.filters_defs,
                state = state.filter_state,
                on_apply = function(new_state)
                    if state.closed then return end
                    if filters_model.states_equal(state.filter_state, new_state) then return end
                    state.filter_state = new_state
                    reload()
                end,
            }
        end)
    end

    clear_all = function()
        if state.closed then return end
        if state.query == "" and not filters_model.has_overrides(state.filter_state) then
            return
        end
        state.query = ""
        filters_model.reset(state.filter_state)
        reload()
    end

    toggle_mode = function()
        if state.closed or not state.source.supports_latest then return end
        state.browse_type = state.browse_type == "LATEST" and "POPULAR" or "LATEST"
        reload()
    end

    fetch_next_page = function()
        local page_data, request_err = request_page(state.api_page + 1)
        if not page_data then return nil, request_err end
        state.api_page = state.api_page + 1
        add_unique(state.items, state.seen_ids, page_data.mangas)
        state.has_next_page = page_data.has_next_page == true
        return true
    end

    function screen:onNextPage()
        if state.closed then return true end
        local per_page = state.layout.per_page
        local next_number = state.page + 1
        local first = (next_number - 1) * per_page + 1
        -- A grid page may cross an API-page boundary: load until the page's
        -- last item is available, or the source runs out.
        local ok, request_err = paging.fill(next_number * per_page,
            function() return #state.items end,
            function() return state.has_next_page end,
            function() return fetch_next_page() end)
        if not ok then
            show_error(request_err)
            return true
        end
        if first <= #state.items then
            state.page = next_number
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

    screen.close_callback = function()
        state.closed = true
        cancel_cover_queue(state)
        if active_screen == screen then active_screen = nil end
    end
    screen.onCloseWidget = function(self, ...)
        state.closed = true
        cancel_cover_queue(state)
        if active_screen == screen then active_screen = nil end
        return Menu.onCloseWidget(self, ...)
    end

    -- Sources whose API page is shorter than a grid page need an extra fetch
    -- before the first render, matching the Next-page fill.
    local initial_needed = compute_layout(screen, false).per_page
    if #state.items < initial_needed and state.has_next_page then
        local fill_ok, fill_err = paging.fill(initial_needed,
            function() return #state.items end,
            function() return state.has_next_page end,
            function() return fetch_next_page() end)
        if not fill_ok then show_error(fill_err) end
    end

    active_screen = screen
    UIManager:show(screen)
    render()
    return true
end

return M
