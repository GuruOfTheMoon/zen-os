-- Normalization of raw Suwayomi GraphQL payloads into UI-friendly tables.
local M = {}

local function trim(value)
    if type(value) ~= "string" then return "" end
    return value:match("^%s*(.-)%s*$") or ""
end

local function id_string(value)
    if type(value) == "string" then
        local id = trim(value)
        return id ~= "" and id or nil
    elseif type(value) == "number" then
        return tostring(value)
    end
    return nil
end

local function string_list(value)
    local out, seen = {}, {}
    local function add(item)
        local text = trim(item)
        if text ~= "" and not seen[text] then
            seen[text] = true
            out[#out + 1] = text
        end
    end
    if type(value) == "table" then
        for _i, item in ipairs(value) do
            if type(item) == "string" then add(item) end
        end
    elseif type(value) == "string" then
        -- Suwayomi normally returns genre as a list; tolerate comma-separated text.
        for item in value:gmatch("[^,]+") do add(item) end
    end
    return out
end

local FILTER_KINDS = {
    HeaderFilter = "header",
    SeparatorFilter = "separator",
    SelectFilter = "select",
    TextFilter = "text",
    CheckBoxFilter = "checkbox",
    TriStateFilter = "tristate",
    SortFilter = "sort",
    GroupFilter = "group",
}

local TRISTATE_VALUES = {
    IGNORE = true,
    INCLUDE = true,
    EXCLUDE = true,
}

local function filter_default(raw, alias)
    local value = raw[alias]
    if value ~= nil then return value end
    return raw.default
end

local function clamp_index(value, count)
    local number = tonumber(value)
    if number == nil or number ~= number then return 0 end
    number = math.floor(number)
    if number < 0 then return 0 end
    local max_index = count - 1
    if max_index < 0 then max_index = 0 end
    if number > max_index then return max_index end
    return number
end

-- Filter values are indexed by the server (default/selected index), so keep
-- every string, including empty entries, and reject malformed lists outright.
local function filter_values(raw)
    local values = raw.values
    if type(values) ~= "table" then return nil end
    local out = {}
    for index = 1, #values do
        local value = values[index]
        if type(value) ~= "string" then return nil end
        out[index] = value
    end
    if #out == 0 then return nil end
    return out
end

-- Filter positions are indices into the source's raw filter list, so every raw
-- entry must occupy a slot in the normalized list. Unsupported or malformed
-- entries become placeholders the UI ignores instead of shifting later indices.
local function unsupported_filter(raw)
    local name = type(raw) == "table" and type(raw.name) == "string"
        and trim(raw.name) or ""
    return { kind = "unsupported", name = name }
end

local function normalize_filter(raw)
    if type(raw) ~= "table" then return unsupported_filter(raw) end
    local kind = type(raw.__typename) == "string" and FILTER_KINDS[raw.__typename] or nil
    if not kind then return unsupported_filter(raw) end
    local name = type(raw.name) == "string" and trim(raw.name) or ""

    if kind == "header" or kind == "separator" then
        return { kind = kind, name = name }
    elseif kind == "text" then
        local default = filter_default(raw, "textDefault")
        return {
            kind = "text",
            name = name,
            default = type(default) == "string" and default or "",
        }
    elseif kind == "checkbox" then
        return {
            kind = "checkbox",
            name = name,
            default = filter_default(raw, "checkDefault") == true,
        }
    elseif kind == "tristate" then
        local default = filter_default(raw, "triDefault")
        if type(default) == "string" then
            default = trim(default):upper()
        end
        if not TRISTATE_VALUES[default] then default = "IGNORE" end
        return { kind = "tristate", name = name, default = default }
    elseif kind == "select" then
        local values = filter_values(raw)
        if not values then return unsupported_filter(raw) end
        return {
            kind = "select",
            name = name,
            values = values,
            default = clamp_index(filter_default(raw, "selectDefault"), #values),
        }
    elseif kind == "sort" then
        local values = filter_values(raw)
        if not values then return unsupported_filter(raw) end
        local raw_default = filter_default(raw, "sortDefault")
        local default = nil
        if type(raw_default) == "table" then
            local index = tonumber(raw_default.index)
            if index ~= nil and index == index then
                default = {
                    index = clamp_index(index, #values),
                    ascending = raw_default.ascending == true,
                }
            end
        end
        return {
            kind = "sort",
            name = name,
            values = values,
            default = default,
        }
    elseif kind == "group" then
        if type(raw.filters) ~= "table" then return unsupported_filter(raw) end
        local children = {}
        for index = 1, #raw.filters do
            children[index] = normalize_filter(raw.filters[index])
        end
        return { kind = "group", name = name, children = children }
    end
end

function M.normalize_source(raw)
    if type(raw) ~= "table" then return nil end
    local id = id_string(raw.id)
    if not id then return nil end
    return {
        id = id,
        name = trim(raw.name),
        lang = trim(raw.lang),
        display_name = trim(raw.displayName),
        icon_url = trim(raw.iconUrl),
        supports_latest = raw.supportsLatest == true,
        is_configurable = raw.isConfigurable == true,
        is_nsfw = raw.isNsfw == true,
    }
end

function M.normalize_manga(raw)
    if type(raw) ~= "table" then return nil end
    local id = id_string(raw.id)
    if not id then return nil end
    return {
        id = id,
        title = trim(raw.title),
        thumbnail_url = trim(raw.thumbnailUrl),
        author = trim(raw.author),
        artist = trim(raw.artist),
        status = trim(raw.status),
        genres = string_list(raw.genre),
        in_library = raw.inLibrary == true,
    }
end

function M.sources_from_response(data)
    local out = {}
    if type(data) ~= "table" then return out end
    local sources = data.sources
    local rows
    if type(sources) == "table" then
        if type(sources.nodes) == "table" then
            rows = sources.nodes
        elseif #sources > 0 or next(sources) == nil then
            rows = sources
        end
    end
    if type(rows) ~= "table" then return out end
    for _i, raw in ipairs(rows) do
        local source = M.normalize_source(raw)
        if source then out[#out + 1] = source end
    end
    return out
end

function M.browse_from_response(data)
    local result = { mangas = {}, has_next_page = false }
    if type(data) ~= "table" then return result end
    local payload = type(data.fetchSourceManga) == "table" and data.fetchSourceManga or nil
    if not payload then return result end
    if type(payload.mangas) == "table" then
        for _i, raw in ipairs(payload.mangas) do
            local manga = M.normalize_manga(raw)
            if manga then result.mangas[#result.mangas + 1] = manga end
        end
    end
    result.has_next_page = payload.hasNextPage == true
    return result
end

local function opt_number(value)
    if type(value) == "number" then
        if value ~= value then return nil end
        return value
    end
    if type(value) == "string" then
        local number = tonumber(value)
        if number ~= nil and number == number then return number end
    end
    return nil
end

local function opt_int(value)
    local number = opt_number(value)
    if number == nil then return nil end
    return math.floor(number)
end

function M.normalize_chapter(raw)
    if type(raw) ~= "table" then return nil end
    local id = id_string(raw.id)
    if not id then return nil end
    local page_count = opt_int(raw.pageCount)
    if page_count ~= nil and page_count <= 0 then page_count = nil end
    local last_page_read = opt_int(raw.lastPageRead) or 0
    if last_page_read < 0 then last_page_read = 0 end
    return {
        id = id,
        url = trim(raw.url),
        name = trim(raw.name),
        chapter_number = opt_number(raw.chapterNumber),
        scanlator = trim(raw.scanlator),
        -- uploadDate is epoch milliseconds, as a string in JSON.
        upload_date = opt_int(raw.uploadDate),
        source_order = opt_int(raw.sourceOrder),
        page_count = page_count,
        is_read = raw.isRead == true,
        last_page_read = last_page_read,
        -- Epoch seconds as a string in JSON; 0 when never read.
        last_read_at = opt_int(raw.lastReadAt) or 0,
        is_bookmarked = raw.isBookmarked == true,
        is_downloaded = raw.isDownloaded == true,
    }
end

-- Normalized series detail; nil when the payload has no usable manga.
function M.normalize_manga_detail(raw)
    if type(raw) ~= "table" then return nil end
    local id = id_string(raw.id)
    if not id then return nil end
    local source = type(raw.source) == "table" and M.normalize_source(raw.source) or nil
    local description = type(raw.description) == "string" and raw.description or ""
    local total_count = type(raw.chapters) == "table" and opt_int(raw.chapters.totalCount) or nil
    return {
        id = id,
        title = trim(raw.title),
        author = trim(raw.author),
        artist = trim(raw.artist),
        description = description,
        status = trim(raw.status),
        genres = string_list(raw.genre),
        thumbnail_url = trim(raw.thumbnailUrl),
        source_id = id_string(raw.sourceId) or (source and source.id) or nil,
        real_url = trim(raw.realUrl),
        in_library = raw.inLibrary == true,
        initialized = raw.initialized == true,
        unread_count = opt_int(raw.unreadCount) or 0,
        has_duplicate_chapters = raw.hasDuplicateChapters == true,
        chapters_total = total_count,
        source = source,
    }
end

local function chapter_list(raw)
    if type(raw) ~= "table" then return nil end
    local chapters = {}
    for _i, entry in ipairs(raw) do
        local chapter = M.normalize_chapter(entry)
        if chapter then chapters[#chapters + 1] = chapter end
    end
    return chapters
end

local function detail_payload(data)
    if type(data) ~= "table" then return nil end
    if type(data.fetchMangaAndChapters) == "table" then
        return data.fetchMangaAndChapters
    end
    -- Tolerate cache-only `manga(id)` / deprecated `fetchChapters` payloads.
    if type(data.manga) == "table" or type(data.fetchChapters) == "table" then
        return { manga = data.manga, chapters = data.fetchChapters and data.fetchChapters.chapters }
    end
end

function M.manga_from_response(data)
    local payload = detail_payload(data)
    return payload and M.normalize_manga_detail(payload.manga) or nil
end

-- Returns the chapter list from a fetchMangaAndChapters (or fetchChapters)
-- response, or nil when the payload is missing (an empty list is valid).
function M.chapters_from_response(data)
    local payload = detail_payload(data)
    if not payload then return nil end
    local list = payload.chapters
    if type(list) ~= "table" then return nil end
    return chapter_list(list)
end

-- Parses fetchMangaAndChapters into manga, chapters (both required: a detail
-- screen without chapters should retry instead of showing a half-empty page).
function M.detail_from_response(data)
    local manga = M.manga_from_response(data)
    if not manga then return nil end
    local chapters = M.chapters_from_response(data)
    if not chapters then return nil end
    return manga, chapters
end

-- Parses fetchChapterPages into page URLs plus the (possibly progress-updated)
-- chapter. An empty page list is returned as-is; callers treat it as no pages.
function M.chapter_pages_from_response(data)
    if type(data) ~= "table" then return nil end
    local payload = data.fetchChapterPages
    if type(payload) ~= "table" or type(payload.pages) ~= "table" then return nil end
    local pages = {}
    -- Page indices are positions in this list; never compact malformed entries,
    -- because that would silently shift every later page's resume offset.
    for index = 1, #payload.pages do
        local raw = payload.pages[index]
        local path = type(raw) == "string" and trim(raw) or ""
        if path == "" then return nil end
        pages[index] = path
    end
    local chapter = M.normalize_chapter(payload.chapter)
    return {
        pages = pages,
        chapter = chapter,
        page_count = chapter and chapter.page_count or #pages,
    }
end

-- Returns the source's normalized filter tree, or nil when the response does
-- not contain a source (e.g. the source id is unknown). The returned list keeps
-- one entry per raw filter (possibly {kind="unsupported"}) so list indices stay
-- aligned with Suwayomi's 0-based filter positions.
function M.filters_from_response(data)
    if type(data) ~= "table" then return nil end
    local source = data.source
    if type(source) ~= "table" then return nil end
    local out = {}
    if type(source.filters) == "table" then
        for index = 1, #source.filters do
            out[index] = normalize_filter(source.filters[index])
        end
    end
    return out
end

return M
