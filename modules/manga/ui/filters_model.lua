-- modules/manga/ui/filters_model.lua
-- State and serialization helpers for Suwayomi source filters (see
-- docs/plans/manga-tab.md §6/§8.2). Definitions come from
-- api/models.filters_from_response(); state stores only overrides from the
-- source's defaults. Paths are the Lua 1-based array indices used for UI
-- navigation and state keys; collect_changes converts them to the zero-based
-- positions Suwayomi expects in FilterChangeInput.

local _ = require("gettext")

local M = {}

local TRISTATE = { IGNORE = true, INCLUDE = true, EXCLUDE = true }

local function key_for(path)
    local parts = {}
    for i = 1, #path do parts[i] = tostring(path[i]) end
    return table.concat(parts, ".")
end

local function copy_value(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for key, item in pairs(value) do out[key] = copy_value(item) end
    return out
end

local function values_equal(a, b)
    if type(a) == "table" or type(b) == "table" then
        if type(a) ~= "table" or type(b) ~= "table" then return false end
        return a.index == b.index and a.ascending == b.ascending
    end
    return a == b
end

function M.new_state()
    return { overrides = {} }
end

function M.copy_state(state)
    local out = M.new_state()
    if type(state) == "table" and type(state.overrides) == "table" then
        for key, value in pairs(state.overrides) do
            out.overrides[key] = copy_value(value)
        end
    end
    return out
end

function M.reset(state)
    if type(state) ~= "table" then return M.new_state() end
    state.overrides = {}
    return state
end

function M.has_overrides(state)
    return type(state) == "table"
        and type(state.overrides) == "table"
        and next(state.overrides) ~= nil
end

function M.states_equal(a, b)
    local a_overrides = type(a) == "table" and type(a.overrides) == "table" and a.overrides or {}
    local b_overrides = type(b) == "table" and type(b.overrides) == "table" and b.overrides or {}
    for key, value in pairs(a_overrides) do
        if not values_equal(value, b_overrides[key]) then return false end
    end
    for key in pairs(b_overrides) do
        if a_overrides[key] == nil then return false end
    end
    return true
end

-- Returns the filter definition at a path of child positions, or nil.
function M.node_at(defs, path)
    if type(defs) ~= "table" or type(path) ~= "table" then return nil end
    local nodes, node = defs, nil
    for i = 1, #path do
        if type(nodes) ~= "table" then return nil end
        node = nodes[path[i]]
        if type(node) ~= "table" then return nil end
        nodes = node.children
    end
    return node
end

function M.default_value(node)
    if type(node) ~= "table" then return nil end
    if node.kind == "select" then
        local default = tonumber(node.default)
        return default ~= nil and math.floor(default) or 0
    elseif node.kind == "text" then
        return type(node.default) == "string" and node.default or ""
    elseif node.kind == "checkbox" then
        return node.default == true
    elseif node.kind == "tristate" then
        return TRISTATE[node.default] and node.default or "IGNORE"
    elseif node.kind == "sort" then
        local default = node.default
        if type(default) == "table" and tonumber(default.index) ~= nil then
            return {
                index = math.floor(tonumber(default.index)),
                ascending = default.ascending == true,
            }
        end
        return nil
    end
end

-- Returns the effective value (override or source default) for a path.
function M.get_value(defs, state, path)
    local node = M.node_at(defs, path)
    if not node then return nil end
    local overrides = type(state) == "table" and state.overrides or nil
    local key = key_for(path)
    -- Check presence, not truthiness: an unchecked default-true checkbox
    -- stores `false`, which `override or nil` would swallow.
    if type(overrides) == "table" and overrides[key] ~= nil then
        return copy_value(overrides[key])
    end
    return M.default_value(node)
end

function M.is_overridden(defs, state, path)
    local node = M.node_at(defs, path)
    if not node then return false end
    local overrides = type(state) == "table" and state.overrides or nil
    local key = key_for(path)
    if type(overrides) ~= "table" or overrides[key] == nil then return false end
    return not values_equal(overrides[key], M.default_value(node))
end

-- Stores a value only when it differs from the source default; returns true
-- when the effective override set changed.
function M.set_value(defs, state, path, value)
    local node = M.node_at(defs, path)
    if not node then return false end
    if type(state) ~= "table" then return false end
    state.overrides = state.overrides or {}
    local key = key_for(path)
    local previous = state.overrides[key]
    local default = M.default_value(node)
    if values_equal(value, default) then
        if previous == nil then return false end
        state.overrides[key] = nil
        return true
    end
    if previous ~= nil and values_equal(previous, value) then return false end
    state.overrides[key] = copy_value(value)
    return true
end

local function leaf_change(node, position, value)
    if node.kind == "select" then
        return { position = position, selectState = math.floor(tonumber(value) or 0) }
    elseif node.kind == "text" then
        return { position = position, textState = tostring(value or "") }
    elseif node.kind == "checkbox" then
        return { position = position, checkBoxState = value == true }
    elseif node.kind == "tristate" then
        return { position = position, triState = value }
    elseif node.kind == "sort" then
        if type(value) ~= "table" then return nil end
        return {
            position = position,
            sortState = {
                index = math.floor(tonumber(value.index) or 0),
                ascending = value.ascending == true,
            },
        }
    end
end

local function collect_changes(nodes, path, overrides, out)
    if type(nodes) ~= "table" then return end
    for position, node in ipairs(nodes) do
        if type(node) == "table" then
            local graphql_position = position - 1
            local current = {}
            for i = 1, #path do current[i] = path[i] end
            current[#current + 1] = position
            if node.kind == "group" then
                local children = {}
                collect_changes(node.children, current, overrides, children)
                for _i, child in ipairs(children) do
                    out[#out + 1] = { position = graphql_position, groupChange = child }
                end
            else
                local value = overrides[key_for(current)]
                if value ~= nil and not values_equal(value, M.default_value(node)) then
                    local change = leaf_change(node, graphql_position, value)
                    if change then out[#out + 1] = change end
                end
            end
        end
    end
end

-- Serializes active overrides into FilterChangeInput objects. Nested group
-- overrides become one top-level chain per active leaf.
function M.changes(defs, state)
    local out = {}
    local overrides = type(state) == "table" and type(state.overrides) == "table"
        and state.overrides or {}
    collect_changes(defs, {}, overrides, out)
    return out
end

function M.label_for(node, value)
    if type(node) ~= "table" then return "" end
    local name = type(node.name) == "string" and node.name ~= "" and node.name or "?"
    if node.kind == "select" then
        local label = type(node.values) == "table" and node.values[(tonumber(value) or 0) + 1]
        if type(label) == "string" then
            return label ~= "" and label or _("Default")
        end
        return name
    elseif node.kind == "text" then
        local text = tostring(value or "")
        return text ~= "" and text or name
    elseif node.kind == "checkbox" then
        if value == false and node.default == true then
            return _("%s (off)"):format(name)
        end
        return name
    elseif node.kind == "tristate" then
        if value == "EXCLUDE" then return _("%s (exclude)"):format(name) end
        return name
    elseif node.kind == "sort" then
        local index = type(value) == "table" and tonumber(value.index) or nil
        local label = index and type(node.values) == "table" and node.values[index + 1] or nil
        return type(label) == "string" and label ~= "" and label or name
    end
    return name
end

local function is_sort_control(node)
    if node.kind == "sort" then return true end
    return node.kind == "select" and type(node.name) == "string"
        and node.name:lower():find("sort", 1, true) ~= nil
end

local function collect_entries(nodes, path, overrides, include_sort, out)
    if type(nodes) ~= "table" then return end
    for position, node in ipairs(nodes) do
        if type(node) == "table" then
            local current = {}
            for i = 1, #path do current[i] = path[i] end
            current[#current + 1] = position
            if node.kind == "group" then
                collect_entries(node.children, current, overrides, include_sort, out)
            elseif node.kind ~= "header" and node.kind ~= "separator"
                    and node.kind ~= "unsupported"
                    and (include_sort or not is_sort_control(node)) then
                local value = overrides[key_for(current)]
                if value ~= nil and not values_equal(value, M.default_value(node))
                        and (include_sort or node.kind ~= "sort") then
                    out[#out + 1] = {
                        path = current,
                        kind = node.kind,
                        name = node.name or "",
                        value = copy_value(value),
                        label = (node.kind == "text" and type(node.name) == "string"
                            and node.name ~= "" and node.name .. ": "
                            .. tostring(value or ""))
                            or M.label_for(node, value),
                    }
                end
            end
        end
    end
end

-- Active non-sort overrides in source order (include_sort=true also returns
-- the sort filter when it differs from its default).
function M.active_entries(defs, state, include_sort)
    local out = {}
    local overrides = type(state) == "table" and type(state.overrides) == "table"
        and state.overrides or {}
    collect_entries(defs, {}, overrides, include_sort == true, out)
    return out
end

function M.active_count(defs, state)
    return #M.active_entries(defs, state, false)
end

local function sort_candidate(defs)
    if type(defs) ~= "table" then return nil, nil end
    for i, node in ipairs(defs) do
        if type(node) == "table" and node.kind == "sort" then
            return node, { i }
        end
    end
    for i, node in ipairs(defs) do
        if type(node) == "table" and node.kind == "select"
                and type(node.name) == "string"
                and node.name:lower():find("sort", 1, true) then
            return node, { i }
        end
    end
end

-- Returns nil when the source has no sort control; otherwise a table with
-- path, node, index, ascending, value, label and overridden.
function M.sort_info(defs, state)
    local node, path = sort_candidate(defs)
    if not node then return nil end
    local value = M.get_value(defs, state, path)
    local overridden = M.is_overridden(defs, state, path)
    if node.kind == "sort" then
        local index = type(value) == "table" and tonumber(value.index) or nil
        local ascending = type(value) == "table" and value.ascending == true
        return {
            path = path,
            node = node,
            kind = "sort",
            index = index,
            ascending = ascending,
            value = value,
            label = M.label_for(node, value),
            overridden = overridden,
        }
    end
    local index = tonumber(value) or 0
    return {
        path = path,
        node = node,
        kind = "select",
        index = index,
        value = index,
        label = M.label_for(node, index),
        overridden = overridden,
    }
end

function M.set_sort(defs, state, index, ascending)
    local info = M.sort_info(defs, state)
    if not info then return false end
    index = math.floor(tonumber(index) or 0)
    if info.kind == "sort" then
        return M.set_value(defs, state, info.path, {
            index = index,
            ascending = ascending == true,
        })
    end
    return M.set_value(defs, state, info.path, index)
end

function M.sort_path(defs)
    local node, path = sort_candidate(defs)
    return node and path or nil
end

local function parse_path(key)
    if type(key) ~= "string" then return nil end
    local path = {}
    for part in key:gmatch("[^.]+") do
        local position = tonumber(part)
        if not position or position < 1 or position ~= math.floor(position) then
            return nil
        end
        path[#path + 1] = position
    end
    if #path == 0 then return nil end
    return path
end

local function clean_override(node, value)
    if type(node) ~= "table" then return nil end
    if node.kind == "text" then
        return type(value) == "string" and value or nil
    elseif node.kind == "checkbox" then
        return type(value) == "boolean" and value or nil
    elseif node.kind == "tristate" then
        if value == "IGNORE" or value == "INCLUDE" or value == "EXCLUDE" then
            return value
        end
        return nil
    elseif node.kind == "select" then
        local index = tonumber(value)
        if not index or index ~= math.floor(index) then return nil end
        if type(node.values) == "table" and (index < 0 or index >= #node.values) then
            return nil
        end
        return index
    elseif node.kind == "sort" then
        if type(value) ~= "table" then return nil end
        local index = tonumber(value.index)
        if not index or index ~= math.floor(index) then return nil end
        if type(node.values) == "table" and (index < 0 or index >= #node.values) then
            return nil
        end
        return { index = index, ascending = value.ascending == true }
    end
    return nil
end

-- Rebuilds a state from saved overrides, dropping paths or values that no
-- longer match the source's filter definitions (extensions change over time).
function M.restore(defs, overrides)
    local state = M.new_state()
    if type(defs) ~= "table" or type(overrides) ~= "table" then return state end
    for key, value in pairs(overrides) do
        local path = parse_path(key)
        if path then
            local clean = clean_override(M.node_at(defs, path), value)
            if clean ~= nil then M.set_value(defs, state, path, clean) end
        end
    end
    return state
end

local function decode_json(json)
    if type(json) ~= "string" or json == "" then return {} end
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok then return {} end
    local ok_decode, data = pcall(rapidjson.decode, json)
    if not ok_decode or type(data) ~= "table" then return {} end
    return data
end

function M.restore_saved(defs, filters_json, sort_json)
    local overrides = {}
    for _i, json in ipairs({ filters_json, sort_json }) do
        for key, value in pairs(decode_json(json)) do
            overrides[key] = value
        end
    end
    return M.restore(defs, overrides)
end

local function encode_overrides(overrides)
    if next(overrides) == nil then return "" end
    local ok, rapidjson = pcall(require, "rapidjson")
    if not ok then return "" end
    local ok_encode, json = pcall(rapidjson.encode, overrides)
    return ok_encode and type(json) == "string" and json or ""
end

-- Splits saved state into the manga_sources columns: filters_json holds
-- regular filters, sort holds the sort control's override.
function M.encode_for_storage(defs, state)
    local filters, sort = {}, {}
    local sort_path = M.sort_path(defs)
    local sort_key = sort_path and key_for(sort_path) or nil
    local overrides = type(state) == "table" and type(state.overrides) == "table"
        and state.overrides or {}
    for key, value in pairs(overrides) do
        if key == sort_key then
            sort[key] = copy_value(value)
        else
            filters[key] = copy_value(value)
        end
    end
    return encode_overrides(filters), encode_overrides(sort)
end

return M
