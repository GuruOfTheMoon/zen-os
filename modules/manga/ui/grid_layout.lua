-- Pure cover-grid layout math for the Manga browse screen. Kept free of
-- device/widget requires so specs can pin screen geometry directly.
local M = {}

M.COLUMNS = 3
M.MAX_ROWS = 4
-- Shrinking cells for a second row is only worth it while covers stay close
-- to full width; smaller screens keep the full-width single-row layout.
M.TWO_ROW_MIN_WIDTH_RATIO = 0.65

local function cover_height(cell_w)
    return math.floor(cell_w * 3 / 2)
end

-- Largest cell width whose 3:2 cover fits inside `max_cover_h`.
local function fit_cell_width(max_cover_h)
    local cell_w = math.floor((max_cover_h * 2 + 1) / 3)
    while cell_w > 1 and cover_height(cell_w) > max_cover_h do
        cell_w = cell_w - 1
    end
    return cell_w
end

-- opts:
--   width        inner screen width in pixels
--   available_h  Menu's available_height in pixels
--   scale        dp -> px converter (Screen:scaleBySize)
--   has_chips    whether the filter/search chip row is shown
function M.compute(opts)
    opts = opts or {}
    local scale_fn = opts.scale or function(dp) return dp end
    local function scaled(dp)
        return math.ceil(scale_fn(dp))
    end
    local width = math.max(1, math.floor(tonumber(opts.width) or 1))
    local available_h = math.max(1, math.floor(tonumber(opts.available_h) or 1))
    local pad = scaled(8)
    local gap = scaled(8)
    local columns = M.COLUMNS
    local title_h = scaled(40)
    local extra_h = scaled(4)
    local footer_h = scaled(54)
    local toolbar_h = scaled(42)
    local chip_h = opts.has_chips and scaled(38) or 0
    local overhead = pad * 2 + toolbar_h + pad + footer_h
    if opts.has_chips then overhead = overhead + chip_h + pad end
    local usable_h = available_h - overhead

    local full_cell_w = math.max(1, math.floor(
        (width - pad * 2 - gap * (columns - 1)) / columns))
    local full_cover_h = cover_height(full_cell_w)
    local full_cell_h = full_cover_h + title_h + extra_h
    local rows = math.max(1, math.floor((usable_h + gap) / (full_cell_h + gap)))
    rows = math.min(rows, M.MAX_ROWS)

    local cell_w, cover_h, cell_h = full_cell_w, full_cover_h, full_cell_h
    if rows == 1 then
        -- A single row leaves a lot of screen unused on tall devices. Try two
        -- rows with shrunken cells, but only if the cells stay near full width.
        local target_rows = 2
        local max_cell_h = math.floor(
            (usable_h - gap * (target_rows - 1)) / target_rows)
        local max_cover_h = max_cell_h - title_h - extra_h
        local candidate_w = max_cover_h > 0 and math.min(full_cell_w,
            fit_cell_width(max_cover_h)) or 0
        local min_cell_w = math.max(
            math.ceil(full_cell_w * M.TWO_ROW_MIN_WIDTH_RATIO),
            scaled(90))
        if candidate_w >= min_cell_w then
            local candidate_cover_h = cover_height(candidate_w)
            local candidate_cell_h = candidate_cover_h + title_h + extra_h
            local needed_h = target_rows * candidate_cell_h
                + gap * (target_rows - 1)
            if needed_h <= usable_h then
                rows = target_rows
                cell_w = candidate_w
                cover_h = candidate_cover_h
                cell_h = candidate_cell_h
            end
        end
    end

    local grid_w = cell_w * columns + gap * (columns - 1)
    -- Leading/trailing spans around each row. Full-width rows keep the legacy
    -- `pad` offset (the parent VerticalGroup centers them); shrunken rows are
    -- centered explicitly so the narrower grid does not drift off-center.
    local row_left, row_right = pad, 0
    if cell_w < full_cell_w and grid_w <= width then
        row_left = math.max(pad, math.floor((width - grid_w) / 2))
        row_right = math.max(0, width - row_left - grid_w)
    end

    return {
        width = width,
        available_h = available_h,
        pad = pad,
        gap = gap,
        columns = columns,
        cell_w = cell_w,
        cover_h = cover_h,
        title_h = title_h,
        cell_h = cell_h,
        footer_h = footer_h,
        toolbar_h = toolbar_h,
        chip_h = chip_h,
        rows = rows,
        per_page = columns * rows,
        grid_w = grid_w,
        row_left = row_left,
        row_right = row_right,
    }
end

return M
