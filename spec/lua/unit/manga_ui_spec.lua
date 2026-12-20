require("ffi/loadlib")

describe("manga UI helpers", function()
    local original_plugin

    before_each(function()
        original_plugin = rawget(_G, "__ZEN_UI_PLUGIN")
        ZenSpec.unload("modules/manga/ui/sources_model")
        ZenSpec.unload("modules/manga/ui/errors")
        ZenSpec.unload("modules/manga/cache/covers")
        ZenSpec.unload("modules/manga")
        ZenSpec.unload("modules/manga/init")
    end)

    after_each(function()
        _G.__ZEN_UI_PLUGIN = original_plugin
    end)

    it("filters sources by language and NSFW visibility", function()
        local model = require("modules/manga/ui/sources_model")
        local sources = {
            { id = "1", name = "EN", lang = "en", is_nsfw = true },
            { id = "2", name = "ALL", lang = "all", is_nsfw = false },
            { id = "3", name = "DE", lang = "de", is_nsfw = false },
        }
        local visible = model.filter(sources, { language = "en", show_nsfw = true })
        assert.are.same({ "1", "2" }, { visible[1].id, visible[2].id })

        visible = model.filter(sources, { language = "en", show_nsfw = false })
        assert.are.same({ "2" }, { visible[1].id })

        visible = model.filter(sources, { language = "all", show_nsfw = true })
        assert.are.equal(3, #visible)
    end)

    it("pins the last used source first without dropping others", function()
        local model = require("modules/manga/ui/sources_model")
        local ordered = model.order({
            { id = "1", name = "One" },
            { id = "2", name = "Two" },
            { id = "3", name = "Three" },
        }, 2)
        assert.are.same({ "2", "1", "3" }, { ordered[1].id, ordered[2].id, ordered[3].id })
    end)

    it("derives display labels and detail lines safely", function()
        local model = require("modules/manga/ui/sources_model")
        assert.are.equal("MangaFire (EN)", model.label({ display_name = "MangaFire (EN)", name = "MangaFire" }))
        assert.are.equal("Name", model.label({ name = "Name" }))
        assert.are.equal("EN · NSFW", model.detail({ lang = "en", is_nsfw = true }))
        assert.are.equal("Local", model.detail({ lang = "localsourcelang", is_nsfw = false }))
    end)

    it("scopes cover cache keys per server", function()
        local covers = require("modules/manga/cache/covers")
        local a = covers.scope({ base_url = "https://a.example", username = "zenos" })
        local b = covers.scope({ base_url = "https://a.example", username = "zenos" })
        local c = covers.scope({ base_url = "https://b.example", username = "zenos" })
        assert.are.equal(a, b)
        assert.are_not.equal(a, c)
    end)

    it("detects whether a manga server is configured", function()
        _G.__ZEN_UI_PLUGIN = { config = { manga = { server = { base_url = "" } } } }
        local Manga = require("modules/manga/init")
        assert.is_false(Manga.isConfigured())
        _G.__ZEN_UI_PLUGIN.config.manga.server.base_url = "https://suwayomi.example"
        assert.is_true(Manga.isConfigured())
    end)

    it("turns a Cloudflare bypass error into an actionable hint", function()
        local errors = require("modules/manga/ui/errors")
        assert.are.equal(
            "This source needs Cloudflare bypass on the Suwayomi server (enable FlareSolverr).",
            errors.message({ kind = "graphql", message = "Cloudflare bypass currently disabled" }))
        assert.are.equal("HTTP error 404",
            errors.message({ kind = "graphql", message = "HTTP error 404" }))
        assert.are.equal("This series is no longer available on the manga server.",
            errors.message({ kind = "graphql", message = "Collection is empty." }))
        assert.are.equal("The manga server URL is invalid — check Manga settings.",
            errors.message({ kind = "invalid_url" }))
        assert.are.equal("The manga server endpoint was not found — check the server URL.",
            errors.message({ kind = "not_found" }))
        assert.are.equal("No pages found for this chapter.",
            errors.message({ kind = "no_pages" }))
        assert.are.equal("This page image is too large to display.",
            errors.message({ kind = "too_large" }))
        assert.are.equal("Could not save the download to the library folder.",
            errors.message({ kind = "storage" }))
    end)

    it("loads the Manga entry through the plain require path", function()
        local Manga = require("modules/manga")
        assert.is_function(Manga.open)
        assert.is_function(Manga.openSettings)
    end)
end)

describe("manga cover cache", function()
    local root

    before_each(function()
        root = os.getenv("KO_HOME") .. "/manga-covers-test"
        os.execute("rm -rf " .. root)
        require("util").makePath(root)
        ZenSpec.replace("datastorage", {
            getDataDir = function() return root end,
        })
        ZenSpec.unload("modules/manga/cache/covers")
    end)

    after_each(function()
        os.execute("rm -rf " .. root)
    end)

    local function write_file(path, content)
        local file = assert(io.open(path, "wb"))
        file:write(content)
        file:close()
        return path
    end

    it("downloads once, sniffs the extension, and reuses the cached file", function()
        local covers = require("modules/manga/cache/covers")
        local calls = 0
        local client = {
            download = function(_self, _url, destination)
                calls = calls + 1
                return write_file(destination, "\255\216\255\224\0\16JFIF")
            end,
        }
        local server = { base_url = "https://a.example", username = "zenos", auth_mode = "basic_auth" }
        local path, err = covers.get(client, server, "/api/v1/manga/1/thumbnail")
        assert.is_nil(err)
        assert.matches("%.jpg$", path)
        assert.are.equal(path, covers.get(client, server, "/api/v1/manga/1/thumbnail"))
        assert.are.equal(1, calls)
    end)

    it("rejects an AVIF cover instead of caching an undecodable image", function()
        local covers = require("modules/manga/cache/covers")
        local client = {
            download = function(_self, _url, destination)
                return write_file(destination, "\0\0\0\28ftypavif")
            end,
        }
        local server = { base_url = "https://a.example", username = "zenos", auth_mode = "basic_auth" }
        local path, err = covers.get(client, server, "/api/v1/manga/1/thumbnail")
        assert.is_nil(path)
        assert.are.equal("unsupported", err.kind)
    end)

    it("prunes least-recently-used covers, keeps the newest, and clears all", function()
        local covers = require("modules/manga/cache/covers")
        local lfs = require("libs/libkoreader-lfs")
        local dir = root .. "/cache/zen-manga-covers"
        require("util").makePath(dir)
        local function seed(name, bytes, mtime)
            local path = write_file(dir .. "/" .. name, string.rep("x", bytes))
            assert(lfs.touch(path, mtime, mtime))
            return path
        end
        local old = seed("a-old.jpg", 100, 100)
        local mid = seed("b-mid.jpg", 100, 200)
        local newest = seed("c-new.jpg", 100, 300)
        local total, removed = covers.prune(150)
        assert.are.equal(100, total)
        assert.are.equal(200, removed)
        assert.is_nil(lfs.attributes(old, "mode"))
        assert.is_nil(lfs.attributes(mid, "mode"))
        assert.are.equal("file", lfs.attributes(newest, "mode"))

        -- A single newest cover larger than the cap is kept.
        local big = seed("big.jpg", 500, 400)
        total, removed = covers.prune(150)
        assert.are.equal(500, total)
        assert.are.equal(100, removed)
        assert.are.equal("file", lfs.attributes(big, "mode"))

        assert.are.equal(500, covers.clear_all())
        assert.are.equal(0, covers.clear_all())
        assert.is_nil(lfs.attributes(big, "mode"))
    end)

    it("refreshes the LRU time on cover cache hits and honors the configured limit", function()
        local covers = require("modules/manga/cache/covers")
        local lfs = require("libs/libkoreader-lfs")
        local server = { base_url = "https://a.example", username = "zenos", auth_mode = "basic_auth" }
        local client = {
            download = function(_self, _url, destination)
                return write_file(destination, "\255\216\255\224\0\16JFIF")
            end,
        }
        local path = assert(covers.get(client, server, "/api/v1/manga/1/thumbnail"))
        local old = os.time() - 3600
        assert(lfs.touch(path, old, old))
        assert.are.equal(path, covers.cached_path(server, "/api/v1/manga/1/thumbnail"))
        assert.is_true(lfs.attributes(path, "modification") > old)

        local saved = rawget(_G, "__ZEN_UI_PLUGIN")
        _G.__ZEN_UI_PLUGIN = { config = { manga = { cache = { cover_max_mb = 80 } } } }
        local limit = covers.max_bytes()
        _G.__ZEN_UI_PLUGIN = saved
        assert.are.equal(80 * 1024 * 1024, limit)
        assert.are.equal(40 * 1024 * 1024, covers.max_bytes())
    end)
end)
