-- GraphQL documents for the Suwayomi-Server API (see docs/plans/manga-tab.md §6).
local M = {}

local SOURCES_QUERY = [[
query ZenMangaSources {
  sources {
    nodes {
      id
      name
      lang
      displayName
      iconUrl
      supportsLatest
      isConfigurable
      isNsfw
    }
  }
}
]]

local ABOUT_SERVER_QUERY = [[
query ZenMangaAboutServer {
  aboutServer {
    version
  }
}
]]

-- The cached `manga(id)` query does not hydrate a browse-only manga (author,
-- description and chapters stay empty), while `fetchChapters` is deprecated and
-- only fetches chapters. This mutation fetches details and chapters together.
local FETCH_MANGA_AND_CHAPTERS_MUTATION = [[
mutation ZenMangaFetchMangaAndChapters($id: Int!, $fetchManga: Boolean!, $fetchChapters: Boolean!) {
  fetchMangaAndChapters(input: { id: $id, fetchManga: $fetchManga, fetchChapters: $fetchChapters }) {
    manga {
      id
      title
      author
      artist
      description
      genre
      status
      thumbnailUrl
      sourceId
      realUrl
      inLibrary
      initialized
      unreadCount
      hasDuplicateChapters
      source {
        id
        name
        lang
      }
      chapters {
        totalCount
      }
    }
    chapters {
      id
      url
      name
      chapterNumber
      scanlator
      uploadDate
      sourceOrder
      pageCount
      isRead
      lastPageRead
      lastReadAt
      isBookmarked
      isDownloaded
    }
  }
}
]]

-- Fetching pages is also what makes Suwayomi resolve the chapter's page count;
-- `lastPageRead` is ignored by updateChapters until that has happened.
local FETCH_CHAPTER_PAGES_MUTATION = [[
mutation ZenMangaFetchChapterPages($chapterId: Int!) {
  fetchChapterPages(input: { chapterId: $chapterId }) {
    pages
    chapter {
      id
      pageCount
      isRead
      lastPageRead
      lastReadAt
    }
  }
}
]]

-- Batch mutation: marking every version of a grouped chapter read is one call.
-- Unknown ids are silently skipped by the server (no error), so the queue must
-- not assume every requested id was updated.
local UPDATE_CHAPTERS_MUTATION = [[
mutation ZenMangaUpdateChapters($ids: [Int!]!, $patch: UpdateChapterPatchInput!) {
  updateChapters(input: { ids: $ids, patch: $patch }) {
    chapters {
      id
      isRead
      lastPageRead
    }
  }
}
]]

local FETCH_SOURCE_MANGA_QUERY = [[
mutation ZenMangaFetchSourceManga($source: LongString!, $type: FetchSourceMangaType!, $page: Int!, $query: String, $filters: [FilterChangeInput!]) {
  fetchSourceManga(input: { source: $source, type: $type, page: $page, query: $query, filters: $filters }) {
    mangas {
      id
      title
      thumbnailUrl
      author
      artist
      status
      genre
      inLibrary
    }
    hasNextPage
  }
}
]]

-- Suwayomi nests filter groups (e.g. Atsumaru/Comick Tags -> letter -> leaves).
-- The `default` field has a different type on each union variant, so every
-- selection aliases it; otherwise GraphQL rejects the document as conflicting.
local SOURCE_FILTER_DEPTH = 3
local FILTER_LEAF_FRAGMENTS = {
    "HeaderFilter { name }",
    "SeparatorFilter { name }",
    "SelectFilter { name values selectDefault: default }",
    "TextFilter { name textDefault: default }",
    "CheckBoxFilter { name checkDefault: default }",
    "TriStateFilter { name triDefault: default }",
    "SortFilter { name values sortDefault: default { index ascending } }",
}

local function filter_selection_lines(indent, depth)
    local lines = { indent .. "__typename" }
    for _i, fragment in ipairs(FILTER_LEAF_FRAGMENTS) do
        lines[#lines + 1] = indent .. "... on " .. fragment
    end
    if depth < SOURCE_FILTER_DEPTH then
        lines[#lines + 1] = indent .. "... on GroupFilter {"
        lines[#lines + 1] = indent .. "  name"
        lines[#lines + 1] = indent .. "  filters {"
        for _i, line in ipairs(filter_selection_lines(indent .. "    ", depth + 1)) do
            lines[#lines + 1] = line
        end
        lines[#lines + 1] = indent .. "  }"
        lines[#lines + 1] = indent .. "}"
    else
        lines[#lines + 1] = indent .. "... on GroupFilter { name }"
    end
    return lines
end

local function build_source_filters_query()
    local lines = {
        "query ZenMangaSourceFilters($id: LongString!) {",
        "  source(id:$id) {",
        "    id",
        "    name",
        "    lang",
        "    filters {",
    }
    for _i, line in ipairs(filter_selection_lines("      ", 1)) do
        lines[#lines + 1] = line
    end
    lines[#lines + 1] = "    }"
    lines[#lines + 1] = "  }"
    lines[#lines + 1] = "}"
    return table.concat(lines, "\n")
end

local SOURCE_FILTERS_QUERY = build_source_filters_query()

function M.sources()
    return SOURCES_QUERY
end

function M.aboutServer()
    return ABOUT_SERVER_QUERY
end

function M.sourceFilters(source_id)
    return SOURCE_FILTERS_QUERY, { id = tostring(source_id or "") }
end

-- Suwayomi's id inputs are Int (unlike the LongString source id), so numeric
-- strings from the normalized models must be sent as numbers.
local function int_id(value)
    local number = tonumber(value)
    if number == nil or number ~= number then return value end
    return math.floor(number)
end

-- Both fetch flags are non-null on the server; pass false to skip one side.
function M.fetchMangaAndChapters(manga_id, opts)
    opts = type(opts) == "table" and opts or {}
    return FETCH_MANGA_AND_CHAPTERS_MUTATION, {
        id = int_id(manga_id),
        fetchManga = opts.fetch_manga ~= false,
        fetchChapters = opts.fetch_chapters ~= false,
    }
end

function M.updateChapters(chapter_ids, patch)
    local ids = {}
    if type(chapter_ids) == "table" then
        for index, value in ipairs(chapter_ids) do
            ids[index] = int_id(value)
        end
    end
    local clean = {}
    if type(patch) == "table" then
        if patch.isRead ~= nil then clean.isRead = patch.isRead == true end
        if patch.lastPageRead ~= nil then
            clean.lastPageRead = math.max(0, math.floor(tonumber(patch.lastPageRead) or 0))
        end
        if patch.isBookmarked ~= nil then clean.isBookmarked = patch.isBookmarked == true end
    end
    return UPDATE_CHAPTERS_MUTATION, { ids = ids, patch = clean }
end

function M.fetchChapterPages(chapter_id)
    return FETCH_CHAPTER_PAGES_MUTATION, { chapterId = int_id(chapter_id) }
end

function M.fetchSourceManga(source_id, manga_type, page, query, filters)
    local variables = {
        source = tostring(source_id or ""),
        type = manga_type or "POPULAR",
        page = math.floor(tonumber(page) or 1),
    }
    if query ~= nil then
        variables.query = query
    end
    -- An empty Lua table encodes as a JSON object by default; omit an empty
    -- filter list instead of sending an invalid [FilterChangeInput!] value.
    local has_filters = filters ~= nil
        and not (type(filters) == "table" and next(filters) == nil)
    if has_filters then
        variables.filters = filters
    end
    return FETCH_SOURCE_MANGA_QUERY, variables
end

return M
