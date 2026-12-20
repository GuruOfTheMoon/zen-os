-- modules/manga/ui/filter_screen.lua
-- Full-screen filter sheet generated from a source's filter definitions.
-- Changes are edited on a working copy and applied when the sheet closes.

local _ = require("gettext")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")

local icons = require("common/inline_icon_map")
local createZenDialog = require("common/ui/zen_dialog")
local openPicker = require("common/ui/zen_menu_picker")
local filters_model = require("modules/manga/ui/filters_model")
local sort_screen = require("modules/manga/ui/sort_screen")

local M = {}

local TRISTATE_NEXT = { IGNORE = "INCLUDE", INCLUDE = "EXCLUDE", EXCLUDE = "IGNORE" }

local function trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
end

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
    local title_text = source_title(opts.source)
    local stack = { { path = {}, nodes = defs, title = _("Filters") } }
    local closed = false
    local menu

    local function active_entries()
        return filters_model.active_entries(defs, working, true)
    end

    local function group_summary(path)
        local labels, count = {}, 0
        for _i, entry in ipairs(active_entries()) do
            local matches = #entry.path > #path
            if matches then
                for i = 1, #path do
                    if entry.path[i] ~= path[i] then
                        matches = false
                        break
                    end
                end
            end
            if matches then
                count = count + 1
                if count <= 2 then labels[#labels + 1] = entry.label end
            end
        end
        if count == 0 then return "" end
        local text = table.concat(labels, ", ")
        if count > 2 then text = text .. " +" .. tostring(count - 2) end
        return text
    end

    local function leaf_path(parent_path, position)
        local path = {}
        for i = 1, #parent_path do path[i] = parent_path[i] end
        path[#path + 1] = position
        return path
    end

    local function build_items(nodes, parent_path)
        local items = {}
        if #parent_path == 0 then
            items[#items + 1] = {
                text = icons.clear .. "  " .. _("Reset filters"),
                dim = not filters_model.has_overrides(working),
                _kind = "reset",
            }
        end
        for position, node in ipairs(nodes) do
            if type(node) == "table" then
                local path = leaf_path(parent_path, position)
                if node.kind ~= "separator" then
                    if node.kind == "header" then
                        items[#items + 1] = {
                            text = node.name or "",
                            select_enabled = false,
                            dim = true,
                        }
                    elseif node.kind == "group" then
                        local summary = group_summary(path)
                        items[#items + 1] = {
                            text = node.name or _("Filters"),
                            mandatory = summary ~= ""
                                and (summary .. "  " .. icons.arrow_right) or icons.arrow_right,
                            mandatory_dim = summary == "",
                            bold = summary ~= "",
                            _kind = "group",
                            _node = node,
                            _path = path,
                        }
                    elseif node.kind == "checkbox" then
                        local value = filters_model.get_value(defs, working, path) == true
                        items[#items + 1] = {
                            text = node.name or "",
                            mandatory = value and icons.check or "",
                            bold = value,
                            _kind = "checkbox",
                            _node = node,
                            _path = path,
                        }
                    elseif node.kind == "tristate" then
                        local value = filters_model.get_value(defs, working, path)
                        local label = value == "INCLUDE" and _("Include")
                            or value == "EXCLUDE" and _("Exclude")
                            or _("Ignore")
                        items[#items + 1] = {
                            text = node.name or "",
                            mandatory = label,
                            mandatory_dim = value == "IGNORE",
                            bold = value ~= "IGNORE",
                            _kind = "tristate",
                            _node = node,
                            _path = path,
                        }
                    elseif node.kind == "text" then
                        local value = filters_model.get_value(defs, working, path) or ""
                        items[#items + 1] = {
                            text = node.name or "",
                            mandatory = value ~= "" and value or _("Not set"),
                            mandatory_dim = value == "",
                            bold = filters_model.is_overridden(defs, working, path),
                            _kind = "text",
                            _node = node,
                            _path = path,
                        }
                    elseif node.kind == "sort" or node.kind == "select" then
                        local value = filters_model.get_value(defs, working, path)
                        items[#items + 1] = {
                            text = node.name or "",
                            mandatory = filters_model.label_for(node, value),
                            bold = filters_model.is_overridden(defs, working, path),
                            _kind = node.kind,
                            _node = node,
                            _path = path,
                        }
                    end
                end
            end
        end
        return items
    end

    local function refresh(page)
        local top = stack[#stack]
        local items = build_items(top.nodes, top.path)
        local target = page or menu.page or 1
        menu:switchItemTable(top.title, items, 1)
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

    local function go_back()
        if closed then return true end
        if #stack > 1 then
            table.remove(stack)
            refresh(1)
            return true
        end
        finish()
        return true
    end

    local function open_select_picker(item)
        local node = item._node
        local values = type(node.values) == "table" and node.values or {}
        if #values == 0 then
            UIManager:show(InfoMessage:new{ text = _("This filter has no values.") })
            return
        end
        local current = tonumber(filters_model.get_value(defs, working, item._path)) or 0
        local picker_items = {}
        for index, value in ipairs(values) do
            local label = value ~= "" and value or _("Default")
            picker_items[#picker_items + 1] = {
                text = label .. (index - 1 == current and ("  " .. icons.check) or ""),
                _index = index - 1,
            }
        end
        openPicker{
            title = node.name or _("Select"),
            items = picker_items,
            on_select = function(choice)
                if choice and choice._index ~= nil then
                    filters_model.set_value(defs, working, item._path, choice._index)
                    refresh()
                end
            end,
        }
    end

    local function open_text_dialog(item)
        local node = item._node
        local current = filters_model.get_value(defs, working, item._path) or ""
        local dialog = createZenDialog{
            title = node.name or _("Filter"),
            input = current,
            input_hint = _("Enter a value"),
            button_text = _("Apply"),
            button_callback = function(dialog)
                local value = trim(dialog:getInputText())
                filters_model.set_value(defs, working, item._path, value)
                UIManager:close(dialog)
                refresh()
            end,
        }
        UIManager:show(dialog)
        if type(dialog.onShowKeyboard) == "function" then dialog:onShowKeyboard() end
    end

    local function open_sort_picker()
        sort_screen.open{
            source = opts.source,
            defs = defs,
            state = working,
            on_apply = function(new_state)
                working = new_state
                refresh()
            end,
        }
    end

    local function on_select(item)
        if type(item) ~= "table" or not item._kind then return true end
        if item._kind == "reset" then
            if filters_model.has_overrides(working) then
                filters_model.reset(working)
                refresh(1)
            end
            return true
        end
        if item._kind == "group" then
            stack[#stack + 1] = {
                path = item._path,
                nodes = item._node.children or {},
                title = item._node.name or _("Filters"),
            }
            refresh(1)
            return true
        elseif item._kind == "checkbox" then
            local value = filters_model.get_value(defs, working, item._path) == true
            filters_model.set_value(defs, working, item._path, not value)
            refresh()
        elseif item._kind == "tristate" then
            local value = filters_model.get_value(defs, working, item._path) or "IGNORE"
            filters_model.set_value(defs, working, item._path,
                TRISTATE_NEXT[value] or "INCLUDE")
            refresh()
        elseif item._kind == "select" then
            open_select_picker(item)
        elseif item._kind == "text" then
            open_text_dialog(item)
        elseif item._kind == "sort" then
            open_sort_picker()
        end
        return true
    end

    menu = Menu:new{
        name = "manga_filters",
        title = _("Filters"),
        item_table = build_items(defs, {}),
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_left_icon = "chevron.left",
        is_enable_shortcut = false,
    }
    menu:updateItems(1)
    if menu.title_bar and type(menu.title_bar.setSubTitle) == "function" then
        menu.title_bar:setSubTitle(title_text, true)
    end

    function menu:onMenuSelect(item)
        return on_select(item)
    end
    function menu:onLeftButtonTap()
        return go_back()
    end
    function menu:onClose()
        return go_back()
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
