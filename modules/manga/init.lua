local logger = require("common/zen_logger").new("manga")
local _ = require("gettext")

local M = {}

local function get_plugin()
    local plugin = rawget(_G, "__ZEN_UI_PLUGIN")
    if type(plugin) == "table" then return plugin end
    local ok, loader = pcall(require, "pluginloader")
    if not ok or type(loader) ~= "table" then return nil end
    local loaded = loader.loaded_plugins
    if type(loaded) == "table" then
        plugin = loaded.zenos or loaded.zen_ui
        if type(plugin) == "table" then return plugin end
    end
    if type(loader.getPluginInstance) == "function" then
        for _i, name in ipairs({ "zenos", "zen_ui" }) do
            local ok_plugin, instance = pcall(loader.getPluginInstance, loader, name)
            if ok_plugin and type(instance) == "table" then return instance end
        end
    end
end

local function get_config()
    local plugin = get_plugin()
    if plugin and type(plugin.config) == "table" then return plugin.config end
    local ok, manager = pcall(require, "config/manager")
    if ok and type(manager) == "table" and type(manager.get) == "function" then
        return manager.get()
    end
end

function M.server()
    local cfg = get_config()
    local server = cfg and cfg.manga and cfg.manga.server
    return type(server) == "table" and server or {}
end

function M.isConfigured()
    local base_url = M.server().base_url
    return type(base_url) == "string" and base_url ~= ""
end

function M.openSettings()
    local plugin = get_plugin()
    if not plugin then return false end
    return require("modules/settings/zen_settings_page").show(plugin, {
        path = { { key = "_zen_settings_root", value = "manga" } },
    })
end

function M.open()
    if not M.isConfigured() then
        local UIManager = require("ui/uimanager")
        UIManager:show(require("ui/widget/confirmbox"):new{
            text = _("No manga server is configured. Set the Suwayomi server URL in Manga settings."),
            ok_text = _("Set up server"),
            cancel_text = _("Cancel"),
            ok_callback = function() M.openSettings() end,
        })
        return true
    end
    local ok, screen = pcall(require, "modules/manga/ui/sources_screen")
    if not ok or type(screen) ~= "table" or type(screen.open) ~= "function" then
        logger.warn("could not load sources screen", screen)
        return false
    end
    local cfg = get_config()
    local opened, err = pcall(screen.open, M.server(), cfg)
    if not opened then
        logger.warn("could not open sources screen", err)
        return false
    end
    return true
end

return M
