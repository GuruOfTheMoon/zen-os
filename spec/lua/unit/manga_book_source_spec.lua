-- Keep native SQLite definitions loaded across Busted's file isolation (as
-- the other SQLite specs do).
expose("manga book source", function()
    require("ffi/loadlib")
    local lfs = require("lfs")
    local sqlite3 = require("lua-ljsqlite3/init")
    local REAL_SQLITE_OPEN = sqlite3.open

    local OWNED_MODULES = {
        "common/book_sources",
        "modules/manga/book_source",
        "modules/manga/store/db",
        "modules/manga/store/library",
        "modules/manga/store/progress",
    }

    local test_dir, settings_dir, data_dir, home_dir, manga_dir
    local original_storage, original_plugin, original_settings
    local qa_plugin, qa_config
    local saved_modules, loaded_before, warnings, clock
    local db, library, progress, BookSource, BookSources
    local ui_state, cover_state, image_state, detail_state, init_state
    local sources_state, dialog_state, confirm_state, info_state

    local function remove_tree(directory)
        if lfs.attributes(directory, "mode") ~= "directory" then return end
        for name in lfs.dir(directory) do
            if name ~= "." and name ~= ".." then
                local path = directory .. "/" .. name
                if lfs.attributes(path, "mode") == "directory" then
                    remove_tree(path)
                else
                    os.remove(path)
                end
            end
        end
        lfs.rmdir(directory)
    end

    local function replace(name, module)
        if saved_modules[name] == nil then
            saved_modules[name] = package.loaded[name] or false
        end
        ZenSpec.replace(name, module)
    end

    local function restore_modules()
        for name, module in pairs(saved_modules) do
            package.loaded[name] = module == false and nil or module
        end
        saved_modules = {}
    end

    local function load_modules()
        db = require("modules/manga/store/db")
        library = require("modules/manga/store/library")
        progress = require("modules/manga/store/progress")
        local conn = assert(db.open())
        db.close(conn)
        BookSource = require("modules/manga/book_source")
        BookSources = require("common/book_sources")
        BookSources.revision() -- register the built-in sources
    end

    local function path_for(source_id, manga_id)
        return assert(BookSource.path_for(source_id, manga_id))
    end

    local function add_favorite(overrides)
        local manga = {
            source_id = "src", manga_id = "m1", title = "Favorite",
        }
        for key, value in pairs(overrides or {}) do manga[key] = value end
        local id = assert(library.add(manga))
        return id
    end

    local function touch_row(overrides)
        local manga = {
            source_id = "src", manga_id = "m1", title = "Reading",
        }
        for key, value in pairs(overrides or {}) do manga[key] = value end
        return assert(library.touch(manga))
    end

    local function watch_changes()
        local reports = {}
        BookSources.onChanged(function(paths, kind)
            reports[#reports + 1] = { paths = paths, kind = kind }
        end)
        return reports
    end

    local function run_next_tick()
        local entry = table.remove(ui_state.scheduled, 1)
        if entry then entry.fn() end
        return entry ~= nil
    end

    local function drain_ticks()
        local count = 0
        while #ui_state.scheduled > 0 and count < 20 do
            run_next_tick()
            count = count + 1
        end
        return count
    end

    local function button_texts(dialog)
        local texts = {}
        for _i, row in ipairs(dialog.buttons or {}) do
            for _j, button in ipairs(row) do
                texts[#texts + 1] = button.text or ""
            end
        end
        return texts
    end

    local function find_button(dialog, needle)
        for _i, row in ipairs(dialog.buttons or {}) do
            for _j, button in ipairs(row) do
                if type(button.text) == "string"
                        and button.text:find(needle, 1, true) then
                    return button
                end
            end
        end
    end

    before_each(function()
        saved_modules = {}
        loaded_before = {}
        warnings = {}
        clock = 1000

        original_storage = package.loaded["datastorage"]
        original_plugin = _G.__ZEN_UI_PLUGIN
        original_settings = _G.G_reader_settings

        for _i, name in ipairs(OWNED_MODULES) do
            loaded_before[name] = package.loaded[name] or false
            package.loaded[name] = nil
            _G[name] = nil
        end

        test_dir = os.tmpname()
        os.remove(test_dir)
        assert(lfs.mkdir(test_dir))
        settings_dir = test_dir .. "/settings"
        data_dir = test_dir .. "/data"
        home_dir = test_dir .. "/home"
        manga_dir = home_dir .. "/CustomManga"
        assert(lfs.mkdir(home_dir))

        replace("common/zen_logger", {
            now = function() return clock end,
            new = function(name)
                local function record(level)
                    return function(...)
                        warnings[#warnings + 1] = {
                            name = name, level = level, args = { ... },
                        }
                    end
                end
                return {
                    warn = record("warn"), dbg = record("dbg"),
                    info = record("info"), err = record("err"),
                }
            end,
        })
        ZenSpec.replace("datastorage", {
            getSettingsDir = function() return settings_dir end,
            getDataDir = function() return data_dir end,
        })
        replace("common/paths", {
            getHomeDir = function() return home_dir end,
            normPath = function(path) return path end,
        })

        ui_state = { scheduled = {}, shown = {}, closed = {} }
        cover_state = { cached = {}, calls = {}, get_result = nil }
        image_state = { calls = {}, fail = false }
        detail_state = { opens = {}, return_value = true }
        init_state = { open_calls = 0, return_value = true }
        sources_state = {}
        dialog_state = { dialogs = {} }
        confirm_state = { boxes = {} }
        info_state = { messages = {} }

        replace("common/book_sources_kindle", {
            books = function() return {} end,
            owns = function() return false end,
            showContextMenu = function() return false end,
            bookInfo = function() return nil end,
        })
        replace("modules/manga/cache/covers", {
            cached_path = function(_server, url) return cover_state.cached[url] end,
            get = function(client, server, url)
                cover_state.calls[#cover_state.calls + 1] = {
                    client = client, server = server, url = url,
                }
                if type(cover_state.get_result) == "function" then
                    return cover_state.get_result(url, client, server)
                end
                return cover_state.get_result
            end,
            scope = function() return "scope" end,
        })
        replace("modules/manga/api/client", {
            new = function(server)
                return { server = server, download = function() return nil end }
            end,
        })
        replace("ui/uimanager", {
            scheduleIn = function(_self, delay, fn)
                ui_state.scheduled[#ui_state.scheduled + 1] = {
                    delay = delay, fn = fn,
                }
                return true
            end,
            show = function(_self, widget)
                ui_state.shown[#ui_state.shown + 1] = widget
                return true
            end,
            close = function(_self, widget)
                ui_state.closed[#ui_state.closed + 1] = widget
                return true
            end,
            nextTick = function(_self, fn) fn() end,
        })
        replace("ui/renderimage", {
            renderImageFile = function(_self, path)
                image_state.calls[#image_state.calls + 1] = path
                if image_state.fail then return nil end
                return {
                    getWidth = function() return 800 end,
                    getHeight = function() return 1200 end,
                }
            end,
        })
        replace("ui/widget/buttondialog", {
            new = function(_self, opts)
                dialog_state.dialogs[#dialog_state.dialogs + 1] = opts
                return opts
            end,
        })
        replace("ui/widget/confirmbox", {
            new = function(_self, opts)
                confirm_state.boxes[#confirm_state.boxes + 1] = opts
                return opts
            end,
        })
        replace("ui/widget/infomessage", {
            new = function(_self, opts)
                info_state.messages[#info_state.messages + 1] = opts
                return opts
            end,
        })
        replace("modules/manga/ui/detail_screen", {
            open = function(opts)
                detail_state.opens[#detail_state.opens + 1] = opts
                return detail_state.return_value
            end,
        })
        replace("modules/manga/init", {
            open = function()
                init_state.open_calls = init_state.open_calls + 1
                return init_state.return_value
            end,
        })
        replace("modules/manga/store/sources", {
            get = function(id) return sources_state[id] end,
        })

        qa_config = {
            manga = {
                server = {
                    base_url = "https://manga.example",
                    auth_mode = "basic_auth",
                    username = "reader",
                    language = "en",
                    show_nsfw = true,
                    push_read_state = true,
                },
                downloads = { directory = manga_dir },
            },
        }
        qa_plugin = { config = qa_config }
        _G.__ZEN_UI_PLUGIN = qa_plugin
        _G.G_reader_settings = ZenSpec.memorySettings()

        load_modules()
    end)

    after_each(function()
        sqlite3.open = REAL_SQLITE_OPEN
        if type(db) == "table" and type(db.close) == "function" then
            pcall(db.close)
        end
        if type(BookSources) == "table" and type(BookSources.unregister) == "function" then
            pcall(BookSources.unregister, "manga")
        end
        for _i, name in ipairs(OWNED_MODULES) do
            package.loaded[name] = loaded_before[name] == false and nil or loaded_before[name]
            _G[name] = nil
        end
        restore_modules()
        package.loaded["datastorage"] = original_storage
        _G.__ZEN_UI_PLUGIN = original_plugin
        _G.G_reader_settings = original_settings
        if test_dir and lfs.attributes(test_dir, "mode") == "directory" then
            remove_tree(test_dir)
        end
    end)

    describe("paths", function()
        it("uses the configured downloads folder and honors the default", function()
            assert.are.equal(manga_dir, BookSource.download_dir())
            qa_config.manga.downloads.directory = ""
            assert.are.equal(home_dir .. "/Manga", BookSource.download_dir())
            qa_config.manga.downloads.directory = "Library/MangaAlt"
            assert.are.equal(home_dir .. "/Library/MangaAlt", BookSource.download_dir())
            qa_config.manga.downloads.directory = manga_dir .. "///"
            assert.are.equal(manga_dir, BookSource.download_dir())
        end)

        it("builds stable ID-based paths that round-trip through owns()", function()
            local plain = path_for("6084907896154116083", "123")
            assert.are.equal(manga_dir .. "/6084907896154116083-123.cbz", plain)
            assert.are.equal(plain, path_for("6084907896154116083", "123"))

            local weird = path_for("src-1", "a/b c")
            assert.are.equal(manga_dir .. "/src%2D1-a%2Fb%20c.cbz", weird)
            assert.is_nil(BookSource.path_for(nil, "123"))
            assert.is_nil(BookSource.path_for("src", ""))

            add_favorite({
                source_id = "src-1", manga_id = "a/b c", title = "Weird IDs",
            })
            assert.is_true(BookSource.owns(weird))
            assert.is_true(BookSources.owns(weird))
            assert.is_false(BookSource.owns(manga_dir .. "/src-1-a.cbz"))
            assert.is_false(BookSource.owns(manga_dir .. "/src%ZZ-m.cbz"))
            assert.is_false(BookSource.owns(manga_dir .. "/../" .. "src%2D1-a%2Fb%20c.cbz"))
            assert.is_false(BookSource.owns(manga_dir .. "/other.cbz"))
            assert.is_false(BookSource.owns(manga_dir .. "/sub/src%2D1-a%2Fb%20c.cbz"))
            assert.is_false(BookSource.owns(home_dir .. "/Manga/src%2D1-a%2Fb%20c.cbz"))
            assert.is_false(BookSource.owns(weird:gsub("%.cbz$", ".cbr")))
            assert.is_false(BookSource.owns(nil))
            assert.is_false(BookSource.owns(""))
        end)
    end)

    describe("books and listing", function()
        it("lists favorites and in-progress series with metadata and attributes", function()
            add_favorite({
                manga_id = "m1", title = "Favorite One", author = "Oda",
                artist = "Oda", description = "Pirates",
                genres = { "Action", "Adventure" },
                thumbnail_url = "https://img/1.jpg", added_at = 1000,
            })
            touch_row({
                manga_id = "m2", title = "Read Two", author = "Author Two",
                description = "Desc", status = "ONGOING", genres = { "Drama" },
                thumbnail_url = "https://img/2.jpg", added_at = 2000,
                last_read_at = 3000, chapters_total = 20,
            })
            db.withDB(function(conn)
                return db.run(conn, [[
INSERT INTO manga_library (source_id, manga_id, title, added_at, favorite)
VALUES ('src', 'stray', 'Stray', 500, 0)
]])
            end)
            assert.is_nil(lfs.attributes(manga_dir, "mode"))

            local books = BookSource.books()
            assert.are.equal(2, #books)
            local first, second = books[1], books[2]
            assert.are.equal(path_for("src", "m2"), first.file)
            assert.are.equal(path_for("src", "m1"), second.file)
            assert.are.equal("directory", lfs.attributes(manga_dir, "mode"))
            assert.are.equal("Read Two", first.info.title)
            assert.are.equal("Author Two", first.info.authors)
            assert.are.equal("Drama", first.info.keywords)
            assert.are.equal("Desc", first.info.description)
            assert.are.equal(0, first.attr.size)
            assert.are.equal(2000, first.attr.modification)
            assert.are.equal(3000, first.attr.access)
            assert.are.equal(2000, first.attr.change)
            assert.are.equal("Favorite One", second.info.title)
            assert.are.equal("Oda", second.info.authors)
            assert.are.equal("Action\nAdventure", second.info.keywords)
            assert.are.equal(1000, second.attr.modification)
            assert.are.equal(1000, second.attr.access)

            -- The file browser's folder listing/count path sees them too.
            local listed = BookSources.booksWithoutFile({ [manga_dir] = true }, {})
            assert.are.equal(2, #listed)
            assert.are.equal("src-m2.cbz", listed[1].name)
            assert.are.equal("src-m1.cbz", listed[2].name)
            assert.are.equal(0, listed[1].attr.size)
            assert.is_true(BookSources.owns(path_for("src", "m2")))
            assert.is_true(BookSources.isLibraryBook(path_for("src", "m2")))
            assert.is_true(BookSources.ownsWithoutFile(path_for("src", "m2")))
            assert.is_false(BookSources.selectable(path_for("src", "m2")))
            local all = BookSources.books()
            assert.are.equal(2, #all)
        end)

        it("has listing keys for the manga folder and its parents only", function()
            -- No books: no folder and no key contribution.
            assert.is_nil(BookSource.listingKey(home_dir))
            assert.are.equal("", BookSources.listingKey(home_dir))
            assert.is_nil(lfs.attributes(manga_dir, "mode"))

            add_favorite({
                manga_id = "m1", title = "One", added_at = 1000,
            })
            local root_key = BookSource.listingKey(home_dir)
            assert.is_truthy(root_key)
            assert.are.equal("directory", lfs.attributes(manga_dir, "mode"))
            assert.are.equal("manga=" .. root_key, BookSources.listingKey(home_dir))
            assert.is_truthy(BookSource.listingKey(manga_dir))
            assert.is_truthy(BookSource.listingKey("/"))
            assert.is_nil(BookSource.listingKey(home_dir .. "/Elsewhere"))
            assert.is_nil(BookSource.listingKey(manga_dir .. "/nested"))
            assert.is_nil(BookSource.listingKey(nil))
            assert.are.equal(root_key, BookSource.listingKey(home_dir))

            -- Adding a book changes the key.
            touch_row({
                manga_id = "m2", title = "Two", added_at = 2000,
                last_read_at = 3000, genres = { "Drama" },
            })
            local added_key = BookSource.listingKey(home_dir)
            assert.are_not.equal(root_key, added_key)

            -- Reading progress and metadata edits change it.
            local row = assert(library.get_by_manga("src", "m2"))
            progress.set(row.id, "ch1", 4, 10, false)
            local progress_key = BookSource.listingKey(home_dir)
            assert.are_not.equal(added_key, progress_key)
            db.withDB(function(conn)
                return db.run(conn, [[
UPDATE manga_library SET title = 'Renamed' WHERE source_id = 'src' AND manga_id = 'm2'
]])
            end)
            local edited_key = BookSource.listingKey(home_dir)
            assert.are_not.equal(progress_key, edited_key)

            -- A new cover cache directory also changes the key.
            assert(lfs.mkdir(data_dir))
            assert(lfs.mkdir(data_dir .. "/cache"))
            assert(lfs.mkdir(data_dir .. "/cache/zen-manga-covers"))
            local cover_key = BookSource.listingKey(home_dir)
            assert.are_not.equal(edited_key, cover_key)
        end)

        it("is empty and silent when there is no manga database", function()
            db.close()
            os.remove(settings_dir .. "/manga.sqlite3")
            local path = path_for("src", "m1")
            assert.are.same({}, BookSource.books())
            assert.are.same({}, BookSources.books())
            assert.are.same({}, BookSource.history())
            assert.is_nil(BookSource.bookInfo(path, false))
            assert.is_nil(BookSource.status(path))
            assert.is_false(BookSource.owns(path))
            assert.is_nil(BookSource.listingKey(home_dir))
            assert.are.equal("", BookSources.listingKey(home_dir))
            assert.is_nil(lfs.attributes(settings_dir .. "/manga.sqlite3", "mode"))
            assert.is_nil(lfs.attributes(manga_dir, "mode"))
            assert.are.equal(0, #warnings)
        end)
    end)

    describe("bookInfo and covers", function()
        it("returns metadata without extracting and fetches covers asynchronously", function()
            touch_row({
                manga_id = "m1", title = "Covered", author = "Author",
                artist = "Artist", description = "Description",
                status = "ONGOING", genres = { "Fantasy" },
                thumbnail_url = "https://img/cover.jpg", added_at = 2000,
                last_read_at = 3000, chapters_total = 5,
            })
            local path = path_for("src", "m1")

            local info = BookSource.bookInfo(path, false)
            assert.are.equal("Covered", info.title)
            assert.are.equal("Author", info.authors)
            assert.are.equal("Fantasy", info.keywords)
            assert.are.equal("Description", info.description)
            assert.are.equal(manga_dir, info.directory)
            assert.are.equal("src-m1.cbz", info.filename)
            assert.are.equal(0, info.filesize)
            assert.are.equal(2000, info.filemtime)
            assert.are.equal("Y", info.cover_fetched)
            assert.is_nil(info.has_cover)
            assert.are.equal(0, #image_state.calls)
            assert.are.equal(0, #cover_state.calls)
            assert.are.equal(1, #ui_state.scheduled)

            -- Repeated bookInfo calls do not queue duplicate fetches, and
            -- bookInfo itself never writes to the database.
            BookSource.bookInfo(path, false)
            assert.are.equal(1, #ui_state.scheduled)
            local stored = assert(library.get_by_manga("src", "m1"))
            assert.are.equal("Covered", stored.title)
            assert.are.equal(3000, stored.last_read_at)
            assert.are.equal(false, stored.favorite)

            -- The queued fetch stores the cover and notifies views once.
            local reports = watch_changes()
            cover_state.get_result = function(url)
                local cover_path = data_dir .. "/cover.jpg"
                cover_state.cached[url] = cover_path
                return cover_path
            end
            assert.are.equal(1, drain_ticks())
            assert.are.equal(1, #cover_state.calls)
            assert.are.equal("https://img/cover.jpg", cover_state.calls[1].url)
            assert.are.equal("https://manga.example",
                cover_state.calls[1].server.base_url)
            assert.are.same({ { paths = { path }, kind = "books" } }, reports)
            assert.are.equal(0, #ui_state.scheduled)

            local cached_info = BookSource.bookInfo(path, false)
            assert.are.equal("Y", cached_info.has_cover)
            assert.are.equal(0, #image_state.calls)
            assert.are.equal(0, #ui_state.scheduled)

            local cover_info = BookSource.bookInfo(path, true)
            assert.are.equal("Y", cover_info.has_cover)
            assert.are.equal(800, cover_info.cover_w)
            assert.are.equal(1200, cover_info.cover_h)
            assert.are.equal("800x1200", cover_info.cover_sizetag)
            assert.is_truthy(cover_info.cover_bb)
            assert.are.equal(1, #image_state.calls)
            assert.are.equal(data_dir .. "/cover.jpg", image_state.calls[1])

            image_state.fail = true
            local failed = BookSource.bookInfo(path, true)
            assert.is_nil(failed.has_cover)
            assert.is_nil(failed.cover_bb)
        end)

        it("uses a stored cover_path file before the cover cache", function()
            local cover_file = test_dir .. "/local-cover.jpg"
            local file = assert(io.open(cover_file, "wb"))
            file:write("cover")
            file:close()
            touch_row({
                manga_id = "m1", title = "Local Cover",
                thumbnail_url = "https://img/never.jpg",
                cover_path = cover_file,
            })
            local info = BookSource.bookInfo(path_for("src", "m1"), false)
            assert.are.equal("Y", info.has_cover)
            assert.are.equal(0, #ui_state.scheduled)
            assert.are.equal(0, #cover_state.calls)
        end)

        it("fails AVIF-style covers gracefully without retry storms", function()
            touch_row({
                manga_id = "m1", title = "Atsumaru Cover",
                thumbnail_url = "https://img/avif",
            })
            local path = path_for("src", "m1")
            local reports = watch_changes()
            cover_state.get_result = function() return nil, { kind = "unsupported" } end

            BookSource.bookInfo(path, false)
            assert.are.equal(1, #ui_state.scheduled)
            drain_ticks()
            assert.are.equal(1, #cover_state.calls)
            assert.are.same({}, reports)
            assert.are.equal(0, #ui_state.scheduled)

            -- Within the cooldown no new fetch is queued.
            BookSource.bookInfo(path, false)
            assert.are.equal(0, #ui_state.scheduled)
            assert.are.equal(1, #cover_state.calls)
            assert.are.same({}, reports)

            -- After the cooldown it tries again (so a server-side proxy that
            -- starts converting covers is picked up without a restart).
            clock = clock + 1801
            BookSource.bookInfo(path, false)
            assert.are.equal(1, #ui_state.scheduled)
            drain_ticks()
            assert.are.equal(2, #cover_state.calls)
            assert.are.same({}, reports)
        end)

        it("fetches covers for a few books at a time and dedupes", function()
            for index = 1, 3 do
                touch_row({
                    manga_id = "m" .. index, title = "Series " .. index,
                    thumbnail_url = "https://img/" .. index .. ".jpg",
                })
            end
            local paths = {}
            for index = 1, 3 do paths[index] = path_for("src", "m" .. index) end
            local reports = watch_changes()
            cover_state.get_result = function(url)
                local cover_path = data_dir .. "/" .. url:match("([^/]+)$")
                cover_state.cached[url] = cover_path
                return cover_path
            end

            for index = 1, 3 do
                BookSource.bookInfo(paths[index], false)
            end
            assert.are.equal(1, #ui_state.scheduled)
            assert.are.equal(0, #cover_state.calls)

            run_next_tick()
            assert.are.equal(2, #cover_state.calls)
            assert.are.equal(2, #reports)
            assert.are.equal(1, #ui_state.scheduled)

            run_next_tick()
            assert.are.equal(3, #cover_state.calls)
            assert.are.equal(3, #reports)
            assert.are.equal(0, #ui_state.scheduled)
        end)
    end)

    describe("history, status and Continue", function()
        it("lists read series as source history and picks the newer entry", function()
            add_favorite({ manga_id = "unread", title = "Unread" })
            touch_row({
                manga_id = "old", title = "Old Read",
                added_at = 1000, last_read_at = 3000,
            })
            touch_row({
                manga_id = "new", title = "New Read",
                added_at = 2000, last_read_at = 5000,
            })
            local old_path = path_for("src", "old")
            local new_path = path_for("src", "new")
            local unread_path = path_for("src", "unread")
            local history = BookSource.history()
            assert.are.equal(2, #history)
            assert.are.same({ file = new_path, time = 5000 }, history[1])
            assert.are.same({ file = old_path, time = 3000 }, history[2])
            assert.are.same(history, BookSources.history())

            assert.are.same({ file = new_path, time = 5000 },
                BookSources.newerHistory(nil))
            assert.are.same({ file = new_path, time = 5000 },
                BookSources.newerHistory(4999))
            assert.is_nil(BookSources.newerHistory(5000))
            assert.is_nil(BookSources.newerHistory(6000))

            -- "Remove from history" hides the entry until a newer read.
            assert.is_true(BookSources.dismissHistory(new_path))
            local after_dismiss = BookSources.history()
            assert.are.equal(1, #after_dismiss)
            assert.are.equal(old_path, after_dismiss[1].file)
            assert.are.same({ file = old_path, time = 3000 },
                BookSources.newerHistory(2000))
            assert.is_nil(BookSources.newerHistory(3000))

            touch_row({
                manga_id = "new", title = "New Read", last_read_at = 7000,
            })
            assert.are.same({ file = new_path, time = 7000 },
                BookSources.newerHistory(6000))
            assert.are.equal(2, #BookSources.history())
            -- An unread favorite is neither history nor Continue.
            for _i, entry in ipairs(BookSources.history()) do
                assert.are_not.equal(unread_path, entry.file)
            end
        end)

        it("derives reading status and a capped percent from progress", function()
            add_favorite({ manga_id = "unread", title = "Unread" })
            local unread_path = path_for("src", "unread")
            assert.is_nil(BookSource.status(unread_path))
            assert.is_nil(BookSources.status(unread_path))

            local opened = touch_row({
                manga_id = "opened", title = "Opened",
                last_read_at = 3000, chapters_total = 10,
            })
            local opened_path = path_for("src", "opened")
            local opened_status = BookSource.status(opened_path)
            assert.are.equal("reading", opened_status.status)
            assert.is_nil(opened_status.percent_finished)

            assert.is_true(progress.set(opened.id, "ch1", 3, 10, false))
            local status = BookSources.status(opened_path)
            assert.are.equal("reading", status.status)
            assert.are.equal(0.03, status.percent_finished)

            assert.is_true(progress.set(opened.id, "ch1", 10, 10, true))
            assert.are.equal(0.1, BookSource.status(opened_path).percent_finished)
            assert.is_true(progress.set(opened.id, "ch2", 5, 10, false))
            assert.are.equal(0.15, BookSource.status(opened_path).percent_finished)

            assert.is_true(progress.set(opened.id, "ch2", 10, 10, true))
            for index = 3, 10 do
                assert.is_true(progress.set(opened.id, "ch" .. index, 10, 10, true))
            end
            local all_read = BookSource.status(opened_path)
            assert.are.equal("reading", all_read.status)
            assert.are.equal(0.99, all_read.percent_finished)

            -- Without a known chapter count the latest chapter's page fraction
            -- is used, and a completed chapter never claims the series complete.
            local no_total = touch_row({
                manga_id = "no_total", title = "No Total",
                last_read_at = 3000,
            })
            local no_total_path = path_for("src", "no_total")
            assert.is_true(progress.set(no_total.id, "ch1", 5, 10, false))
            local partial = BookSource.status(no_total_path)
            assert.are.equal("reading", partial.status)
            assert.are.equal(0.5, partial.percent_finished)
            assert.is_true(progress.set(no_total.id, "ch1", 10, 10, true))
            local completed = BookSource.status(no_total_path)
            assert.are.equal("reading", completed.status)
            assert.are.equal(0.99, completed.percent_finished)
        end)
    end)

    describe("open and context menu", function()
        it("opens the Manga detail screen with server and series metadata", function()
            touch_row({
                manga_id = "m1", title = "Series One", author = "Author",
                artist = "Artist", description = "Desc",
                status = "ONGOING", genres = { "Action" },
                thumbnail_url = "https://img/1.jpg", last_read_at = 3000,
            })
            sources_state.src = {
                id = "src", name = "MangaFire", lang = "en",
                display_name = "MangaFire (EN)",
            }
            local path = path_for("src", "m1")
            assert.is_true(BookSource.open(path, "fm"))
            assert.are.equal(1, #detail_state.opens)
            local opts = detail_state.opens[1]
            assert.are.equal("https://manga.example", opts.server.base_url)
            assert.are.equal("basic_auth", opts.server.auth_mode)
            assert.are.equal("reader", opts.server.username)
            assert.are.equal("m1", opts.manga.id)
            assert.are.equal("m1", opts.manga.manga_id)
            assert.are.equal("src", opts.manga.source_id)
            assert.are.equal("Series One", opts.manga.title)
            assert.are.equal("Author", opts.manga.author)
            assert.are.equal("Artist", opts.manga.artist)
            assert.are.equal("Desc", opts.manga.description)
            assert.are.equal("ONGOING", opts.manga.status)
            assert.are.same({ "Action" }, opts.manga.genres)
            assert.are.equal("https://img/1.jpg", opts.manga.thumbnail_url)
            assert.are.equal("src", opts.source.id)
            assert.are.equal("MangaFire (EN)", opts.source.display_name)

            assert.is_false(BookSource.open(path_for("src", "missing"), "fm"))
            assert.is_false(BookSource.open(manga_dir .. "/bad.cbz", "fm"))
            assert.are.equal(1, #detail_state.opens)
        end)

        it("prompts for a server and reports detail failures", function()
            touch_row({ manga_id = "m1", title = "Series One" })
            local path = path_for("src", "m1")

            qa_config.manga.server.base_url = ""
            assert.is_true(BookSource.open(path))
            assert.are.equal(1, init_state.open_calls)
            assert.are.equal(0, #detail_state.opens)

            init_state.return_value = false
            assert.is_true(BookSource.open(path))
            assert.are.equal(2, init_state.open_calls)
            assert.is_true(#info_state.messages >= 1)
            assert.is_string(info_state.messages[#info_state.messages].text)

            qa_config.manga.server.base_url = "https://manga.example"
            detail_state.return_value = false
            local before = #info_state.messages
            assert.is_true(BookSource.open(path))
            assert.is_true(#info_state.messages > before)
        end)

        it("shows a safe long-press menu with history and library actions", function()
            touch_row({
                manga_id = "m1", title = "Menu Series", last_read_at = 3000,
            })
            local path = path_for("src", "m1")
            local reports = watch_changes()
            local changed_paths = {}
            local function after_change(changed)
                changed_paths[#changed_paths + 1] = changed
            end

            assert.is_true(BookSource.showContextMenu(nil, {
                path = path, file = path,
                _zen_is_history = true, _zen_history_path = path,
            }, after_change))
            assert.are.equal(1, #dialog_state.dialogs)
            local dialog = dialog_state.dialogs[1]
            assert.are.equal("Menu Series", dialog.title)
            assert.are.equal(3, #dialog.buttons)
            for _i, text in ipairs(button_texts(dialog)) do
                assert.is_nil(text:find("Delete", 1, true), "no destructive file action")
                assert.is_nil(text:find("Move", 1, true), "no file move")
                assert.is_nil(text:find("Copy", 1, true), "no file copy")
                assert.is_nil(text:find("Edit metadata", 1, true), "no file metadata edit")
            end

            -- Open series enters the Manga flow.
            find_button(dialog, "Open series").callback()
            assert.is_true(#ui_state.closed >= 1)
            assert.are.equal(1, #detail_state.opens)

            -- Remove from history dismisses the source history entry.
            local history_dialog = dialog_state.dialogs[1]
            find_button(history_dialog, "Remove from history").callback()
            assert.is_true(#changed_paths >= 1)
            assert.are.equal(path, changed_paths[#changed_paths])
            for _i, entry in ipairs(BookSources.history()) do
                assert.are_not.equal(path, entry.file)
            end

            -- A non-history long-press has Open + Remove from library only.
            touch_row({ manga_id = "m2", title = "Remove Me" })
            local path2 = path_for("src", "m2")
            assert.is_true(BookSource.showContextMenu(nil, {
                path = path2, file = path2,
            }, after_change))
            local second_dialog = dialog_state.dialogs[2]
            assert.are.equal(2, #second_dialog.buttons)
            find_button(second_dialog, "Remove from library").callback()
            assert.are.equal(1, #confirm_state.boxes)
            local confirm = confirm_state.boxes[1]
            assert.is_truthy(confirm.text)
            local before_reports = #reports
            confirm.ok_callback()
            assert.is_nil(library.get_by_manga("src", "m2"))
            assert.is_true(#reports > before_reports)
            assert.are.equal(path2, changed_paths[#changed_paths])

            assert.is_false(BookSource.showContextMenu(nil, {
                path = path_for("src", "missing"),
            }))
            assert.is_false(BookSource.showContextMenu(nil, { path = "bad" }))
        end)
    end)

    describe("recording reads", function()
        it("auto-adds read series, creates the folder and notifies views", function()
            local reports = watch_changes()
            local row, err = BookSource.record_read({
                source_id = "src", manga_id = "m1", title = "Series One",
                author = "Author", artist = "Artist", description = "Desc",
                status = "ONGOING", genres = { "Action", "Drama" },
                thumbnail_url = "https://img/1.jpg", chapters_total = 12,
            })
            assert.is_nil(err)
            assert.is_truthy(row.id)
            assert.are.equal(false, row.favorite)
            assert.are.equal("Series One", row.title)
            assert.are.equal("Author", row.author)
            assert.are.equal("Artist", row.artist)
            assert.are.equal("Desc", row.description)
            assert.are.equal("ONGOING", row.status)
            assert.are.same({ "Action", "Drama" }, row.genres)
            assert.are.equal("https://img/1.jpg", row.thumbnail_url)
            assert.are.equal(12, row.chapters_total)
            assert.is_truthy(row.last_read_at)
            local path = path_for("src", "m1")
            assert.are.equal("directory", lfs.attributes(manga_dir, "mode"))
            assert.are.same({ { paths = { path }, kind = "books" } }, reports)

            local books = BookSources.books()
            assert.are.equal(1, #books)
            assert.are.equal(path, books[1].file)
            assert.are.equal("Series One", books[1].info.title)
            local history = BookSources.history()
            assert.are.equal(1, #history)
            assert.are.equal(path, history[1].file)
            assert.are.equal(row.last_read_at, history[1].time)
            assert.are.equal("reading", BookSource.status(path).status)

            -- Progress announcements keep Home/Continue in sync.
            progress.set(row.id, "ch1", 2, 10, false)
            BookSource.notify_progress()
            assert.are.equal("status", reports[#reports].kind)
            assert.is_nil(reports[#reports].paths)
            local status = BookSources.status(path)
            assert.are.equal("reading", status.status)
            assert.are.equal(0.2 / 12, status.percent_finished)

            BookSource.notify_changed("src", "m1")
            assert.are.equal("books", reports[#reports].kind)
            assert.are.same({ path }, reports[#reports].paths)
            BookSource.notify_changed()
            assert.are.equal("books", reports[#reports].kind)
            assert.is_nil(reports[#reports].paths)
        end)

        it("keeps an existing favorite and its metadata when reading", function()
            local fav_id = add_favorite({
                manga_id = "m1", title = "Favorite Title", author = "Original",
                description = "Original description", genres = { "Action" },
                added_at = 1000,
            })
            local row = assert(BookSource.record_read({
                source_id = "src", manga_id = "m1", title = "New Title",
                author = "New Author", artist = "Artist",
                description = "New description", status = "ONGOING",
                thumbnail_url = "https://img/new.jpg", chapters_total = 24,
            }))
            assert.are.equal(fav_id, row.id)
            assert.are.equal(true, row.favorite)
            assert.are.equal("Favorite Title", row.title)
            assert.are.equal("Original", row.author)
            assert.are.equal("Original description", row.description)
            assert.are.same({ "Action" }, row.genres)
            assert.are.equal("Artist", row.artist)
            assert.are.equal("ONGOING", row.status)
            assert.are.equal("https://img/new.jpg", row.thumbnail_url)
            assert.are.equal(24, row.chapters_total)
            assert.is_truthy(row.last_read_at)
        end)
    end)
end)
