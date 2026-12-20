require("ffi/loadlib")

local lfs = require("libs/libkoreader-lfs")
local util = require("util")

local JPEG = "\255\216\255\224\0\16JFIF\0\0"
local PNG = "\137PNG\r\n\26\n\0\0\0\rIHDR"
local AVIF = "\0\0\0\28ftypavif"

local function write_file(path, content)
    local file = assert(io.open(path, "wb"))
    file:write(content)
    file:close()
    return path
end

local function read_file(path)
    local file = assert(io.open(path, "rb"))
    local data = file:read("*a")
    file:close()
    return data
end

describe("manga download naming and paths", function()
    local root, naming, paths

    before_each(function()
        root = os.getenv("KO_HOME") .. "/manga-downloads-test"
        os.execute("rm -rf " .. root)
        util.makePath(root)
        ZenSpec.replace("datastorage", {
            getDataDir = function() return root .. "/data" end,
            getSettingsDir = function() return root .. "/data" end,
        })
        ZenSpec.replace("common/paths", {
            getHomeDir = function() return root .. "/library" end,
        })
        ZenSpec.unload("modules/manga/downloads/naming")
        ZenSpec.unload("modules/manga/downloads/paths")
        naming = require("modules/manga/downloads/naming")
        paths = require("modules/manga/downloads/paths")
    end)

    after_each(function()
        os.execute("rm -rf " .. root)
    end)

    it("builds readable, safe CBZ filenames", function()
        assert.are.equal(
            "The Former Pastor’s Otherworldly Life - Ch. 1.cbz",
            naming.filename({
                series_title = "The Former Pastor’s Otherworldly Life",
                chapter_title = "Ch. 1",
            }))
        assert.are.equal("Manga - Ch. 2.5.cbz", naming.filename({
            chapter_number = 2.5,
        }))
        assert.are.equal("Manga - Chapter 42.cbz", naming.filename({
            chapter_id = 42,
        }))
        assert.are.equal("Manga - Chapter.cbz", naming.filename({}))
        assert.are.equal("Series - Ch. 1.cbz", naming.filename({
            series_title = "Series", chapter_number = 1,
        }))
        assert.are.equal("A B C - hidden.cbz", naming.filename({
            series_title = '  A/B: "C"?  ',
            chapter_title = " .hidden. ",
        }))
        assert.are.equal("Series - Ch. 1.cbz", naming.filename({
            series_title = "Series", chapter_title = "Ch. 1",
            chapter_number = 1, chapter_id = 99,
        }))
    end)

    it("truncates long names on UTF-8 boundaries", function()
        assert.are.equal("é", naming.utf8_truncate("ééé", 3))
        assert.are.equal("a", naming.utf8_truncate("aé", 2))
        assert.are.equal("", naming.utf8_truncate("€", 2))
        assert.are.equal("abc", naming.utf8_truncate("abc", 10))

        local long_series = string.rep("Series ", 30)
        local long_chapter = string.rep("Chapter name ", 30)
        local filename = naming.filename({
            series_title = long_series,
            chapter_title = long_chapter,
        })
        assert.is_true(#filename <= 200, "filename too long: " .. #filename)
        assert.matches("%.cbz$", filename)
    end)

    it("resolves default and configured download folders", function()
        assert.are.equal(root .. "/library/Manga", paths.download_dir({
            manga = { downloads = { directory = "" } },
        }))
        assert.are.equal(root .. "/library/Manga", paths.download_dir(nil))
        assert.are.equal(root .. "/library/Books", paths.download_dir({
            manga = { downloads = { directory = "Books" } },
        }))
        assert.are.equal(root .. "/abs", paths.download_dir({
            manga = { downloads = { directory = root .. "/abs/" } },
        }))
        assert.are.equal("Books", paths.configured_dir({
            manga = { downloads = { directory = "  Books  " } },
        }))
        assert.are.equal("", paths.configured_dir({}))

        ZenSpec.replace("common/paths", { getHomeDir = function() return nil end })
        ZenSpec.replace("device", { home_dir = nil })
        ZenSpec.unload("modules/manga/downloads/paths")
        paths = require("modules/manga/downloads/paths")
        assert.is_nil(paths.download_dir(nil))
        assert.are.equal(root .. "/abs", paths.download_dir({
            manga = { downloads = { directory = root .. "/abs" } },
        }))
    end)

    it("creates folders and manages temporary download files", function()
        local dir = root .. "/library/Manga"
        assert.is_true(paths.ensure_dir(dir))
        assert.are.equal("directory", lfs.attributes(dir, "mode"))
        assert.is_true(paths.ensure_dir(dir))

        local blocker = write_file(root .. "/blocker", "x")
        local ok, err = paths.ensure_dir(blocker .. "/sub")
        assert.is_nil(ok)
        assert.is_truthy(err)

        local temp = paths.temp_dir("ch/1")
        assert.is_true(paths.temp_dir("a/b") ~= paths.temp_dir("a_b"))
        assert.is_true(paths.status_path("a/b") ~= paths.status_path("a_b"))
        assert.is_true(paths.ensure_dir(temp))
        write_file(temp .. "/0001.jpg", JPEG)
        write_file(paths.status_path("ch/1"), '{"state":"downloading"}')
        assert.is_true(paths.is_cbz_path("/x/y.cbz"))
        assert.is_true(paths.is_cbz_path("/x/y.CBZ"))
        assert.is_false(paths.is_cbz_path("/x/y.zip"))
        assert.is_false(paths.is_cbz_path(nil))

        paths.cleanup("ch/1")
        assert.is_nil(lfs.attributes(temp, "mode"))
        assert.is_nil(lfs.attributes(paths.status_path("ch/1"), "mode"))

        assert.is_true(paths.ensure_dir(paths.temp_dir("other")))
        write_file(paths.temp_dir("other") .. "/page.jpg", JPEG)
        paths.cleanup_all()
        assert.is_nil(lfs.attributes(paths.temp_dir("other"), "mode"))
        assert.is_nil(lfs.attributes(paths.cache_root(), "mode"))
    end)
end)

describe("manga download job", function()
    local root, job, cbz, library

    before_each(function()
        root = os.getenv("KO_HOME") .. "/manga-download-job-test"
        os.execute("rm -rf " .. root)
        util.makePath(root .. "/library")
        ZenSpec.replace("datastorage", {
            getDataDir = function() return root .. "/data" end,
            getSettingsDir = function() return root .. "/data" end,
        })
        ZenSpec.unload("modules/manga/cache/cbz")
        ZenSpec.unload("modules/manga/downloads/job")
        cbz = require("modules/manga/cache/cbz")
        job = require("modules/manga/downloads/job")
        library = root .. "/library"
    end)

    after_each(function()
        os.execute("rm -rf " .. root)
    end)

    local function fake_client(opts)
        opts = opts or {}
        local calls = { graphql = 0, downloads = {} }
        local client = {
            graphql = function(_self, document, variables)
                calls.graphql = calls.graphql + 1
                calls.document = document
                calls.variables = variables
                if opts.graphql_error then return nil, opts.graphql_error end
                return {
                    fetchChapterPages = {
                        pages = opts.pages or { "/api/page/1", "/api/page/2" },
                        chapter = { id = variables.chapterId, pageCount = 2 },
                    },
                }
            end,
            download = function(_self, url, destination)
                calls.downloads[#calls.downloads + 1] = url
                if opts.fail_on and opts.fail_on == #calls.downloads then
                    return nil, { kind = "network", message = "boom" }
                end
                local content = opts.content or JPEG
                if type(content) == "function" then content = content(url) end
                return write_file(destination, content)
            end,
        }
        return client, calls
    end

    it("downloads pages, reports progress and packs a CBZ", function()
        local client, calls = fake_client()
        local destination = library .. "/Series - Ch. 1.cbz"
        local progress = {}
        local comment = '{"source_id":"s1","manga_id":"m1","chapter_id":"ch1"}'
        local result, err = job.run({
            client = client,
            chapter_id = "ch1",
            destination = destination,
            comment = comment,
            comic_info = cbz.comic_info({
                series = "Series", title = "Ch. 1", number = 1, writer = "Author",
            }),
            temp_dir = root .. "/tmp-job",
        }, function(event) progress[#progress + 1] = event end)
        assert.is_nil(err)
        assert.are.equal(destination, result.path)
        assert.are.equal(2, result.page_count)
        assert.is_true(result.bytes > 0)
        assert.are.equal(1, calls.graphql)
        assert.are.same({ "/api/page/1", "/api/page/2" }, calls.downloads)

        assert.are.equal(0, progress[1].pages)
        local seen = {}
        for _i, event in ipairs(progress) do
            assert.are.equal("downloading", event.state)
            if event.pages > 0 then seen[event.page] = event.percent end
        end
        assert.are.equal(0, seen[0])
        assert.are.equal(50, seen[1])
        assert.are.equal(100, seen[2])

        assert.are.equal("file", lfs.attributes(destination, "mode"))
        assert.is_nil(lfs.attributes(destination .. ".part", "mode"))
        assert.is_nil(lfs.attributes(root .. "/tmp-job", "mode"))
        assert.are.equal(comment, cbz.comment(destination))
        local entries = cbz.pages(destination)
        assert.are.equal(2, #entries)
        assert.are.equal("0001.jpg", entries[1].name)
        local extracted = root .. "/extracted.jpg"
        assert.is_true(cbz.extract(destination, "0001.jpg", extracted))
        assert.are.equal(read_file(extracted), JPEG)
        local props = require("common/comic_info").read(destination)
        assert.are.equal("Series #1", props.series)
    end)

    it("supports mixed page extensions from the downloaded bytes", function()
        local client = fake_client({
            pages = { "/p/1", "/p/2", "/p/3" },
            content = function(url)
                if url == "/p/2" then return PNG end
                return JPEG
            end,
        })
        local destination = library .. "/Mixed.cbz"
        local result, err = job.run({
            client = client,
            chapter_id = "ch2",
            destination = destination,
            temp_dir = root .. "/tmp-mixed",
        })
        assert.is_nil(err)
        assert.are.equal(3, result.page_count)
        local entries = cbz.pages(destination)
        assert.are.same({ "0001.jpg", "0002.png", "0003.jpg" }, {
            entries[1].name, entries[2].name, entries[3].name,
        })
        assert.is_nil(cbz.comment(destination))
    end)

    it("reuses pages already in the page cache instead of downloading them again", function()
        local pages = require("modules/manga/cache/pages")
        local server = { base_url = "https://manga.example", auth_mode = "none", username = "" }
        local seed_client = {
            download = function(_self, _url, destination)
                return write_file(destination, JPEG)
            end,
        }
        local cached = assert(pages.get(seed_client, server, "ch1", "/api/page/1"))
        local client, calls = fake_client({ pages = { "/api/page/1", "/api/page/2" } })
        local destination = library .. "/Cached.cbz"
        local result, err = job.run({
            client = client,
            server = server,
            chapter_id = "ch1",
            destination = destination,
            temp_dir = root .. "/tmp-cached",
        })
        assert.is_nil(err)
        assert.are.equal(2, result.page_count)
        assert.are.same({ "/api/page/2" }, calls.downloads)
        assert.are.equal("file", lfs.attributes(cached, "mode"))
        local entries = cbz.pages(destination)
        assert.are.same({ "0001.jpg", "0002.jpg" }, { entries[1].name, entries[2].name })
        local extracted = root .. "/cached-extracted.jpg"
        assert.is_true(cbz.extract(destination, "0001.jpg", extracted))
        assert.are.equal(JPEG, read_file(extracted))
    end)

    it("returns server, page and image errors and cleans temporary files", function()
        local destination = library .. "/Bad.cbz"
        local client = fake_client({ graphql_error = { kind = "offline" } })
        local result, err = job.run({
            client = client, chapter_id = "ch1", destination = destination,
            temp_dir = root .. "/tmp-offline",
        })
        assert.is_nil(result)
        assert.are.equal("offline", err.kind)
        assert.is_nil(lfs.attributes(root .. "/tmp-offline", "mode"))

        client = fake_client({ pages = {} })
        result, err = job.run({
            client = client, chapter_id = "ch1", destination = destination,
            temp_dir = root .. "/tmp-empty",
        })
        assert.is_nil(result)
        assert.are.equal("no_pages", err.kind)

        client = fake_client({ fail_on = 2 })
        result, err = job.run({
            client = client, chapter_id = "ch1", destination = destination,
            temp_dir = root .. "/tmp-network",
        })
        assert.is_nil(result)
        assert.are.equal("network", err.kind)
        assert.is_nil(lfs.attributes(root .. "/tmp-network", "mode"))
        assert.is_nil(lfs.attributes(destination, "mode"))

        client = fake_client({ pages = { "/p/avif" }, content = AVIF })
        result, err = job.run({
            client = client, chapter_id = "ch1", destination = destination,
            temp_dir = root .. "/tmp-avif",
        })
        assert.is_nil(result)
        assert.are.equal("unsupported", err.kind)
        assert.is_nil(lfs.attributes(destination, "mode"))

        result, err = job.run({
            client = fake_client(), chapter_id = "ch1",
            destination = library .. "/not-a-cbz.zip",
        })
        assert.is_nil(result)
        assert.are.equal("storage", err.kind)

        result, err = job.run({
            client = fake_client(), destination = destination,
        })
        assert.is_nil(result)
        assert.are.equal("malformed", err.kind)
    end)
end)
