require("ffi/loadlib")

local lfs = require("libs/libkoreader-lfs")
local util = require("util")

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

local function compression_methods(path)
    local data = read_file(path)
    local eocd
    for pos = #data - 21, math.max(1, #data - 65535 - 21), -1 do
        if data:sub(pos, pos + 3) == "PK\005\006" then
            eocd = pos
            break
        end
    end
    assert.is_truthy(eocd, "EOCD not found")
    local function u16(pos)
        return data:byte(pos) + data:byte(pos + 1) * 256
    end
    local function u32(pos)
        return data:byte(pos) + data:byte(pos + 1) * 256
            + data:byte(pos + 2) * 65536 + data:byte(pos + 3) * 16777216
    end
    local total = u16(eocd + 10)
    local pos = u32(eocd + 16) + 1
    local methods = {}
    for _i = 1, total do
        assert.are.equal("PK\001\002", data:sub(pos, pos + 3))
        methods[#methods + 1] = u16(pos + 10)
        local name_len = u16(pos + 28)
        local extra_len = u16(pos + 30)
        local comment_len = u16(pos + 32)
        pos = pos + 46 + name_len + extra_len + comment_len
    end
    return methods
end

describe("manga CBZ and page source", function()
    local root, data_dir, cbz, page_source

    before_each(function()
        root = os.getenv("KO_HOME") .. "/manga-cbz-test"
        os.execute("rm -rf " .. root)
        data_dir = root .. "/data"
        util.makePath(data_dir)
        ZenSpec.replace("datastorage", {
            getDataDir = function() return data_dir end,
            getSettingsDir = function() return data_dir end,
        })
        ZenSpec.unload("modules/manga/cache/covers")
        ZenSpec.unload("modules/manga/cache/pages")
        ZenSpec.unload("modules/manga/cache/cbz")
        ZenSpec.unload("modules/manga/cache/page_source")
        cbz = require("modules/manga/cache/cbz")
        page_source = require("modules/manga/cache/page_source")
    end)

    after_each(function()
        os.execute("rm -rf " .. root)
    end)

    it("builds ComicInfo.xml with escaped fields and formatted numbers", function()
        local xml = cbz.comic_info({
            series = "A & B <Series>",
            title = 'Ch. 1 "Start"',
            number = 1.5,
            writer = "Writer <One>",
            language = "en",
            page_count = 12,
        })
        assert.matches("<Series>A &amp; B &lt;Series&gt;</Series>", xml, 1, true)
        assert.matches("<Title>Ch. 1 &quot;Start&quot;</Title>", xml, 1, true)
        assert.matches("<Number>1.5</Number>", xml, 1, true)
        assert.matches("<Writer>Writer &lt;One&gt;</Writer>", xml, 1, true)
        assert.matches("<LanguageISO>en</LanguageISO>", xml, 1, true)
        assert.matches("<PageCount>12</PageCount>", xml, 1, true)

        local minimal = cbz.comic_info({ series = "Only" })
        assert.matches("<Series>Only</Series>", minimal, 1, true)
        assert.is_nil(minimal:find("<Title>", 1, true))
        assert.is_nil(minimal:find("<Number>", 1, true))

        -- common/comic_info parses our generated XML into document props.
        local ComicInfo = require("common/comic_info")
        local parsed = ComicInfo.parse(xml)
        assert.are.equal("Ch. 1 \"Start\"", parsed.title)
        assert.are.equal("A & B <Series> #1.5", parsed.series)
        assert.are.equal("Writer <One>", parsed.authors)
        assert.are.equal("en", parsed.language)
    end)

    it("writes stored pages, ComicInfo and the origin zip comment", function()
        local dir = root .. "/pages"
        util.makePath(dir)
        local p1 = write_file(dir .. "/a.jpg", "\255\216\255" .. string.rep("A", 500))
        local p2 = write_file(dir .. "/b.png", "\137PNG\r\n\26\n" .. string.rep("B", 700))
        local destination = root .. "/Series - Ch. 1.cbz"
        local comment = '{"source_id":"s1","manga_id":"m1","chapter_id":"ch1"}'
        local ok, err = cbz.write(destination, { p1, { path = p2, ext = ".png" } }, {
            comment = comment,
            comic_info = cbz.comic_info({
                series = "Series", title = "Ch. 1", number = 1, writer = "Author",
            }),
        })
        assert.is_true(ok)
        assert.is_nil(err)
        assert.are.equal("file", lfs.attributes(destination, "mode"))
        assert.is_nil(lfs.attributes(destination .. ".part", "mode"))

        local entries = cbz.pages(destination)
        assert.are.equal(2, #entries)
        assert.are.equal("0001.jpg", entries[1].name)
        assert.are.equal("0002.png", entries[2].name)
        assert.are.equal(".jpg", entries[1].ext)
        assert.are.equal(".png", entries[2].ext)
        assert.are.equal(503, entries[1].size)
        assert.are.equal(708, entries[2].size)

        local methods = compression_methods(destination)
        assert.are.equal(3, #methods)
        for _i, method in ipairs(methods) do assert.are.equal(0, method) end

        assert.are.equal(comment, cbz.comment(destination))
        local decoded = require("json").decode(assert(cbz.comment(destination)))
        assert.are.equal("s1", decoded.source_id)
        assert.are.equal("m1", decoded.manga_id)
        assert.are.equal("ch1", decoded.chapter_id)

        -- ComicInfo.xml is in the archive and readable by common/comic_info.
        local ComicInfo = require("common/comic_info")
        local props = ComicInfo.read(destination)
        assert.are.equal("Series #1", props.series)
        assert.are.equal("Ch. 1", props.title)
        assert.are.equal("Author", props.authors)

        local extracted = root .. "/extracted.jpg"
        assert.is_true(cbz.extract(destination, "0001.jpg", extracted))
        assert.are.equal(read_file(p1), read_file(extracted))
        local extract_ok, extract_err = cbz.extract(destination, "missing.jpg", root .. "/missing.jpg")
        assert.is_nil(extract_ok)
        assert.are.equal("malformed", extract_err.kind)
        assert.is_nil(lfs.attributes(root .. "/missing.jpg", "mode"))
    end)

    it("rejects empty, missing and unsupported pages and cleans temp files", function()
        local destination = root .. "/out.cbz"
        local ok, err = cbz.write(destination, {}, {})
        assert.is_nil(ok)
        assert.are.equal("malformed", err.kind)

        ok, err = cbz.write(destination, { root .. "/does-not-exist.jpg" }, {})
        assert.is_nil(ok)
        assert.are.equal("storage", err.kind)
        assert.is_nil(lfs.attributes(destination, "mode"))
        assert.is_nil(lfs.attributes(destination .. ".part", "mode"))

        local unknown = write_file(root .. "/page.txt", "not an image")
        ok, err = cbz.write(destination, { unknown }, {})
        assert.is_nil(ok)
        assert.are.equal("malformed", err.kind)

        local bad_dest = cbz.write("", { unknown }, {})
        assert.is_nil(bad_dest)
    end)

    it("reads image entries in archive order and rejects non-archives", function()
        local destination = root .. "/mixed.cbz"
        local dir = root .. "/mixed"
        util.makePath(dir)
        local p1 = write_file(dir .. "/1.jpg", "one")
        local p2 = write_file(dir .. "/2.webp", "two")
        assert.is_true(cbz.write(destination, { p1, p2 }, {}))
        local entries = cbz.pages(destination)
        assert.are.same({ "0001.jpg", "0002.webp" }, { entries[1].name, entries[2].name })
        assert.is_nil(cbz.comment(destination))

        local junk = write_file(root .. "/junk.cbz", "not a zip")
        local list, err = cbz.pages(junk)
        assert.is_nil(list)
        assert.are.equal("malformed", err.kind)
        list, err = cbz.pages(root .. "/missing.cbz")
        assert.is_nil(list)
        assert.are.equal("not_found", err.kind)
        assert.is_nil(cbz.comment(junk))
    end)

    it("serves downloaded CBZ pages offline and caches extracted images", function()
        local destination = root .. "/offline.cbz"
        local dir = root .. "/offline-pages"
        util.makePath(dir)
        local first = write_file(dir .. "/001.jpg", "\255\216\255" .. "first")
        local second = write_file(dir .. "/002.jpg", "\255\216\255" .. "second")
        assert.is_true(cbz.write(destination, { first, second }, {
            comment = '{"source_id":"s","manga_id":"m","chapter_id":"c1"}',
        }))

        local server = { base_url = "http://manga.example", auth_mode = "none" }
        local source, err = page_source.cbz(destination, server, "c1")
        assert.is_truthy(source)
        assert.is_nil(err)
        assert.are.equal(2, source:count())
        assert.is_true(source:is_offline())

        local path1, get_err = source:get(1)
        assert.is_nil(get_err)
        assert.are.equal("file", lfs.attributes(path1, "mode"))
        assert.are.equal(read_file(first), read_file(path1))
        assert.matches("/cache/zen-manga-pages/", path1, 1, true)
        local cached, _ = source:get(1)
        assert.are.equal(path1, cached)

        local path2 = source:get(2)
        assert.are.equal(read_file(second), read_file(path2))
        assert.is_nil(source:get(3))

        local bad = root .. "/not-a-cbz.cbz"
        write_file(bad, "junk")
        assert.is_nil(page_source.cbz(bad, server, "c1"))
    end)

    it("serves online pages through the page cache", function()
        local calls = {}
        local client = {
            download = function(_self, url, destination)
                calls[#calls + 1] = url
                return write_file(destination, "\255\216\255" .. url)
            end,
        }
        local server = { base_url = "http://manga.example", auth_mode = "none" }
        local source = page_source.online(client, server, "c2", { "/page/1", "/page/2" })
        assert.are.equal(2, source:count())
        assert.is_false(source:is_offline())
        local path = source:get(2)
        assert.are.equal("file", lfs.attributes(path, "mode"))
        assert.are.same({ "/page/2" }, calls)
        assert.is_nil(source:get(0))
    end)
end)
