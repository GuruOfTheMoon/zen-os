-- modules/manga/ui/chapters_model.lua
-- Pure helpers for the chapter list: grouping by chapter number, ordering,
-- labels and the pending-push overlay. Grouping keeps multi-scanlator
-- uploads (Atsumaru returns up to nine versions of one chapter) to one row.

local _ = require("gettext")

local M = {}

local function trim(value)
    if type(value) ~= "string" then return "" end
    return value:match("^%s*(.-)%s*$") or ""
end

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

-- Formats a chapter number without a trailing ".0" ("12", "12.5").
function M.format_number(value)
    local number = as_number(value)
    if not number then return nil end
    if number == math.floor(number) then return tostring(math.floor(number)) end
    return (string.format("%.2f", number):gsub("0+$", ""):gsub("%.$", ""))
end

-- True when a name like "Ch. 12", "Chapter 12" or "Episode 12" already carries
-- the chapter number, so the row title does not need a "Ch. 12 · " prefix.
local function name_has_number(name, number)
    if name == "" or number == nil then return false end
    local lower = name:lower()
    if not (lower:match("^ch[%./]?%s*")
            or lower:match("^chapter%s+")
            or lower:match("^episode%s+")) then
        return false
    end
    local rest = name:match("^[%a%.]+%s*(.-)$") or ""
    local found = rest:match("^([%d%.]+)")
    return found ~= nil and as_number(found) ~= nil
        and as_number(found) == as_number(number)
end

function M.title(chapter)
    if type(chapter) ~= "table" then return _("Chapter") end
    local number = M.format_number(chapter.chapter_number)
    local name = trim(chapter.name)
    if name ~= "" then
        if name_has_number(name, number) then return name end
        if number then return _("Ch. %s · %s"):format(number, name) end
        return name
    end
    if number then return _("Ch. %s"):format(number) end
    return _("Chapter")
end

local function format_date(upload_date)
    local value = as_number(upload_date)
    if not value or value <= 0 then return nil end
    -- uploadDate is epoch milliseconds; tolerate seconds too.
    local seconds = value > 1e11 and math.floor(value / 1000) or math.floor(value)
    local ok, text = pcall(os.date, "%Y-%m-%d", seconds)
    return ok and text or nil
end

function M.meta(chapter, version_count)
    if type(chapter) ~= "table" then return "" end
    local parts = {}
    local scanlator = trim(chapter.scanlator)
    if scanlator ~= "" then parts[#parts + 1] = scanlator end
    local date = format_date(chapter.upload_date)
    if date then parts[#parts + 1] = date end
    if type(version_count) == "number" and version_count > 1 then
        parts[#parts + 1] = _("%d versions"):format(version_count)
    end
    return table.concat(parts, " · ")
end

function M.marker(chapter)
    if type(chapter) ~= "table" then return "" end
    if chapter.is_read then return "✓" end
    if (as_int(chapter.last_page_read) or 0) > 0
            or (as_int(chapter.last_read_offset) or 0) > 0 then
        return "•"
    end
    return ""
end

local function has_progress(chapter)
    return (as_int(chapter.last_page_read) or 0) > 0
        or (as_int(chapter.last_read_offset) or 0) > 0
end

local function is_official(chapter)
    -- Match the "official" scanlator, not "unofficial" (which contains it).
    local scanlator = trim(chapter.scanlator):lower()
    return scanlator == "official" or scanlator:find("^official[%s%-]") ~= nil
end

-- Preferred version first: official scanlations, then the newest upload, then
-- the source's own order, then the id. Independent of read state so marking a
-- chapter read does not reshuffle which version is shown.
local function version_less(a, b)
    local a_official, b_official = is_official(a), is_official(b)
    if a_official ~= b_official then return a_official end
    local a_upload = as_number(a.upload_date) or 0
    local b_upload = as_number(b.upload_date) or 0
    if a_upload ~= b_upload then return a_upload > b_upload end
    local a_order, b_order = as_number(a.source_order), as_number(b.source_order)
    if a_order ~= b_order then
        if a_order == nil then return false end
        if b_order == nil then return true end
        return a_order < b_order
    end
    local a_id, b_id = tonumber(a.id), tonumber(b.id)
    if a_id and b_id and a_id ~= b_id then return a_id < b_id end
    return tostring(a.id or "") < tostring(b.id or "")
end

local function chapter_key(chapter)
    local number = as_number(chapter.chapter_number)
    if number ~= nil then return "n:" .. tostring(number), number end
    return "id:" .. tostring(chapter.id), nil
end

-- Returns ordered groups: each has key, number, primary, versions, count,
-- title, meta, read (any version read), in_progress, marker.
-- `order` is "newest" (default, descending chapter number) or "oldest".
function M.groups(chapters, order)
    local newest = order ~= "oldest"
    local by_key, groups = {}, {}
    for _i, chapter in ipairs(chapters or {}) do
        if type(chapter) == "table" and chapter.id ~= nil then
            local key, number = chapter_key(chapter)
            local group = by_key[key]
            if not group then
                group = { key = key, number = number, versions = {} }
                by_key[key] = group
                groups[#groups + 1] = group
            end
            group.versions[#group.versions + 1] = chapter
        end
    end
    for _i, group in ipairs(groups) do
        table.sort(group.versions, version_less)
        local any_read, any_progress = false, false
        for _j, chapter in ipairs(group.versions) do
            if chapter.is_read then
                any_read = true
            elseif has_progress(chapter) then
                any_progress = true
            end
        end
        local primary = group.versions[1]
        group.primary = primary
        group.count = #group.versions
        group.read = any_read
        group.in_progress = not any_read and any_progress
        group.title = M.title(primary)
        group.meta = M.meta(primary, group.count)
        group.marker = any_read and "✓" or (group.in_progress and "•" or "")
    end
    table.sort(groups, function(a, b)
        if a.number ~= nil and b.number ~= nil then
            if a.number ~= b.number then
                if newest then return a.number > b.number end
                return a.number < b.number
            end
            return a.key < b.key
        end
        if a.number ~= nil or b.number ~= nil then
            return a.number ~= nil
        end
        local a_order = as_number(a.primary and a.primary.source_order) or math.huge
        local b_order = as_number(b.primary and b.primary.source_order) or math.huge
        if a_order ~= b_order then return a_order < b_order end
        return tostring(a.key) < tostring(b.key)
    end)
    return groups
end

-- Overlays exact local reader positions on server/pending chapter state.
-- Positions within the clock tolerance of the same page still win (the push
-- flushed on close can make server lastReadAt a few seconds newer). Read
-- chapters keep their read state and are not turned back into in-progress.
function M.apply_positions(chapters, positions, tolerance)
    if type(chapters) ~= "table" or type(positions) ~= "table" then return 0 end
    local zoom = as_int(tolerance) or 60
    local applied = 0
    for _i, chapter in ipairs(chapters) do
        if type(chapter) == "table" then
            chapter.last_read_offset = nil
        end
        local pos = type(chapter) == "table" and chapter.id ~= nil
            and positions[tostring(chapter.id)] or nil
        if type(chapter) == "table" and not chapter.is_read and type(pos) == "table" then
            local pos_at = as_int(pos.read_at) or 0
            local chapter_at = as_int(chapter.last_read_at) or 0
            local page = as_int(pos.page) or 0
            local current_page = as_int(chapter.last_page_read) or 0
            local same_page = page == current_page
            if pos_at > 0 and (pos_at >= chapter_at
                    or (same_page and pos_at >= chapter_at - zoom)) then
                chapter.last_page_read = page
                chapter.last_read_offset = math.max(0, as_int(pos.offset) or 0)
                if pos_at > chapter_at then chapter.last_read_at = pos_at end
                applied = applied + 1
            end
        end
    end
    return applied
end

-- Applies queued read-state changes on top of server chapters so unsynced
-- marks survive a reload. Returns how many chapters were overridden.
function M.apply_pending(chapters, pushes)
    if type(chapters) ~= "table" or type(pushes) ~= "table" then return 0 end
    local by_id = {}
    for _i, push in ipairs(pushes) do
        if type(push) == "table" and push.chapter_id ~= nil then
            by_id[tostring(push.chapter_id)] = push
        end
    end
    local applied = 0
    for _i, chapter in ipairs(chapters) do
        local push = chapter and by_id[tostring(chapter.id)]
        if push then
            chapter.is_read = push.is_read == true
            chapter.last_page_read = math.max(0, as_int(push.page) or 0)
            local queued_at = as_int(push.queued_at)
            if queued_at and queued_at > (as_int(chapter.last_read_at) or 0) then
                chapter.last_read_at = queued_at
            end
            applied = applied + 1
        end
    end
    return applied
end

return M
