-- Continuous long-strip renderer. Decodes each page once at native size,
-- keeps a small LRU of native pages, and renders screen-width slices from a
-- native-aligned tile grid instead of holding a full-height scaled image.
-- All offsets are in display pixels; layout math lives in strip_model.lua.
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local RenderImage = require("ui/renderimage")

local PageCache = require("modules/manga/cache/pages")
local strip_model = require("modules/manga/ui/strip_model")
local logger = require("common/zen_logger").new("manga_strip")

local Screen = Device.screen
local M = {}

-- Atsumaru's longest cached strips are 800x15328 (~12.3M pixels); 16M keeps
-- those while rejecting 20k+ strips that would decode to OOM-sized RGB32.
local MAX_NATIVE_PIXELS = 16 * 1024 * 1024
local MAX_CACHED_PAGES = 2

local StripView = {}
StripView.__index = StripView

local function free_bb(bb)
    if bb then pcall(bb.free, bb) end
end

local function free_tile(tile)
    if tile then free_bb(tile.bb) end
end

local function free_page_tiles(data)
    if not data or not data.tiles then return end
    for index, tile in pairs(data.tiles) do
        free_tile(tile)
        data.tiles[index] = nil
    end
end

local function malformed(message)
    return { kind = "malformed", message = message }
end

-- WebP decodes to RGB32 even on grayscale Kindles; converting once keeps both
-- the native page and its tiles quarter-sized (the probe measured ~89 MiB
-- decode vs ~7 MiB native for an 800x9271 strip).
local function to_screen_color(native)
    if Device.hasColorScreen and Device:hasColorScreen() then return native end
    if native:getType() == Blitbuffer.TYPE_BB8 then return native end
    local nw, nh = native:getWidth(), native:getHeight()
    local ok, mono = pcall(function()
        local out = Blitbuffer.new(nw, nh, Blitbuffer.TYPE_BB8)
        if Screen.sw_dithering then
            local dithered = pcall(out.ditherblitFrom, out, native)
            if not dithered then out:blitFrom(native) end
        else
            out:blitFrom(native)
        end
        return out
    end)
    if ok and mono then
        free_bb(native)
        return mono
    end
    return native
end

function M.new(opts)
    opts = type(opts) == "table" and opts or {}
    local self = setmetatable({}, StripView)
    self.client = opts.client
    self.server = opts.server
    self.chapter = opts.chapter
    self.pages = type(opts.pages) == "table" and opts.pages or {}
    self.page_count = tonumber(opts.page_count) or #self.pages
    self.width = math.max(1, tonumber(opts.width) or Screen:getWidth())
    self.height = math.max(1, tonumber(opts.height) or Screen:getHeight())
    self.page_data = {}
    self.layout = nil
    self.scroll_y = 0
    self.clock = 0
    return self
end

function StripView:_touch(data)
    self.clock = self.clock + 1
    data.last_used = self.clock
end

function StripView:_free_page(index)
    local data = self.page_data[index]
    if not data then return end
    free_page_tiles(data)
    free_bb(data.native)
    self.page_data[index] = nil
end

-- Decodes one page at native resolution and records its tile grid.
function StripView:load_page(index)
    index = tonumber(index)
    if not index then return nil, malformed("invalid page index") end
    index = math.floor(index)
    if index < 0 or index >= self.page_count then
        return nil, malformed("page index out of range")
    end
    local cached = self.page_data[index]
    if cached then
        self:_touch(cached)
        return cached
    end
    local url = self.pages[index + 1]
    if type(url) ~= "string" or url == "" then
        return nil, malformed("missing page url")
    end
    local path, err = PageCache.get(self.client, self.server, self.chapter.id, url)
    if not path then return nil, err end
    local ok_render, native = pcall(RenderImage.renderImageFile, RenderImage, path, false)
    if not ok_render or not native then
        logger.warn("could not decode strip page:", path, tostring(native))
        return nil, malformed("could not decode page image")
    end
    local nw, nh = native:getWidth(), native:getHeight()
    if nw <= 0 or nh <= 0 then
        free_bb(native)
        return nil, malformed("empty page image")
    end
    if nw * nh > MAX_NATIVE_PIXELS then
        free_bb(native)
        return nil, { kind = "too_large", message = "page image is too large" }
    end
    native = to_screen_color(native)
    local grid = strip_model.tile_grid(nw, nh, self.width, self.height)
    if not grid then
        free_bb(native)
        return nil, malformed("invalid page dimensions")
    end
    local data = {
        path = path,
        native = native,
        w = nw,
        h = nh,
        grid = grid,
        tiles = {},
    }
    self:_touch(data)
    self.page_data[index] = data
    return data
end

-- Returns the native-aligned tile for a page, scaling its source rows to the
-- matching display rows. Tiles never alias the native buffer.
function StripView:tile_for(page, data, tile_index)
    local existing = data.tiles[tile_index]
    if existing then return existing end
    local sy0, sh, y0, y1 = strip_model.tile_rect(data.grid, tile_index)
    if not sy0 then return nil, malformed("invalid tile index") end
    local viewport = data.native:viewport(0, sy0, data.w, sh)
    local ok_scale, scaled = pcall(RenderImage.scaleBlitBuffer, RenderImage,
        viewport, self.width, y1 - y0, false)
    if not ok_scale or not scaled then
        logger.warn("could not scale strip page tile", page, tile_index, tostring(scaled))
        return nil, malformed("could not scale page image")
    end
    if scaled == viewport then
        -- scaleBlitBuffer returns its input unchanged when no scaling is needed.
        scaled = viewport:copy()
    end
    local tile = { y0 = y0, y1 = y1, bb = scaled }
    data.tiles[tile_index] = tile
    return tile
end

function StripView:visible_range()
    if not self.layout then return nil end
    local first = strip_model.page_at(self.layout, self.scroll_y)
    if not first then return nil end
    local last = first
    local screen_bottom = self.scroll_y + self.height
    for page = first, self.layout.last do
        if self.layout.tops[page] >= screen_bottom then break end
        last = page
    end
    return first, last
end

function StripView:prune_pages()
    if not self.layout then return end
    local first, last = self:visible_range()
    if not first then
        first, last = self.layout.first, self.layout.last
    end
    local visible_count = last - first + 1
    local allowed = math.max(MAX_CACHED_PAGES, visible_count + 1)
    local candidates = {}
    for index, data in pairs(self.page_data) do
        if index < first or index > last then
            candidates[#candidates + 1] = { index = index, data = data }
        end
    end
    table.sort(candidates, function(a, b)
        if a.data.last_used ~= b.data.last_used then
            return a.data.last_used < b.data.last_used
        end
        return a.index < b.index
    end)
    local total = 0
    for _i in pairs(self.page_data) do total = total + 1 end
    for _i, entry in ipairs(candidates) do
        if total <= allowed then break end
        self:_free_page(entry.index)
        total = total - 1
    end
end

-- Loads/rebuilds the visible tiles (plus a one-tile margin) and evicts tiles
-- that moved off-screen.
function StripView:ensure_visible()
    if not self.layout then return nil, malformed("strip layout not ready") end
    local first, last = self:visible_range()
    if not first then return true end
    local keep = {}
    for page = first, last do
        local data, err = self:load_page(page)
        if not data then return nil, err end
        local top = self.layout.tops[page]
        local v0 = math.max(0, self.scroll_y - top)
        local v1 = math.min(data.grid.display_h, self.scroll_y + self.height - top)
        local tile_first, tile_last = strip_model.tiles_for_visible(data.grid, v0, v1, 1)
        if tile_first then
            keep[page] = {}
            for index = tile_first, tile_last do
                keep[page][index] = true
                local _, tile_err = self:tile_for(page, data, index)
                if tile_err then return nil, tile_err end
            end
        end
    end
    for index, data in pairs(self.page_data) do
        local page_keep = keep[index]
        for tile_index, tile in pairs(data.tiles) do
            if not (page_keep and page_keep[tile_index]) then
                free_tile(tile)
                data.tiles[tile_index] = nil
            end
        end
    end
    self:prune_pages()
    return true
end

-- Loads pages below the viewport until it is covered or the chapter ends.
function StripView:fill_forward()
    if not self.layout then return nil, malformed("strip layout not ready") end
    while self.layout.last + 1 < self.page_count do
        if self.layout.bottom > self.scroll_y + self.height then break end
        local index = self.layout.last + 1
        local data, err = self:load_page(index)
        if not data then return nil, err end
        strip_model.append(self.layout, data.grid.display_h)
    end
    return true
end

-- Grows the loaded window one page downward (used for background prefetch and
-- edge loads). Returns true when a page was appended.
function StripView:append_page()
    if not self.layout or self.layout.last + 1 >= self.page_count then return false end
    local index = self.layout.last + 1
    local data, err = self:load_page(index)
    if not data then return nil, err end
    strip_model.append(self.layout, data.grid.display_h)
    return true
end

-- Grows the loaded window one page upward. The caller repositions the scroll
-- target after prepending.
function StripView:prepend_page()
    if not self.layout or self.layout.first <= 0 then return false end
    local index = self.layout.first - 1
    local data, err = self:load_page(index)
    if not data then return nil, err end
    local _, height = strip_model.prepend(self.layout, data.grid.display_h)
    return true, height
end

function StripView:preload_next()
    local ok, err = self:append_page()
    if ok then self:prune_pages() end
    return ok, err
end

function StripView:open(page, offset)
    page = tonumber(page) or 0
    page = math.floor(page)
    if page < 0 or page >= self.page_count then
        return nil, malformed("page index out of range")
    end
    local data, err = self:load_page(page)
    if not data then return nil, err end
    self.layout = strip_model.new_layout(self.page_count, page, data.grid.display_h)
    if not self.layout then return nil, malformed("invalid page layout") end
    local start_offset = math.max(0, tonumber(offset) or 0)
    -- Keep the unclamped target while filling forward: a saved offset near the
    -- bottom of a page may depend on the next page being visible.
    self.scroll_y = (self.layout.tops[page] or 0) + start_offset
    local filled, fill_err = self:fill_forward()
    if not filled then return nil, fill_err end
    self.scroll_y = strip_model.scroll_for_position(
        self.layout, page, start_offset, self.height) or 0
    local ready, ready_err = self:ensure_visible()
    if not ready then return nil, ready_err end
    return true
end

function StripView:scroll_to(y)
    if not self.layout then return 0 end
    self.scroll_y = strip_model.clamp_scroll(self.layout, y, self.height)
    return self.scroll_y
end

function StripView:position()
    if not self.layout then return nil end
    return strip_model.position(self.layout, self.scroll_y, self.height)
end

function StripView:paint(bb, x, y)
    if not self.layout then return end
    local first, last = self:visible_range()
    if not first then return end
    for page = first, last do
        local data = self.page_data[page]
        if data then
            local top = self.layout.tops[page]
            local v0 = math.max(0, self.scroll_y - top)
            local v1 = math.min(data.grid.display_h, self.scroll_y + self.height - top)
            local tile_first, tile_last = strip_model.tiles_for_visible(data.grid, v0, v1, 0)
            if tile_first then
                for index = tile_first, tile_last do
                    local tile = data.tiles[index]
                    if tile then
                        bb:blitFrom(tile.bb, x, y + top + tile.y0 - self.scroll_y)
                    end
                end
            end
        end
    end
end

function StripView:free()
    for index in pairs(self.page_data) do
        self:_free_page(index)
    end
    self.page_data = {}
    self.layout = nil
end

return M
