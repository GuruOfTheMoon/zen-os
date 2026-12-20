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
