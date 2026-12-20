require("ffi/loadlib")

local function chapter(id, number, opts)
    opts = opts or {}
    return {
        id = tostring(id),
        chapter_number = number,
        name = opts.name or ("Ch. " .. tostring(number)),
        scanlator = opts.scanlator or "official",
        source_order = opts.order or tonumber(id),
        is_read = opts.read == true,
        last_page_read = opts.page or 0,
        last_read_at = opts.at or 0,
        page_count = opts.count,
    }
end

describe("manga reader model", function()
    local rm

    before_each(function()
        ZenSpec.unload("modules/manga/ui/chapters_model")
        ZenSpec.unload("modules/manga/ui/reader_model")
        rm = require("modules/manga/ui/reader_model")
    end)

    it("orders groups oldest-first for reading", function()
        local groups = rm.ordered_groups({
            chapter(3, 3), chapter(1, 1), chapter(2, 2),
        })
        assert.are.same({ 1, 2, 3 }, {
            groups[1].number, groups[2].number, groups[3].number,
        })
        assert.are.same({}, rm.ordered_groups(nil))
    end)

    it("chooses the first unread chapter for Read", function()
        local target = rm.continue_target({
            chapter(1, 1, { read = true, page = 9, at = 100 }),
            chapter(2, 2),
            chapter(3, 3),
        })
        assert.are.equal("2", target.chapter.id)
        assert.are.equal(0, target.page)
        assert.is_false(target.in_progress)
        assert.are.equal("Read", target.label)
        assert.are.equal(2, target.group_index)
    end)

    it("continues the in-progress chapter with the newest read time", function()
        local target = rm.continue_target({
            chapter(1, 1, { read = true, page = 9, at = 100 }),
            chapter(2, 2, { page = 4, at = 200 }),
            chapter(3, 3, { page = 7, at = 300 }),
        })
        assert.are.equal("3", target.chapter.id)
        assert.are.equal(7, target.page)
        assert.is_true(target.in_progress)
        assert.are.equal("Continue", target.label)
        assert.are.equal(3, target.group_index)

        -- The more recently read chapter wins even when it is earlier in order.
        target = rm.continue_target({
            chapter(1, 1, { page = 2, at = 400 }),
            chapter(2, 2, { page = 3, at = 200 }),
        })
        assert.are.equal("1", target.chapter.id)
        assert.are.equal(2, target.page)
    end)

    it("resumes the in-progress version instead of the primary", function()
        local groups = rm.ordered_groups({
            chapter(10, 2, { scanlator = "unofficial", order = 1, page = 6, at = 200 }),
            chapter(11, 2, { scanlator = "official", order = 2 }),
        })
        assert.are.equal(1, #groups)
        assert.are.equal("11", groups[1].primary.id)
        local target = rm.group_target(groups[1])
        assert.are.equal("10", target.chapter.id)
        assert.are.equal(6, target.page)
        assert.is_true(target.in_progress)

        -- A read group starts over from the primary version.
        local read_target = rm.group_target({
            primary = { id = "11", is_read = true, last_page_read = 5 },
            versions = { { id = "11", is_read = true, last_page_read = 5 } },
            read = true,
        })
        assert.are.equal("11", read_target.chapter.id)
        assert.are.equal(0, read_target.page)
        assert.is_false(read_target.in_progress)

        -- One read version does not hide another version's in-progress page.
        local mixed_target = rm.group_target({
            primary = { id = "11", is_read = true, last_page_read = 5 },
            versions = {
                { id = "11", is_read = true, last_page_read = 5 },
                { id = "10", is_read = false, last_page_read = 6, last_read_at = 200 },
            },
            read = true,
        })
        assert.are.equal("10", mixed_target.chapter.id)
        assert.are.equal(6, mixed_target.page)
        assert.is_true(mixed_target.in_progress)

        -- A page-0 long-strip offset still marks the group as in progress.
        local offset_target = rm.group_target({
            primary = { id = "20", is_read = false, last_page_read = 0,
                last_read_offset = 3200, last_read_at = 100 },
            versions = {
                { id = "20", is_read = false, last_page_read = 0,
                    last_read_offset = 3200, last_read_at = 100 },
            },
            read = false,
        })
        assert.are.equal("20", offset_target.chapter.id)
        assert.is_true(offset_target.in_progress)
    end)

    it("falls back to the first chapter when everything is read", function()
        local target = rm.continue_target({
            chapter(1, 1, { read = true }),
            chapter(2, 2, { read = true }),
        })
        assert.are.equal("1", target.chapter.id)
        assert.are.equal(0, target.page)
        assert.are.equal("Read", target.label)
        assert.is_nil(rm.continue_target({}))
        assert.is_nil(rm.continue_target(nil))
    end)

    it("resumes in-progress chapters and restarts read ones", function()
        assert.are.equal(0, rm.resume_page({ is_read = true, last_page_read = 9 }, 10))
        assert.are.equal(4, rm.resume_page({ is_read = false, last_page_read = 4 }, 10))
        assert.are.equal(9, rm.resume_page({ is_read = false, last_page_read = 99 }, 10))
        assert.are.equal(4, rm.resume_page({ is_read = false, last_page_read = 4 }))
        assert.are.equal(0, rm.resume_page({ is_read = false, last_page_read = -3 }, 10))
        assert.are.equal(0, rm.resume_page(nil, 10))
        assert.are.equal(0, rm.clamp_page(0, 0))
        assert.are.equal(0, rm.clamp_page(-2, nil))
        assert.are.equal(2, rm.clamp_page("2", 5))
    end)

    it("fits pages to width and caps extreme tall pages", function()
        local w, h = rm.page_dimensions(940, 1843, 1272, 1396)
        assert.are.equal(1272, w)
        assert.are.equal(2494, h)

        local short_w, short_h = rm.page_dimensions(100, 50, 1272, 1396)
        assert.are.equal(1272, short_w)
        assert.are.equal(636, short_h)

        -- A tall webtoon slice hits the ten-screen cap and narrows slightly.
        local tall_w, tall_h = rm.page_dimensions(800, 9271, 1272, 1396)
        assert.are.equal(13960, tall_h)
        assert.are.equal(1205, tall_w)

        -- Fit-page shrinks the whole image inside the screen; tall pages
        -- become narrow instead of being capped.
        local page_w, page_h = rm.page_dimensions(940, 1843, 1272, 1396, "page")
        assert.are.equal(712, page_w)
        assert.are.equal(1396, page_h)
        local tall_page_w, tall_page_h = rm.page_dimensions(800, 9271, 1272, 1396, "page")
        assert.are.equal(120, tall_page_w)
        assert.are.equal(1396, tall_page_h)
        local short_page_w, short_page_h = rm.page_dimensions(100, 50, 1272, 1396, "page")
        assert.are.equal(1272, short_page_w)
        assert.are.equal(636, short_page_h)

        assert.is_nil(rm.page_dimensions(0, 100, 1272, 1396))
        assert.is_nil(rm.page_dimensions(100, 100, 0, 1396))
        assert.is_nil(rm.page_dimensions(nil, nil, nil, nil))
    end)

    it("resumes from a newer exact local position when available", function()
        local server_chapter = { is_read = false, last_page_read = 2, last_read_at = 100 }

        local pos = rm.resume_position(server_chapter, 10, { page = 4, offset = 730, read_at = 200 })
        assert.are.same({ page = 4, offset = 730, source = "position" }, pos)

        -- Equal timestamps still use the local offset (same-second saves).
        pos = rm.resume_position(server_chapter, 10, { page = 5, offset = 12, read_at = 100 })
        assert.are.same({ page = 5, offset = 12, source = "position" }, pos)

        -- Older local positions lose to newer server/pending progress.
        pos = rm.resume_position(server_chapter, 10, { page = 8, offset = 999, read_at = 50 })
        assert.are.same({ page = 2, offset = 0, source = "chapter" }, pos)

        -- A push flushed on close can make server lastReadAt a few seconds
        -- newer; on the same page the exact local offset still wins.
        pos = rm.resume_position(server_chapter, 10, { page = 2, offset = 500, read_at = 60 })
        assert.are.same({ page = 2, offset = 500, source = "position" }, pos)
        pos = rm.resume_position(server_chapter, 10,
            { page = 2, offset = 500, read_at = 100 - rm.POSITION_CLOCK_TOLERANCE - 1 })
        assert.are.same({ page = 2, offset = 0, source = "chapter" }, pos)
        -- A different page older than the server is still stale.
        pos = rm.resume_position(server_chapter, 10, { page = 3, offset = 500, read_at = 90 })
        assert.are.same({ page = 2, offset = 0, source = "chapter" }, pos)

        -- Positions are clamped to the chapter.
        pos = rm.resume_position(server_chapter, 10, { page = 99, offset = -4, read_at = 200 })
        assert.are.same({ page = 9, offset = 0, source = "position" }, pos)

        -- Read chapters always restart, even with a saved position.
        pos = rm.resume_position({ is_read = true, last_read_at = 100 }, 10,
            { page = 4, offset = 730, read_at = 200 })
        assert.are.same({ page = 0, offset = 0, source = "restart" }, pos)

        pos = rm.resume_position(server_chapter, 10, nil)
        assert.are.same({ page = 2, offset = 0, source = "chapter" }, pos)
        assert.are.same({ page = 0, offset = 0, source = "restart" },
            rm.resume_position(nil, 10, nil))
    end)

    it("marks read on the last page and keeps read state sticky", function()
        local mid = rm.progress_after({ is_read = false }, 3, 10)
        assert.are.equal(3, mid.page)
        assert.is_false(mid.is_read)
        assert.is_false(mid.completed)
        assert.is_false(mid.at_end)

        local last = rm.progress_after({ is_read = false }, 9, 10)
        assert.are.equal(9, last.page)
        assert.is_true(last.is_read)
        assert.is_true(last.completed)
        assert.is_true(last.at_end)

        local reread = rm.progress_after({ is_read = true }, 2, 10)
        assert.are.equal(2, reread.page)
        assert.is_true(reread.is_read)
        assert.is_false(reread.at_end)

        local past_end = rm.progress_after({ is_read = false }, 15, 10)
        assert.are.equal(9, past_end.page)
        assert.is_true(past_end.is_read)

        local single = rm.progress_after({ is_read = false }, 0, 1)
        assert.is_true(single.is_read)
        assert.is_true(single.at_end)
    end)

    it("maps RTL and LTR tap zones to page turns", function()
        assert.are.equal("next", rm.tap_action("left", true))
        assert.are.equal("prev", rm.tap_action("right", true))
        assert.are.equal("hud", rm.tap_action("middle", true))
        assert.are.equal("prev", rm.tap_action("left", false))
        assert.are.equal("next", rm.tap_action("right", false))
        assert.are.equal("hud", rm.tap_action("middle", false))
        assert.is_nil(rm.tap_action("top", true))
    end)

    it("finds and steps adjacent chapters in reading order", function()
        local groups = rm.ordered_groups({
            chapter(30, 3), chapter(10, 1), chapter(20, 2),
        })
        assert.are.equal(2, rm.adjacent_group(groups, 1, 1))
        assert.are.equal(1, rm.adjacent_group(groups, 2, -1))
        assert.is_nil(rm.adjacent_group(groups, 3, 1))
        assert.is_nil(rm.adjacent_group(groups, 1, -1))
        assert.are.equal(1, rm.adjacent_group(groups, 1, 0))
        assert.is_nil(rm.adjacent_group(nil, 1, 1))

        local index, group, found_chapter = rm.find_group(groups, "20")
        assert.are.equal(2, index)
        assert.are.equal("20", group.primary.id)
        assert.are.equal("20", found_chapter.id)
        local found = rm.find_group(groups, 30)
        assert.are.equal(3, found)
        assert.is_nil(rm.find_group(groups, "missing"))
        assert.is_nil(rm.find_group(nil, "1"))
    end)
end)
