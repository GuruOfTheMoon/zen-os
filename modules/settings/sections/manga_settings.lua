-- settings/sections/manga_settings.lua
-- Manga settings items for ZenOS (Zen Settings > Manga).

local _ = require("gettext")
local T = require("ffi/util").template
local UIManager = require("ui/uimanager")
local MangaPassword = require("config/manga_password")
local ReaderOptions = require("modules/manga/reader_options")
local MangaConfig = require("modules/manga/config")

local M = {}

local SERVER_LANGUAGES = { "all", "en", "de" }

local function trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
end

function M.normalizeBaseUrl(value)
    return (trim(value):gsub("/+$", ""))
end

function M.maskedPassword(value)
    value = tostring(value or "")
    if value == "" then return _("Not set") end
    if #value <= 4 then return "••••" end
    return "••••" .. value:sub(-4)
end

function M.connectionErrorMessage(err)
    local kind = type(err) == "table" and err.kind or nil
    if kind == "offline" then
        return _("Could not reach the manga server.")
    elseif kind == "unauthorized" then
        return _("Authentication failed. Check the username and password.")
    elseif kind == "forbidden" then
        return _("The manga server refused the request.")
    elseif kind == "rate_limited" then
        return _("The manga server is rate limiting requests. Try again later.")
    elseif kind == "server" then
        return _("The manga server reported an error.")
    elseif kind == "graphql" then
        return type(err) == "table" and type(err.message) == "string" and err.message ~= ""
            and err.message or _("The manga server rejected the request.")
    elseif kind == "malformed" then
        return _("The manga server returned an unexpected response.")
    elseif kind == "not_found" then
        return _("The manga server endpoint was not found. Check the server URL.")
    elseif kind == "invalid_url" then
        return _("The manga server URL is invalid. Check the server URL in Manga settings.")
    end
    return _("Could not reach the manga server.")
end

local function ensure_server(config)
    if type(config.manga) ~= "table" then config.manga = {} end
    local manga = config.manga
    if type(manga.server) ~= "table" then manga.server = {} end
    local server = manga.server
    if type(server.base_url) ~= "string" then server.base_url = "" end
    if server.auth_mode ~= "basic_auth" then server.auth_mode = "none" end
    if type(server.username) ~= "string" then server.username = "" end
    if server.language ~= "all" and server.language ~= "en" and server.language ~= "de" then
        server.language = "en"
    end
    if type(server.show_nsfw) ~= "boolean" then server.show_nsfw = true end
    if type(server.push_read_state) ~= "boolean" then server.push_read_state = true end
    return server
end

local function ensure_reader(config)
    if type(config.manga) ~= "table" then config.manga = {} end
    local reader = ReaderOptions.from_config(config)
    config.manga.reader = reader
    return reader
end

local function ensure_downloads(config)
    if type(config.manga) ~= "table" then config.manga = {} end
    if type(config.manga.downloads) ~= "table" then config.manga.downloads = {} end
    local downloads = config.manga.downloads
    if type(downloads.directory) ~= "string" then downloads.directory = "" end
    return downloads
end

local function ensure_performance(config)
    if type(config.manga) ~= "table" then config.manga = {} end
    local normalized = MangaConfig.read(config)
    config.manga.preload_pages = normalized.preload_pages
    if type(config.manga.cache) ~= "table" then config.manga.cache = {} end
    config.manga.cache.cover_max_mb = normalized.cover_max_mb
    config.manga.cache.page_max_mb = normalized.page_max_mb
    return config.manga
end

function M.build(ctx)
    ctx = ctx or {}
    local config = type(ctx.config) == "table" and ctx.config or {}
    local plugin = ctx.plugin
    local server = ensure_server(config)
    local reader = ensure_reader(config)
    local downloads = ensure_downloads(config)
    local performance = ensure_performance(config)

    local function save(touchmenu_instance)
        if plugin then plugin:saveConfig() end
        if touchmenu_instance and type(touchmenu_instance.updateItems) == "function" then
            touchmenu_instance:updateItems()
        end
    end

    local function edit_text(opts, touchmenu_instance)
        local InputDialog = require("ui/widget/inputdialog")
        local dialog
        dialog = InputDialog:new{
            title = opts.title,
            description = opts.description,
            input = opts.value or "",
            input_hint = opts.hint,
            buttons = {{
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        opts.on_save(dialog:getInputText())
                        UIManager:close(dialog)
                        save(touchmenu_instance)
                    end,
                },
            }},
        }
        UIManager:show(dialog)
        if type(dialog.onShowKeyboard) == "function" then dialog:onShowKeyboard() end
    end

    local function edit_password(touchmenu_instance)
        local InputDialog = require("ui/widget/inputdialog")
        local dlg
        dlg = InputDialog:new{
            title = _("Suwayomi password"),
            description = _("The password is stored locally as plain text and is never logged."),
            input = MangaPassword.get(),
            text_type = "password",
            buttons = {{
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(dlg) end,
                },
                {
                    text = _("Save"),
                    is_enter_default = true,
                    callback = function()
                        local value = MangaPassword.clean(dlg:getInputText())
                        if not value then
                            UIManager:show(require("ui/widget/infomessage"):new{
                                text = _("Enter a valid Suwayomi password without spaces."),
                            })
                            return
                        end
                        if not MangaPassword.save(value) then
                            UIManager:show(require("ui/widget/infomessage"):new{
                                text = _("The Suwayomi password could not be saved."),
                            })
                            return
                        end
                        UIManager:close(dlg)
                        if touchmenu_instance and type(touchmenu_instance.updateItems) == "function" then
                            touchmenu_instance:updateItems()
                        end
                    end,
                },
            }},
        }
        UIManager:show(dlg)
        if type(dlg.onShowKeyboard) == "function" then dlg:onShowKeyboard() end
    end

    local function test_connection()
        local InfoMessage = require("ui/widget/infomessage")
        local function show(text)
            UIManager:show(InfoMessage:new{ text = text })
        end

        if server.base_url == "" then
            show(_("Set the Manga server URL first."))
            return
        end

        local ok_client, Client = pcall(require, "modules/manga/api/client")
        local ok_queries, queries = pcall(require, "modules/manga/api/queries")
        if not (ok_client and type(Client) == "table" and type(Client.new) == "function"
                and ok_queries and type(queries) == "table" and type(queries.aboutServer) == "function") then
            show(_("Manga API is not available."))
            return
        end

        local ok_new, client = pcall(Client.new, server)
        if not ok_new or type(client) ~= "table" or type(client.graphql) ~= "function" then
            show(_("Manga API is not available."))
            return
        end

        local function run_query()
            return client:graphql(queries.aboutServer())
        end
        local ok_loading, loading = pcall(require, "modules/manga/ui/loading")
        local ok_graphql, data, err
        if ok_loading and type(loading) == "table" and type(loading.run) == "function" then
            ok_graphql, data, err = pcall(function()
                return loading.run(_("Connecting…"), run_query)
            end)
        else
            ok_graphql, data, err = pcall(run_query)
        end
        if ok_graphql then
            local about = type(data) == "table" and data.aboutServer or nil
            local version = type(about) == "table" and about.version or nil
            if version ~= nil and tostring(version) ~= "" then
                show(T(_("Connected to Suwayomi %1"), tostring(version)))
                return
            end
        end
        show(M.connectionErrorMessage(err))
    end

    local language_items = (function()
        local labels = {
            all = _("All languages"),
            en = _("English"),
            de = _("German"),
        }
        local entries = {}
        for _i, option_code in ipairs(SERVER_LANGUAGES) do
            local code = option_code
            entries[#entries + 1] = {
                text = labels[code],
                radio = true,
                checked_func = function() return server.language == code end,
                callback = function(touchmenu_instance)
                    server.language = code
                    save(touchmenu_instance)
                end,
            }
        end
        return entries
    end)()

    local mode_items = {
        {
            text = _("Paged"),
            radio = true,
            checked_func = function() return reader.mode == "paged" end,
            callback = function(touchmenu_instance)
                reader.mode = "paged"
                save(touchmenu_instance)
            end,
        },
        {
            text = _("Long strip"),
            radio = true,
            checked_func = function() return reader.mode == "strip" end,
            callback = function(touchmenu_instance)
                reader.mode = "strip"
                save(touchmenu_instance)
            end,
        },
    }
    local direction_items = {
        {
            text = _("Right to left"),
            radio = true,
            checked_func = function() return reader.direction == "rtl" end,
            callback = function(touchmenu_instance)
                reader.direction = "rtl"
                save(touchmenu_instance)
            end,
        },
        {
            text = _("Left to right"),
            radio = true,
            checked_func = function() return reader.direction == "ltr" end,
            callback = function(touchmenu_instance)
                reader.direction = "ltr"
                save(touchmenu_instance)
            end,
        },
    }
    local fit_items = {
        {
            text = _("Fit width"),
            radio = true,
            checked_func = function() return reader.fit == "width" end,
            callback = function(touchmenu_instance)
                reader.fit = "width"
                save(touchmenu_instance)
            end,
        },
        {
            text = _("Fit page"),
            radio = true,
            checked_func = function() return reader.fit == "page" end,
            callback = function(touchmenu_instance)
                reader.fit = "page"
                save(touchmenu_instance)
            end,
        },
    }

    local items = {
        {
            text_func = function()
                local url = server.base_url
                return _("Server URL") .. ": " .. (url ~= "" and url or _("Not set"))
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                edit_text({
                    title = _("Server URL"),
                    description = _("Suwayomi server address, e.g. https://suwayomi.example.com"),
                    value = server.base_url,
                    hint = "https://",
                    on_save = function(text)
                        server.base_url = M.normalizeBaseUrl(text)
                    end,
                }, touchmenu_instance)
            end,
        },
        {
            text_func = function()
                local username = server.username
                return _("Username") .. ": " .. (username ~= "" and username or _("Not set"))
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                edit_text({
                    title = _("Username"),
                    value = server.username,
                    on_save = function(text)
                        server.username = trim(text)
                    end,
                }, touchmenu_instance)
            end,
        },
        {
            text_func = function()
                return _("Password") .. ": " .. M.maskedPassword(MangaPassword.get())
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                edit_password(touchmenu_instance)
            end,
        },
        {
            text = _("Clear Suwayomi password"),
            enabled_func = function() return MangaPassword.get() ~= "" end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                local ConfirmBox = require("ui/widget/confirmbox")
                UIManager:show(ConfirmBox:new{
                    text = _("Clear the saved Suwayomi password?"),
                    ok_text = _("Clear"),
                    ok_callback = function()
                        if not MangaPassword.clear() then
                            UIManager:show(require("ui/widget/infomessage"):new{
                                text = _("The Suwayomi password could not be cleared."),
                            })
                        end
                        if touchmenu_instance and type(touchmenu_instance.updateItems) == "function" then
                            touchmenu_instance:updateItems()
                        end
                    end,
                })
            end,
        },
        {
            text_func = function()
                return _("Authentication") .. ": "
                    .. (server.auth_mode == "basic_auth" and _("Basic auth") or _("None"))
            end,
            sub_item_table = {
                {
                    text = _("None"),
                    radio = true,
                    checked_func = function() return server.auth_mode == "none" end,
                    callback = function(touchmenu_instance)
                        server.auth_mode = "none"
                        save(touchmenu_instance)
                    end,
                },
                {
                    text = _("Basic auth"),
                    radio = true,
                    checked_func = function() return server.auth_mode == "basic_auth" end,
                    callback = function(touchmenu_instance)
                        server.auth_mode = "basic_auth"
                        save(touchmenu_instance)
                    end,
                },
            },
        },
        {
            text = _("Server language"),
            sub_item_table = language_items,
        },
        {
            text = _("Show NSFW sources"),
            checked_func = function() return server.show_nsfw ~= false end,
            callback = function(touchmenu_instance)
                server.show_nsfw = server.show_nsfw == false
                save(touchmenu_instance)
            end,
        },
        {
            text = _("Push read state"),
            checked_func = function() return server.push_read_state ~= false end,
            callback = function(touchmenu_instance)
                server.push_read_state = server.push_read_state == false
                save(touchmenu_instance)
            end,
        },
        {
            text_func = function()
                return _("Reading mode") .. ": "
                    .. (reader.mode == "strip" and _("Long strip") or _("Paged"))
            end,
            sub_item_table = mode_items,
        },
        {
            text_func = function()
                return _("Reading direction") .. ": "
                    .. (reader.direction == "ltr" and _("Left to right") or _("Right to left"))
            end,
            sub_item_table = direction_items,
        },
        {
            text_func = function()
                return _("Fit mode") .. ": "
                    .. (reader.fit == "page" and _("Fit page") or _("Fit width"))
            end,
            sub_item_table = fit_items,
        },
        {
            text = _("Auto-advance chapters"),
            checked_func = function() return reader.auto_advance == true end,
            callback = function(touchmenu_instance)
                reader.auto_advance = not reader.auto_advance
                save(touchmenu_instance)
            end,
        },
        {
            text_func = function()
                local value = performance.preload_pages
                return _("Preload pages (paged)") .. ": "
                    .. (value == 0 and _("Off") or T(_("%1 pages"), value))
            end,
            sub_item_table = (function()
                local entries = {}
                for _i, value in ipairs(MangaConfig.PRELOAD_CHOICES) do
                    local count = value
                    entries[#entries + 1] = {
                        text = count == 0 and _("Off") or tostring(count),
                        radio = true,
                        checked_func = function() return performance.preload_pages == count end,
                        callback = function(touchmenu_instance)
                            performance.preload_pages = count
                            save(touchmenu_instance)
                        end,
                    }
                end
                return entries
            end)(),
        },
        {
            text_func = function()
                return _("Cover cache limit") .. ": "
                    .. T(_("%1 MB"), tostring(performance.cache.cover_max_mb))
            end,
            sub_item_table = (function()
                local entries = {}
                for _i, value in ipairs(MangaConfig.COVER_MB_CHOICES) do
                    local mb = value
                    entries[#entries + 1] = {
                        text = T(_("%1 MB"), tostring(mb)),
                        radio = true,
                        checked_func = function() return performance.cache.cover_max_mb == mb end,
                        callback = function(touchmenu_instance)
                            performance.cache.cover_max_mb = mb
                            save(touchmenu_instance)
                            local ok, covers = pcall(require, "modules/manga/cache/covers")
                            if ok and type(covers) == "table" and type(covers.prune) == "function" then
                                pcall(covers.prune, mb * 1024 * 1024)
                            end
                        end,
                    }
                end
                return entries
            end)(),
        },
        {
            text_func = function()
                return _("Page cache limit") .. ": "
                    .. T(_("%1 MB"), tostring(performance.cache.page_max_mb))
            end,
            sub_item_table = (function()
                local entries = {}
                for _i, value in ipairs(MangaConfig.PAGE_MB_CHOICES) do
                    local mb = value
                    entries[#entries + 1] = {
                        text = T(_("%1 MB"), tostring(mb)),
                        radio = true,
                        checked_func = function() return performance.cache.page_max_mb == mb end,
                        callback = function(touchmenu_instance)
                            performance.cache.page_max_mb = mb
                            save(touchmenu_instance)
                            local ok, pages = pcall(require, "modules/manga/cache/pages")
                            if ok and type(pages) == "table"
                                    and type(pages.prune_all) == "function" then
                                pcall(pages.prune_all, nil, nil, mb * 1024 * 1024)
                            end
                        end,
                    }
                end
                return entries
            end)(),
        },
        {
            text_func = function()
                local configured = trim(downloads.directory)
                local shown = configured ~= "" and configured
                    or (_("Library folder") .. "/Manga")
                return _("Downloads folder") .. ": "
                    .. shown
            end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                edit_text({
                    title = _("Downloads folder"),
                    description = _("Folder for downloaded CBZ files. Leave empty to use <library>/Manga."),
                    value = downloads.directory or "",
                    hint = _("Default: <library>/Manga"),
                    on_save = function(text)
                        downloads.directory = trim(text)
                    end,
                }, touchmenu_instance)
            end,
        },
        {
            text = _("Clear page cache"),
            keep_menu_open = true,
            callback = function()
                local ConfirmBox = require("ui/widget/confirmbox")
                UIManager:show(ConfirmBox:new{
                    text = _("Clear cached manga pages? Downloaded CBZ files are not affected."),
                    ok_text = _("Clear"),
                    ok_callback = function()
                        local ok, pages = pcall(require, "modules/manga/cache/pages")
                        local removed = 0
                        if ok and type(pages) == "table" and type(pages.clear_all) == "function" then
                            removed = pages.clear_all() or 0
                        end
                        UIManager:show(require("ui/widget/infomessage"):new{
                            text = removed > 0 and _("Page cache cleared.")
                                or _("Page cache is already empty."),
                        })
                    end,
                })
            end,
        },
        {
            text = _("Clear cover cache"),
            keep_menu_open = true,
            callback = function()
                local ConfirmBox = require("ui/widget/confirmbox")
                UIManager:show(ConfirmBox:new{
                    text = _("Clear cached manga covers?"),
                    ok_text = _("Clear"),
                    ok_callback = function()
                        local ok, covers = pcall(require, "modules/manga/cache/covers")
                        local removed = 0
                        if ok and type(covers) == "table" and type(covers.clear_all) == "function" then
                            removed = covers.clear_all() or 0
                        end
                        UIManager:show(require("ui/widget/infomessage"):new{
                            text = removed > 0 and _("Cover cache cleared.")
                                or _("Cover cache is already empty."),
                        })
                    end,
                })
            end,
        },
        {
            text = _("Test connection"),
            keep_menu_open = false,
            callback = function() test_connection() end,
        },
    }

    return items
end

return M
