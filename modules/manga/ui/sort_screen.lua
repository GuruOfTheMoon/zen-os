-- modules/manga/ui/sort_screen.lua
-- Sort chooser for a source's SortFilter (values + direction) or its
-- SelectFilter sort control. Applies on close, like the filter sheet.

local _ = require("gettext")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")

local icons = require("common/inline_icon_map")
local filters_model = require("modules/manga/ui/filters_model")

local M = {}

local function source_title(source)
    source = type(source) == "table" and source or {}
    local title = source.display_name
    if type(title) ~= "string" or title == "" then title = source.name end
    return type(title) == "string" and title ~= "" and title or _("Manga")
end

function M.open(opts)
    opts = type(opts) == "table" and opts or {}
    local defs = type(opts.defs) == "table" and opts.defs or {}
    local working = filters_model.copy_state(opts.state)
    local info = filters_model.sort_info(defs, working)
    if not info then return false end

    local closed = false
    local menu

    local function refresh(page)
        local current = filters_model.sort_info(defs, working)
        if not current then return end
        local items = {}
        for index, value in ipairs(current.node.values or {}) do
            local selected = current.index == index - 1
            items[#items + 1] = {
                text = value ~= "" and value or _("Default"),
                mandatory = selected and icons.check or "",
                bold = selected,
                _kind = "value",
                _index = index - 1,
            }
        end
        if current.kind == "sort" then
            local ascending = current.ascending == true
            items[#items + 1] = {
                text = _("Reverse order"),
                mandatory = ascending and icons.check or "",
                bold = ascending,
                _kind = "reverse",
            }
        end
        local target = page or menu.page or 1
        menu:switchItemTable(current.node.name or _("Sort"), items, 1)
        target = math.min(target, menu.page_num or 1)
        if target > 1 then menu:onGotoPage(target) end
    end

    local function finish()
        if closed then return end
        closed = true
        local result = filters_model.copy_state(working)
        UIManager:close(menu)
        if type(opts.on_apply) == "function" then
            UIManager:nextTick(function() opts.on_apply(result) end)
        end
    end

    local function on_select(item)
        if type(item) ~= "table" or not item._kind then return true end
        local current = filters_model.sort_info(defs, working)
        if not current then
            finish()
            return true
        end
        if item._kind == "value" then
            filters_model.set_sort(defs, working, item._index, current.ascending)
            finish()
        elseif item._kind == "reverse" then
            filters_model.set_sort(defs, working, current.index or 0,
                not current.ascending)
            refresh()
        end
        return true
    end

    menu = Menu:new{
        name = "manga_sort",
        title = info.node.name or _("Sort"),
        item_table = {},
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_left_icon = "chevron.left",
        is_enable_shortcut = false,
    }
    refresh(1)
    if menu.title_bar and type(menu.title_bar.setSubTitle) == "function" then
        menu.title_bar:setSubTitle(source_title(opts.source), true)
    end

    function menu:onMenuSelect(item)
        return on_select(item)
    end
    function menu:onLeftButtonTap()
        finish()
        return true
    end
    function menu:onClose()
        finish()
        return true
    end
    function menu:onCloseAllMenus()
        finish()
        return true
    end
    local orig_onCloseWidget = menu.onCloseWidget
    function menu:onCloseWidget(...)
        closed = true
        if orig_onCloseWidget then return orig_onCloseWidget(self, ...) end
    end

    UIManager:show(menu)
    return true
end

return M
