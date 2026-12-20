require("ffi/loadlib")

local function read_fixture(name)
    local path = ZenSpec.root .. "/spec/fixtures/suwayomi/" .. name
    local file = assert(io.open(path, "rb"))
    local content = file:read("*a")
    file:close()
    return assert(require("json").decode(content))
end

local function scanlators(group)
    local out = {}
    for _i, chapter in ipairs(group.versions) do
        out[#out + 1] = chapter.scanlator or ""
    end
    return out
end

describe("manga chapters model", function()
    local models, m

    before_each(function()
        ZenSpec.unload("modules/manga/api/models")
        ZenSpec.unload("modules/manga/ui/chapters_model")
        models = require("modules/manga/api/models")
        m = require("modules/manga/ui/chapters_model")
    end)

    it("groups multi-scanlator chapters and picks the newest upload first", function()
        local chapters = models.chapters_from_response(
            read_fixture("chapters_sample_atsumaru.json"))
        local groups = m.groups(chapters, "newest")
        assert.are.equal(2, #groups)

        assert.are.equal(150, groups[1].number)
        assert.are.equal(3, groups[1].count)
        assert.are.equal("Alpha", groups[1].primary.scanlator)
        assert.are.equal("Episode 150", groups[1].title)
        assert.are.same({ "Alpha", "Asura", "Bubblestea" }, scanlators(groups[1]))
        assert.is_false(groups[1].read)
        assert.are.equal("", groups[1].marker)

        assert.are.equal(1, groups[2].number)
        assert.are.equal(6, groups[2].count)
        assert.are.equal("Kayn", groups[2].primary.scanlator)
        assert.are.equal("Chapter 1", groups[2].title)
        assert.are.same({
            "Kayn", "QI", "Vortex", "Dusk", "Flame", "Webtoon",
        }, scanlators(groups[2]))
        local date = os.date("%Y-%m-%d", math.floor(1797599040503 / 1000))
        assert.are.equal("Kayn · " .. date .. " · 6 versions", groups[2].meta)

        local oldest = m.groups(chapters, "oldest")
        assert.are.equal(1, oldest[1].number)
        assert.are.equal(150, oldest[2].number)
    end)

    it("prefers official scanlations and keeps fractional and zero numbers", function()
        local chapters = models.chapters_from_response(
            read_fixture("chapters_sample_fractional.json"))
        local groups = m.groups(chapters, "newest")
        assert.are.equal(8, #groups)
        local numbers = {}
        for _i, group in ipairs(groups) do numbers[#numbers + 1] = group.number end
        assert.are.same({ 200.5, 200, 40.1, 3.5, 3.2, 3.1, 0.1, 0 }, numbers)

        local group_200 = groups[2]
        assert.are.equal(2, group_200.count)
        assert.are.equal("official", group_200.primary.scanlator)
        assert.are.equal("4821", group_200.primary.id)
        assert.are.equal("Ch. 200", group_200.title)
        assert.are.equal("Ch. 200.5", groups[1].title)
        assert.are.equal("Ch. 40.1", groups[3].title)
        assert.are.equal("Ch. 0", groups[8].title)
        assert.are.equal("official", groups[8].primary.scanlator)
        assert.are.equal("4367", groups[8].primary.id)

        local mf = models.chapters_from_response(read_fixture("chapters_sample.json"))
        local mf_groups = m.groups(mf, "newest")
        assert.are.equal(5, #mf_groups)
        assert.are.equal(232, mf_groups[1].number)
        assert.are.equal("official", mf_groups[1].primary.scanlator)
        assert.are.equal("Ch. 232", mf_groups[1].title)
        for _i, group in ipairs(mf_groups) do
            assert.are.equal(2, group.count)
            assert.are.equal("official", group.primary.scanlator)
        end
        assert.are.equal("Ch. 1 - Dog and Chainsaw", mf_groups[5].versions[2].name)
    end)

    it("formats chapter titles without redundant number prefixes", function()
        assert.are.same({ "Episode 1" }, { m.title({ chapter_number = 1, name = "Episode 1" }) })
        assert.are.same({ "Chapter 1" }, { m.title({ chapter_number = 1, name = "Chapter 1" }) })
        assert.are.same({ "Ch. 1" }, { m.title({ chapter_number = 1, name = "Ch. 1" }) })
        assert.are.same({ "Ch. 1 - Dog and Chainsaw" }, {
            m.title({ chapter_number = 1, name = "Ch. 1 - Dog and Chainsaw" }),
        })
        assert.are.equal("Ch. 0 · Prologue", m.title({ chapter_number = 0, name = "Prologue" }))
        assert.are.equal("Ch. 12 · Chapter 13",
            m.title({ chapter_number = 12, name = "Chapter 13" }))
        assert.are.equal("Ch. 1.5", m.title({ chapter_number = 1.5, name = "" }))
        assert.are.equal("Special", m.title({ chapter_number = nil, name = "Special" }))
        assert.are.equal("Chapter", m.title({ chapter_number = nil, name = "" }))
        assert.are.equal("Chapter", m.title("bad"))

        assert.are.equal("1", m.format_number(1.0))
        assert.are.equal("0", m.format_number(0))
        assert.are.equal("12.5", m.format_number(12.5))
        assert.are.equal("200.5", m.format_number("200.5"))
        assert.is_nil(m.format_number(nil))
        assert.is_nil(m.format_number("x"))
    end)

    it("derives read and in-progress state from any version and pending pushes", function()
        local chapters = models.chapters_from_response(read_fixture("chapters_sample.json"))
        local groups = m.groups(chapters, "newest")
        local group_1 = groups[5]
        assert.is_false(group_1.read)
        assert.are.equal("", group_1.marker)

        -- Server read state on the official version marks the group read.
        group_1.primary.is_read = true
        local refreshed = m.groups(chapters, "newest")
        assert.is_true(refreshed[5].read)
        assert.are.equal("✓", refreshed[5].marker)
        group_1.primary.is_read = false

        -- A queued "mark unread" overrides the server's read state.
        chapters = models.chapters_from_response(read_fixture("chapters_sample.json"))
        chapters[2].is_read = true
        local applied = m.apply_pending(chapters, {
            { chapter_id = "3903", is_read = false, page = 0 },
            { chapter_id = "999999", is_read = true, page = 0 },
        })
        assert.are.equal(1, applied)
        assert.is_false(chapters[2].is_read)
        assert.is_false(m.groups(chapters, "newest")[5].read)

        -- Any version with a saved page shows the in-progress dot.
        chapters = models.chapters_from_response(read_fixture("chapters_sample.json"))
        m.apply_pending(chapters, { { chapter_id = "3902", is_read = false, page = 7 } })
        local in_progress = m.groups(chapters, "newest")[5]
        assert.is_false(in_progress.read)
        assert.is_true(in_progress.in_progress)
        assert.are.equal("•", in_progress.marker)
        assert.are.equal("✓", m.marker({ is_read = true }))
        assert.are.equal("", m.marker({ is_read = false, last_page_read = 0 }))
        assert.are.equal("•", m.marker({ is_read = false, last_page_read = 0,
            last_read_offset = 300 }))
        assert.are.equal(0, m.apply_pending(chapters, { { chapter_id = "nope" } }))
    end)

    it("keeps unnumbered chapters after numbered ones and skips malformed input", function()
        local groups = m.groups({
            { id = "10", name = "Special A", source_order = 2, scanlator = "x" },
            { id = "11", name = "Ch. 2", chapter_number = 2, source_order = 1, scanlator = "y" },
            { id = "12", name = "Special B", source_order = 1, scanlator = "z" },
            "bad",
            { name = "no id" },
        }, "newest")
        assert.are.equal(3, #groups)
        assert.are.equal(2, groups[1].number)
        assert.are.equal("Special B", groups[2].title)
        assert.are.equal("Special A", groups[3].title)
        assert.are.equal("Special A", m.groups({
            { id = "10", name = "Special A" },
        }, "oldest")[1].title)
        assert.are.same({}, m.groups(nil))
        assert.are.same({}, m.groups({}))
    end)

    it("formats scanlator, date and version count in the meta line", function()
        local ms = 1797599040503
        local date = os.date("%Y-%m-%d", math.floor(ms / 1000))
        assert.are.equal("Kayn · " .. date,
            m.meta({ scanlator = "Kayn", upload_date = ms }, 1))
        assert.are.equal("Kayn · " .. date .. " · 2 versions",
            m.meta({ scanlator = "Kayn", upload_date = ms }, 2))
        -- Epoch seconds are tolerated as well as milliseconds.
        assert.are.equal(os.date("%Y-%m-%d", 1706918400),
            m.meta({ upload_date = 1706918400 }, 1))
        assert.are.equal("", m.meta({}, 1))
        assert.are.equal("", m.meta(nil))
    end)

    it("uses the pending queue time to order unsynced progress", function()
        local chapters = {
            { id = "1", chapter_number = 1, is_read = false, last_page_read = 0,
                last_read_at = 100 },
            { id = "2", chapter_number = 2, is_read = false, last_page_read = 3,
                last_read_at = 50 },
        }
        local applied = m.apply_pending(chapters, {
            { chapter_id = "1", is_read = false, page = 9, queued_at = 200 },
        })
        assert.are.equal(1, applied)
        assert.are.equal(9, chapters[1].last_page_read)
        assert.are.equal(200, chapters[1].last_read_at)
        -- Queued timestamps only move forward; server progress is kept when newer.
        m.apply_pending(chapters, {
            { chapter_id = "2", is_read = false, page = 7, queued_at = 10 },
        })
        assert.are.equal(50, chapters[2].last_read_at)
        assert.are.equal(7, chapters[2].last_page_read)
    end)

    it("overlays exact long-strip positions and tolerates a flushed push", function()
        local chapters = {
            { id = "1", chapter_number = 1, is_read = false, last_page_read = 0,
                last_read_at = 100 },
            { id = "2", chapter_number = 2, is_read = false, last_page_read = 2,
                last_read_at = 100 },
            { id = "3", chapter_number = 3, is_read = false, last_page_read = 0,
                last_read_at = 100 },
            { id = "4", chapter_number = 4, is_read = true, last_page_read = 0,
                last_read_at = 100 },
        }
        local applied = m.apply_positions(chapters, {
            ["1"] = { page = 0, offset = 3000, read_at = 100 },
            -- 60s tolerance: same page, server timestamp slightly newer.
            ["2"] = { page = 2, offset = 500, read_at = 60 },
            -- Older and on a different page: stale.
            ["3"] = { page = 1, offset = 900, read_at = 50 },
            -- Read chapters never turn back into in-progress.
            ["4"] = { page = 0, offset = 700, read_at = 200 },
        })
        assert.are.equal(2, applied)
        assert.are.equal(3000, chapters[1].last_read_offset)
        assert.are.equal(0, chapters[1].last_page_read)
        assert.are.equal(500, chapters[2].last_read_offset)
        assert.is_nil(chapters[3].last_read_offset)
        assert.is_nil(chapters[4].last_read_offset)

        local groups = m.groups(chapters, "oldest")
        assert.are.equal("•", m.marker(chapters[1]))
        -- Chapter 1's page-0 offset is enough to make the group in progress.
        local group_1 = groups[1]
        assert.are.equal("1", group_1.primary.id)
        assert.is_true(group_1.in_progress)
        assert.is_false(group_1.read)

        -- Applying again with no positions clears stale offsets.
        assert.are.equal(0, m.apply_positions(chapters, {}))
        assert.is_nil(chapters[1].last_read_offset)
        assert.is_nil(chapters[2].last_read_offset)
        assert.are.equal(0, m.apply_positions(nil, {}))
    end)
end)
