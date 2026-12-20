require("ffi/loadlib")

describe("manga strip view", function()
    local StripView, BB
    local pages, created, freed
    local page_sizes

    local function make_bb(w, h)
        local bb = { w = w, h = h, created_index = #created + 1 }
        created[#created + 1] = bb
        function bb:getWidth() return self.w end
        function bb:getHeight() return self.h end
        function bb:getType() return BB.TYPE_BB8 end
        function bb:viewport(x, y, vw, vh)
            local viewport = {
                w = vw, h = vh, is_viewport = true, parent = self,
            }
            function viewport:getWidth() return self.w end
            function viewport:getHeight() return self.h end
            function viewport:getType() return BB.TYPE_BB8 end
            function viewport:copy() return make_bb(vw, vh) end
            function viewport:free() end
            return viewport
        end
        function bb:copy()
            local copy = make_bb(self.w, self.h)
            copy.copied = true
            return copy
        end
        function bb:free()
            if not self.freed then
                self.freed = true
                freed[#freed + 1] = self
            end
        end
        return bb
    end

    local function new_view(page_count)
        local urls = {}
        for index = 1, page_count do urls[index] = "u" .. index end
        return StripView.new{
            client = {},
            server = {},
            chapter = { id = "ch1" },
            pages = urls,
            page_count = page_count,
            width = 800,
            height = 800,
        }
    end

    before_each(function()
        created, freed = {}, {}
        page_sizes = {}
        BB = require("ffi/blitbuffer")
        ZenSpec.replace("device", {
            screen = { sw_dithering = false },
            hasColorScreen = function() return false end,
        })
        ZenSpec.replace("modules/manga/cache/pages", {
            get = function(_client, _server, _chapter_id, url)
                return "/pages/" .. url
            end,
        })
        ZenSpec.replace("ui/renderimage", {
            renderImageFile = function(_self, path)
                local url = path:match("([^/]+)$")
                local size = page_sizes[url]
                if not size then error("unknown page " .. tostring(path)) end
                return make_bb(size[1], size[2])
            end,
            scaleBlitBuffer = function(_self, _source, width, height)
                return make_bb(width, height)
            end,
        })
        ZenSpec.unload("modules/manga/ui/strip_model")
        ZenSpec.unload("modules/manga/ui/strip_view")
        StripView = require("modules/manga/ui/strip_view")
    end)

    it("keeps a near-bottom exact offset and loads the next page", function()
        page_sizes = {
            u1 = { 800, 2000 },
            u2 = { 800, 2000 },
            u3 = { 800, 1000 },
        }
        -- 1500 + 800 overflows page u2, so u3 is visible at the bottom.
        local view = new_view(3)
        assert.is_true(view:open(1, 1500))
        local position = view:position()
        assert.are.equal(1, position.page)
        assert.are.equal(1500, position.offset)
        assert.is_false(position.at_end)
        assert.are.equal(2, view.layout.last)

        view:free()
    end)

    it("reports a short single-page chapter as already at the end", function()
        page_sizes = { u1 = { 800, 300 } }
        local view = new_view(1)
        assert.is_true(view:open(0, 0))
        local position = view:position()
        assert.are.equal(0, position.page)
        assert.are.equal(0, position.offset)
        assert.is_true(position.at_end)
        assert.are.equal(0, view.layout.last)
        view:free()
    end)

    it("rejects oversized native decodes and frees the decoded buffer", function()
        page_sizes = { u1 = { 800, 30000 } }
        local view = new_view(1)
        local ok, err = view:open(0, 0)
        assert.is_nil(ok)
        assert.are.equal("too_large", err.kind)
        assert.are.equal(#created, #freed)
        view:free()
    end)

    it("frees native pages and tiles when closed or pages are evicted", function()
        page_sizes = {
            u1 = { 800, 2000 },
            u2 = { 800, 2000 },
            u3 = { 800, 2000 },
        }
        local view = new_view(3)
        assert.is_true(view:open(0, 0))
        assert.is_true(view:append_page())
        assert.is_true(view:append_page())
        assert.are.equal(2, view.layout.last)
        view:ensure_visible()
        view:free()
        assert.are.equal(#created, #freed)

        -- A fresh view at page 0 only keeps the current page and one prefetched
        -- page; loading a third evicts the oldest non-visible native page.
        created, freed = {}, {}
        local second = new_view(4)
        assert.is_true(second:open(0, 0))
        assert.is_true(second:append_page())
        assert.is_true(second:append_page())
        second:ensure_visible()
        assert.is_true(#second.page_data <= 2)
        second:free()
        assert.are.equal(#created, #freed)
    end)
end)
