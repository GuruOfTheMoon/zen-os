require("ffi/loadlib")

local function sample_defs()
    return {
        {
            kind = "sort",
            name = "Sort",
            values = { "Latest", "Popular", "Highest Rating" },
            default = { index = 0, ascending = false },
        },
        {
            kind = "group",
            name = "Genres",
            children = {
                { kind = "tristate", name = "Action", default = "IGNORE" },
                { kind = "tristate", name = "Romance", default = "IGNORE" },
            },
        },
        {
            kind = "group",
            name = "Type",
            children = {
                { kind = "checkbox", name = "Manga", default = false },
                { kind = "checkbox", name = "Manhwa", default = false },
            },
        },
        { kind = "text", name = "Minimum Chapters", default = "" },
        {
            kind = "select",
            name = "Status",
            values = { "", "Ongoing", "Completed" },
            default = 0,
        },
        { kind = "checkbox", name = "Only Official", default = false },
        { kind = "header", name = "Note" },
        { kind = "separator", name = "" },
    }
end

describe("manga filter state model", function()
    local model
    local defs
    local state

    before_each(function()
        ZenSpec.unload("modules/manga/ui/filters_model")
        model = require("modules/manga/ui/filters_model")
        defs = sample_defs()
        state = model.new_state()
    end)

    it("returns effective defaults until overridden", function()
        assert.are.equal("IGNORE", model.get_value(defs, state, { 2, 1 }))
        assert.are.equal(false, model.get_value(defs, state, { 3, 1 }))
        assert.are.equal("", model.get_value(defs, state, { 4 }))
        assert.are.equal(0, model.get_value(defs, state, { 5 }))
        assert.are.equal("Default", model.label_for(defs[5], 0))
        assert.are.same({ 0, false }, {
            model.get_value(defs, state, { 1 }).index,
            model.get_value(defs, state, { 1 }).ascending,
        })
        assert.is_false(model.is_overridden(defs, state, { 2, 1 }))
        assert.is_false(model.has_overrides(state))
        assert.are.same({}, model.changes(defs, state))
    end)

    it("serializes multi-select genres as nested group changes", function()
        assert.is_true(model.set_value(defs, state, { 2, 1 }, "INCLUDE"))
        assert.is_true(model.set_value(defs, state, { 2, 2 }, "EXCLUDE"))
        assert.are.same({
            { position = 1, groupChange = { position = 0, triState = "INCLUDE" } },
            { position = 1, groupChange = { position = 1, triState = "EXCLUDE" } },
        }, model.changes(defs, state))
        assert.are.equal(2, model.active_count(defs, state))

        local entries = model.active_entries(defs, state)
        assert.are.equal(2, #entries)
        assert.are.same({ 2, 1 }, entries[1].path)
        assert.are.equal("Action", entries[1].name)
        assert.are.equal("Action", entries[1].label)
        assert.are.equal("Romance (exclude)", entries[2].label)
    end)

    it("removes an override when it is set back to the default", function()
        model.set_value(defs, state, { 2, 1 }, "INCLUDE")
        assert.is_true(model.set_value(defs, state, { 2, 1 }, "IGNORE"))
        assert.is_false(model.has_overrides(state))
        assert.are.same({}, model.changes(defs, state))
        assert.is_false(model.set_value(defs, state, { 2, 1 }, "IGNORE"))
    end)

    it("serializes checkbox, text and select filters", function()
        model.set_value(defs, state, { 3, 1 }, true)
        model.set_value(defs, state, { 4 }, "100")
        model.set_value(defs, state, { 5 }, 2)
        model.set_value(defs, state, { 6 }, true)
        assert.are.same({
            { position = 2, groupChange = { position = 0, checkBoxState = true } },
            { position = 3, textState = "100" },
            { position = 4, selectState = 2 },
            { position = 5, checkBoxState = true },
        }, model.changes(defs, state))
        local entries = model.active_entries(defs, state)
        assert.are.equal(4, #entries)
        assert.are.equal("Manga", entries[1].label)
        assert.are.equal("Minimum Chapters: 100", entries[2].label)
        assert.are.equal("Completed", entries[3].label)
        assert.are.equal("Only Official", entries[4].label)
    end)

    it("can turn off a checkbox whose default is true", function()
        local checkbox_defs = {
            { kind = "checkbox", name = "Safe", default = true },
        }
        local checkbox_state = model.new_state()
        assert.is_true(model.get_value(checkbox_defs, checkbox_state, { 1 }))
        assert.is_false(model.is_overridden(checkbox_defs, checkbox_state, { 1 }))
        assert.is_true(model.set_value(checkbox_defs, checkbox_state, { 1 }, false))
        assert.is_false(model.get_value(checkbox_defs, checkbox_state, { 1 }))
        assert.is_true(model.is_overridden(checkbox_defs, checkbox_state, { 1 }))
        assert.is_true(model.has_overrides(checkbox_state))
        assert.are.equal(1, model.active_count(checkbox_defs, checkbox_state))
        assert.are.same({
            { position = 0, checkBoxState = false },
        }, model.changes(checkbox_defs, checkbox_state))
        local entries = model.active_entries(checkbox_defs, checkbox_state)
        assert.are.equal("Safe (off)", entries[1].label)
        -- Setting it back to the default removes the override and chip.
        assert.is_true(model.set_value(checkbox_defs, checkbox_state, { 1 }, true))
        assert.is_false(model.has_overrides(checkbox_state))
        assert.are.same({}, model.changes(checkbox_defs, checkbox_state))
    end)

    it("handles SortFilter value and direction state", function()
        local info = model.sort_info(defs, state)
        assert.are.equal("sort", info.kind)
        assert.are.equal(0, info.index)
        assert.is_false(info.ascending)
        assert.is_false(info.overridden)

        assert.is_true(model.set_sort(defs, state, 1, false))
        info = model.sort_info(defs, state)
        assert.are.equal(1, info.index)
        assert.is_false(info.ascending)
        assert.are.equal("Popular", info.label)
        assert.is_true(info.overridden)
        assert.are.equal(0, model.active_count(defs, state))
        assert.are.same({
            { position = 0, sortState = { index = 1, ascending = false } },
        }, model.changes(defs, state))

        assert.is_true(model.set_sort(defs, state, 1, true))
        assert.are.same({
            { position = 0, sortState = { index = 1, ascending = true } },
        }, model.changes(defs, state))

        assert.is_true(model.set_sort(defs, state, 0, false))
        assert.is_false(model.has_overrides(state))
        assert.are.same({}, model.changes(defs, state))
    end)

    it("finds a SelectFilter sort control when there is no SortFilter", function()
        local select_defs = {
            { kind = "text", name = "Year", default = "" },
            {
                kind = "select",
                name = "Sort By",
                values = { "Popularity", "Title" },
                default = 0,
            },
        }
        local info = model.sort_info(select_defs, state)
        assert.are.equal("select", info.kind)
        assert.is_true(model.set_sort(select_defs, state, 1, false))
        assert.are.same({
            { position = 1, selectState = 1 },
        }, model.changes(select_defs, state))
        assert.are.equal("Title", model.sort_info(select_defs, state).label)
        assert.are.equal(0, model.active_count(select_defs, state))
        assert.are.same({}, model.active_entries(select_defs, state))
        assert.is_true(model.set_sort(select_defs, state, 0, false))
        assert.is_false(model.has_overrides(state))
    end)

    it("reports no sort control for a filterless source", function()
        assert.is_nil(model.sort_info({}, state))
        assert.is_nil(model.sort_info(nil, state))
        assert.is_false(model.set_sort({}, state, 0, false))
    end)

    it("copies, compares and resets states", function()
        model.set_value(defs, state, { 2, 1 }, "INCLUDE")
        local copy = model.copy_state(state)
        assert.is_true(model.states_equal(state, copy))
        copy.overrides["2.1"] = "EXCLUDE"
        assert.is_false(model.states_equal(state, copy))
        assert.are.equal("INCLUDE", model.get_value(defs, state, { 2, 1 }))
        assert.are.same(state, model.reset(state))
        assert.is_false(model.has_overrides(state))
        assert.is_false(model.states_equal(state, copy))
    end)

    it("ignores unknown paths and malformed definitions", function()
        assert.is_false(model.set_value(defs, state, { 99 }, "x"))
        assert.is_nil(model.get_value(defs, state, { 99 }))
        assert.is_false(model.set_value(nil, state, { 1 }, "x"))
        assert.is_false(model.set_value(defs, nil, { 1 }, "x"))
        assert.are.same({}, model.changes(nil, state))
        assert.are.same({}, model.active_entries(nil, state))
        assert.are.equal(0, model.active_count(nil, state))
        assert.is_false(model.has_overrides(nil))
    end)

    it("splits and restores saved filters and sort for one source", function()
        assert.are.same({ 1 }, model.sort_path(defs))
        assert.is_nil(model.sort_path({}))
        assert.is_true(model.set_sort(defs, state, 2, true))
        model.set_value(defs, state, { 2, 1 }, "INCLUDE")
        model.set_value(defs, state, { 4 }, "100")
        model.set_value(defs, state, { 6 }, true)

        local filters_json, sort_json = model.encode_for_storage(defs, state)
        assert.is_truthy(filters_json)
        assert.is_truthy(sort_json)
        local restored = model.restore_saved(defs, filters_json, sort_json)
        assert.is_true(model.states_equal(state, restored))
        assert.are.same(model.changes(defs, state), model.changes(defs, restored))

        -- Empty or missing state is stored as empty strings.
        assert.are.same({ "", "" }, { model.encode_for_storage(defs, model.new_state()) })
        assert.is_false(model.has_overrides(model.restore_saved(defs, "", "")))
    end)

    it("drops stale or malformed saved overrides and ignores bad JSON", function()
        local stale = model.restore_saved(defs,
            '{"2.1":"MAYBE","4":42,"5":9,"99":true}',
            '{"1":{"index":9,"ascending":true}}')
        assert.is_false(model.has_overrides(stale))

        local valid = model.restore_saved(defs,
            '{"2.1":"INCLUDE","4":"abc"}', "")
        assert.are.equal("INCLUDE", model.get_value(defs, valid, { 2, 1 }))
        assert.are.equal("abc", model.get_value(defs, valid, { 4 }))

        -- Values equal to the source defaults are not kept as overrides.
        assert.is_false(model.has_overrides(model.restore_saved(defs, '{"4":""}', "")))
        assert.is_false(model.has_overrides(model.restore_saved(defs, "{bad", "[]")))
        assert.is_false(model.has_overrides(model.restore_saved(nil, "{}", "{}")))
    end)
end)
