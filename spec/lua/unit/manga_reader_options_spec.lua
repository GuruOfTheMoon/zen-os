describe("manga reader options", function()
    local options

    before_each(function()
        ZenSpec.unload("modules/manga/reader_options")
        options = require("modules/manga/reader_options")
    end)

    it("provides safe defaults for every field", function()
        assert.are.same({
            mode = "paged", direction = "rtl", fit = "width", auto_advance = false,
        }, options.merge(options.DEFAULTS, nil))
        assert.are.same({
            mode = "paged", direction = "rtl", fit = "width", auto_advance = false,
        }, options.from_config(nil))
        assert.are.same({
            mode = "paged", direction = "rtl", fit = "width", auto_advance = false,
        }, options.from_config({}))
    end)

    it("reads valid global reader settings from config", function()
        local settings = options.from_config({
            manga = { reader = {
                mode = "strip", direction = "ltr", fit = "page", auto_advance = true,
            } },
        })
        assert.are.same({
            mode = "strip", direction = "ltr", fit = "page", auto_advance = true,
        }, settings)
    end)

    it("layers overrides and ignores invalid values", function()
        local defaults = {
            mode = "paged", direction = "rtl", fit = "width", auto_advance = false,
        }
        assert.are.same({
            mode = "strip", direction = "ltr", fit = "page", auto_advance = true,
        }, options.merge(defaults, {
            mode = "strip", direction = "ltr", fit = "page", auto_advance = 1,
        }))

        -- Invalid override fields keep the defaults.
        assert.are.same(defaults, options.merge(defaults, {
            mode = "scroll", direction = "sideways", fit = "cover", auto_advance = "nope",
        }))

        -- Missing override fields also keep the defaults.
        assert.are.same({
            mode = "strip", direction = "rtl", fit = "width", auto_advance = false,
        }, options.merge(defaults, { mode = "strip" }))

        -- Config-level invalid values fall back to the built-in defaults.
        assert.are.same({
            mode = "paged", direction = "rtl", fit = "width", auto_advance = false,
        }, options.from_config({
            manga = { reader = { mode = "x", direction = 5, fit = {}, auto_advance = "x" } },
        }))

        -- Boolean-like auto_advance values are accepted.
        assert.is_true(options.merge(nil, { auto_advance = "true" }).auto_advance)
        assert.is_true(options.merge(nil, { auto_advance = 1 }).auto_advance)
        assert.is_false(options.merge(nil, { auto_advance = 0 }).auto_advance)
        assert.is_false(options.merge(nil, { auto_advance = "false" }).auto_advance)

        -- Inputs are not mutated.
        local original = { mode = "strip", direction = "ltr", fit = "page", auto_advance = true }
        options.merge(defaults, original)
        assert.are.same({
            mode = "strip", direction = "ltr", fit = "page", auto_advance = true,
        }, original)
    end)
end)
