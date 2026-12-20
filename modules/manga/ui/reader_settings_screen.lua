-- Per-series reader settings menu. Changes are saved to the series override
-- as they are tapped; the reader applies the final settings when the menu
-- closes so mode/fit switches happen on a clean screen.
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local _ = require("gettext")

local M = {}

local function copy(values)
    return {
        mode = values.mode,
        direction = values.direction,
        fit = values.fit,
        auto_advance = values.auto_advance == true,
    }
end

function M.open(opts)
    if type(opts) ~= "table" then return false end
    local defaults = copy(opts.defaults or {})
    local current = copy(opts.settings or defaults)
    local menu
    local closed = false

    local function finish()
        if closed then return end
        closed = true
        UIManager:close(menu)
        if type(opts.on_close) == "function" then
            pcall(opts.on_close, copy(current))
        end
    end

    local function save_current()
        if type(opts.save) == "function" then
            local ok, err = opts.save(copy(current))
            if not ok then
                UIManager:show(InfoMessage:new{
                    text = _("Could not save reader settings: %s"):format(tostring(err)),
                })
            end
        end
    end

    local function changed()
        save_current()
        menu:updateItems(1)
    end

    local function reset()
        current = copy(defaults)
        if type(opts.clear) == "function" then
            local ok, err = opts.clear()
            if not ok then
                UIManager:show(InfoMessage:new{
                    text = _("Could not reset reader settings: %s"):format(tostring(err)),
                })
            end
        end
        menu:updateItems(1)
    end

    menu = Menu:new{
        name = "manga_reader_settings",
        title = _("Reader settings"),
        item_table = {
            {
                text_func = function()
                    return _("Reading mode") .. ": "
                        .. (current.mode == "strip" and _("Long strip") or _("Paged"))
                end,
                callback = function()
                    current.mode = current.mode == "strip" and "paged" or "strip"
                    changed()
                end,
            },
            {
                text_func = function()
                    return _("Reading direction") .. ": "
                        .. (current.direction == "ltr" and _("Left to right") or _("Right to left"))
                end,
                callback = function()
                    current.direction = current.direction == "ltr" and "rtl" or "ltr"
                    changed()
                end,
            },
            {
                text_func = function()
                    return _("Fit mode (paged)") .. ": "
                        .. (current.fit == "page" and _("Fit page") or _("Fit width"))
                end,
                callback = function()
                    current.fit = current.fit == "page" and "width" or "page"
                    changed()
                end,
            },
            {
                text_func = function()
                    return _("Auto-advance chapters") .. ": "
                        .. (current.auto_advance and _("On") or _("Off"))
                end,
                callback = function()
                    current.auto_advance = not current.auto_advance
                    changed()
                end,
            },
            {
                text = _("Reset series settings"),
                callback = reset,
            },
            {
                text = _("Close"),
                callback = finish,
            },
        },
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_left_icon = "chevron.left",
        is_enable_shortcut = false,
    }
    menu:updateItems(1)
    menu.onLeftButtonTap = function()
        finish()
        return true
    end
    menu.onClose = function()
        finish()
        return true
    end

    UIManager:show(menu)
    return true
end

return M
