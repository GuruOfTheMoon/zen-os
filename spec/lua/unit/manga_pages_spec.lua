require("ffi/loadlib")

local lfs = require("libs/libkoreader-lfs")
local util = require("util")

local function write_file(path, content)
    local file = assert(io.open(path, "wb"))
    file:write(content)
    file:close()
    return path
end

describe("manga page cache", function()
    local root, pages, server
    local other_server

    before_each(function()
        root = os.getenv("KO_HOME") .. "/manga-pages-test"
        os.execute("rm -rf " .. root)
        util.makePath(root)
        ZenSpec.replace("datastorage", {
            getDataDir = function() return root end,
        })
        ZenSpec.unload("modules/manga/cache/covers")
        ZenSpec.unload("modules/manga/cache/pages")
        pages = require("modules/manga/cache/pages")
        server = {
            base_url = "https://a.example", username = "zenos", auth_mode = "basic_auth",
        }
        other_server = {
            base_url = "https://b.example", username = "zenos", auth_mode = "basic_auth",
        }
    end)

    after_each(function()
        os.execute("rm -rf " .. root)
    end)

    local function seed(target, chapter_id, bytes)
        local dir = pages.chapter_dir(target, chapter_id)
        util.makePath(dir)
        return write_file(dir .. "/page.bin", string.rep("x", bytes))
    end

    it("downloads a page once, sniffs the extension and reuses the cache", function()
        local calls = 0
        local client = {
            download = function(_self, url, destination)
                calls = calls + 1
                assert.are.equal("/api/v1/manga/44/chapter/1/page/0", url)
                return write_file(destination, "\255\216\255\224\0\16JFIF\0\0")
            end,
        }
        local url = "/api/v1/manga/44/chapter/1/page/0"
        local path, err = pages.get(client, server, "5004", url)
        assert.is_nil(err)
        assert.matches("%.jpg$", path)
        assert.are.equal(path, pages.cached_path(server, "5004", url))
        assert.are.equal(path, pages.get(client, server, "5004", url))
        assert.are.equal(1, calls)

        -- A cache hit refreshes the mtime so re-read chapters are not pruned.
        local old = os.time() - 3600
        assert(lfs.touch(path, old, old))
        assert.are.equal(path, pages.get(client, server, "5004", url))
        assert.is_true(lfs.attributes(path, "modification") > old)
        assert.are.equal(1, calls)

        assert.is_nil(pages.get(nil, server, "5004", url))
        assert.is_nil(pages.get(client, server, "", url))
        assert.is_nil(pages.get(client, server, "5004", ""))
        assert.is_nil(pages.cached_path(server, "5004", ""))
    end)

    it("rejects AVIF pages and propagates download failures", function()
        local avif_client = {
            download = function(_self, _url, destination)
                return write_file(destination, "\0\0\0\28ftypavif")
            end,
        }
        local path, err = pages.get(avif_client, server, "1", "/api/v1/page/0")
        assert.is_nil(path)
        assert.are.equal("unsupported", err.kind)
        assert.is_nil(pages.cached_path(server, "1", "/api/v1/page/0"))

        local offline_client = {
            download = function() return nil, { kind = "offline" } end,
        }
        path, err = pages.get(offline_client, server, "1", "/api/v1/page/1")
        assert.is_nil(path)
        assert.are.equal("offline", err.kind)
        assert.is_nil(pages.cached_path(server, "1", "/api/v1/page/1"))
    end)

    it("prunes the least recently used chapters but keeps the open one", function()
        seed(server, "1", 100)
        seed(server, "2", 100)
        seed(server, "3", 100)
        local total, removed = pages.prune(server, "1", 150)
        assert.are.equal(100, total)
        assert.are.equal(200, removed)
        assert.are.equal("file", lfs.attributes(pages.chapter_dir(server, "1") .. "/page.bin", "mode"))
        assert.is_nil(lfs.attributes(pages.chapter_dir(server, "2") .. "/page.bin", "mode"))
        assert.is_nil(lfs.attributes(pages.chapter_dir(server, "3") .. "/page.bin", "mode"))

        -- A chapter larger than the cap is still kept while it is open.
        pages.clear(server)
        seed(server, "4", 500)
        total, removed = pages.prune(server, "4", 150)
        assert.are.equal(500, total)
        assert.are.equal(0, removed)
        assert.are.equal("file", lfs.attributes(pages.chapter_dir(server, "4") .. "/page.bin", "mode"))
    end)

    it("only counts and clears cache entries for the requested server", function()
        seed(server, "1", 100)
        seed(server, "2", 100)
        seed(other_server, "9", 100)
        local total, removed = pages.prune(server, nil, 150)
        assert.are.equal(100, total)
        assert.are.equal(100, removed)
        local first_left = lfs.attributes(pages.chapter_dir(server, "1") .. "/page.bin", "mode")
        local second_left = lfs.attributes(pages.chapter_dir(server, "2") .. "/page.bin", "mode")
        assert.is_true((first_left == "file") ~= (second_left == "file"))
        assert.are.equal("file",
            lfs.attributes(pages.chapter_dir(other_server, "9") .. "/page.bin", "mode"))

        assert.are.equal(100, pages.clear(server))
        assert.is_nil(lfs.attributes(pages.chapter_dir(server, "1") .. "/page.bin", "mode"))
        assert.is_nil(lfs.attributes(pages.chapter_dir(server, "2") .. "/page.bin", "mode"))
        assert.are.equal("file",
            lfs.attributes(pages.chapter_dir(other_server, "9") .. "/page.bin", "mode"))
        assert.are.equal(100, pages.clear(other_server))
    end)

    it("clears every server's page cache at once", function()
        seed(server, "1", 100)
        seed(other_server, "9", 40)
        assert.are.equal(140, pages.clear_all())
        assert.is_nil(lfs.attributes(pages.chapter_dir(server, "1"), "mode"))
        assert.is_nil(lfs.attributes(pages.chapter_dir(other_server, "9"), "mode"))
        assert.are.equal(0, pages.clear_all())
    end)

    it("prunes across servers for the global page cache limit and keeps the open chapter", function()
        seed(server, "1", 100)
        seed(server, "2", 100)
        seed(other_server, "9", 100)
        local total, removed = pages.prune_all(server, "1", 150)
        assert.are.equal(100, total)
        assert.are.equal(200, removed)
        assert.are.equal("file",
            lfs.attributes(pages.chapter_dir(server, "1") .. "/page.bin", "mode"))
        assert.is_nil(lfs.attributes(pages.chapter_dir(server, "2"), "mode"))
        assert.is_nil(lfs.attributes(pages.chapter_dir(other_server, "9"), "mode"))
    end)

    it("reads the page cache limit from config with safe bounds", function()
        local saved = rawget(_G, "__ZEN_UI_PLUGIN")
        _G.__ZEN_UI_PLUGIN = { config = { manga = { cache = { page_max_mb = 50 } } } }
        local limit = pages.max_bytes()
        _G.__ZEN_UI_PLUGIN = { config = { manga = { cache = { page_max_mb = 1 } } } }
        local low = pages.max_bytes()
        _G.__ZEN_UI_PLUGIN = saved
        assert.are.equal(50 * 1024 * 1024, limit)
        assert.are.equal(20 * 1024 * 1024, low)
        assert.are.equal(200 * 1024 * 1024, pages.max_bytes())
    end)
end)
