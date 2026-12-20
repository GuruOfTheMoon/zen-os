require("ffi/loadlib")

local lfs = require("lfs")
local sqlite3 = require("lua-ljsqlite3/init")
local REAL_SQLITE_OPEN = sqlite3.open

describe("manga store", function()
    local STORE_MODULES = {
        "modules/manga/store/db",
        "modules/manga/store/sources",
        "modules/manga/store/library",
        "modules/manga/store/progress",
        "modules/manga/store/reader_settings",
        "modules/manga/store/downloads",
        "modules/manga/sync",
        "modules/manga/downloads/manager",
    }

    local test_dir, db_path
    local original_storage, original_logger
    local warnings
    local db, sources, library, progress, reader_settings, downloads, sync
    local saved_plugin

    local function remove_tree(directory)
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

    local function load_store()
        db = require(STORE_MODULES[1])
        sources = require(STORE_MODULES[2])
        library = require(STORE_MODULES[3])
        progress = require(STORE_MODULES[4])
        reader_settings = require(STORE_MODULES[5])
        downloads = require(STORE_MODULES[6])
        sync = require(STORE_MODULES[7])
    end

    local function mock_client(handler)
        return {
            graphql = function(_self, document, variables)
                return handler(document, variables)
            end,
        }
    end

    local function enqueue(chapter_id, is_read, page, queued_at)
        assert.is_true(progress.enqueue_push(chapter_id, is_read, page, queued_at))
    end

    local function unload_store()
        for _i, name in ipairs(STORE_MODULES) do
            ZenSpec.unload(name)
        end
    end

    -- ljsqlite3 conn:exec returns column-major results: result[column][row].
    local function columns_of(conn, table_name)
        local result, count = conn:exec("PRAGMA table_info(" .. table_name .. ")")
        local columns = {}
        for index = 1, count do
            columns[#columns + 1] = result[2][index]
        end
        return columns
    end

    local function types_of(conn, table_name)
        local result, count = conn:exec("PRAGMA table_info(" .. table_name .. ")")
        local types = {}
        for index = 1, count do
            types[result[2][index]] = result[3][index]
        end
        return types
    end

    before_each(function()
        original_storage = package.loaded["datastorage"]
        original_logger = package.loaded["common/zen_logger"]
        saved_plugin = _G.__ZEN_UI_PLUGIN
        warnings = {}
        ZenSpec.replace("common/zen_logger", {
            new = function(name)
                return {
                    warn = function(...)
                        warnings[#warnings + 1] = { name = name, args = { ... } }
                    end,
                }
            end,
        })
        test_dir = os.tmpname()
        os.remove(test_dir)
        assert(lfs.mkdir(test_dir))
        ZenSpec.replace("datastorage", {
            getSettingsDir = function() return test_dir end,
            getDataDir = function() return test_dir end,
        })
        unload_store()
        db_path = test_dir .. "/manga.sqlite3"
        load_store()
    end)

    after_each(function()
        sqlite3.open = REAL_SQLITE_OPEN
        local loaded_db = package.loaded[STORE_MODULES[1]]
        if type(loaded_db) == "table" and type(loaded_db.close) == "function" then
            pcall(loaded_db.close)
        end
        unload_store()
        package.loaded["datastorage"] = original_storage
        package.loaded["common/zen_logger"] = original_logger
        _G.__ZEN_UI_PLUGIN = saved_plugin
        if lfs.attributes(test_dir, "mode") == "directory" then
            remove_tree(test_dir)
        end
    end)

    it("resolves the settings path and creates the full schema", function()
        assert.are.equal(test_dir .. "/manga.sqlite3", db.path())
        assert.is_nil(lfs.attributes(db_path, "mode"))

        local nested = test_dir .. "/nested/settings/manga.sqlite3"
        local conn, err = db.open(nested)
        assert.is_nil(err)
        assert.is_truthy(conn)
        assert.are.equal("directory", lfs.attributes(test_dir .. "/nested/settings", "mode"))
        assert.are.equal("file", lfs.attributes(nested, "mode"))

        local expected_columns = {
            manga_library = {
                "id", "source_id", "manga_id", "title", "author", "artist",
                "description", "status", "genres", "cover_path", "thumbnail_url",
                "added_at", "last_chapter_id", "last_read_at", "chapters_total",
                "chapters_read", "favorite",
            },
            manga_progress = {
                "library_id", "chapter_id", "page", "page_count", "completed", "read_at",
            },
            manga_pending_push = { "chapter_id", "is_read", "page", "queued_at" },
            manga_reader_positions = {
                "chapter_id", "page", "offset", "page_count", "at_end", "read_at",
            },
            manga_reader_settings = {
                "source_id", "manga_id", "mode", "direction", "fit",
                "auto_advance", "updated_at",
            },
            manga_downloads = {
                "chapter_id", "library_id", "source_id", "manga_id",
                "series_title", "chapter_title", "chapter_number", "scanlator",
                "author", "language", "state", "percent", "path", "bytes",
                "error", "page_count", "created_at", "updated_at", "finished_at",
            },
            manga_sources = {
                "source_id", "name", "lang", "icon_url", "supports_latest",
                "last_used_at", "filters_json", "sort", "display_name",
                "is_configurable", "is_nsfw",
            },
        }
        local tables = {}
        local table_result, table_count = conn:exec(
            "SELECT name FROM sqlite_master WHERE type = 'table'")
        for index = 1, table_count do
            tables[table_result[1][index]] = true
        end
        for name, columns in pairs(expected_columns) do
            assert.is_true(tables[name] == true, "missing table " .. name)
            assert.are.same(columns, columns_of(conn, name))
        end

        local library_types = types_of(conn, "manga_library")
        assert.are.equal("INTEGER", library_types.id)
        assert.are.equal("TEXT", library_types.source_id)
        assert.are.equal("TEXT", library_types.manga_id)
        assert.are.equal("TEXT", library_types.title)
        assert.are.equal("TEXT", library_types.genres)
        assert.are.equal("INTEGER", library_types.added_at)
        assert.are.equal("INTEGER", library_types.favorite)
        local progress_types = types_of(conn, "manga_progress")
        assert.are.equal("INTEGER", progress_types.library_id)
        assert.are.equal("TEXT", progress_types.chapter_id)
        assert.are.equal("INTEGER", progress_types.completed)
        local push_types = types_of(conn, "manga_pending_push")
        assert.are.equal("TEXT", push_types.chapter_id)
        assert.are.equal("INTEGER", push_types.is_read)
        assert.are.equal("INTEGER", push_types.queued_at)
        local position_types = types_of(conn, "manga_reader_positions")
        assert.are.equal("TEXT", position_types.chapter_id)
        assert.are.equal("INTEGER", position_types.page)
        assert.are.equal("INTEGER", position_types.offset)
        assert.are.equal("INTEGER", position_types.at_end)
        assert.are.equal("INTEGER", position_types.read_at)
        local settings_types = types_of(conn, "manga_reader_settings")
        assert.are.equal("TEXT", settings_types.source_id)
        assert.are.equal("TEXT", settings_types.manga_id)
        assert.are.equal("TEXT", settings_types.mode)
        assert.are.equal("INTEGER", settings_types.auto_advance)
        assert.are.equal("INTEGER", settings_types.updated_at)
        local download_types = types_of(conn, "manga_downloads")
        assert.are.equal("TEXT", download_types.chapter_id)
        assert.are.equal("TEXT", download_types.source_id)
        assert.are.equal("REAL", download_types.chapter_number)
        assert.are.equal("TEXT", download_types.state)
        assert.are.equal("INTEGER", download_types.bytes)
        assert.are.equal("INTEGER", download_types.finished_at)
        local source_types = types_of(conn, "manga_sources")
        assert.are.equal("TEXT", source_types.source_id)
        assert.are.equal("INTEGER", source_types.supports_latest)
        assert.are.equal("INTEGER", source_types.last_used_at)
        assert.are.equal("INTEGER", source_types.is_configurable)
        assert.are.equal("INTEGER", source_types.is_nsfw)

        assert.are.equal(1, tonumber(conn:exec("PRAGMA foreign_keys")[1][1]))
        db.close(conn)

        local default_conn, default_err = db.open()
        assert.is_nil(default_err)
        assert.is_truthy(default_conn)
        assert.are.equal("file", lfs.attributes(db_path, "mode"))
        db.close(default_conn)
    end)

    it("reuses the shared connection and closes it cleanly", function()
        local opens = 0
        sqlite3.open = function(...)
            opens = opens + 1
            return REAL_SQLITE_OPEN(...)
        end
        local ok, err = pcall(function()
            assert.are.same({}, sources.list())
            assert.are.same({}, library.list())
            assert.are.same({}, progress.pending_pushes())
            assert.are.equal(1, opens)
            assert.is_true(db.close())
            assert.are.equal(1, opens)
            assert.are.same({}, sources.list())
            assert.are.equal(2, opens)
            assert.is_true(db.close())
            assert.are.equal(2, opens)
        end)
        sqlite3.open = REAL_SQLITE_OPEN
        assert(ok, err)
    end)

    it("reports database and filesystem failures as nil, err", function()
        local conn, err = db.open("")
        assert.is_nil(conn)
        assert.matches("invalid database path", err)
        conn, err = db.open(123)
        assert.is_nil(conn)
        assert.matches("invalid database path", err)

        local blocked = test_dir .. "/blocked"
        local file = assert(io.open(blocked, "wb"))
        file:write("x")
        file:close()
        conn, err = db.open(blocked .. "/manga.sqlite3")
        assert.is_nil(conn)
        assert.matches("could not create directory", err)

        ZenSpec.replace("datastorage", {
            getSettingsDir = function() error("storage exploded") end,
        })
        local path, path_err = db.path()
        assert.is_nil(path)
        assert.is_truthy(tostring(path_err):find("storage exploded", 1, true))
        ZenSpec.replace("datastorage", {
            getSettingsDir = function() return nil end,
        })
        path, path_err = db.path()
        assert.is_nil(path)
        assert.is_truthy(tostring(path_err):find("settings directory unavailable", 1, true))
        ZenSpec.replace("datastorage", {
            getSettingsDir = function() return test_dir end,
        })

        sqlite3.open = function() error("disk I/O error") end
        conn, err = db.open(db_path)
        assert.is_nil(conn)
        assert.is_truthy(tostring(err):find("disk I/O error", 1, true))
        local list, list_err = sources.list()
        assert.is_nil(list)
        assert.is_truthy(tostring(list_err):find("disk I/O error", 1, true))
        assert.is_true(#warnings > 0)
        sqlite3.open = REAL_SQLITE_OPEN

        local corrupt = assert(io.open(db_path, "wb"))
        corrupt:write("this is not an SQLite database")
        corrupt:close()
        conn, err = db.open(db_path)
        assert.is_nil(conn)
        assert.is_truthy(tostring(err):find("not a database", 1, true))
        local favorites, favorites_err = library.list()
        assert.is_nil(favorites)
        assert.is_truthy(tostring(favorites_err):find("not a database", 1, true))

        os.remove(db_path)
        local ok, run_err = db.withDB(function(shared)
            return db.run(shared, "INSERT INTO missing_table VALUES (1)")
        end)
        assert.is_nil(ok)
        assert.is_truthy(tostring(run_err):find("missing_table", 1, true))
        local rows, query_err = db.withDB(function(shared)
            return db.query(shared, "SELECT * FROM missing_table")
        end)
        assert.is_nil(rows)
        assert.is_truthy(tostring(query_err):find("missing_table", 1, true))
        assert.are.same({}, sources.list())
    end)

    it("caches sources in the normalized UI shape and accepts camelCase payloads", function()
        assert.is_true(sources.replaceAll({
            {
                id = "src-1", name = "MangaFire", lang = "en",
                displayName = "MangaFire (EN)", iconUrl = "https://img/i.png",
                supportsLatest = true, isConfigurable = false, isNsfw = true,
            },
            {
                id = "src-2", name = "Atsumaru", lang = "de",
                display_name = "Atsumaru DE", icon_url = "/i",
                supports_latest = false, is_configurable = true, is_nsfw = false,
            },
            { id = 42, name = "Numbered" },
        }))
        local list = sources.list()
        assert.are.equal(3, #list)
        assert.are.equal("src-2", list[1].id)
        assert.are.same({
            id = "src-2", name = "Atsumaru", lang = "de",
            display_name = "Atsumaru DE", icon_url = "/i",
            supports_latest = false, is_configurable = true, is_nsfw = false,
        }, list[1])
        assert.are.equal("src-1", list[2].id)
        assert.are.same({
            id = "src-1", name = "MangaFire", lang = "en",
            display_name = "MangaFire (EN)", icon_url = "https://img/i.png",
            supports_latest = true, is_configurable = false, is_nsfw = true,
        }, sources.get("src-1"))
        assert.are.equal("Numbered", list[3].name)
        assert.are.equal("42", sources.get(42).id)
        assert.is_false(sources.get(42).is_nsfw)
        assert.is_nil(sources.get("missing"))
        local missing, missing_err = sources.get(nil)
        assert.is_nil(missing)
        assert.matches("invalid source id", missing_err)
    end)

    it("preserves last-used time and saved source state across refreshes and drops removed sources", function()
        assert.is_true(sources.replaceAll({
            { id = "a", name = "Alpha", lang = "en", supports_latest = true },
            { id = "b", name = "Beta", lang = "en", supports_latest = false },
            { id = "c", name = "Gamma", lang = "de" },
        }))
        db.withDB(function(conn)
            assert(db.run(conn, [[
UPDATE manga_sources SET last_used_at = ?, filters_json = ?, sort = ?
WHERE source_id = ?
]], 111, '["genres","Action"]', "POPULAR", "a"))
            assert(db.run(conn, [[
UPDATE manga_sources SET last_used_at = ?, filters_json = ?, sort = ?
WHERE source_id = ?
]], 222, '["genres","Drama"]', "LATEST", "b"))
            assert(db.run(conn,
                "UPDATE manga_sources SET last_used_at = ? WHERE source_id = ?", 333, "c"))
        end)
        assert.are.equal("c", sources.last_used().id)

        assert.is_true(sources.replaceAll({
            {
                id = "a", name = "Alpha 2", lang = "en",
                supports_latest = true, is_nsfw = true,
            },
            { id = "b", name = "Beta", lang = "en", supports_latest = false },
            { id = "d", name = "Delta", lang = "en", supports_latest = true },
        }))
        local list = sources.list()
        assert.are.equal(3, #list)
        assert.is_nil(sources.get("c"))
        assert.are.equal("b", list[1].id)
        assert.are.equal("a", list[2].id)
        assert.are.equal("d", list[3].id)
        assert.are.equal("b", sources.last_used().id)

        local a = sources.get("a")
        assert.are.equal("Alpha 2", a.name)
        assert.are.equal(111, a.last_used_at)
        assert.are.equal('["genres","Action"]', a.filters_json)
        assert.are.equal("POPULAR", a.sort)
        assert.is_true(a.is_nsfw)
        local b = sources.get("b")
        assert.are.equal(222, b.last_used_at)
        assert.are.equal('["genres","Drama"]', b.filters_json)
        assert.are.equal("LATEST", b.sort)
        assert.is_false(b.is_nsfw)
        local d = sources.get("d")
        assert.is_nil(d.last_used_at)
        assert.is_nil(d.filters_json)
        assert.is_nil(d.sort)

        local before = os.time()
        local touched, touch_err = sources.touch("d")
        local after = os.time()
        assert.is_true(touched)
        assert.is_nil(touch_err)
        local after_d = sources.get("d")
        assert.is_true(after_d.last_used_at >= before and after_d.last_used_at <= after)
        assert.are.equal("d", sources.last_used().id)

        local missing, missing_err = sources.touch("missing")
        assert.is_nil(missing)
        assert.matches("source not found", missing_err)
        local invalid, invalid_err = sources.touch(nil)
        assert.is_nil(invalid)
        assert.matches("invalid source id", invalid_err)
    end)

    it("saves and clears per-source browse preferences", function()
        assert.is_true(sources.replaceAll({
            { id = "a", name = "Alpha", lang = "en" },
            { id = "b", name = "Beta", lang = "en" },
        }))
        assert.is_true(sources.save_preferences("a",
            '{"1":1,"2":{"1":"INCLUDE"}}', '{"3":{"index":1,"ascending":true}}'))
        local saved = sources.get("a")
        assert.are.equal('{"1":1,"2":{"1":"INCLUDE"}}', saved.filters_json)
        assert.are.equal('{"3":{"index":1,"ascending":true}}', saved.sort)
        assert.is_nil(sources.get("b").filters_json)
        assert.is_nil(sources.get("b").sort)

        -- Preferences survive a source refresh (upsert keeps the stored columns).
        assert.is_true(sources.replaceAll({
            { id = "a", name = "Alpha 2", lang = "en" },
            { id = "b", name = "Beta", lang = "en" },
        }))
        assert.are.equal('{"1":1,"2":{"1":"INCLUDE"}}', sources.get("a").filters_json)
        assert.are.equal('{"3":{"index":1,"ascending":true}}', sources.get("a").sort)

        assert.is_true(sources.save_preferences("a", "", ""))
        assert.are.equal("", sources.get("a").filters_json)
        assert.are.equal("", sources.get("a").sort)

        local invalid, invalid_err = sources.save_preferences(nil, "{}", "{}")
        assert.is_nil(invalid)
        assert.matches("invalid source id", invalid_err)
        local missing, missing_err = sources.save_preferences("missing", "{}", "{}")
        assert.is_nil(missing)
        assert.matches("source not found", missing_err)
        local bad, bad_err = sources.save_preferences("a", {}, {})
        assert.is_nil(bad)
        assert.matches("must be strings", bad_err)
    end)

    it("rejects malformed source lists without changing the cache", function()
        assert.is_true(sources.replaceAll({ { id = "a", name = "Alpha" } }))
        local ok, err = sources.replaceAll("not a list")
        assert.is_nil(ok)
        assert.matches("must be a table", err)
        ok, err = sources.replaceAll({ { id = "a", name = "Alpha" }, { name = "No id" } })
        assert.is_nil(ok)
        assert.matches("missing id", err)
        ok, err = sources.replaceAll({ "not a table" })
        assert.is_nil(ok)
        assert.matches("expected a table", err)
        local list = sources.list()
        assert.are.equal(1, #list)
        assert.are.equal("Alpha", list[1].name)

        assert.is_true(sources.clear())
        assert.are.same({}, sources.list())
        assert.is_true(sources.replaceAll({}))
        assert.are.same({}, sources.list())
    end)

    it("adds, updates and removes favorites with JSON genres", function()
        local id1, err = library.add({
            source_id = "src", manga_id = "m1", title = "One Piece",
            author = "Oda", artist = "Oda", description = "Pirates",
            status = "ONGOING", genres = { "Action", "Adventure" },
            thumbnail_url = "https://img/1.jpg", added_at = 1000,
        })
        assert.is_nil(err)
        assert.is_true(type(id1) == "number" and id1 > 0)
        assert.are.same({
            id = id1, source_id = "src", manga_id = "m1", title = "One Piece",
            author = "Oda", artist = "Oda", description = "Pirates",
            status = "ONGOING", genres = { "Action", "Adventure" },
            thumbnail_url = "https://img/1.jpg", added_at = 1000,
            favorite = true,
        }, library.get(id1))
        local raw = db.withDB(function(conn)
            return db.query(conn, "SELECT genres, favorite FROM manga_library WHERE id = ?", id1)
        end)
        assert.are.equal('["Action","Adventure"]', raw[1].genres)
        assert.are.equal(1, raw[1].favorite)
        assert.is_true(library.is_favorite("src", "m1"))
        assert.is_false(library.is_favorite("src", "other"))
        assert.is_false(library.is_favorite(nil, "m1"))

        local before2 = os.time()
        local id2 = library.add({ source_id = "src", manga_id = "m2", title = "No Genre" })
        local after2 = os.time()
        assert.is_true(id2 ~= id1)
        local row2 = library.get(id2)
        assert.are.same({}, row2.genres)
        assert.is_true(row2.added_at >= before2 and row2.added_at <= after2)
        raw = db.withDB(function(conn)
            return db.query(conn, "SELECT genres FROM manga_library WHERE id = ?", id2)
        end)
        assert.are.equal("[]", raw[1].genres)

        local updated_id = library.add({
            source_id = "src", manga_id = "m1", title = "One Piece (Updated)",
            genres = '["Drama"]',
        })
        assert.are.equal(id1, updated_id)
        local updated = library.get(id1)
        assert.are.equal("One Piece (Updated)", updated.title)
        assert.are.same({ "Drama" }, updated.genres)
        assert.are.equal(1000, updated.added_at)
        assert.is_nil(updated.description)
        local explicit_id = library.add({
            source_id = "src", manga_id = "m1", title = "One Piece (Updated)",
            genres = '["Drama"]', added_at = 1234,
        })
        assert.are.equal(id1, explicit_id)
        assert.are.equal(1234, library.get(id1).added_at)
        local favorites = library.list()
        assert.are.equal(2, #favorites)
        assert.are.equal(id2, favorites[1].id)
        assert.are.equal(id1, favorites[2].id)
        assert.are.equal(id1, library.get_by_manga("src", "m1").id)
        assert.is_nil(library.get_by_manga("src", "missing"))

        assert.is_true(library.remove("src", "m1"))
        assert.is_false(library.is_favorite("src", "m1"))
        assert.is_nil(library.get(id1))
        assert.are.equal(1, #library.list())
        assert.is_true(library.remove("src", "m1"))
    end)

    it("auto-adds read series without favoriting and lists them with favorites", function()
        local fav_id = library.add({
            source_id = "s", manga_id = "m1", title = "Favorite",
            description = "Pirates", author = "Oda", added_at = 1000,
        })
        local read_row, touch_err = library.touch({
            source_id = "s", manga_id = "m2", title = "Reading",
            author = "A", artist = "B", description = "Read online",
            status = "ONGOING", genres = { "Action" },
            thumbnail_url = "https://img/2.jpg",
            added_at = 2000, last_read_at = 3000, chapters_total = 100,
        })
        assert.is_nil(touch_err)
        assert.are.equal("Reading", read_row.title)
        assert.are.equal(false, read_row.favorite)
        assert.are.equal(3000, read_row.last_read_at)
        assert.are.equal(100, read_row.chapters_total)
        assert.are.same({ "Action" }, read_row.genres)
        assert.are.equal(fav_id, library.get(fav_id).id)

        -- Favorites stay favorites-only; list_all adds in-progress series.
        local favorites = library.list()
        assert.are.equal(1, #favorites)
        assert.are.equal(fav_id, favorites[1].id)
        assert.is_true(favorites[1].favorite)
        assert.is_false(library.is_favorite("s", "m2"))
        local all = library.list_all()
        assert.are.equal(2, #all)
        assert.are.equal("m2", all[1].manga_id)
        assert.are.equal(false, all[1].favorite)
        assert.are.equal("m1", all[2].manga_id)
        assert.are.equal(true, all[2].favorite)

        -- Touching an existing favorite keeps its flag and metadata, filling
        -- only empty fields and growing chapters_total.
        local touched = assert(library.touch({
            source_id = "s", manga_id = "m1",
            title = "Ignored title", author = "Other author",
            artist = "Artist", description = "New description",
            status = "ONGOING", genres = { "Drama" },
            thumbnail_url = "https://img/1.jpg",
            last_read_at = 4000, chapters_total = 80,
        }))
        assert.are.equal("Favorite", touched.title)
        assert.are.equal("Oda", touched.author)
        assert.are.equal("Artist", touched.artist)
        assert.are.equal("Pirates", touched.description)
        assert.are.equal("ONGOING", touched.status)
        assert.are.same({ "Drama" }, touched.genres)
        assert.are.equal("https://img/1.jpg", touched.thumbnail_url)
        assert.are.equal(true, touched.favorite)
        assert.are.equal(4000, touched.last_read_at)
        assert.are.equal(80, touched.chapters_total)
        assert.are.equal(80, assert(library.touch({
            source_id = "s", manga_id = "m1", title = "Favorite",
            last_read_at = 4100, chapters_total = 50,
        })).chapters_total)

        -- Favoriting an auto-added series keeps its progress/history.
        assert.is_true(library.set_favorite("s", "m2", true))
        assert.is_true(library.is_favorite("s", "m2"))
        local favorited = library.get_by_manga("s", "m2")
        assert.is_true(favorited.favorite)
        assert.are.equal(3000, favorited.last_read_at)
        assert.are.equal(2, #library.list())

        -- Reading progress keeps the history time moving.
        assert.is_true(progress.set(read_row.id, "ch1", 5, 10, false))
        assert.is_true(library.get(read_row.id).last_read_at >= 3000)
        assert.is_not_nil(progress.get(read_row.id, "ch1"))

        -- Unfavoriting a read series keeps the row and progress (Continue),
        -- but takes it out of Favorites.
        assert.is_true(library.set_favorite("s", "m2", false))
        assert.is_false(library.is_favorite("s", "m2"))
        assert.are.equal(1, #library.list())
        local kept = library.get_by_manga("s", "m2")
        assert.is_not_nil(kept)
        assert.are.equal(false, kept.favorite)
        assert.is_not_nil(progress.get(read_row.id, "ch1"))
        assert.are.equal(2, #library.list_all())

        -- Unfavoriting a series that was never read removes its row.
        local unread_id = library.add({ source_id = "s", manga_id = "m3", title = "Unread" })
        assert.is_not_nil(library.get(unread_id))
        assert.is_true(library.set_favorite("s", "m3", false))
        assert.is_nil(library.get(unread_id))
        assert.is_nil(library.get_by_manga("s", "m3"))
        assert.are.equal(2, #library.list_all())

        -- An unfavorited row with no read state is not listed either (e.g.
        -- left behind by an older schema or a manual edit).
        db.withDB(function(conn)
            return db.run(conn, [[
INSERT INTO manga_library (source_id, manga_id, title, added_at, favorite)
VALUES ('s', 'stray', 'Stray', 500, 0)
]])
        end)
        assert.is_not_nil(library.get_by_manga("s", "stray"))
        local listed = library.list_all()
        assert.are.equal(2, #listed)
        for _i, row in ipairs(listed) do
            assert.is_true(row.favorite or row.last_read_at ~= nil)
        end

        -- Invalid set_favorite input and missing rows.
        local ok, err = library.set_favorite("s", "m2", "maybe")
        assert.is_nil(ok)
        assert.matches("favorite must be a boolean", err)
        ok, err = library.set_favorite(nil, "m2", false)
        assert.is_nil(ok)
        assert.matches("source_id and manga_id are required", err)
        ok, err = library.set_favorite("s", "missing", true)
        assert.is_nil(ok)
        assert.matches("not in the library", err)
        assert.is_true(library.set_favorite("s", "missing", false))
        ok, err = library.touch("nope")
        assert.is_nil(ok)
        assert.matches("must be a table", err)
    end)

    it("updates library history and read counts when progress changes", function()
        local lib_id = library.add({ source_id = "s", manga_id = "m", title = "T" })
        assert.is_nil(library.get(lib_id).last_read_at)
        local before = os.time()
        assert.is_true(progress.set(lib_id, "ch1", 2, 10, false))
        local after = os.time()
        local row = library.get(lib_id)
        assert.is_true(row.last_read_at >= before and row.last_read_at <= after)
        assert.are.equal(0, row.chapters_read)
        local summary = assert(progress.summary(lib_id))
        assert.are.equal(0, summary.chapters_read)
        assert.are.equal("ch1", summary.latest.chapter_id)
        assert.are.equal(2, summary.latest.page)
        assert.is_false(summary.latest.completed)

        assert.is_true(progress.set(lib_id, "ch1", 10, 10, true))
        assert.are.equal(1, library.get(lib_id).chapters_read)
        assert.is_true(progress.set(lib_id, "ch2", 1, 8, false))
        row = library.get(lib_id)
        assert.are.equal(1, row.chapters_read)
        summary = assert(progress.summary(lib_id))
        assert.are.equal(1, summary.chapters_read)
        assert.are.equal("ch2", summary.latest.chapter_id)
        assert.are.equal(1, summary.latest.page)

        local missing, missing_err = progress.summary("bad")
        assert.is_nil(missing)
        assert.matches("invalid library id", missing_err)
        local empty = assert(progress.summary(9999))
        assert.is_nil(empty.latest)
        assert.are.equal(0, empty.chapters_read)
    end)

    it("rejects malformed favorite input and survives corrupt stored genres", function()
        local ok, err = library.add("nope")
        assert.is_nil(ok)
        assert.matches("must be a table", err)
        ok, err = library.add({})
        assert.is_nil(ok)
        assert.matches("source_id", err)
        ok, err = library.add({ source_id = "s" })
        assert.is_nil(ok)
        assert.matches("manga_id", err)
        ok, err = library.add({ source_id = "s", manga_id = "m" })
        assert.is_nil(ok)
        assert.matches("title", err)
        ok, err = library.add({
            source_id = "s", manga_id = "m", title = "T", genres = "not json",
        })
        assert.is_nil(ok)
        assert.matches("JSON array", err)
        ok, err = library.add({
            source_id = "s", manga_id = "m", title = "T", genres = 42,
        })
        assert.is_nil(ok)
        assert.matches("table or JSON string", err)
        assert.are.same({}, library.list())

        local id = library.add({
            sourceId = 7, mangaId = 8, title = "Numeric", genre = { "Action" },
        })
        assert.is_true(type(id) == "number")
        assert.is_true(library.is_favorite(7, 8))
        assert.are.same({ "Action" }, library.get(id).genres)

        db.withDB(function(conn)
            assert(db.run(conn, "UPDATE manga_library SET genres = ? WHERE id = ?",
                "[not json", id))
        end)
        assert.are.same({}, library.get(id).genres)

        local missing, missing_err = library.get("bad")
        assert.is_nil(missing)
        assert.matches("invalid library id", missing_err)
        assert.is_nil(library.get(9999))
        local removed, removed_err = library.remove(nil, "m")
        assert.is_nil(removed)
        assert.matches("required", removed_err)
    end)

    it("stores progress and cascades it when the favorite is removed", function()
        local lib_id = library.add({ source_id = "s", manga_id = "m", title = "T" })
        local missing, missing_err = progress.get(lib_id, "ch1")
        assert.is_nil(missing)
        assert.is_nil(missing_err)

        local before = os.time()
        assert.is_true(progress.set(lib_id, "ch1", 3, 20, false))
        local after = os.time()
        local row = progress.get(lib_id, "ch1")
        assert.are.same({
            library_id = lib_id, chapter_id = "ch1", page = 3,
            page_count = 20, completed = false, read_at = row.read_at,
        }, row)
        assert.is_true(row.read_at >= before and row.read_at <= after)

        assert.is_true(progress.set(lib_id, "ch1", 20, 20, true))
        local updated = progress.get(lib_id, "ch1")
        assert.are.equal(20, updated.page)
        assert.are.equal(20, updated.page_count)
        assert.is_true(updated.completed)
        assert.is_true(updated.read_at >= row.read_at)

        assert.is_true(progress.set(lib_id, "ch2"))
        local defaults = progress.get(lib_id, "ch2")
        assert.are.equal(0, defaults.page)
        assert.is_nil(defaults.page_count)
        assert.is_false(defaults.completed)
        assert.is_true(progress.set(lib_id, "ch3", -5, -1, 0))
        local clamped = progress.get(lib_id, "ch3")
        assert.are.equal(0, clamped.page)
        assert.is_nil(clamped.page_count)
        assert.is_false(clamped.completed)

        local fk_ok, fk_err = progress.set(999999, "ch1", 1, 2, false)
        assert.is_nil(fk_ok)
        assert.is_truthy(tostring(fk_err):find("FOREIGN KEY", 1, true))

        assert.is_true(library.remove("s", "m"))
        assert.is_nil(progress.get(lib_id, "ch1"))
        assert.is_nil(progress.get(lib_id, "ch2"))
    end)

    it("returns nil, err for invalid progress input and missing favorites", function()
        local lib_id = library.add({ source_id = "s", manga_id = "m", title = "T" })
        local row, err = progress.get(nil, "ch1")
        assert.is_nil(row)
        assert.matches("invalid library id", err)
        row, err = progress.get(lib_id, nil)
        assert.is_nil(row)
        assert.matches("invalid chapter id", err)
        row, err = progress.get("abc", "ch1")
        assert.is_nil(row)
        assert.matches("invalid library id", err)
        assert.is_nil(progress.get(lib_id, "never-read"))

        local ok, set_err = progress.set(lib_id, "ch1", "bad", 10, false)
        assert.is_nil(ok)
        assert.matches("invalid page", set_err)
        ok, set_err = progress.set(nil, "ch1", 1, 10, false)
        assert.is_nil(ok)
        assert.matches("invalid library id", set_err)
        ok, set_err = progress.set(lib_id, "", 1, 10, false)
        assert.is_nil(ok)
        assert.matches("invalid chapter id", set_err)
        assert.are.same({}, progress.pending_pushes())
    end)

    it("stores exact reader positions independently of favorites", function()
        local before = os.time()
        assert.is_true(progress.set_position("ch1", 3, 450, 10, false))
        local after = os.time()
        local row = progress.get_position("ch1")
        assert.are.equal("ch1", row.chapter_id)
        assert.are.equal(3, row.page)
        assert.are.equal(450, row.offset)
        assert.are.equal(10, row.page_count)
        assert.is_false(row.at_end)
        assert.is_true(row.read_at >= before and row.read_at <= after)

        assert.is_true(progress.set_position("ch1", 9, 1200, 10, true))
        row = progress.get_position("ch1")
        assert.are.equal(9, row.page)
        assert.are.equal(1200, row.offset)
        assert.is_true(row.at_end)

        -- Page indexes are clamped to a known page count; negatives become 0.
        assert.is_true(progress.set_position("ch2", 99, -5, 10, 0))
        row = progress.get_position("ch2")
        assert.are.equal(9, row.page)
        assert.are.equal(0, row.offset)
        assert.is_false(row.at_end)
        assert.is_true(progress.set_position("ch3", nil, nil, -1, nil))
        row = progress.get_position("ch3")
        assert.are.equal(0, row.page)
        assert.are.equal(0, row.offset)
        assert.is_nil(row.page_count)

        local positions = progress.positions_map()
        assert.are.equal(9, positions["ch1"].page)
        assert.are.equal(1200, positions["ch1"].offset)
        assert.are.equal(9, positions["ch2"].page)
        assert.are.equal(0, positions["ch3"].page)
        assert.is_nil(positions["missing"])

        assert.is_nil(progress.get_position("missing"))
        assert.is_true(progress.clear_position("ch1"))
        assert.is_true(progress.clear_position("missing"))
        assert.is_nil(progress.get_position("ch1"))
        assert.is_nil(progress.positions_map()["ch1"])

        local ok, err = progress.get_position(nil)
        assert.is_nil(ok)
        assert.matches("invalid chapter id", err)
        ok, err = progress.set_position(nil, 1, 0)
        assert.is_nil(ok)
        assert.matches("invalid chapter id", err)
        ok, err = progress.set_position("ch4", "bad", 0)
        assert.is_nil(ok)
        assert.matches("invalid page", err)
        ok, err = progress.set_position("ch4", 0, "bad")
        assert.is_nil(ok)
        assert.matches("invalid offset", err)
        ok, err = progress.clear_position(nil)
        assert.is_nil(ok)
        assert.matches("invalid chapter id", err)
    end)

    it("resolves per-series reader settings against defaults", function()
        local defaults = {
            mode = "paged", direction = "rtl", fit = "page", auto_advance = false,
        }
        local settings, custom, err = reader_settings.resolve("s1", "m1", defaults)
        assert.is_nil(err)
        assert.is_false(custom)
        assert.are.same(defaults, settings)

        assert.is_true(reader_settings.save("s1", "m1", {
            mode = "strip", direction = "ltr", fit = "page", auto_advance = true,
        }))
        local stored = reader_settings.get("s1", "m1")
        assert.are.equal("strip", stored.mode)
        assert.are.equal("ltr", stored.direction)
        assert.are.equal("page", stored.fit)
        assert.is_true(stored.auto_advance)
        assert.is_true(stored.updated_at > 0)
        settings, custom, err = reader_settings.resolve("s1", "m1", defaults)
        assert.is_nil(err)
        assert.is_true(custom)
        assert.are.same({
            mode = "strip", direction = "ltr", fit = "page", auto_advance = true,
        }, settings)

        -- Saving normalizes invalid values back to defaults.
        assert.is_true(reader_settings.save("s2", "m2", {
            mode = "bogus", direction = "up", fit = "huge", auto_advance = "maybe",
        }))
        local normalized = reader_settings.get("s2", "m2")
        assert.are.same({
            mode = "paged", direction = "rtl", fit = "page", auto_advance = false,
        }, {
            mode = normalized.mode, direction = normalized.direction,
            fit = normalized.fit, auto_advance = normalized.auto_advance,
        })

        -- A missing row means defaults; clearing restores that.
        assert.is_true(reader_settings.clear("s1", "m1"))
        assert.is_true(reader_settings.clear("s1", "m1"))
        assert.is_nil(reader_settings.get("s1", "m1"))
        settings, custom, err = reader_settings.resolve("s1", "m1", defaults)
        assert.is_nil(err)
        assert.is_false(custom)
        assert.are.same(defaults, settings)

        local bad, bad_err = reader_settings.get(nil, "m1")
        assert.is_nil(bad)
        assert.matches("required", bad_err)
        bad, bad_err = reader_settings.save("s1", "", defaults)
        assert.is_nil(bad)
        assert.matches("required", bad_err)
        local fallback, is_custom, resolve_err = reader_settings.resolve("", "m1", defaults)
        assert.is_false(is_custom)
        assert.matches("required", resolve_err)
        assert.are.same(defaults, fallback)
    end)

    it("queues downloads, tracks progress and finishes with CBZ metadata", function()
        local row, queued = downloads.queue({
            chapter_id = "ch1", library_id = 7, source_id = "s1", manga_id = "m1",
            series_title = "Series One", chapter_title = "Ch. 1", chapter_number = 1,
            scanlator = "official", author = "Author", language = "en",
        }, 100)
        assert.is_true(queued)
        assert.are.equal("ch1", row.chapter_id)
        assert.are.equal(7, row.library_id)
        assert.are.equal("queued", row.state)
        assert.are.equal(0, row.percent)
        assert.are.equal(100, row.created_at)

        local again, again_queued = downloads.queue({ chapter_id = "ch1" }, 101)
        assert.is_false(again_queued)
        assert.are.equal("queued", again.state)
        assert.are.equal("Series One", again.series_title)

        local row2, queued2 = downloads.queue({
            chapter_id = "ch2", source_id = "s1", manga_id = "m1",
            series_title = "Series One", chapter_title = "Ch. 2", chapter_number = 2,
        }, 102)
        assert.is_true(queued2)
        assert.are.equal("ch2", row2.chapter_id)
        assert.are.equal(2, row2.chapter_number)

        local list = downloads.list()
        assert.are.equal("ch1", list[1].chapter_id)
        assert.are.equal("ch2", list[2].chapter_id)

        assert.is_true(downloads.mark_downloading("ch1", 110))
        assert.is_true(downloads.set_progress("ch1", 55, 20, 120))
        local active = downloads.get("ch1")
        assert.are.equal("downloading", active.state)
        assert.are.equal(55, active.percent)
        assert.are.equal(20, active.page_count)

        local path = "/library/Manga/Series One - Ch. 1.cbz"
        assert.is_true(downloads.set_done("ch1", path, 12345, 20, 130))
        local done = downloads.get("ch1")
        assert.are.equal("done", done.state)
        assert.are.equal(100, done.percent)
        assert.are.equal(path, done.path)
        assert.are.equal(12345, done.bytes)
        assert.are.equal(20, done.page_count)
        assert.are.equal(130, done.finished_at)
        assert.is_nil(done.error)

        local done_again, requeued = downloads.queue({ chapter_id = "ch1" }, 140)
        assert.is_false(requeued)
        assert.are.equal("done", done_again.state)
        assert.are.equal(path, done_again.path)

        assert.is_true(downloads.set_error("ch2", "Offline", 150))
        local failed = downloads.get("ch2")
        assert.are.equal("error", failed.state)
        assert.are.equal("Offline", failed.error)
        assert.is_nil(failed.finished_at)

        local retried, retried_queued = downloads.queue({
            chapter_id = "ch2", source_id = "s1", manga_id = "m1",
            series_title = "Series One", chapter_title = "Ch. 2", chapter_number = 2,
        }, 160)
        assert.is_true(retried_queued)
        assert.are.equal("queued", retried.state)
        assert.is_nil(retried.error)
        assert.is_nil(retried.path)
        assert.are.equal(160, retried.created_at)
        assert.are.equal(0, retried.percent)

        local map = downloads.map()
        assert.are.equal("done", map.ch1.state)
        assert.are.equal("queued", map.ch2.state)

        -- A server/series change for the same numeric chapter id must requeue
        -- instead of reusing another server's finished download.
        local mismatch, mismatch_queued = downloads.queue({
            chapter_id = "ch1", source_id = "s2", manga_id = "m2",
            series_title = "Other Series", chapter_title = "Ch. 1",
        }, 170)
        assert.is_true(mismatch_queued)
        assert.are.equal("queued", mismatch.state)
        assert.are.equal("s2", mismatch.source_id)

        assert.is_true(downloads.remove("ch2"))
        assert.is_nil(downloads.get("ch2"))
    end)

    it("orders active downloads first and validates input", function()
        downloads.queue({ chapter_id = "a" }, 1)
        downloads.queue({ chapter_id = "b" }, 2)
        downloads.mark_downloading("a", 3)
        downloads.set_done("a", "/x/a.cbz", 10, 1, 4)
        downloads.set_error("b", "Boom", 5)
        downloads.queue({ chapter_id = "c" }, 6)
        local list = downloads.list()
        assert.are.same({ "c", "b", "a" }, {
            list[1].chapter_id, list[2].chapter_id, list[3].chapter_id,
        })

        local row, err = downloads.queue({})
        assert.is_nil(row)
        assert.matches("chapter_id", err)
        row, err = downloads.queue("nope")
        assert.is_nil(row)
        assert.matches("metadata", err)
        local ok
        ok, err = downloads.mark_downloading(nil)
        assert.is_nil(ok)
        assert.matches("chapter id", err)
        ok, err = downloads.set_progress("a", 10, -1)
        assert.is_nil(ok)
        assert.matches("page count", err)
        ok, err = downloads.set_done("a", "", 0)
        assert.is_nil(ok)
        assert.matches("path", err)
        ok = downloads.set_error("a", "")
        assert.is_true(ok)
        assert.are.equal("Download failed", downloads.get("a").error)
        ok, err = downloads.remove(nil)
        assert.is_nil(ok)
        assert.matches("chapter id", err)

        assert.is_true(downloads.set_progress("missing", 50))
        assert.is_nil(downloads.get("missing"))
    end)

    it("queues read-state pushes oldest first and clears them", function()
        assert.is_true(progress.enqueue_push("ch-b", false, 4, 200))
        assert.is_true(progress.enqueue_push("ch-a", true, 0, 100))
        assert.is_true(progress.enqueue_push("ch-c", false, 7, 300))
        local queued = progress.pending_pushes()
        assert.are.same({
            { chapter_id = "ch-a", is_read = true, page = 0, queued_at = 100 },
            { chapter_id = "ch-b", is_read = false, page = 4, queued_at = 200 },
            { chapter_id = "ch-c", is_read = false, page = 7, queued_at = 300 },
        }, queued)

        assert.is_true(progress.enqueue_push("ch-b", true, 12, 999))
        queued = progress.pending_pushes()
        assert.are.equal("ch-a", queued[1].chapter_id)
        assert.are.equal("ch-c", queued[2].chapter_id)
        assert.are.equal("ch-b", queued[3].chapter_id)
        assert.is_true(queued[3].is_read)
        assert.are.equal(12, queued[3].page)
        assert.are.equal(999, queued[3].queued_at)

        assert.is_true(progress.enqueue_push("ch-x", true, 1))
        assert.is_true(progress.enqueue_push("ch-y", false, 2))
        queued = progress.pending_pushes()
        local index = {}
        for position, item in ipairs(queued) do
            index[item.chapter_id] = position
        end
        assert.is_true(index["ch-x"] < index["ch-y"])

        assert.is_true(progress.clear_push("ch-b"))
        assert.is_true(progress.clear_push("ch-missing"))
        queued = progress.pending_pushes()
        local ids = {}
        for _i, item in ipairs(queued) do
            ids[#ids + 1] = item.chapter_id
        end
        assert.are.same({ "ch-a", "ch-c", "ch-x", "ch-y" }, ids)

        local ok, err = progress.enqueue_push(nil, true, 0)
        assert.is_nil(ok)
        assert.matches("invalid chapter id", err)
        ok, err = progress.enqueue_push("ch-z", "banana", 0)
        assert.is_nil(ok)
        assert.matches("invalid is_read", err)
        ok, err = progress.enqueue_push("ch-z", true, "banana")
        assert.is_nil(ok)
        assert.matches("invalid page", err)
        ok, err = progress.clear_push(nil)
        assert.is_nil(ok)
        assert.matches("invalid chapter id", err)
    end)

    it("persists all store tables across reconnects", function()
        assert.is_true(sources.replaceAll({
            { id = "s1", name = "Source", lang = "en" },
        }))
        local lib_id = library.add({
            source_id = "s1", manga_id = "m1", title = "Persisted",
            genres = { "Action" },
        })
        assert.is_true(progress.set(lib_id, "ch1", 7, 10, false))
        assert.is_true(progress.enqueue_push("ch1", false, 7, 500))
        db.close()

        unload_store()
        load_store()

        local list = sources.list()
        assert.are.equal(1, #list)
        assert.are.equal("s1", list[1].id)
        local row = library.get(lib_id)
        assert.are.equal("Persisted", row.title)
        assert.are.same({ "Action" }, row.genres)
        local saved_progress = progress.get(lib_id, "ch1")
        assert.are.equal(7, saved_progress.page)
        local pushes = progress.pending_pushes()
        assert.are.equal(1, #pushes)
        assert.are.equal("ch1", pushes[1].chapter_id)
        db.close()

        local conn, err = db.open(db_path)
        assert.is_nil(err)
        assert.is_truthy(conn)
        assert.are.equal(1, tonumber(conn:exec("SELECT count(*) FROM manga_library")[1][1]))
        db.close(conn)
    end)

    it("adds missing columns to an existing database without losing rows", function()
        local raw = assert(REAL_SQLITE_OPEN(db_path))
        raw:exec([[
            CREATE TABLE manga_library (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                source_id TEXT NOT NULL,
                manga_id TEXT NOT NULL,
                title TEXT NOT NULL,
                added_at INTEGER NOT NULL
            );
            INSERT INTO manga_library (source_id, manga_id, title, added_at)
            VALUES ('s1', 'm1', 'Old Favorite', 123);
            CREATE TABLE manga_sources (
                source_id TEXT PRIMARY KEY,
                name TEXT
            );
            INSERT INTO manga_sources (source_id, name) VALUES ('s1', 'Old Source');
            CREATE TABLE manga_downloads (
                chapter_id TEXT PRIMARY KEY,
                library_id INTEGER,
                state TEXT,
                percent INTEGER,
                path TEXT,
                bytes INTEGER,
                error TEXT,
                updated_at INTEGER
            );
        ]])
        raw:close()

        unload_store()
        load_store()

        local favorites = library.list()
        assert.are.equal(1, #favorites)
        assert.are.equal("Old Favorite", favorites[1].title)
        assert.are.same({}, favorites[1].genres)
        assert.is_true(favorites[1].favorite)
        assert.is_true(library.is_favorite("s1", "m1"))
        assert.are.equal(123, favorites[1].added_at)
        local old_favorite = db.withDB(function(conn)
            return db.query(conn, [[
SELECT favorite FROM manga_library WHERE source_id = 's1' AND manga_id = 'm1'
]])
        end)
        assert.are.equal(1, old_favorite[1].favorite)

        local source = sources.get("s1")
        assert.are.equal("Old Source", source.name)
        assert.is_false(source.is_nsfw)
        assert.is_false(source.supports_latest)

        local old_download, queued = downloads.queue({
            chapter_id = "old-ch", source_id = "s1", manga_id = "m1",
            series_title = "Old Series", chapter_title = "Ch. 1",
        }, 200)
        assert.is_true(queued)
        assert.are.equal("Old Series", old_download.series_title)
        assert.are.equal(200, old_download.created_at)

        local conn, err = db.open(db_path)
        assert.is_nil(err)
        local result = conn:exec("PRAGMA table_info(manga_library)")
        local names = {}
        for index = 1, #result[2] do names[result[2][index]] = true end
        for _i, name in ipairs({
            "author", "artist", "description", "status", "genres", "cover_path",
            "thumbnail_url", "last_chapter_id", "last_read_at", "chapters_total",
            "chapters_read", "favorite",
        }) do
            assert.is_true(names[name], name)
        end
        local download_result = conn:exec("PRAGMA table_info(manga_downloads)")
        local download_names = {}
        for index = 1, #download_result[2] do
            download_names[download_result[2][index]] = true
        end
        for _i, name in ipairs({
            "source_id", "manga_id", "series_title", "chapter_title",
            "chapter_number", "scanlator", "author", "language", "page_count",
            "created_at", "finished_at",
        }) do
            assert.is_true(download_names[name], name)
        end
        db.close(conn)
    end)

    it("does nothing when the read-state queue is empty", function()
        local calls = 0
        local pushed, remaining, err = sync.flush(mock_client(function()
            calls = calls + 1
            return { updateChapters = { chapters = {} } }
        end))
        assert.are.equal(0, pushed)
        assert.are.equal(0, remaining)
        assert.is_nil(err)
        assert.are.equal(0, calls)
    end)

    it("batches read-state pushes with the same patch into one updateChapters call", function()
        enqueue("1", true, 0, 30)
        enqueue("2", true, 0, 10)
        enqueue("3", true, 0, 20)
        local calls = {}
        local pushed, remaining, err = sync.flush(mock_client(function(document, variables)
            calls[#calls + 1] = { document = document, variables = variables }
            return { updateChapters = { chapters = {} } }
        end))
        assert.are.equal(3, pushed)
        assert.are.equal(0, remaining)
        assert.is_nil(err)
        assert.are.equal(1, #calls)
        assert.are.same({ 2, 3, 1 }, calls[1].variables.ids)
        assert.are.same({ isRead = true, lastPageRead = 0 }, calls[1].variables.patch)
        assert.is_truthy(calls[1].document:find("updateChapters", 1, true))
        assert.are.same({}, progress.pending_pushes())
    end)

    it("splits different read-state patches into separate calls", function()
        enqueue("1", true, 0)
        enqueue("2", false, 0)
        enqueue("3", true, 0)
        enqueue("4", false, 7)
        local calls = {}
        local pushed, remaining, err = sync.flush(mock_client(function(_document, variables)
            calls[#calls + 1] = variables
            return { updateChapters = { chapters = {} } }
        end))
        assert.are.equal(4, pushed)
        assert.are.equal(0, remaining)
        assert.is_nil(err)
        assert.are.equal(3, #calls)
        assert.are.same({ 1, 3 }, calls[1].ids)
        assert.are.same({ isRead = true, lastPageRead = 0 }, calls[1].patch)
        assert.are.same({ 2 }, calls[2].ids)
        assert.are.same({ isRead = false, lastPageRead = 0 }, calls[2].patch)
        assert.are.same({ 4 }, calls[3].ids)
        assert.are.same({ isRead = false, lastPageRead = 7 }, calls[3].patch)
    end)

    it("keeps the read-state queue on transport errors", function()
        enqueue("1", true, 0)
        enqueue("2", true, 0)
        local pushed, remaining, err = sync.flush(mock_client(function()
            return nil, { kind = "offline" }
        end))
        assert.are.equal(0, pushed)
        assert.are.equal(2, remaining)
        assert.are.equal("offline", err.kind)
        assert.are.equal(2, #progress.pending_pushes())

        local calls = 0
        pushed, remaining, err = sync.flush(mock_client(function(_document, variables)
            calls = calls + 1
            assert.are.same({ 1, 2 }, variables.ids)
            return { updateChapters = { chapters = {} } }
        end))
        assert.are.equal(2, pushed)
        assert.are.equal(0, remaining)
        assert.is_nil(err)
        assert.are.equal(1, calls)
        assert.are.same({}, progress.pending_pushes())
    end)

    it("stops at the first failed push batch and keeps the remaining entries", function()
        enqueue("1", true, 0)
        enqueue("2", false, 0)
        local calls = 0
        local pushed, remaining, err = sync.flush(mock_client(function()
            calls = calls + 1
            if calls == 1 then
                return { updateChapters = { chapters = { { id = 1 } } } }
            end
            return nil, { kind = "server", status = 500 }
        end))
        assert.are.equal(1, pushed)
        assert.are.equal(1, remaining)
        assert.are.equal("server", err.kind)
        local pending = progress.pending_pushes()
        assert.are.equal(1, #pending)
        assert.are.equal("2", pending[1].chapter_id)
    end)

    it("drops rejected push batches instead of blocking later pushes", function()
        enqueue("1", true, 0)
        enqueue("2", false, 0)
        local calls = 0
        local pushed, remaining, err = sync.flush(mock_client(function()
            calls = calls + 1
            if calls == 1 then
                return nil, { kind = "graphql", message = "Collection is empty." }
            end
            return { updateChapters = { chapters = {} } }
        end))
        assert.are.equal(1, pushed)
        assert.are.equal(0, remaining)
        assert.are.equal("graphql", err.kind)
        assert.are.same({}, progress.pending_pushes())
    end)

    it("rejects malformed clients and drops pushes without numeric chapter ids", function()
        local pushed, remaining, err = sync.flush(nil)
        assert.are.equal(0, pushed)
        assert.is_nil(remaining)
        assert.are.equal("malformed", err.kind)

        enqueue("not-a-number", true, 0)
        local calls = 0
        pushed, remaining, err = sync.flush(mock_client(function()
            calls = calls + 1
            return { updateChapters = { chapters = {} } }
        end))
        assert.are.equal(0, pushed)
        assert.are.equal(0, remaining)
        assert.is_nil(err)
        assert.are.equal(0, calls)
        assert.are.same({}, progress.pending_pushes())
    end)
end)

describe("manga download manager", function()
    local STORE_MODULES = {
        "modules/manga/store/db",
        "modules/manga/store/downloads",
        "modules/manga/downloads/manager",
    }
    local test_dir, db, downloads, manager, Paths
    local saved_plugin, saved_storage, saved_logger, saved_job
    local behavior, spawned, scheduled, terminated, next_pid
    local standby_prevented, standby_allowed
    local server

    local function write_file(path, content)
        local file = assert(io.open(path, "wb"))
        file:write(content)
        file:close()
        return path
    end

    local function unload()
        for _i, name in ipairs(STORE_MODULES) do ZenSpec.unload(name) end
    end

    local function load()
        db = require(STORE_MODULES[1])
        downloads = require(STORE_MODULES[2])
        manager = require(STORE_MODULES[3])
    end

    local function hooks()
        return {
            spawn = function(fn)
                next_pid = next_pid + 1
                spawned[next_pid] = { fn = fn, done = false }
                return next_pid
            end,
            is_done = function(pid)
                return spawned[pid] ~= nil and spawned[pid].done == true
            end,
            terminate = function(pid)
                if spawned[pid] then
                    spawned[pid].done = true
                    terminated[pid] = true
                end
            end,
            reap = function() return true end,
            schedule = function(delay, fn)
                scheduled[#scheduled + 1] = { delay = delay, fn = fn }
            end,
            prevent_standby = function()
                standby_prevented = standby_prevented + 1
            end,
            allow_standby = function()
                standby_allowed = standby_allowed + 1
            end,
            now = function() return 5000 end,
        }
    end

    local function run_child(pid)
        local child = assert(spawned[pid], "no child process " .. tostring(pid))
        child.fn()
        child.done = true
    end

    local function chapter(id)
        return { id = id, chapter_number = 1, name = "Ch. 1", scanlator = "official" }
    end

    local function enqueue(id, opts)
        opts = opts or {}
        return manager.enqueue{
            server = opts.server or server,
            manga = {
                id = "m1", source_id = "s1", title = "Series", author = "Author",
            },
            chapter = chapter(id),
            library_id = opts.library_id,
        }
    end

    before_each(function()
        saved_plugin = _G.__ZEN_UI_PLUGIN
        saved_storage = package.loaded["datastorage"]
        saved_logger = package.loaded["common/zen_logger"]
        saved_job = { loaded = package.loaded["modules/manga/downloads/job"],
            preload = package.preload["modules/manga/downloads/job"] }
        behavior, spawned, scheduled, terminated, next_pid = {}, {}, {}, {}, 0
        standby_prevented, standby_allowed = 0, 0
        test_dir = os.tmpname()
        os.remove(test_dir)
        assert(lfs.mkdir(test_dir))
        ZenSpec.replace("common/zen_logger", {
            new = function() return { warn = function() end } end,
        })
        ZenSpec.replace("datastorage", {
            getSettingsDir = function() return test_dir end,
            getDataDir = function() return test_dir end,
        })
        server = { base_url = "https://manga.example", auth_mode = "none" }
        _G.__ZEN_UI_PLUGIN = {
            config = { manga = { downloads = { directory = test_dir .. "/library" } } },
        }
        local fake_job = {
            run = function(opts, progress)
                progress({ state = "downloading", percent = 10, page = 0, pages = 2 })
                if behavior[opts.chapter_id] == "error" then
                    return nil, { kind = "offline", message = "offline" }
                end
                if behavior[opts.chapter_id] == "write_then_error" then
                    write_file(opts.destination, "CBZ")
                    write_file(opts.destination .. ".part", "partial")
                    return nil, { kind = "network", message = "after write" }
                end
                write_file(opts.destination, "CBZ")
                progress({ state = "downloading", percent = 100, page = 2, pages = 2 })
                return { path = opts.destination, bytes = 3, page_count = 2 }
            end,
        }
        package.loaded["modules/manga/downloads/job"] = fake_job
        package.preload["modules/manga/downloads/job"] = function() return fake_job end
        unload()
        load()
        Paths = require("modules/manga/downloads/paths")
        assert(Paths.ensure_dir(test_dir .. "/library"))
        manager._hooks = hooks()
        manager._reset()
    end)

    after_each(function()
        if db and type(db.close) == "function" then pcall(db.close) end
        unload()
        if saved_job.loaded ~= nil then
            package.loaded["modules/manga/downloads/job"] = saved_job.loaded
        else
            package.loaded["modules/manga/downloads/job"] = nil
        end
        package.preload["modules/manga/downloads/job"] = saved_job.preload
        package.loaded["datastorage"] = saved_storage
        package.loaded["common/zen_logger"] = saved_logger
        _G.__ZEN_UI_PLUGIN = saved_plugin
        if test_dir and lfs.attributes(test_dir, "mode") == "directory" then
            Paths.remove_tree(test_dir)
        end
    end)

    it("runs a job, reports progress and completes with a library CBZ", function()
        local notified = 0
        local unsubscribe = manager.subscribe(function() notified = notified + 1 end)
        local row, queued = enqueue("ch1")
        assert.is_true(queued)
        assert.are.equal("downloading", row.state)
        assert.are.equal(1, next_pid)
        assert.are.equal(1, manager._snapshot().active)
        assert.are.equal(0, manager._snapshot().pending)
        local expected = test_dir .. "/library/Series - Ch. 1.cbz"
        assert.are.equal("ch1", manager._snapshot().reserved[expected])
        assert.is_true(notified >= 1)
        assert.are.equal(1, standby_prevented)
        assert.are.equal(0, standby_allowed)

        -- A child status update is applied without finishing the job.
        write_file(Paths.status_path("ch1"),
            '{"state":"downloading","percent":42,"page":1,"pages":3}')
        manager._tick()
        local active = downloads.get("ch1")
        assert.are.equal("downloading", active.state)
        assert.are.equal(42, active.percent)
        assert.are.equal(3, active.page_count)
        assert.is_true(notified >= 2)

        run_child(1)
        manager._tick()
        local done = downloads.get("ch1")
        assert.are.equal("done", done.state)
        assert.are.equal(expected, done.path)
        assert.are.equal(3, done.bytes)
        assert.are.equal(2, done.page_count)
        assert.are.equal("file", lfs.attributes(expected, "mode"))
        assert.are.equal(0, manager._snapshot().active)
        assert.is_nil(next(manager._snapshot().reserved))
        assert.are.equal(1, standby_prevented)
        assert.are.equal(1, standby_allowed)
        assert.is_nil(lfs.attributes(Paths.status_path("ch1"), "mode"))
        assert.is_nil(lfs.attributes(Paths.temp_dir("ch1"), "mode"))

        local again, again_queued = enqueue("ch1")
        assert.is_false(again_queued)
        assert.are.equal("done", again.state)
        assert.are.equal(1, next_pid)

        local bad, bad_err = enqueue("nocfg", { server = { base_url = "" } })
        assert.is_nil(bad)
        assert.matches("not configured", bad_err)
        bad, bad_err = manager.enqueue{ server = server, manga = { title = "S" }, chapter = {} }
        assert.is_nil(bad)
        assert.matches("no id", bad_err)
        unsubscribe()
        local before = notified
        manager._tick()
        assert.are.equal(before, notified)
    end)

    it("runs at most two jobs and starts queued jobs as slots free up", function()
        enqueue("ch1")
        enqueue("ch2")
        enqueue("ch3")
        assert.are.equal(2, next_pid)
        assert.are.equal(2, manager._snapshot().active)
        assert.are.equal(1, manager._snapshot().pending)

        run_child(1)
        manager._tick()
        assert.are.equal(3, next_pid)
        assert.are.equal(2, manager._snapshot().active)
        assert.are.equal(0, manager._snapshot().pending)
        assert.are.equal("done", downloads.get("ch1").state)
        assert.are.equal("downloading", downloads.get("ch2").state)
        assert.are.equal("downloading", downloads.get("ch3").state)

        run_child(2)
        run_child(3)
        manager._tick()
        assert.are.equal(0, manager._snapshot().active)
        local paths = {}
        for _i, id in ipairs({ "ch1", "ch2", "ch3" }) do
            assert.are.equal("done", downloads.get(id).state)
            paths[#paths + 1] = downloads.get(id).path
            assert.are.equal("file", lfs.attributes(paths[#paths], "mode"))
        end
        table.sort(paths)
        assert.are.same({
            test_dir .. "/library/Series - Ch. 1 [ch2].cbz",
            test_dir .. "/library/Series - Ch. 1 [ch3].cbz",
            test_dir .. "/library/Series - Ch. 1.cbz",
        }, paths)
    end)

    it("records errors, retries failures and removes active or finished rows", function()
        -- A CBZ written just before the child failed must not stay behind.
        behavior.orphan = "write_then_error"
        enqueue("orphan")
        run_child(next_pid)
        manager._tick()
        local orphan = downloads.get("orphan")
        assert.are.equal("error", orphan.state)
        local orphan_path = test_dir .. "/library/Series - Ch. 1.cbz"
        assert.is_nil(lfs.attributes(orphan_path, "mode"))
        assert.is_nil(lfs.attributes(orphan_path .. ".part", "mode"))
        assert.are.equal(0, manager._snapshot().active)
        assert.is_nil(next(manager._snapshot().reserved))
        manager.remove("orphan")

        behavior.bad = "error"
        enqueue("bad")
        run_child(next_pid)
        manager._tick()
        local failed = downloads.get("bad")
        assert.are.equal("error", failed.state)
        assert.matches("Offline", failed.error)
        assert.are.equal(0, manager._snapshot().active)
        assert.is_nil(next(manager._snapshot().reserved))
        local failed_path = test_dir .. "/library/Series - Ch. 1.cbz"
        assert.is_nil(lfs.attributes(failed_path, "mode"))

        behavior.bad = nil
        local retried, retry_queued = manager.retry("bad", server)
        assert.is_true(retry_queued)
        assert.are.equal("downloading", retried.state)
        run_child(next_pid)
        manager._tick()
        assert.are.equal("done", downloads.get("bad").state)
        assert.are.equal("file", lfs.attributes(failed_path, "mode"))

        -- A finished row whose CBZ disappeared is reconciled and can be retried.
        os.remove(failed_path)
        local reconciled = manager.map()["bad"]
        assert.are.equal("error", reconciled.state)
        assert.matches("missing", reconciled.error)
        local re_done, re_queued = manager.retry("bad", server)
        assert.is_true(re_queued)
        assert.are.equal("downloading", re_done.state)
        run_child(next_pid)
        manager._tick()
        assert.are.equal("done", downloads.get("bad").state)
        assert.are.equal("file", lfs.attributes(failed_path, "mode"))

        -- Removing an error row must not delete a CBZ that exists at its old path.
        local keep_path = test_dir .. "/library/user-book.cbz"
        write_file(keep_path, "book")
        downloads.queue({ chapter_id = "keep", source_id = "s1", manga_id = "m1" }, 7000)
        downloads.set_done("keep", keep_path, 4, 1, 7001)
        downloads.set_error("keep", "The downloaded file is missing.", 7002)
        assert.is_true(manager.remove("keep"))
        assert.are.equal("file", lfs.attributes(keep_path, "mode"))
        os.remove(keep_path)

        assert.is_true(manager.remove("bad"))
        assert.is_nil(downloads.get("bad"))
        assert.is_nil(lfs.attributes(failed_path, "mode"))

        enqueue("slow")
        local pid = next_pid
        local destination = next(manager._snapshot().reserved)
        write_file(destination, "partial")
        assert.is_true(manager.remove("slow"))
        assert.is_true(terminated[pid])
        assert.are.equal(0, manager._snapshot().active)
        assert.is_nil(downloads.get("slow"))
        assert.is_nil(lfs.attributes(destination, "mode"))

        enqueue("q1")
        enqueue("q2")
        enqueue("q3")
        assert.are.equal(1, manager._snapshot().pending)
        assert.is_true(manager.remove("q3"))
        assert.is_nil(downloads.get("q3"))
        assert.are.equal(0, manager._snapshot().pending)
        manager.remove("q1")
        manager.remove("q2")
    end)

    it("recovers interrupted and missing downloads on startup", function()
        downloads.queue({ chapter_id = "interrupted", series_title = "S" }, 1)
        downloads.mark_downloading("interrupted", 2)
        downloads.queue({ chapter_id = "missing", series_title = "S" }, 3)
        downloads.set_done("missing", test_dir .. "/library/gone.cbz", 10, 1, 4)
        local ok_path = test_dir .. "/library/ok.cbz"
        write_file(ok_path, "CBZ")
        downloads.queue({ chapter_id = "ok", series_title = "S" }, 5)
        downloads.set_done("ok", ok_path, 3, 1, 6)

        assert.is_true(Paths.ensure_dir(Paths.temp_dir("interrupted")))
        write_file(Paths.temp_dir("interrupted") .. "/0001.jpg", "page")
        write_file(Paths.status_path("interrupted"), '{"state":"downloading"}')

        manager._reset()
        manager.ensure_started()
        local interrupted = downloads.get("interrupted")
        assert.are.equal("error", interrupted.state)
        assert.matches("interrupted", interrupted.error)
        local missing = downloads.get("missing")
        assert.are.equal("error", missing.state)
        assert.matches("missing", missing.error)
        assert.are.equal("done", downloads.get("ok").state)
        assert.is_nil(lfs.attributes(Paths.temp_dir("interrupted"), "mode"))
        assert.is_nil(lfs.attributes(Paths.status_path("interrupted"), "mode"))

        enqueue("fresh")
        run_child(next_pid)
        manager._tick()
        assert.are.equal("done", downloads.get("fresh").state)
    end)
end)
