local OLD_TAB_ORDER = {
    "books", "authors", "series", "languages", "home", "continue", "favorites",
}
local NEW_TAB_ORDER = {
    "books", "authors", "series", "languages", "home", "manga", "favorites",
}

local function legacy_navbar()
    return {
        tab_order = { unpack(OLD_TAB_ORDER) },
        show_tabs = {
            books = true,
            authors = true,
            series = true,
            languages = false,
            home = true,
            continue = true,
            favorites = true,
            manga = false,
        },
        manga_action = "rakuyomi",
    }
end

describe("manga config migration", function()
    local Manager
    local settings_file
    local stores
    local saved_modules = {}
    local saved_reader_settings

    local function capture(name)
        saved_modules[name] = {
            loaded = package.loaded[name],
            preload = package.preload[name],
        }
    end

    local function restore_modules()
        for name, saved in pairs(saved_modules) do
            package.loaded[name] = saved.loaded
            package.preload[name] = saved.preload
        end
        saved_modules = {}
    end

    local function reload_manager()
        _G.G_reader_settings = ZenSpec.memorySettings()
        ZenSpec.unload("config/defaults")
        ZenSpec.unload("config/manager")
        Manager = require("config/manager")
    end

    before_each(function()
        saved_reader_settings = _G.G_reader_settings
        for _i, name in ipairs({
            "device",
            "modules/reader/patches/reader_footer_presets",
            "luasettings",
            "util",
            "config/preset_store",
            "modules/menu/app_launcher/store",
            "config/hardcover_token",
            "config/google_books_key",
            "modules/filebrowser/patches/home/home_presets",
            "modules/filebrowser/patches/home/home_quotes",
            "bookinfomanager",
            "config/defaults",
            "config/manager",
        }) do
            capture(name)
        end
        ZenSpec.replace("device", { hasColorScreen = function() return false end })
        ZenSpec.unload("modules/reader/patches/reader_footer_presets")
        settings_file = { data = {}, flush = function() end }
        stores = {
            home = { settings = {}, presets = {} },
            reader = { settings = {}, presets = {} },
        }
        ZenSpec.replace("luasettings", { open = function() return settings_file end })
        ZenSpec.replace("util", {
            tableDeepCopy = function(value) return value end,
            writeToFile = function() return true end,
            readFromFile = function() return nil end,
        })
        ZenSpec.replace("config/preset_store", {
            rootDir = function() return "/tmp/zen-ui-spec" end,
            getSettings = function() return {} end,
            saveSettings = function() return true end,
            loadStore = function(kind) return stores[kind] or { settings = {}, presets = {} } end,
            getActivePreset = function(kind) return stores[kind].active_preset end,
            saveStore = function(kind, store)
                stores[kind] = store
                return true
            end,
            migrateStores = function() return false end,
        })
        ZenSpec.replace("modules/menu/app_launcher/store", {
            load = function() return {} end,
            save = function() return true end,
        })
        ZenSpec.replace("config/hardcover_token", { ensureFile = function() return false end })
        ZenSpec.replace("config/google_books_key", { ensureFile = function() return false end })
        ZenSpec.replace("modules/filebrowser/patches/home/home_presets", {
            DEFAULT_PRESET_NAME = "Zen Default",
            BOOKSHELF_PRESET_NAME = "Bookshelf",
            applyMosaicTitlesToStrips = function() end,
            defaultHomePage = function() return { quotes = { font_size = 12 } } end,
            normalizeStripConfig = function() return false end,
        })
        ZenSpec.replace("modules/filebrowser/patches/home/home_quotes", {
            ensureFile = function() return false end,
        })
        ZenSpec.replace("bookinfomanager", {
            getSetting = function() return nil end,
            saveSetting = function() end,
        })
        reload_manager()
    end)

    after_each(function()
        restore_modules()
        _G.G_reader_settings = saved_reader_settings
    end)

    it("swaps the old default Continue tab for Manga", function()
        settings_file.data = { navbar = legacy_navbar() }

        local config = Manager.load()

        assert.are.same(NEW_TAB_ORDER, config.navbar.tab_order)
        assert.is_true(config.navbar.show_tabs.manga)
        assert.is_false(config.navbar.show_tabs.continue)
        assert.are.equal("online", config.navbar.manga_action)
        assert.are.equal(1, config._meta.manga_tab_swap)
        assert.are.same(NEW_TAB_ORDER, settings_file.data.navbar.tab_order)
        assert.are.equal(1, settings_file.data._meta.manga_tab_swap)
    end)

    it("sets the online action only when the old action was not customized", function()
        local navbar = legacy_navbar()
        navbar.manga_action = nil
        settings_file.data = { navbar = navbar }

        local config = Manager.load()

        assert.are.same(NEW_TAB_ORDER, config.navbar.tab_order)
        assert.are.equal("online", config.navbar.manga_action)
        assert.are.equal(1, config._meta.manga_tab_swap)

        reload_manager()
        local folder_navbar = legacy_navbar()
        folder_navbar.manga_action = "folder"
        folder_navbar.manga_folder = "/manga"
        settings_file.data = { navbar = folder_navbar }

        local folder_config = Manager.load()

        assert.are.same(NEW_TAB_ORDER, folder_config.navbar.tab_order)
        assert.are.equal("folder", folder_config.navbar.manga_action)
        assert.are.equal("/manga", folder_config.navbar.manga_folder)
        assert.is_true(folder_config.navbar.show_tabs.manga)
        assert.is_false(folder_config.navbar.show_tabs.continue)
        assert.are.equal(1, folder_config._meta.manga_tab_swap)
    end)

    it("leaves a customized tab order untouched", function()
        local custom_order = { "home", "books", "continue", "favorites" }
        settings_file.data = {
            navbar = {
                tab_order = custom_order,
                show_tabs = { manga = false, continue = true },
                manga_action = "rakuyomi",
            },
        }

        local config = Manager.load()

        assert.are.same(custom_order, config.navbar.tab_order)
        assert.is_false(config.navbar.show_tabs.manga)
        assert.is_true(config.navbar.show_tabs.continue)
        assert.are.equal("rakuyomi", config.navbar.manga_action)
        assert.is_false(config._meta.manga_tab_swap)
    end)

    it("leaves the old default layout untouched when Continue was hidden", function()
        local navbar = legacy_navbar()
        navbar.show_tabs.continue = false
        settings_file.data = { navbar = navbar }

        local config = Manager.load()

        assert.are.same(OLD_TAB_ORDER, config.navbar.tab_order)
        assert.is_false(config.navbar.show_tabs.continue)
        assert.is_false(config.navbar.show_tabs.manga)
        assert.are.equal("rakuyomi", config.navbar.manga_action)
        -- Marked as handled so re-enabling Continue later cannot trigger the swap.
        assert.are.equal(1, config._meta.manga_tab_swap)
        assert.are.equal(1, settings_file.data._meta.manga_tab_swap)

        settings_file.data.navbar.show_tabs.continue = true
        reload_manager()
        local reenabled = Manager.load()
        assert.are.same(OLD_TAB_ORDER, reenabled.navbar.tab_order)
        assert.is_true(reenabled.navbar.show_tabs.continue)
        assert.is_false(reenabled.navbar.show_tabs.manga)
        assert.are.equal("rakuyomi", reenabled.navbar.manga_action)
    end)

    it("skips the swap when the marker is already set", function()
        settings_file.data = {
            _meta = { manga_tab_swap = 1 },
            navbar = legacy_navbar(),
        }

        local config = Manager.load()

        assert.are.same(OLD_TAB_ORDER, config.navbar.tab_order)
        assert.is_true(config.navbar.show_tabs.continue)
        assert.is_false(config.navbar.show_tabs.manga)
        assert.are.equal("rakuyomi", config.navbar.manga_action)
        assert.are.equal(1, config._meta.manga_tab_swap)
    end)

    it("does not swap again after the saved marker is present", function()
        settings_file.data = { navbar = legacy_navbar() }

        local first = Manager.load()
        assert.are.same(NEW_TAB_ORDER, first.navbar.tab_order)
        assert.are.equal(1, first._meta.manga_tab_swap)

        settings_file.data.navbar.tab_order = { unpack(OLD_TAB_ORDER) }
        settings_file.data.navbar.show_tabs.continue = true
        settings_file.data.navbar.show_tabs.manga = false
        settings_file.data.navbar.manga_action = "rakuyomi"

        local second = Manager.load()

        assert.are.same(OLD_TAB_ORDER, second.navbar.tab_order)
        assert.is_true(second.navbar.show_tabs.continue)
        assert.is_false(second.navbar.show_tabs.manga)
        assert.are.equal("rakuyomi", second.navbar.manga_action)
        assert.are.equal(1, second._meta.manga_tab_swap)
    end)

    it("gives fresh configs the new Manga defaults without swapping", function()
        local config = Manager.load()

        assert.are.same(NEW_TAB_ORDER, config.navbar.tab_order)
        assert.is_true(config.navbar.show_tabs.manga)
        assert.is_false(config.navbar.show_tabs.continue)
        assert.are.equal("online", config.navbar.manga_action)
        assert.is_false(config._meta.manga_tab_swap)
        assert.are.same({
            base_url = "",
            auth_mode = "none",
            username = "",
            language = "en",
            show_nsfw = true,
            push_read_state = true,
        }, config.manga.server)
        assert.are.same({
            mode = "paged", direction = "rtl", fit = "width", auto_advance = false,
        }, config.manga.reader)
        assert.are.equal(2, config.manga.preload_pages)
        assert.are.same({ cover_max_mb = 40, page_max_mb = 200 }, config.manga.cache)
        assert.are.same({ directory = "" }, config.manga.downloads)
    end)
end)

describe("manga settings", function()
    local Settings
    local saved_modules = {}
    local saved_reader_settings
    local shown
    local closed
    local saves
    local credentials
    local input_text
    local config
    local plugin
    local graphql_data
    local graphql_err
    local client_new_calls
    local graphql_calls

    local function capture(name)
        saved_modules[name] = {
            loaded = package.loaded[name],
            preload = package.preload[name],
        }
    end

    local function restore_modules()
        for name, saved in pairs(saved_modules) do
            package.loaded[name] = saved.loaded
            package.preload[name] = saved.preload
        end
        saved_modules = {}
    end

    local function find_by_text(items, needle)
        for _i, entry in ipairs(items) do
            local label = type(entry.text_func) == "function" and entry.text_func() or entry.text
            if label == needle then return entry end
            if type(label) == "string" and label:sub(1, #needle + 1) == needle .. ":" then
                return entry
            end
        end
        return nil
    end

    local function find_sub_item(items, text)
        for _i, entry in ipairs(items) do
            if entry.text == text then return entry end
        end
        return nil
    end

    before_each(function()
        saved_reader_settings = _G.G_reader_settings
        for _i, name in ipairs({
            "gettext",
            "ffi/util",
            "ui/uimanager",
            "config/manga_password",
            "modules/settings/sections/manga_settings",
            "modules/manga/api/client",
            "modules/manga/api/queries",
            "modules/manga/cache/covers",
            "modules/manga/cache/pages",
            "ui/widget/inputdialog",
            "ui/widget/infomessage",
            "ui/widget/confirmbox",
        }) do
            capture(name)
        end
        shown = {}
        closed = 0
        saves = 0
        credentials = { password = "" }
        input_text = ""
        graphql_data = nil
        graphql_err = nil
        client_new_calls = 0
        graphql_calls = 0
        config = {
            manga = {
                server = {
                    base_url = "https://suwayomi.example.com",
                    auth_mode = "none",
                    username = "zenos",
                    language = "en",
                    show_nsfw = true,
                    push_read_state = true,
                },
                reader = { mode = "paged", direction = "rtl" },
            },
        }
        plugin = { saveConfig = function() saves = saves + 1 end }
        ZenSpec.replace("gettext", function(text) return text end)
        ZenSpec.replace("ffi/util", {
            template = function(text, value)
                return text:gsub("%%1", tostring(value))
            end,
        })
        ZenSpec.replace("ui/uimanager", {
            show = function(_self, widget) shown[#shown + 1] = widget end,
            close = function() end,
            forceRePaint = function() end,
            close = function() closed = closed + 1 end,
        })
        ZenSpec.replace("config/manga_password", {
            clean = function(value)
                value = tostring(value or ""):match("^%s*(.-)%s*$") or ""
                if value == "" or value:find("%s") then return nil end
                return value
            end,
            get = function() return credentials.password end,
            save = function(value)
                if credentials.save_error then return nil, credentials.save_error end
                credentials.password = value
                return true
            end,
            clear = function()
                if credentials.clear_error then return nil, credentials.clear_error end
                credentials.password = ""
                return true
            end,
        })
        ZenSpec.replace("modules/manga/api/client", {
            new = function(server)
                client_new_calls = client_new_calls + 1
                return {
                    server = server,
                    graphql = function(_self, query)
                        graphql_calls = graphql_calls + 1
                        credentials.last_query = query
                        return graphql_data, graphql_err
                    end,
                }
            end,
        })
        ZenSpec.replace("modules/manga/api/queries", {
            aboutServer = function() return "{ aboutServer { version } }" end,
        })
        ZenSpec.replace("ui/widget/inputdialog", {
            new = function(_self, opts)
                opts.getInputText = function() return input_text end
                opts.onShowKeyboard = function() end
                return opts
            end,
        })
        ZenSpec.replace("ui/widget/infomessage", {
            new = function(_self, opts) return opts end,
        })
        ZenSpec.replace("ui/widget/confirmbox", {
            new = function(_self, opts) return opts end,
        })
        ZenSpec.unload("modules/settings/sections/manga_settings")
        Settings = require("modules/settings/sections/manga_settings")
    end)

    after_each(function()
        restore_modules()
        _G.G_reader_settings = saved_reader_settings
    end)

    it("normalizes server URLs", function()
        assert.are.equal("https://suwayomi.example.com",
            Settings.normalizeBaseUrl("https://suwayomi.example.com/"))
        assert.are.equal("http://host:4567",
            Settings.normalizeBaseUrl("  http://host:4567///  "))
        assert.are.equal("https://host/path",
            Settings.normalizeBaseUrl("https://host/path"))
        assert.are.equal("", Settings.normalizeBaseUrl(nil))
        assert.are.equal("", Settings.normalizeBaseUrl("   "))
    end)

    it("masks saved passwords", function()
        assert.are.equal("Not set", Settings.maskedPassword(""))
        assert.are.equal("••••", Settings.maskedPassword("abc"))
        assert.are.equal("••••t123", Settings.maskedPassword("secret123"))
    end)

    it("maps connection failures to user-facing messages", function()
        assert.are.equal("Could not reach the manga server.",
            Settings.connectionErrorMessage({ kind = "offline" }))
        assert.are.equal("Authentication failed. Check the username and password.",
            Settings.connectionErrorMessage({ kind = "unauthorized" }))
        assert.are.equal("The manga server reported an error.",
            Settings.connectionErrorMessage({ kind = "server" }))
        assert.are.equal("The manga server returned an unexpected response.",
            Settings.connectionErrorMessage({ kind = "malformed" }))
        assert.are.equal("The manga server endpoint was not found. Check the server URL.",
            Settings.connectionErrorMessage({ kind = "not_found" }))
        assert.are.equal(
            "The manga server URL is invalid. Check the server URL in Manga settings.",
            Settings.connectionErrorMessage({ kind = "invalid_url" }))
        assert.are.equal("Could not reach the manga server.",
            Settings.connectionErrorMessage({ kind = "network" }))
        assert.are.equal("Could not reach the manga server.",
            Settings.connectionErrorMessage(nil))
        assert.are.equal("boom",
            Settings.connectionErrorMessage({ kind = "graphql", message = "boom" }))
    end)

    it("saves server URL and username through input dialogs", function()
        local items = Settings.build{ config = config, plugin = plugin }
        assert.are.equal(19, #items)

        local url_item = find_by_text(items, "Server URL")
        assert.are.equal("Server URL: https://suwayomi.example.com", url_item.text_func())
        input_text = "  https://suwayomi.example.com///  "
        url_item.callback()
        local url_dialog = shown[#shown]
        assert.are.equal("Server URL", url_dialog.title)
        assert.are.equal("https://suwayomi.example.com", url_dialog.input)
        url_dialog.buttons[1][2].callback()
        assert.are.equal("https://suwayomi.example.com", config.manga.server.base_url)
        assert.are.equal(1, saves)
        assert.are.equal(1, closed)
        assert.are.equal("Server URL: https://suwayomi.example.com", url_item.text_func())

        local username_item = find_by_text(items, "Username")
        assert.are.equal("Username: zenos", username_item.text_func())
        input_text = "  newuser  "
        username_item.callback()
        local username_dialog = shown[#shown]
        assert.are.equal("Username", username_dialog.title)
        username_dialog.buttons[1][2].callback()
        assert.are.equal("newuser", config.manga.server.username)
        assert.are.equal(2, saves)
        assert.are.equal("Username: newuser", username_item.text_func())
    end)

    it("saves, masks, and clears the Suwayomi password", function()
        credentials.password = "secret"
        local items = Settings.build{ config = config, plugin = plugin }
        local password_item = find_by_text(items, "Password")
        assert.are.equal("Password: ••••cret", password_item.text_func())

        input_text = "newpassword"
        password_item.callback()
        local dialog = shown[#shown]
        assert.are.equal("password", dialog.text_type)
        assert.are.equal("secret", dialog.input)
        dialog.buttons[1][2].callback()
        assert.are.equal("newpassword", credentials.password)
        assert.are.equal(1, closed)
        assert.are.equal("Password: ••••word", password_item.text_func())

        local clear_item = find_by_text(items, "Clear Suwayomi password")
        assert.is_true(clear_item.enabled_func())
        clear_item.callback()
        local confirm = shown[#shown]
        assert.are.equal("Clear the saved Suwayomi password?", confirm.text)
        confirm.ok_callback()
        assert.are.equal("", credentials.password)
        assert.is_false(clear_item.enabled_func())
    end)

    it("keeps the password dialog open when the password is invalid", function()
        credentials.password = "original"
        local items = Settings.build{ config = config, plugin = plugin }
        local password_item = find_by_text(items, "Password")
        input_text = "bad password"
        password_item.callback()
        local dialog = shown[1]
        dialog.buttons[1][2].callback()

        assert.are.equal("original", credentials.password)
        assert.are.equal(0, closed)
        assert.are.equal("Enter a valid Suwayomi password without spaces.", shown[2].text)
    end)

    it("saves authentication, language, and NSFW preferences", function()
        local items = Settings.build{ config = config, plugin = plugin }

        local auth_item = find_by_text(items, "Authentication")
        assert.are.equal("Authentication: None", auth_item.text_func())
        local none_item = find_sub_item(auth_item.sub_item_table, "None")
        local basic_item = find_sub_item(auth_item.sub_item_table, "Basic auth")
        assert.is_true(none_item.checked_func())
        assert.is_false(basic_item.checked_func())
        basic_item.callback()
        assert.are.equal("basic_auth", config.manga.server.auth_mode)
        assert.are.equal(1, saves)
        assert.is_true(basic_item.checked_func())
        assert.is_false(none_item.checked_func())
        assert.are.equal("Authentication: Basic auth", auth_item.text_func())
        none_item.callback()
        assert.are.equal("none", config.manga.server.auth_mode)
        assert.are.equal(2, saves)

        local language_item = find_by_text(items, "Server language")
        assert.are.equal(3, #language_item.sub_item_table)
        assert.is_true(find_sub_item(language_item.sub_item_table, "English").checked_func())
        find_sub_item(language_item.sub_item_table, "German").callback()
        assert.are.equal("de", config.manga.server.language)
        assert.are.equal(3, saves)
        assert.is_true(find_sub_item(language_item.sub_item_table, "German").checked_func())
        assert.is_false(find_sub_item(language_item.sub_item_table, "English").checked_func())

        local nsfw_item = find_by_text(items, "Show NSFW sources")
        assert.is_true(nsfw_item.checked_func())
        nsfw_item.callback()
        assert.is_false(config.manga.server.show_nsfw)
        assert.are.equal(4, saves)
        nsfw_item.callback()
        assert.is_true(config.manga.server.show_nsfw)
        assert.are.equal(5, saves)
    end)

    it("saves global reader preferences and fills missing defaults", function()
        config.manga.reader = nil
        local items = Settings.build{ config = config, plugin = plugin }
        assert.are.same({
            mode = "paged", direction = "rtl", fit = "width", auto_advance = false,
        }, config.manga.reader)

        local mode_item = find_by_text(items, "Reading mode")
        assert.are.equal("Reading mode: Paged", mode_item.text_func())
        local strip_item = find_sub_item(mode_item.sub_item_table, "Long strip")
        assert.is_false(strip_item.checked_func())
        strip_item.callback()
        assert.are.equal("strip", config.manga.reader.mode)
        assert.is_true(strip_item.checked_func())
        assert.are.equal("Reading mode: Long strip", mode_item.text_func())
        assert.are.equal(1, saves)

        local direction_item = find_by_text(items, "Reading direction")
        assert.are.equal("Reading direction: Right to left", direction_item.text_func())
        find_sub_item(direction_item.sub_item_table, "Left to right").callback()
        assert.are.equal("ltr", config.manga.reader.direction)
        assert.are.equal("Reading direction: Left to right", direction_item.text_func())

        local fit_item = find_by_text(items, "Fit mode")
        assert.are.equal("Fit mode: Fit width", fit_item.text_func())
        find_sub_item(fit_item.sub_item_table, "Fit page").callback()
        assert.are.equal("page", config.manga.reader.fit)
        assert.are.equal("Fit mode: Fit page", fit_item.text_func())

        local auto_item = find_by_text(items, "Auto-advance chapters")
        assert.is_false(auto_item.checked_func())
        auto_item.callback()
        assert.is_true(config.manga.reader.auto_advance)
        assert.are.equal(4, saves)
    end)

    it("saves preload and cache limits and enforces both caches", function()
        local cover_pruned, page_pruned
        ZenSpec.replace("modules/manga/cache/covers", {
            prune = function(bytes)
                cover_pruned = bytes
                return 0, 0
            end,
            clear_all = function() return 0 end,
        })
        ZenSpec.replace("modules/manga/cache/pages", {
            prune_all = function(_server, _chapter, bytes)
                page_pruned = bytes
                return 0, 0
            end,
            clear_all = function() return 0 end,
        })
        config.manga.preload_pages = nil
        config.manga.cache = nil
        local items = Settings.build{ config = config, plugin = plugin }
        assert.are.equal(2, config.manga.preload_pages)
        assert.are.same({ cover_max_mb = 40, page_max_mb = 200 }, config.manga.cache)

        local preload_item = find_by_text(items, "Preload pages (paged)")
        assert.are.equal("Preload pages (paged): 2 pages", preload_item.text_func())
        assert.are.equal(4, #preload_item.sub_item_table)
        find_sub_item(preload_item.sub_item_table, "3").callback()
        assert.are.equal(3, config.manga.preload_pages)
        assert.are.equal("Preload pages (paged): 3 pages", preload_item.text_func())
        find_sub_item(preload_item.sub_item_table, "Off").callback()
        assert.are.equal(0, config.manga.preload_pages)
        assert.are.equal("Preload pages (paged): Off", preload_item.text_func())

        local cover_item = find_by_text(items, "Cover cache limit")
        assert.are.equal("Cover cache limit: 40 MB", cover_item.text_func())
        assert.are.equal(4, #cover_item.sub_item_table)
        find_sub_item(cover_item.sub_item_table, "80 MB").callback()
        assert.are.equal(80, config.manga.cache.cover_max_mb)
        assert.are.equal(80 * 1024 * 1024, cover_pruned)
        assert.are.equal("Cover cache limit: 80 MB", cover_item.text_func())

        local page_item = find_by_text(items, "Page cache limit")
        assert.are.equal("Page cache limit: 200 MB", page_item.text_func())
        assert.are.equal(4, #page_item.sub_item_table)
        find_sub_item(page_item.sub_item_table, "400 MB").callback()
        assert.are.equal(400, config.manga.cache.page_max_mb)
        assert.are.equal(400 * 1024 * 1024, page_pruned)
        assert.are.equal("Page cache limit: 400 MB", page_item.text_func())
        assert.are.equal(4, saves)
    end)

    it("toggles pushing read state to the server", function()
        local items = Settings.build{ config = config, plugin = plugin }
        local item = find_by_text(items, "Push read state")
        assert.is_true(item.checked_func())
        item.callback()
        assert.is_false(config.manga.server.push_read_state)
        assert.is_false(item.checked_func())
        item.callback()
        assert.is_true(config.manga.server.push_read_state)
        assert.are.equal(2, saves)
    end)

    it("saves the downloads folder and fills its default", function()
        config.manga.downloads = nil
        local items = Settings.build{ config = config, plugin = plugin }
        assert.are.same({ directory = "" }, config.manga.downloads)

        local item = find_by_text(items, "Downloads folder")
        assert.is_truthy(item)
        input_text = "  /mnt/us/Books  "
        item.callback()
        local dialog = shown[#shown]
        assert.are.equal("Downloads folder", dialog.title)
        assert.are.equal("", dialog.input)
        dialog.buttons[1][2].callback()
        assert.are.equal("/mnt/us/Books", config.manga.downloads.directory)
        assert.are.equal("Downloads folder: /mnt/us/Books", item.text_func())
        assert.are.equal(1, saves)
    end)

    it("clears the manga page cache from settings", function()
        local cleared = 0
        local removed = 42
        ZenSpec.replace("modules/manga/cache/pages", {
            clear_all = function()
                cleared = cleared + 1
                return removed
            end,
        })
        local items = Settings.build{ config = config, plugin = plugin }
        local item = find_by_text(items, "Clear page cache")
        assert.is_truthy(item)
        item.callback()
        local confirm = shown[#shown]
        assert.matches("Clear cached manga pages", confirm.text)
        confirm.ok_callback()
        assert.are.equal(1, cleared)
        assert.are.equal("Page cache cleared.", shown[#shown].text)

        removed = 0
        item.callback()
        shown[#shown].ok_callback()
        assert.are.equal(2, cleared)
        assert.are.equal("Page cache is already empty.", shown[#shown].text)
    end)

    it("clears the manga cover cache from settings", function()
        local cleared = 0
        local removed = 12
        ZenSpec.replace("modules/manga/cache/covers", {
            clear_all = function()
                cleared = cleared + 1
                return removed
            end,
        })
        local items = Settings.build{ config = config, plugin = plugin }
        local item = find_by_text(items, "Clear cover cache")
        assert.is_truthy(item)
        item.callback()
        local confirm = shown[#shown]
        assert.are.equal("Clear cached manga covers?", confirm.text)
        confirm.ok_callback()
        assert.are.equal(1, cleared)
        assert.are.equal("Cover cache cleared.", shown[#shown].text)

        removed = 0
        item.callback()
        shown[#shown].ok_callback()
        assert.are.equal(2, cleared)
        assert.are.equal("Cover cache is already empty.", shown[#shown].text)
    end)

    it("shows the server version on a successful connection test", function()
        graphql_data = { aboutServer = { version = "v2.4.2373" } }
        local items = Settings.build{ config = config, plugin = plugin }
        find_by_text(items, "Test connection").callback()

        assert.are.equal(1, client_new_calls)
        assert.are.equal(1, graphql_calls)
        assert.are.equal("{ aboutServer { version } }", credentials.last_query)
        assert.are.equal("Connected to Suwayomi v2.4.2373", shown[#shown].text)
    end)

    it("shows mapped errors when the connection test fails", function()
        local items = Settings.build{ config = config, plugin = plugin }
        local test_item = find_by_text(items, "Test connection")

        graphql_err = { kind = "offline" }
        test_item.callback()
        assert.are.equal("Could not reach the manga server.", shown[#shown].text)

        graphql_err = { kind = "unauthorized" }
        test_item.callback()
        assert.are.equal("Authentication failed. Check the username and password.",
            shown[#shown].text)

        graphql_err = { kind = "server" }
        test_item.callback()
        assert.are.equal("The manga server reported an error.", shown[#shown].text)
    end)

    it("asks for a server URL before testing the connection", function()
        config.manga.server.base_url = ""
        graphql_data = { aboutServer = { version = "unused" } }
        local items = Settings.build{ config = config, plugin = plugin }
        find_by_text(items, "Test connection").callback()

        assert.are.equal(0, client_new_calls)
        assert.are.equal("Set the Manga server URL first.", shown[#shown].text)
    end)
end)
