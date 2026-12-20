-- Pure long-strip layout math: a contiguous window of loaded page heights
-- stacked vertically, scroll clamping, page/offset mapping and tile ranges.
-- The display window can grow lazily in both directions; pages above the
-- starting page are prepended without changing what is currently on screen.
local M = {}

local function as_number(value)
    local number = tonumber(value)
    if number == nil or number ~= number then return nil end
    return number
end

local function as_int(value)
    local number = as_number(value)
    if number == nil then return nil end
    return math.floor(number)
end

local function as_index(value)
    local number = as_number(value)
    if number == nil or number ~= math.floor(number) then return nil end
    return math.floor(number)
end

local function as_height(value)
    local number = as_number(value)
    if not number or number <= 0 then return nil end
    return math.max(1, math.floor(number + 0.5))
end

-- Creates a layout anchored on the page we start reading. Page offsets are
-- relative to that starting page until previous pages are prepended.
function M.new_layout(page_count, page, height)
    local count, index, h = as_index(page_count), as_index(page), as_height(height)
    if not count or count <= 0 or not index or index < 0 or index >= count or not h then
        return nil
    end
    return {
        page_count = count,
        first = index,
        last = index,
        top = 0,
        bottom = h,
        tops = { [index] = 0 },
        heights = { [index] = h },
    }
end

-- Adds the next page below the loaded window. Returns its index or nil.
function M.append(layout, height)
    if not layout then return nil end
    if layout.last + 1 >= layout.page_count then return nil end
    local h = as_height(height)
    if not h then return nil end
    local index = layout.last + 1
    layout.last = index
    layout.tops[index] = layout.bottom
    layout.heights[index] = h
    layout.bottom = layout.bottom + h
    return index
end

-- Adds the previous page above the loaded window. Returns its index and
-- height, or nil. The viewport must be shifted down by the returned height to
-- keep showing the same content.
function M.prepend(layout, height)
    if not layout then return nil end
    if layout.first - 1 < 0 then return nil end
    local h = as_height(height)
    if not h then return nil end
    local index = layout.first - 1
    layout.first = index
    layout.top = layout.top - h
    layout.tops[index] = layout.top
    layout.heights[index] = h
    return index, h
end

function M.max_scroll(layout, view_h)
    if not layout then return nil end
    local view = as_number(view_h)
    if not view or view <= 0 then return layout.top end
    local max_y = layout.bottom - view
    if max_y < layout.top then max_y = layout.top end
    return max_y
end

function M.clamp_scroll(layout, scroll_y, view_h)
    local y = as_number(scroll_y) or 0
    local max_y = M.max_scroll(layout, view_h)
    if not max_y then return y end
    if y < layout.top then y = layout.top end
    if y > max_y then y = max_y end
    return y
end

-- Page containing content y, clamped to the loaded window.
function M.page_at(layout, y)
    if not layout then return nil end
    local value = as_number(y) or layout.top
    if value <= layout.top then return layout.first end
    if value >= layout.bottom then return layout.last end
    for index = layout.first, layout.last do
        local next_top = layout.tops[index + 1]
        if not next_top or value < next_top then return index end
    end
    return layout.last
end

-- True when the bottom of the last page is at the bottom of the viewport and
-- no later pages are still unloaded.
function M.at_end(layout, scroll_y, view_h)
    if not layout or layout.last < layout.page_count - 1 then return false end
    local max_y = M.max_scroll(layout, view_h)
    return (as_number(scroll_y) or 0) >= max_y - 0.5
end

-- Position for the current viewport. `page` is the page to persist (the last
-- page at chapter end) and `offset` is its within-page display offset.
-- `top_page` is what the page counter shows: the page under the viewport top.
function M.position(layout, scroll_y, view_h)
    if not layout then return nil end
    local y = M.clamp_scroll(layout, scroll_y, view_h)
    local top_page = M.page_at(layout, y)
    local at_end = M.at_end(layout, y, view_h)
    local page = top_page
    local offset = math.max(0, y - layout.tops[top_page])
    if at_end and top_page < layout.page_count - 1 then
        page = layout.page_count - 1
        offset = 0
    end
    return {
        page = page,
        offset = offset,
        top_page = top_page,
        scroll_y = y,
        at_end = at_end,
    }
end

-- Scroll position that shows `page` at `offset` (clamped to the current
-- loaded content). Used to apply a restored exact offset and mode switches.
function M.scroll_for_position(layout, page, offset, view_h)
    if not layout or not layout.tops[page] then return nil end
    local y = layout.tops[page] + math.max(0, as_int(offset) or 0)
    return M.clamp_scroll(layout, y, view_h)
end

-- Native-aligned tile grid for one page. Slicing on native row boundaries
-- avoids the vertical phase drift of mapping independent screen-space tiles to
-- source rows. Each tile is roughly one screen tall at fit-width.
function M.tile_grid(orig_w, orig_h, screen_w, screen_h)
    local nw, nh = as_number(orig_w), as_number(orig_h)
    local sw, sh = as_number(screen_w), as_number(screen_h)
    if not nw or not nh or not sw or not sh or nw <= 0 or nh <= 0 or sw <= 0 or sh <= 0 then
        return nil
    end
    local display_h = math.max(1, math.floor(nh * sw / nw + 0.5))
    local tile_n = math.max(1, math.ceil(sh * nw / sw))
    local count = math.ceil(nh / tile_n)
    return {
        orig_w = nw,
        orig_h = nh,
        screen_w = sw,
        screen_h = sh,
        display_h = display_h,
        tile_n = tile_n,
        count = count,
    }
end

-- Native rows [sy0, sy0+sh) and display rows [y0, y1) for tile index.
function M.tile_rect(grid, index)
    if type(grid) ~= "table" or type(grid.tile_n) ~= "number" then return nil end
    local i = as_index(index)
    if not i or i < 0 or i >= grid.count then return nil end
    local sy0 = i * grid.tile_n
    local sh = math.min(grid.tile_n, grid.orig_h - sy0)
    if sh <= 0 then return nil end
    local y0 = math.floor(sy0 * grid.screen_w / grid.orig_w + 0.5)
    local y1 = math.floor((sy0 + sh) * grid.screen_w / grid.orig_w + 0.5)
    if y1 <= y0 then y1 = y0 + 1 end
    return sy0, sh, y0, y1
end

-- First/last tile indices intersecting a page-relative display span, expanded
-- by margin tiles on each side. Returns nil when the span is outside the page.
function M.tiles_for_visible(grid, top, bottom, margin)
    if type(grid) ~= "table" or type(grid.tile_n) ~= "number" or grid.tile_n <= 0 then
        return nil
    end
    local lo = math.max(0, as_number(top) or 0)
    local hi = math.min(grid.display_h, as_number(bottom) or 0)
    if hi <= lo then return nil end
    local pad = math.max(0, as_index(margin) or 0)
    local first, last
    for index = 0, grid.count - 1 do
        local _, _, y0, y1 = M.tile_rect(grid, index)
        if y1 > lo and y0 < hi then
            if not first then first = index end
            last = index
        end
    end
    if not first then return nil end
    first = math.max(0, first - pad)
    last = math.min(grid.count - 1, last + pad)
    return first, last
end

return M
