local _ = require("gettext")
local UIManager = require("ui/uimanager")
local ConfirmBox = require("ui/widget/confirmbox")
local InfoMessage = require("ui/widget/infomessage")

local Client = require("modules/manga/api/client")
local queries = require("modules/manga/api/queries")
local models = require("modules/manga/api/models")
local SourcesStore = require("modules/manga/store/sources")
local SourceModel = require("modules/manga/ui/sources_model")
local errors = require("modules/manga/ui/errors")
local loading = require("modules/manga/ui/loading")
local utils = require("common/utils")
local plugin_root = require("common/plugin_root")
local logger = require("common/zen_logger").new("manga_sources")

local M = {}

local active_picker

function M.open(server)
    if active_picker then return true end
    if type(server) ~= "table" or type(server.base_url) ~= "string" or server.base_url == "" then
        return false
    end
    local client = Client.new(server)
    local sources, err = loading.run(_("Loading sources…"), function()
        local data, request_err = client:graphql(queries.sources())
        if data then
            local list = models.sources_from_response(data)
            local ok_store, store_err = pcall(SourcesStore.replaceAll, list)
            if not ok_store then logger.warn("could not cache sources", store_err) end
            return list, nil
        end
        local ok_cached, cached = pcall(SourcesStore.list)
        if ok_cached and type(cached) == "table" and #cached > 0 then
            return cached, request_err
        end
        return nil, request_err
    end)

    if type(sources) ~= "table" then
        UIManager:show(ConfirmBox:new{
            text = errors.message(err),
            ok_text = _("Retry"),
            cancel_text = _("Close"),
            ok_callback = function() M.open(server) end,
        })
        return true
    end

    local visible = SourceModel.filter(sources, server)
    local ok_last, last_used = pcall(SourcesStore.last_used)
    local last_used_id = ok_last and type(last_used) == "table" and last_used.id or nil
    visible = SourceModel.order(visible, last_used_id)

    if #visible == 0 then
        local message = #sources == 0
            and _("No sources — install extensions on your Suwayomi server.")
            or _("No sources match the current language/NSFW filters.")
        UIManager:show(ConfirmBox:new{
            text = message,
            ok_text = _("Open Manga settings"),
            cancel_text = _("Close"),
            ok_callback = function()
                local Manga = require("modules/manga")
                if type(Manga.openSettings) == "function" then Manga.openSettings() end
            end,
        })
        return true
    end

    local items = {}
    for _i, source in ipairs(visible) do
        items[#items + 1] = {
            text = SourceModel.label(source),
            secondary_text = SourceModel.detail(source),
            keep_open = true,
            bold = last_used_id ~= nil and tostring(source.id) == tostring(last_used_id),
            _manga_source = source,
        }
    end
    -- A list row keeps the existing Favorites/Refresh footer intact while
    -- making the download queue reachable offline.
    table.insert(items, 1, {
        text = _("Downloads"),
        secondary_text = _("Downloaded chapters and queue"),
        keep_open = true,
        _manga_action = "downloads",
    })

    local settings_icon = plugin_root
        and utils.resolveLocalIcon(plugin_root .. "/icons/", "settings_cog") or nil
    local footer_buttons = {}
    if not settings_icon then
        footer_buttons[#footer_buttons + 1] = {
            text = _("Settings"), keep_open = true, _manga_action = "settings",
        }
    end
    footer_buttons[#footer_buttons + 1] = {
        text = _("Favorites"), keep_open = true, _manga_action = "favorites",
    }
    footer_buttons[#footer_buttons + 1] = {
        text = _("Refresh"), keep_open = true, _manga_action = "refresh",
    }
    local show_settings = function()
        local Manga = require("modules/manga")
        if type(Manga.openSettings) == "function" then Manga.openSettings() end
    end
    local picker
    picker = require("common/ui/zen_menu_picker"){
        title = _("Manga Sources"),
        items = items,
        footer_buttons = footer_buttons,
        title_action_icon = settings_icon,
        title_action_keep_open = true,
        title_action_callback = settings_icon and show_settings or nil,
        on_select = function(item)
            if type(item) ~= "table" then return end
            if item._manga_action == "settings" then
                show_settings()
                return
            end
            if item._manga_action == "favorites" then
                local ok_library, library = pcall(require, "modules/manga/ui/library_screen")
                if ok_library and type(library) == "table" and type(library.open) == "function" then
                    library.open(server)
                end
                return
            end
            if item._manga_action == "downloads" then
                local ok_downloads, downloads = pcall(require, "modules/manga/ui/downloads_screen")
                if ok_downloads and type(downloads) == "table"
                        and type(downloads.open) == "function" then
                    downloads.open(server)
                end
                return
            end
            if item._manga_action == "refresh" then
                if picker and type(picker.onCancelOrClose) == "function" then
                    picker:onCancelOrClose()
                end
                UIManager:nextTick(function() M.open(server) end)
                return
            end
            local source = item._manga_source
            if not source then return end
            pcall(SourcesStore.touch, source.id)
            require("modules/manga/ui/browse_screen").open(source, server)
        end,
        on_close = function()
            if active_picker == picker then active_picker = nil end
        end,
    }
    active_picker = picker
    -- Also clear on teardown paths that bypass closeDialog, so the Manga tab
    -- never stays blocked behind a stale picker reference.
    local orig_on_close_widget = picker.onCloseWidget
    picker.onCloseWidget = function(self, ...)
        if active_picker == picker then active_picker = nil end
        if orig_on_close_widget then return orig_on_close_widget(self, ...) end
    end
    if err then
        UIManager:show(InfoMessage:new{
            text = _("Could not refresh sources; showing the cached list."),
        })
    end
    return true
end

return M
