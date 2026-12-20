describe("manga strip layout model", function()
    local sm

    before_each(function()
        ZenSpec.unload("modules/manga/ui/strip_model")
        sm = require("modules/manga/ui/strip_model")
    end)

    it("builds a lazy window and grows it in both directions", function()
        assert.is_nil(sm.new_layout(0, 0, 100))
        assert.is_nil(sm.new_layout(5, 5, 100))
        assert.is_nil(sm.new_layout(5, -1, 100))
        assert.is_nil(sm.new_layout(5, 0, 0))

        local layout = sm.new_layout(5, 2, 1000)
        assert.are.equal(0, layout.top)
        assert.are.equal(1000, layout.bottom)
        assert.are.equal(2, layout.first)
        assert.are.equal(2, layout.last)

        assert.are.equal(3, sm.append(layout, 500))
        assert.are.equal(1000, layout.tops[3])
        assert.are.equal(1500, layout.bottom)
        assert.are.equal(4, sm.append(layout, 300))
        assert.is_nil(sm.append(layout, 200))

        local prev, height = sm.prepend(layout, 400)
        assert.are.equal(1, prev)
        assert.are.equal(400, height)
        assert.are.equal(-400, layout.top)
        assert.are.equal(-400, layout.tops[1])
        assert.are.equal(1800, layout.bottom)
        assert.are.equal(0, sm.prepend(layout, 200))
        assert.is_nil(sm.prepend(layout, 200))
        assert.are.equal(0, layout.first)
        assert.are.equal(4, layout.last)
        assert.are.equal(-600, layout.top)

        assert.is_nil(sm.append(layout, 0))
        assert.is_nil(sm.append(layout, "bad"))
    end)

    it("clamps scrolling and detects the chapter end only when fully loaded", function()
        local layout = sm.new_layout(3, 0, 1000)
        assert.are.equal(600, sm.max_scroll(layout, 400))
        assert.are.equal(0, sm.clamp_scroll(layout, -50, 400))
        assert.are.equal(600, sm.clamp_scroll(layout, 5000, 400))
        assert.is_false(sm.at_end(layout, 600, 400))

        sm.append(layout, 300)
        assert.are.equal(900, sm.max_scroll(layout, 400))
        assert.is_false(sm.at_end(layout, 900, 400))

        sm.append(layout, 200)
        assert.are.equal(1100, sm.max_scroll(layout, 400))
        assert.is_true(sm.at_end(layout, 1100, 400))
        assert.is_false(sm.at_end(layout, 1099, 400))

        -- Short content: the whole chapter fits on one screen.
        local short = sm.new_layout(1, 0, 200)
        assert.are.equal(0, sm.max_scroll(short, 400))
        assert.is_true(sm.at_end(short, 0, 400))
        assert.is_nil(sm.max_scroll(nil, 400))
    end)

    it("maps scroll positions to pages and within-page offsets", function()
        local layout = sm.new_layout(4, 2, 1000)
        sm.prepend(layout, 500)
        sm.append(layout, 500)
        -- page 1: [-500, 0), page 2: [0, 1000), page 3: [1000, 1500)

        assert.are.equal(1, sm.page_at(layout, -900))
        assert.are.equal(1, sm.page_at(layout, -500))
        assert.are.equal(1, sm.page_at(layout, -1))
        assert.are.equal(2, sm.page_at(layout, 0))
        assert.are.equal(2, sm.page_at(layout, 999))
        assert.are.equal(3, sm.page_at(layout, 1000))
        assert.are.equal(3, sm.page_at(layout, 9999))

        local position = sm.position(layout, 600, 400)
        assert.are.same({
            page = 2, offset = 600, top_page = 2, scroll_y = 600, at_end = false,
        }, position)

        position = sm.position(layout, 1100, 400)
        assert.are.same({
            page = 3, offset = 100, top_page = 3, scroll_y = 1100, at_end = true,
        }, position)

        -- A short last page can leave the viewport top on the previous page,
        -- but the persisted progress page is still the last chapter page.
        local short_last = sm.new_layout(2, 0, 1000)
        sm.append(short_last, 100)
        position = sm.position(short_last, 700, 400)
        assert.are.equal(0, position.top_page)
        assert.are.equal(1, position.page)
        assert.are.equal(0, position.offset)
        assert.is_true(position.at_end)

        assert.are.equal(600, sm.scroll_for_position(layout, 2, 600, 400))
        assert.are.equal(1100, sm.scroll_for_position(layout, 3, 100, 400))
        assert.are.equal(1100, sm.scroll_for_position(layout, 3, 9999, 400))
        assert.is_nil(sm.scroll_for_position(layout, 9, 0, 400))
        assert.is_nil(sm.position(nil, 0, 400))
    end)

    it("builds native-aligned tile grids for lazy slicing", function()
        local grid = sm.tile_grid(800, 2000, 1272, 1396)
        assert.are.equal(800, grid.orig_w)
        assert.are.equal(2000, grid.orig_h)
        assert.are.equal(3180, grid.display_h)
        assert.are.equal(878, grid.tile_n)
        assert.are.equal(3, grid.count)

        local sy0, sh, y0, y1 = sm.tile_rect(grid, 0)
        assert.are.equal(0, sy0)
        assert.are.equal(878, sh)
        assert.are.equal(0, y0)
        assert.are.equal(1396, y1)
        sy0, sh, y0, y1 = sm.tile_rect(grid, 1)
        assert.are.equal(878, sy0)
        assert.are.equal(878, sh)
        assert.are.equal(1396, y0)
        assert.are.equal(2792, y1)
        sy0, sh, y0, y1 = sm.tile_rect(grid, 2)
        assert.are.equal(1756, sy0)
        assert.are.equal(244, sh)
        assert.are.equal(2792, y0)
        assert.are.equal(3180, y1)
        assert.is_nil(sm.tile_rect(grid, 3))
        assert.is_nil(sm.tile_rect(grid, -1))
        assert.is_nil(sm.tile_rect(grid, 1.5))
        assert.is_nil(sm.tile_rect(nil, 0))

        -- Tiles are contiguous in display space (no seams or overlaps).
        for index = 1, grid.count - 1 do
            local _, _, _, previous_bottom = sm.tile_rect(grid, index - 1)
            local _, _, next_top = sm.tile_rect(grid, index)
            assert.are.equal(previous_bottom, next_top)
        end

        local first, last = sm.tiles_for_visible(grid, 0, 1396, 0)
        assert.are.equal(0, first)
        assert.are.equal(0, last)
        first, last = sm.tiles_for_visible(grid, 1396, 1450, 0)
        assert.are.equal(1, first)
        assert.are.equal(1, last)
        first, last = sm.tiles_for_visible(grid, 300, 500, 1)
        assert.are.equal(0, first)
        assert.are.equal(1, last)
        first, last = sm.tiles_for_visible(grid, 3179, 3180, 0)
        assert.are.equal(2, first)
        assert.are.equal(2, last)
        assert.is_nil(sm.tiles_for_visible(grid, 3200, 3400, 0))
        assert.is_nil(sm.tiles_for_visible(sm.tile_grid(0, 100, 100, 100), 0, 10, 0))
        assert.is_nil(sm.tile_grid(800, 2000, 0, 1396))
    end)
end)
