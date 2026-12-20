require("ffi/loadlib")

describe("manga browse paging", function()
    local paging

    before_each(function()
        ZenSpec.unload("modules/manga/ui/paging")
        paging = require("modules/manga/ui/paging")
    end)

    -- Simulates the browse grid: API pages of api_size items, grid pages of
    -- per_page items, and a fill before each grid page is shown.
    local function simulate(api_size, total, per_page)
        local loaded, api_page, has_next = 0, 0, true
        local fetch_calls = 0
        local function fetch()
            fetch_calls = fetch_calls + 1
            api_page = api_page + 1
            local first = (api_page - 1) * api_size + 1
            local last = math.min(first + api_size - 1, total)
            loaded = math.max(loaded, last)
            has_next = last < total
            return true, nil
        end
        local seen, duplicated = {}, {}
        local pages = math.ceil(total / per_page)
        for page = 1, pages do
            local needed = page * per_page
            local ok, err = paging.fill(needed,
                function() return loaded end,
                function() return has_next end,
                fetch)
            assert.is_true(ok)
            assert.is_nil(err)
            local first = (page - 1) * per_page + 1
            local last = math.min(first + per_page - 1, loaded)
            assert.is_true(first <= loaded,
                ("page %d starts at %d but only %d items loaded (api %d, per %d)")
                    :format(page, first, loaded, api_size, per_page))
            for index = first, last do
                if seen[index] then duplicated[index] = true end
                seen[index] = true
            end
        end
        return seen, duplicated, fetch_calls
    end

    it("fills grid pages across API-page boundaries without skipping items", function()
        for _i, api_size in ipairs({ 10, 20, 30, 40, 50 }) do
            for _j, per_page in ipairs({ 3, 12 }) do
                local seen, duplicated = simulate(api_size, 200, per_page)
                for index = 1, 200 do
                    assert.is_true(seen[index],
                        ("item %d skipped (api %d, per %d)"):format(index, api_size, per_page))
                    assert.is_nil(duplicated[index],
                        ("item %d shown twice (api %d, per %d)"):format(index, api_size, per_page))
                end
            end
        end
    end)

    it("absorbs duplicate-only API pages and stops after max_fetches", function()
        local attempts = 0
        local loaded = 0
        local function fetch_current()
            attempts = attempts + 1
            if attempts == 2 then loaded = 4 end
            return true
        end
        local ok, err, fetches = paging.fill(4,
            function() return loaded end,
            function() return true end,
            fetch_current, 5)
        assert.is_true(ok)
        assert.is_nil(err)
        assert.are.equal(2, fetches)
        assert.are.equal(2, attempts)

        attempts = 0
        local stuck_ok, stuck_err, stuck_fetches = paging.fill(3,
            function() return 0 end,
            function() return true end,
            function() return true end, 4)
        assert.is_true(stuck_ok)
        assert.is_nil(stuck_err)
        assert.are.equal(4, stuck_fetches)
    end)

    it("stops and reports fetch errors", function()
        local ok, err, fetches = paging.fill(3,
            function() return 1 end,
            function() return true end,
            function() return nil, { kind = "offline" } end)
        assert.is_false(ok)
        assert.are.equal("offline", err.kind)
        assert.is_nil(fetches)

        local done_ok, done_err, done_fetches = paging.fill(3,
            function() return 5 end,
            function() return false end,
            function() error("must not fetch") end)
        assert.is_true(done_ok)
        assert.is_nil(done_err)
        assert.are.equal(0, done_fetches)
    end)
end)
