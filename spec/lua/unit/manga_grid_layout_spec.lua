require("ffi/loadlib")

describe("manga browse grid layout", function()
    local grid

    before_each(function()
        ZenSpec.unload("modules/manga/ui/grid_layout")
        grid = require("modules/manga/ui/grid_layout")
    end)

    local function scale_for(width, height)
        local factor = math.min(width, height) / 600
        return function(dp) return math.ceil(dp * factor) end
    end

    local function compute(width, height, available_h, has_chips)
        return grid.compute{
            width = width,
            available_h = available_h,
            scale = scale_for(width, height),
            has_chips = has_chips,
        }
    end

    it("keeps the full-width one-row grid on 800x600", function()
        -- Menu metrics measured in the 800x600 emulator: inner width 800 and
        -- available_height 505; every plausible Menu height must keep one row
        -- so the committed 800x600 golden stays pixel-identical.
        for _i, available_h in ipairs({ 400, 450, 505, 550, 600 }) do
            local layout = compute(800, 600, available_h)
            assert.are.equal(8, layout.pad)
            assert.are.equal(8, layout.gap)
            assert.are.equal(42, layout.toolbar_h)
            assert.are.equal(54, layout.footer_h)
            assert.are.equal(3, layout.columns)
            assert.are.equal(256, layout.cell_w)
            assert.are.equal(384, layout.cover_h)
            assert.are.equal(40, layout.title_h)
            assert.are.equal(428, layout.cell_h)
            assert.are.equal(1, layout.rows)
            assert.are.equal(3, layout.per_page)
            assert.are.equal(8, layout.row_left)
            assert.are.equal(0, layout.row_right)
        end
    end)

    it("keeps the one-row grid on 800x600 when chips are visible", function()
        local layout = compute(800, 600, 505, true)
        assert.are.equal(38, layout.chip_h)
        assert.are.equal(256, layout.cell_w)
        assert.are.equal(384, layout.cover_h)
        assert.are.equal(428, layout.cell_h)
        assert.are.equal(1, layout.rows)
        assert.are.equal(3, layout.per_page)
        assert.are.equal(8, layout.row_left)
        assert.are.equal(0, layout.row_right)
    end)

    it("fits two rows of three on 1072x1448", function()
        -- Kindle Basic 11 2024: Menu title bar is 89px, available_height 1275.
        local layout = compute(1072, 1448, 1275)
        assert.are.equal(15, layout.pad)
        assert.are.equal(15, layout.gap)
        assert.are.equal(76, layout.toolbar_h)
        assert.are.equal(97, layout.footer_h)
        assert.are.equal(72, layout.title_h)
        assert.are.equal(2, layout.rows)
        assert.are.equal(3, layout.columns)
        assert.are.equal(6, layout.per_page)
        assert.are.equal(294, layout.cell_w)
        assert.are.equal(441, layout.cover_h)
        assert.are.equal(521, layout.cell_h)
        assert.are.equal(912, layout.grid_w)
        assert.are.equal(80, layout.row_left)
        assert.are.equal(80, layout.row_right)

        -- Two rows plus fixed chrome must fit inside Menu's available height.
        local fixed_h = layout.pad * 2 + layout.toolbar_h + layout.pad
            + layout.footer_h
        local grid_h = layout.rows * layout.cell_h
            + layout.gap * (layout.rows - 1)
        assert.is_true(fixed_h + grid_h <= layout.available_h)
        -- Cells stay close to the full-width size.
        local full_cell_w = math.floor(
            (layout.width - layout.pad * 2 - layout.gap * 2) / 3)
        assert.is_true(layout.cell_w >= full_cell_w * grid.TWO_ROW_MIN_WIDTH_RATIO)
        -- The shrunken grid is horizontally centered: row spans fill the width.
        assert.are.equal(layout.width, layout.row_left + layout.grid_w
            + layout.row_right)
        assert.is_true(math.abs(layout.row_left - layout.row_right) <= 1)
    end)

    it("still fits two rows on 1072x1448 with chips visible", function()
        local layout = compute(1072, 1448, 1275, true)
        assert.are.equal(68, layout.chip_h)
        assert.are.equal(2, layout.rows)
        assert.are.equal(6, layout.per_page)
        assert.are.equal(266, layout.cell_w)
        assert.are.equal(399, layout.cover_h)
        assert.are.equal(479, layout.cell_h)
        assert.are.equal(828, layout.grid_w)
        assert.are.equal(122, layout.row_left)
        assert.are.equal(122, layout.row_right)

        local fixed_h = layout.pad * 2 + layout.toolbar_h + layout.pad
            + layout.footer_h + layout.chip_h + layout.pad
        local grid_h = layout.rows * layout.cell_h
            + layout.gap * (layout.rows - 1)
        assert.is_true(fixed_h + grid_h <= layout.available_h)
    end)

    it("keeps full-width cells when two rows already fit", function()
        local layout = compute(1072, 1800, 1600)
        assert.are.equal(2, layout.rows)
        assert.are.equal(6, layout.per_page)
        assert.are.equal(337, layout.cell_w)
        assert.are.equal(505, layout.cover_h)
        assert.are.equal(585, layout.cell_h)
        assert.are.equal(15, layout.row_left)
        assert.are.equal(0, layout.row_right)
    end)

    it("falls back to one row when the two-row cells would be too small", function()
        local layout = compute(1072, 900, 750)
        assert.are.equal(1, layout.rows)
        assert.are.equal(3, layout.per_page)
        assert.are.equal(341, layout.cell_w)
        assert.are.equal(511, layout.cover_h)
        assert.are.equal(577, layout.cell_h)
        assert.are.equal(12, layout.row_left)
        assert.are.equal(0, layout.row_right)
    end)
end)
