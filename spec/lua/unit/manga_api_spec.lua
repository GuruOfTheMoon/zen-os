local JSON = require("json")
local lfs = require("libs/libkoreader-lfs")

local function json_response(data, status, headers)
    return {
        status = status or 200,
        headers = headers or {},
        body = type(data) == "string" and data or JSON.encode(data),
    }
end

local function read_fixture(name)
    local path = ZenSpec.root .. "/spec/fixtures/suwayomi/" .. name
    local file = assert(io.open(path, "rb"))
    local content = file:read("*a")
    file:close()
    return assert(JSON.decode(content))
end

local function count_plain(haystack, needle)
    local count, start = 0, 1
    while true do
        local first = haystack:find(needle, start, true)
        if not first then return count end
        count = count + 1
        start = first + #needle
    end
end

local function remove_tree(path)
    local mode = lfs.attributes(path, "mode")
    if mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                remove_tree(path .. "/" .. name)
            end
        end
        lfs.rmdir(path)
    elseif mode then
        os.remove(path)
    end
end

local function make_temp_dir()
    local path = os.tmpname()
    os.remove(path)
    assert.is_true(lfs.mkdir(path))
    return path
end

describe("Manga API layer", function()
    local Client
    local queries
    local models
    local temp_root
    local saved_password_module
    local saved_http_module

    before_each(function()
        for _i, name in ipairs({
            "modules/manga/api/client",
            "modules/manga/api/queries",
            "modules/manga/api/models",
        }) do
            ZenSpec.unload(name)
        end
        Client = require("modules/manga/api/client")
        queries = require("modules/manga/api/queries")
        models = require("modules/manga/api/models")
    end)

    after_each(function()
        if temp_root then
            remove_tree(temp_root)
            temp_root = nil
        end
        if saved_password_module then
            package.loaded["config/manga_password"] = saved_password_module.value
            saved_password_module = nil
        end
        if saved_http_module then
            package.loaded["modules/filebrowser/metadata/http"] = saved_http_module.value
            ZenSpec.unload("modules/manga/api/client")
            saved_http_module = nil
        end
    end)

    describe("query documents", function()
        it("requests sources with the fields the model reads", function()
            local query = queries.sources()
            assert.is_string(query)
            assert.is_nil(query:find("$", 1, true))
            assert.is_truthy(query:find("sources", 1, true))
            assert.is_truthy(query:find("nodes", 1, true))
            for _i, field in ipairs({
                "id", "name", "lang", "displayName", "iconUrl",
                "supportsLatest", "isConfigurable", "isNsfw",
            }) do
                assert.is_truthy(query:find(field, 1, true), field)
            end
        end)

        it("requests the server version", function()
            local query = queries.aboutServer()
            assert.is_string(query)
            assert.is_truthy(query:find("aboutServer", 1, true))
            assert.is_truthy(query:find("version", 1, true))
            assert.is_nil(query:find("$", 1, true))
        end)

        it("builds fetchSourceManga variables with defaults", function()
            local query, variables = queries.fetchSourceManga("6084907896154116083")
            assert.are.same({
                source = "6084907896154116083",
                type = "POPULAR",
                page = 1,
            }, variables)
            assert.is_nil(variables.query)
            assert.is_nil(variables.filters)
            assert.is_truthy(query:find("mutation", 1, true))
            assert.is_truthy(query:find("$source: LongString!", 1, true))
            assert.is_truthy(query:find("$type: FetchSourceMangaType!", 1, true))
            assert.is_truthy(query:find("$page: Int!", 1, true))
            assert.is_truthy(query:find("$query: String", 1, true))
            assert.is_truthy(query:find("$filters: [FilterChangeInput!]", 1, true))
            assert.is_truthy(query:find(
                "fetchSourceManga(input: { source: $source, type: $type, page: $page, query: $query, filters: $filters })",
                1, true))
            for _i, field in ipairs({
                "id", "title", "thumbnailUrl", "author", "artist",
                "status", "genre", "inLibrary", "hasNextPage",
            }) do
                assert.is_truthy(query:find(field, 1, true), field)
            end
            assert.is_nil(query:find("6084907896154116083", 1, true))
        end)

        it("passes an explicit type and page through variables", function()
            local query, variables = queries.fetchSourceManga(190, "LATEST", 4)
            assert.are.same({ source = "190", type = "LATEST", page = 4 }, variables)
            assert.is_nil(query:find("LATEST", 1, true))
            assert.is_nil(query:find("190", 1, true))

            local default_query, default_variables = queries.fetchSourceManga("s", nil, "3")
            assert.are.same({ source = "s", type = "POPULAR", page = 3 },
                default_variables)
            assert.is_truthy(default_query:find("FetchSourceMangaType!", 1, true))
        end)

        it("passes search query and filter changes only when supplied", function()
            local filters = {
                { position = 0, triState = "INCLUDE" },
                { position = 3, groupChange = { position = 1, checkBoxState = true } },
                { position = 5, sortState = { index = 2, ascending = false } },
            }
            local query, variables = queries.fetchSourceManga(
                "6084907896154116083", "SEARCH", 2, "one piece", filters)
            assert.are.same({
                source = "6084907896154116083",
                type = "SEARCH",
                page = 2,
                query = "one piece",
                filters = filters,
            }, variables)
            assert.is_nil(query:find("one piece", 1, true))
            assert.is_nil(query:find("6084907896154116083", 1, true))
            assert.is_truthy(query:find("query: $query, filters: $filters", 1, true))

            local _query_only, query_only = queries.fetchSourceManga("s", "SEARCH", 1, "")
            assert.are.same({ source = "s", type = "SEARCH", page = 1, query = "" },
                query_only)
            assert.is_nil(query_only.filters)

            local _filters_only, filters_only = queries.fetchSourceManga(
                "s", "SEARCH", 1, nil, filters)
            assert.are.same({
                source = "s",
                type = "SEARCH",
                page = 1,
                filters = filters,
            }, filters_only)
            assert.is_nil(filters_only.query)

            local _empty, empty_filters = queries.fetchSourceManga("s", "SEARCH", 1, "q", {})
            assert.are.same({ source = "s", type = "SEARCH", page = 1, query = "q" },
                empty_filters)
            assert.is_nil(empty_filters.filters)
        end)

        it("builds the source filters query with aliased defaults and nested groups", function()
            local query, variables = queries.sourceFilters(190)
            assert.are.same({ id = "190" }, variables)
            assert.is_string(query)
            assert.is_truthy(query:find("query ZenMangaSourceFilters($id: LongString!)",
                1, true))
            assert.is_truthy(query:find("source(id:$id)", 1, true))
            for _i, field in ipairs({
                "id", "name", "lang", "filters", "__typename", "values", "index", "ascending",
            }) do
                assert.is_truthy(query:find(field, 1, true), field)
            end
            for _i, typename in ipairs({
                "HeaderFilter", "SeparatorFilter", "SelectFilter", "TextFilter",
                "CheckBoxFilter", "TriStateFilter", "SortFilter", "GroupFilter",
            }) do
                assert.is_truthy(query:find("... on " .. typename, 1, true), typename)
            end
            local aliases = {
                "selectDefault: default",
                "textDefault: default",
                "checkDefault: default",
                "triDefault: default",
                "sortDefault: default { index ascending }",
            }
            local without_aliases = query
            for _i, alias in ipairs(aliases) do
                assert.are.equal(3, count_plain(query, alias), alias)
                without_aliases = without_aliases:gsub(alias, "")
            end
            -- Three filter selections: top level, group children, nested group children.
            assert.are.equal(3, count_plain(query, "... on GroupFilter"), "GroupFilter depth")
            assert.are.equal(3, count_plain(query, "filters {"), "filters depth")
            assert.is_nil(without_aliases:find("default", 1, true))

            local _nil_query, nil_variables = queries.sourceFilters(nil)
            assert.are.same({ id = "" }, nil_variables)
        end)

        it("requests details and chapters in one fetchMangaAndChapters mutation", function()
            local query, variables = queries.fetchMangaAndChapters(482)
            assert.are.same({ id = 482, fetchManga = true, fetchChapters = true }, variables)
            assert.is_truthy(query:find("fetchMangaAndChapters", 1, true))
            assert.is_truthy(query:find("$id: Int!", 1, true))
            assert.is_truthy(query:find("$fetchManga: Boolean!", 1, true))
            assert.is_truthy(query:find("$fetchChapters: Boolean!", 1, true))
            for _i, field in ipairs({
                "initialized", "unreadCount", "hasDuplicateChapters", "totalCount",
                "chapterNumber", "scanlator", "uploadDate", "sourceOrder", "pageCount",
                "isRead", "lastPageRead", "lastReadAt", "isBookmarked", "isDownloaded",
            }) do
                assert.is_truthy(query:find(field, 1, true), field)
            end
            assert.is_truthy(query:find("chapters {", 1, true))

            local _query, only_chapters = queries.fetchMangaAndChapters("9", {
                fetch_manga = false,
            })
            assert.are.same({ id = 9, fetchManga = false, fetchChapters = true }, only_chapters)
        end)

        it("builds fetchChapterPages with a numeric chapter id", function()
            local query, variables = queries.fetchChapterPages("5004")
            assert.are.same({ chapterId = 5004 }, variables)
            assert.is_truthy(query:find("fetchChapterPages(input: { chapterId: $chapterId })",
                1, true))
            assert.is_truthy(query:find("$chapterId: Int!", 1, true))
            for _i, field in ipairs({
                "pages", "pageCount", "isRead", "lastPageRead", "lastReadAt",
            }) do
                assert.is_truthy(query:find(field, 1, true), field)
            end
        end)

        it("builds updateChapters variables with numeric ids and a whitelisted patch", function()
            local query, variables = queries.updateChapters(
                { "1", 2, "3" }, { isRead = true, lastPageRead = "5", bogus = true })
            assert.are.same({ 1, 2, 3 }, variables.ids)
            assert.are.same({ isRead = true, lastPageRead = 5 }, variables.patch)
            assert.is_truthy(query:find("updateChapters(input: { ids: $ids, patch: $patch })",
                1, true))
            assert.is_truthy(query:find("$ids: [Int!]!", 1, true))
            assert.is_truthy(query:find("$patch: UpdateChapterPatchInput!", 1, true))

            local _unread, unread = queries.updateChapters({ 7 }, {
                isRead = false, lastPageRead = -3,
            })
            assert.are.same({ isRead = false, lastPageRead = 0 }, unread.patch)

            local _empty, empty = queries.updateChapters({}, {})
            assert.are.same({}, empty.ids)
            assert.are.same({}, empty.patch)
        end)
    end)

    describe("models", function()
        it("maps the sources fixture", function()
            local list = models.sources_from_response(read_fixture("sources.json"))
            assert.are.equal(3, #list)
            assert.are.same({
                id = "6084907896154116083",
                name = "MangaFire",
                lang = "en",
                display_name = "MangaFire (EN)",
                icon_url = "/api/v1/source/6084907896154116083/icon",
                supports_latest = true,
                is_configurable = false,
                is_nsfw = true,
            }, list[1])
            assert.are.equal("2327480808438768017", list[2].id)
            assert.are.equal("Atsumaru", list[2].display_name)
            assert.are.equal("comick", list[3].id)
            assert.are.equal("all", list[3].lang)
            assert.are.equal("", list[3].icon_url)
            assert.is_false(list[3].supports_latest)
            assert.is_true(list[3].is_configurable)
            assert.is_false(list[3].is_nsfw)
        end)

        it("maps the browse fixture", function()
            local page = models.browse_from_response(read_fixture("browse_page1.json"))
            assert.is_true(page.has_next_page)
            assert.are.equal(3, #page.mangas)
            assert.are.same({
                id = "1",
                title = "One Piece",
                thumbnail_url = "/api/v1/manga/1/thumbnail",
                author = "Eiichiro Oda",
                artist = "Eiichiro Oda",
                status = "ONGOING",
                genres = { "Action", "Adventure", "Comedy" },
                in_library = false,
            }, page.mangas[1])
            assert.are.equal("2", page.mangas[2].id)
            assert.are.equal("", page.mangas[2].artist)
            assert.are.same({ "Action", "Dark Fantasy" }, page.mangas[2].genres)
            assert.is_true(page.mangas[2].in_library)
            assert.are.equal("3", page.mangas[3].id)
            assert.are.equal("The Beginning After the End", page.mangas[3].title)
            assert.is_false(page.mangas[3].in_library)
        end)

        it("normalizes missing values safely", function()
            assert.are.same({
                id = "42",
                name = "",
                lang = "",
                display_name = "",
                icon_url = "",
                supports_latest = false,
                is_configurable = false,
                is_nsfw = false,
            }, models.normalize_source({ id = 42 }))

            assert.are.same({
                id = "7",
                title = "",
                thumbnail_url = "",
                author = "",
                artist = "",
                status = "",
                genres = {},
                in_library = false,
            }, models.normalize_manga({ id = 7 }))

            local manga = models.normalize_manga({
                id = "x",
                title = "  Spaced Title  ",
                genre = "Action, Adventure",
                inLibrary = true,
            })
            assert.are.equal("Spaced Title", manga.title)
            assert.are.same({ "Action", "Adventure" }, manga.genres)
            assert.is_true(manga.in_library)

            local deduped = models.normalize_manga({
                id = "y",
                genre = { "Action", "Action", "", "Adventure" },
            })
            assert.are.same({ "Action", "Adventure" }, deduped.genres)
        end)

        it("skips malformed entries and responses", function()
            assert.is_nil(models.normalize_source(nil))
            assert.is_nil(models.normalize_source("bad"))
            assert.is_nil(models.normalize_source({}))
            assert.is_nil(models.normalize_source({ name = "No id" }))
            assert.is_nil(models.normalize_source({ id = "" }))
            assert.is_nil(models.normalize_manga(nil))
            assert.is_nil(models.normalize_manga({ title = "No id" }))
            assert.is_nil(models.normalize_manga({ id = {} }))

            local list = models.sources_from_response({
                sources = {
                    nodes = {
                        "bad",
                        { name = "No id" },
                        { id = false, name = "Bad id" },
                        { id = 9, name = "Good" },
                    },
                },
            })
            assert.are.equal(1, #list)
            assert.are.equal("9", list[1].id)

            local direct = models.sources_from_response({
                sources = { { id = "a", name = "A" }, { id = "b", name = "B" } },
            })
            assert.are.equal(2, #direct)

            local page = models.browse_from_response({
                fetchSourceManga = {
                    mangas = {
                        "bad",
                        { title = "No id" },
                        { id = 5, title = "Good" },
                    },
                    hasNextPage = false,
                },
            })
            assert.are.equal(1, #page.mangas)
            assert.are.equal("5", page.mangas[1].id)
            assert.is_false(page.has_next_page)

            assert.are.same({}, models.sources_from_response(nil))
            assert.are.same({}, models.sources_from_response({}))
            assert.are.same({}, models.sources_from_response({ sources = "bad" }))
            assert.are.same({ mangas = {}, has_next_page = false },
                models.browse_from_response(nil))
            assert.are.same({ mangas = {}, has_next_page = false },
                models.browse_from_response({ fetchSourceManga = "bad" }))
        end)

        it("maps the source filters fixture", function()
            local defs = assert(models.filters_from_response(
                read_fixture("source_filters.json")))
            assert.are.equal(11, #defs)
            assert.are.same({ kind = "header", name = "Browse filters" }, defs[1])
            assert.are.same({
                kind = "select",
                name = "Status",
                values = { "", "Ongoing", "Completed", "Hiatus" },
                default = 2,
            }, defs[2])
            assert.are.same({
                kind = "text",
                name = "Author / Artist",
                default = "One Piece",
            }, defs[3])
            assert.are.same({ kind = "checkbox", name = "Safe", default = true }, defs[4])
            assert.are.same({ kind = "tristate", name = "Action", default = "INCLUDE" },
                defs[5])
            assert.are.same({ kind = "tristate", name = "Hentai", default = "EXCLUDE" },
                defs[6])
            assert.are.same({ kind = "tristate", name = "Drama", default = "IGNORE" },
                defs[7])
            assert.are.same({
                kind = "sort",
                name = "Sort by",
                values = { "Latest update", "Best match", "Title" },
                default = { index = 1, ascending = false },
            }, defs[8])
            assert.are.same({ kind = "separator", name = "" }, defs[9])

            assert.are.equal("group", defs[10].kind)
            assert.are.equal("Genres", defs[10].name)
            assert.are.equal(3, #defs[10].children)
            assert.are.same({
                kind = "tristate",
                name = "Adventure",
                default = "INCLUDE",
            }, defs[10].children[1])
            local themes = defs[10].children[2]
            assert.are.equal("group", themes.kind)
            assert.are.equal("Themes", themes.name)
            assert.are.same({
                { kind = "checkbox", name = "Magic", default = false },
                { kind = "tristate", name = "Isekai", default = "IGNORE" },
            }, themes.children)
            assert.are.same({
                kind = "select",
                name = "Match mode",
                values = { "AND", "OR" },
                default = 1,
            }, defs[10].children[3])

            assert.are.equal("group", defs[11].kind)
            assert.are.equal("Tags", defs[11].name)
            local letter = defs[11].children[1]
            assert.are.equal("group", letter.kind)
            assert.are.equal("0-9", letter.name)
            assert.are.same({
                { kind = "tristate", name = "1-Koma", default = "IGNORE" },
            }, letter.children)
        end)

        it("accepts raw default fields and value fallbacks", function()
            local defs = assert(models.filters_from_response({
                source = {
                    filters = {
                        { __typename = "SelectFilter", name = "Select",
                            values = { "A", "B" }, default = 9 },
                        { __typename = "SelectFilter", name = "Negative",
                            values = { "A", "B" }, default = -5 },
                        { __typename = "SelectFilter", name = "Missing",
                            values = { "A", "B" } },
                        { __typename = "TextFilter", name = "Text", default = "hello" },
                        { __typename = "TextFilter", name = "Bad text", default = 42 },
                        { __typename = "CheckBoxFilter", name = "Check", default = true },
                        { __typename = "CheckBoxFilter", name = "Alias wins",
                            checkDefault = false, default = true },
                        { __typename = "CheckBoxFilter", name = "Bad check",
                            default = "yes" },
                        { __typename = "TriStateFilter", name = "Tri", default = "exclude" },
                        { __typename = "TriStateFilter", name = "Bad tri",
                            triDefault = "MAYBE" },
                        { __typename = "SortFilter", name = "Sort",
                            values = { "A", "B" }, default = { index = 7, ascending = true } },
                        { __typename = "SortFilter", name = "Sort missing default",
                            values = { "A", "B" } },
                        { __typename = "SortFilter", name = "Sort bad default",
                            values = { "A", "B" }, sortDefault = { ascending = true } },
                        { __typename = "HeaderFilter" },
                        { __typename = "SeparatorFilter", name = "" },
                    },
                },
            }))
            assert.are.equal(15, #defs)
            assert.are.same({
                kind = "select",
                name = "Select",
                values = { "A", "B" },
                default = 1,
            }, defs[1])
            assert.are.equal(0, defs[2].default)
            assert.are.equal(0, defs[3].default)
            assert.are.same({ kind = "text", name = "Text", default = "hello" }, defs[4])
            assert.are.equal("", defs[5].default)
            assert.are.same({ kind = "checkbox", name = "Check", default = true }, defs[6])
            assert.are.same({ kind = "checkbox", name = "Alias wins", default = false },
                defs[7])
            assert.is_false(defs[8].default)
            assert.are.same({ kind = "tristate", name = "Tri", default = "EXCLUDE" },
                defs[9])
            assert.are.equal("IGNORE", defs[10].default)
            assert.are.same({
                kind = "sort",
                name = "Sort",
                values = { "A", "B" },
                default = { index = 1, ascending = true },
            }, defs[11])
            assert.are.equal("sort", defs[12].kind)
            assert.is_nil(defs[12].default)
            assert.are.equal("sort", defs[13].kind)
            assert.is_nil(defs[13].default)
            assert.are.same({ kind = "header", name = "" }, defs[14])
            assert.are.same({ kind = "separator", name = "" }, defs[15])
        end)

        it("preserves positions for unsupported and malformed filter entries", function()
            local defs = assert(models.filters_from_response({
                source = {
                    filters = {
                        "not a filter",
                        { __typename = "FutureFilter", name = "Future" },
                        { __typename = "SelectFilter", name = "Bad values",
                            values = "bad" },
                        { __typename = "SelectFilter", name = "After bad",
                            values = { "A", "B" }, selectDefault = 1 },
                        { __typename = "SortFilter", name = "Bad sort", values = {} },
                        { __typename = "GroupFilter", name = "Bad group",
                            filters = "bad" },
                        { __typename = "GroupFilter", name = "Group", filters = {
                            { __typename = "UnknownFilter", name = "Unknown" },
                            { __typename = "CheckBoxFilter", name = "Kept",
                                checkDefault = true },
                        } },
                        { __typename = "HeaderFilter", name = "After group" },
                    },
                },
            }))
            assert.are.equal(8, #defs)
            assert.are.same({ kind = "unsupported", name = "" }, defs[1])
            assert.are.same({ kind = "unsupported", name = "Future" }, defs[2])
            assert.are.same({ kind = "unsupported", name = "Bad values" }, defs[3])
            -- The malformed entry before this select must not shift its position.
            assert.are.same({
                kind = "select",
                name = "After bad",
                values = { "A", "B" },
                default = 1,
            }, defs[4])
            assert.are.same({ kind = "unsupported", name = "Bad sort" }, defs[5])
            assert.are.same({ kind = "unsupported", name = "Bad group" }, defs[6])
            assert.are.same({
                kind = "group",
                name = "Group",
                children = {
                    { kind = "unsupported", name = "Unknown" },
                    { kind = "checkbox", name = "Kept", default = true },
                },
            }, defs[7])
            assert.are.same({ kind = "header", name = "After group" }, defs[8])
        end)

        it("returns nil for filter responses without a source", function()
            assert.is_nil(models.filters_from_response(nil))
            assert.is_nil(models.filters_from_response("bad"))
            assert.is_nil(models.filters_from_response({}))
            assert.is_nil(models.filters_from_response({ source = "bad" }))
            assert.is_nil(models.filters_from_response({ source = false }))
            assert.are.same({}, models.filters_from_response({ source = {} }))
            assert.are.same({}, models.filters_from_response(
                { source = { filters = "bad" } }))
            assert.are.same({}, models.filters_from_response(
                { source = { filters = {} } }))
        end)

        it("maps the series detail fixtures", function()
            local mf = models.manga_from_response(read_fixture("manga_detail_mangafire.json"))
            assert.are.equal("482", mf.id)
            assert.are.equal("Chainsaw Man", mf.title)
            assert.are.equal("FUJIMOTO Tatsuki", mf.author)
            assert.are.equal("Fujimoto Tatsuki", mf.artist)
            assert.are.equal("COMPLETED", mf.status)
            assert.are.equal("6084907896154116083", mf.source_id)
            assert.are.equal("/api/v1/manga/482/thumbnail", mf.thumbnail_url)
            assert.are.equal("https://mangafire.to/title/0w5k-chainsaw-mann", mf.real_url)
            assert.is_true(mf.initialized)
            assert.are.equal(463, mf.chapters_total)
            assert.are.equal(463, mf.unread_count)
            assert.is_true(mf.has_duplicate_chapters)
            assert.is_false(mf.in_library)
            assert.are.equal(16, #mf.genres)
            assert.are.same({
                id = "6084907896154116083",
                name = "MangaFire",
                lang = "en",
                display_name = "",
                icon_url = "",
                supports_latest = false,
                is_configurable = false,
                is_nsfw = false,
            }, mf.source)

            local atsu = models.manga_from_response(read_fixture("manga_detail_atsumaru.json"))
            assert.are.equal("The Stellar Swordmaster", atsu.title)
            assert.are.equal(75, #atsu.genres)
            assert.are.equal(1367, atsu.chapters_total)
            assert.are.equal("Atsumaru", atsu.source.name)

            local uninitialized = models.manga_from_response(
                read_fixture("manga_detail_uninitialized.json"))
            assert.is_false(uninitialized.initialized)
            assert.are.equal("UNKNOWN", uninitialized.status)
            assert.are.equal("", uninitialized.author)
            assert.are.equal("", uninitialized.artist)
            assert.are.equal("", uninitialized.description)
            assert.are.equal("", uninitialized.real_url)
            assert.are.same({}, uninitialized.genres)
            assert.are.equal(0, uninitialized.chapters_total)
        end)

        it("parses the combined fetchMangaAndChapters response", function()
            local fixture = read_fixture("manga_refresh_comick.json")
            local detail, chapters = models.detail_from_response(fixture)
            assert.are.same(fixture.fetchMangaAndChapters.manga.title, detail.title)
            assert.are.equal("225", detail.id)
            assert.are.equal("", detail.author)
            assert.are.equal("", detail.artist)
            assert.are.equal(8, detail.chapters_total)
            assert.are.equal(8, #chapters)
            assert.are.equal("4823", chapters[1].id)
            assert.are.equal("Ch. 1", chapters[1].name)
            assert.are.equal(1, chapters[1].chapter_number)
            assert.are.equal("Mangakakalot", chapters[1].scanlator)
            assert.are.equal(1797165282000, chapters[1].upload_date)
            assert.are.equal(1, chapters[1].source_order)
            assert.is_nil(chapters[1].page_count)
            assert.is_false(chapters[1].is_read)

            assert.is_nil(models.detail_from_response(nil))
            assert.is_nil(models.detail_from_response({}))
            assert.is_nil(models.detail_from_response(
                { fetchMangaAndChapters = { manga = {}, chapters = {} } }))
            assert.is_nil(models.detail_from_response(
                { fetchMangaAndChapters = { manga = { id = 1 }, chapters = nil } }))
            assert.is_nil(models.chapters_from_response(
                { fetchMangaAndChapters = { manga = { id = 1 }, chapters = "bad" } }))
            assert.is_nil(models.manga_from_response(
                { fetchMangaAndChapters = { manga = false, chapters = {} } }))
        end)

        it("normalizes chapter lists and tolerates odd values", function()
            local chapters = models.chapters_from_response(
                read_fixture("chapters_sample_atsumaru.json"))
            assert.are.equal(9, #chapters)
            assert.are.equal("1", chapters[1].id)
            assert.are.equal("Episode 1", chapters[1].name)
            assert.are.equal(1, chapters[1].chapter_number)
            assert.are.equal("Webtoon", chapters[1].scanlator)
            assert.are.equal(1706918400000, chapters[1].upload_date)
            assert.are.equal(1, chapters[1].source_order)
            assert.are.equal(242, chapters[1].page_count)
            assert.is_false(chapters[1].is_read)
            assert.are.equal(0, chapters[1].last_page_read)
            assert.is_nil(chapters[3].page_count)

            assert.are.same({}, models.chapters_from_response({ fetchChapters = { chapters = {} } }))
            assert.is_nil(models.chapters_from_response({ fetchChapters = {} }))
            assert.is_nil(models.normalize_chapter(nil))
            assert.is_nil(models.normalize_chapter({ name = "No id" }))
            local minimal = models.normalize_chapter({
                id = 5,
                chapterNumber = "1.5",
                uploadDate = "not-a-date",
                lastPageRead = -2,
                pageCount = 0,
            })
            assert.are.equal("5", minimal.id)
            assert.are.equal(1.5, minimal.chapter_number)
            assert.is_nil(minimal.upload_date)
            assert.are.equal(0, minimal.last_page_read)
            assert.is_nil(minimal.page_count)
            assert.is_false(minimal.is_read)
            assert.is_false(minimal.is_downloaded)
            assert.are.equal(0, minimal.last_read_at)
            local with_progress = models.normalize_chapter({
                id = 6, lastReadAt = "1700000000", pageCount = 12,
                isRead = true, lastPageRead = 11,
            })
            assert.are.equal(1700000000, with_progress.last_read_at)
            assert.is_true(with_progress.is_read)
            assert.are.equal(11, with_progress.last_page_read)
            assert.are.equal(12, with_progress.page_count)
        end)

        it("parses fetchChapterPages payloads", function()
            local payload = models.chapter_pages_from_response(
                read_fixture("chapter_pages.json"))
            assert.are.same({
                "/api/v1/manga/44/chapter/1/page/0",
                "/api/v1/manga/44/chapter/1/page/1",
                "/api/v1/manga/44/chapter/1/page/2",
            }, payload.pages)
            assert.are.equal(3, payload.page_count)
            assert.are.equal("5004", payload.chapter.id)
            assert.are.equal(3, payload.chapter.page_count)
            assert.are.equal(1, payload.chapter.last_page_read)
            assert.are.equal(1797780949, payload.chapter.last_read_at)
            assert.is_false(payload.chapter.is_read)

            local empty = models.chapter_pages_from_response({
                fetchChapterPages = { pages = {}, chapter = { id = 7, pageCount = 0 } },
            })
            assert.are.same({}, empty.pages)
            assert.are.equal(0, empty.page_count)

            local trimmed = models.chapter_pages_from_response({
                fetchChapterPages = {
                    pages = { " /a/0 ", "/a/1" },
                    chapter = { id = 8, pageCount = 2 },
                },
            })
            assert.are.same({ "/a/0", "/a/1" }, trimmed.pages)
            assert.are.equal(2, trimmed.page_count)
            -- A bad entry must fail the payload, not move later pages up.
            assert.is_nil(models.chapter_pages_from_response({
                fetchChapterPages = {
                    pages = { "/a/0", "", "/a/2" },
                    chapter = { id = 8, pageCount = 3 },
                },
            }))
            assert.is_nil(models.chapter_pages_from_response({
                fetchChapterPages = {
                    pages = { "/a/0", false, "/a/2" },
                    chapter = { id = 8, pageCount = 3 },
                },
            }))

            assert.is_nil(models.chapter_pages_from_response(nil))
            assert.is_nil(models.chapter_pages_from_response({}))
            assert.is_nil(models.chapter_pages_from_response(
                { fetchChapterPages = { chapter = { id = 1 } } }))
        end)
    end)

    describe("client base URL", function()
        it("normalizes valid origins", function()
            local cases = {
                { "https://suwayomi.example.com/", "https://suwayomi.example.com",
                    "https", "suwayomi.example.com", nil },
                { "http://192.168.1.10:4567/", "http://192.168.1.10:4567",
                    "http", "192.168.1.10", 4567 },
                { "  http://localhost:4567///  ", "http://localhost:4567",
                    "http", "localhost", 4567 },
                { "HTTPS://Suwayomi.Example.COM/", "https://suwayomi.example.com",
                    "https", "suwayomi.example.com", nil },
                { "https://host:8443", "https://host:8443", "https", "host", 8443 },
            }
            for _i, case in ipairs(cases) do
                local client = Client.new({ base_url = case[1] })
                assert.are.equal(case[2], client.base_url)
                assert.are.equal(case[3], client.scheme)
                assert.are.equal(case[4], client.host)
                if case[5] == nil then
                    assert.is_nil(client.port)
                else
                    assert.are.equal(case[5], client.port)
                end
            end
        end)

        it("rejects paths, queries and malformed URLs", function()
            local calls = 0
            local transport = function()
                calls = calls + 1
                return json_response({ data = { ok = true } })
            end
            assert.is_nil(Client.new({ base_url = nil }).base_url)
            assert.is_nil(Client.new({}).base_url)
            local invalid = {
                "",
                "   ",
                "suwayomi.example.com",
                "ftp://host",
                "https://",
                "https:///api",
                "https://host/api",
                "https://host/?x=1",
                "https://host?x=1",
                "https://host#frag",
                "https://user:pass@host",
                "https://host:",
                "https://host:abc",
                "https://host:0",
                "https://host:99999",
                "https://ho st",
                "https://host:4567:8",
                "http://host/path/",
                "//host",
            }
            for _i, value in ipairs(invalid) do
                local client = Client.new({ base_url = value }, { transport = transport })
                assert.is_nil(client.base_url, value)
                local data, err = client:graphql("query { x }")
                assert.is_nil(data, value)
                assert.are.equal("invalid_url", err.kind, value)
                local saved, download_err = client:download("/api/v1/x", "/tmp/unused")
                assert.is_nil(saved, value)
                assert.are.equal("invalid_url", download_err.kind, value)
            end
            assert.are.equal(0, calls)
        end)
    end)

    describe("client graphql", function()
        it("posts JSON with User-Agent and returns GraphQL data", function()
            local requests = {}
            local transport = function(request)
                requests[#requests + 1] = request
                return json_response({
                    data = { aboutServer = { version = "2.4.2373" } },
                })
            end
            local client = Client.new({
                base_url = "https://suwayomi.example.com/",
                auth_mode = "none",
                username = "",
            }, { transport = transport })
            local query = queries.aboutServer()
            local data, err = client:graphql(query)
            assert.is_nil(err)
            assert.are.same({ aboutServer = { version = "2.4.2373" } }, data)
            assert.are.equal(1, #requests)
            local request = requests[1]
            assert.are.equal("POST", request.method)
            assert.are.equal("https://suwayomi.example.com/api/graphql", request.url)
            assert.are.equal("https", request.scheme)
            assert.are.equal("suwayomi.example.com", request.host)
            assert.is_nil(request.port)
            assert.are.equal("ZenOS/0.1 (KOReader)", request.headers["User-Agent"])
            assert.are.equal("application/json", request.headers["Accept"])
            assert.are.equal("application/json", request.headers["Content-Type"])
            assert.are.equal(tostring(#request.body), request.headers["Content-Length"])
            assert.is_nil(request.headers["Authorization"])
            assert.are.equal(2 * 1024 * 1024, request.max_bytes)
            assert.is_truthy(request.body:find('"variables":{}', 1, true))
            local payload = JSON.decode(request.body)
            assert.are.equal(query, payload.query)
            assert.are.same({}, payload.variables)
        end)

        it("sends variables and Basic auth credentials", function()
            local password_calls = 0
            local requests = {}
            local transport = function(request)
                requests[#requests + 1] = request
                return json_response({
                    data = { fetchSourceManga = { mangas = {}, hasNextPage = false } },
                })
            end
            local client = Client.new({
                base_url = "http://192.168.1.10:4567/",
                auth_mode = "basic_auth",
                username = "zenos",
            }, {
                transport = transport,
                password_getter = function()
                    password_calls = password_calls + 1
                    return "secret"
                end,
            })
            local query, variables = queries.fetchSourceManga(
                "6084907896154116083", "LATEST", 2)
            local data, err = client:graphql(query, variables)
            assert.is_nil(err)
            assert.are.same({ fetchSourceManga = { mangas = {}, hasNextPage = false } }, data)
            assert.are.equal(1, password_calls)
            assert.are.equal(1, #requests)
            local request = requests[1]
            assert.are.equal("http://192.168.1.10:4567/api/graphql", request.url)
            assert.are.equal("http", request.scheme)
            assert.are.equal("192.168.1.10", request.host)
            assert.are.equal(4567, request.port)
            assert.are.equal("Basic emVub3M6c2VjcmV0", request.headers["Authorization"])
            assert.are.same(variables, JSON.decode(request.body).variables)
        end)

        it("reads config/manga_password lazily only for basic auth", function()
            local saved = package.loaded["config/manga_password"]
            saved_password_module = { value = saved }
            local password_calls = 0
            package.loaded["config/manga_password"] = {
                get = function()
                    password_calls = password_calls + 1
                    return "secret"
                end,
            }
            local responses = {
                json_response({ data = { ok = true } }),
                json_response({ data = { ok = true } }),
            }
            local requests = {}
            local transport = function(request)
                requests[#requests + 1] = request
                return responses[#requests]
            end
            local none = Client.new({
                base_url = "https://host",
                auth_mode = "none",
            }, { transport = transport })
            assert.are.same({ ok = true }, assert(none:graphql("query { ok }")))
            assert.are.equal(0, password_calls)
            assert.is_nil(requests[1].headers["Authorization"])

            local basic = Client.new({
                base_url = "https://host",
                auth_mode = "basic_auth",
                username = "zenos",
            }, { transport = transport })
            assert.are.same({ ok = true }, assert(basic:graphql("query { ok }")))
            assert.are.equal(1, password_calls)
            assert.are.equal("Basic emVub3M6c2VjcmV0",
                requests[2].headers["Authorization"])
        end)

        it("returns the first GraphQL error message", function()
            local transport = function()
                return json_response({
                    data = { aboutServer = { version = "2.4.2373" } },
                    errors = {
                        { message = "first error" },
                        { message = "second error" },
                    },
                })
            end
            local client = Client.new({ base_url = "https://host" },
                { transport = transport })
            local data, err = client:graphql(queries.aboutServer())
            assert.is_nil(data)
            assert.are.same({ kind = "graphql", message = "first error" }, err)
        end)

        it("sanitizes GraphQL error messages from Java stack traces", function()
            local cases = {
                {
                    "Exception while fetching data (/fetchSourceManga) : HTTP error 404\r\n\r\njava.lang.RuntimeException: boom\r\n\tat source",
                    "HTTP error 404",
                },
                {
                    "Exception while fetching data (/fetchSourceManga) : Cloudflare bypass currently disabled\r\n\tat source",
                    "Cloudflare bypass currently disabled",
                },
                {
                    "Exception while fetching data (/fetchSourceManga) : Exception while fetching data (/fetchSourceManga) : nested cause\njava",
                    "nested cause",
                },
                {
                    "Exception while fetching data (/source) : source exploded\nstack",
                    "source exploded",
                },
                { "first error", "first error" },
                { "  Simple message  ", "Simple message" },
                {
                    "Exception while fetching data (/fetchSourceManga) :\r\n\r\njava.lang.RuntimeException",
                    "GraphQL error",
                },
            }
            for _i, case in ipairs(cases) do
                local client = Client.new({ base_url = "https://host" }, {
                    transport = function()
                        return json_response({
                            data = {},
                            errors = { { message = case[1] } },
                        })
                    end,
                })
                local data, err = client:graphql("mutation { x }")
                assert.is_nil(data, case[2])
                assert.are.same({ kind = "graphql", message = case[2] }, err, case[2])
            end
        end)

        it("treats a JSON null errors field as no error", function()
            local client = Client.new({ base_url = "https://host" }, {
                transport = function()
                    return {
                        status = 200,
                        headers = {},
                        body = '{"data":{"aboutServer":{"version":"2.4.2373"}},"errors":null}',
                    }
                end,
            })
            local data, err = client:graphql(queries.aboutServer())
            assert.is_nil(err)
            assert.are.same({ aboutServer = { version = "2.4.2373" } }, data)
        end)

        it("maps HTTP status codes to error kinds", function()
            local cases = {
                { 401, "unauthorized" },
                { 403, "forbidden" },
                { 404, "not_found" },
                { 429, "rate_limited" },
                { 500, "server" },
                { 503, "server" },
                { 400, "malformed" },
                { 418, "network" },
            }
            for _i, case in ipairs(cases) do
                local status = case[1]
                local client = Client.new({ base_url = "https://host" }, {
                    transport = function()
                        return { status = status, headers = {}, body = "failure" }
                    end,
                })
                local data, err = client:graphql("query { x }")
                assert.is_nil(data, "status " .. status)
                assert.are.equal(case[2], err.kind, "status " .. status)
                assert.are.equal(status, err.status)
            end
        end)

        it("maps parse and response shape errors to malformed", function()
            local cases = {
                "not json",
                "",
                "{}",
                JSON.encode({ data = "not a table" }),
                '{"data":null}',
            }
            for _i, body in ipairs(cases) do
                local client = Client.new({ base_url = "https://host" }, {
                    transport = function()
                        return { status = 200, headers = {}, body = body }
                    end,
                })
                local data, err = client:graphql("query { x }")
                assert.is_nil(data, body)
                assert.are.equal("malformed", err.kind, body)
                assert.are.equal(200, err.status, body)
            end

            local missing_status = Client.new({ base_url = "https://host" }, {
                transport = function()
                    return { headers = {}, body = JSON.encode({ data = {} }) }
                end,
            })
            local data, err = missing_status:graphql("query { x }")
            assert.is_nil(data)
            assert.are.equal("malformed", err.kind)

            local non_table = Client.new({ base_url = "https://host" }, {
                transport = function() return "oops" end,
            })
            data, err = non_table:graphql("query { x }")
            assert.is_nil(data)
            assert.are.equal("malformed", err.kind)

            local empty_data = Client.new({ base_url = "https://host" }, {
                transport = function()
                    return json_response({ data = {} })
                end,
            })
            assert.are.same({}, assert(empty_data:graphql("query { x }")))
        end)

        it("preserves offline and transport failures", function()
            local cases = {
                { err = { kind = "offline" }, kind = "offline" },
                { err = { kind = "network", message = "boom" }, kind = "network" },
                { err = { kind = "unauthorized", status = 401 }, kind = "unauthorized" },
                { err = { kind = "weird" }, kind = "network" },
                { err = { status = 403 }, kind = "forbidden" },
                { err = "socket closed", kind = "network" },
            }
            for _i, case in ipairs(cases) do
                local client = Client.new({ base_url = "https://host" }, {
                    transport = function() return nil, case.err end,
                })
                local data, err = client:graphql("query { x }")
                assert.is_nil(data)
                assert.are.equal(case.kind, err.kind)
                if type(case.err) == "table" then
                    assert.are.equal(tonumber(case.err.status), tonumber(err.status))
                    if type(case.err.message) == "string" then
                        assert.are.equal(case.err.message, err.message)
                    end
                else
                    assert.are.equal(case.err, err.message)
                end
            end

            local crashing = Client.new({ base_url = "https://host" }, {
                transport = function() error("boom") end,
            })
            local data, err = crashing:graphql("query { x }")
            assert.is_nil(data)
            assert.are.equal("network", err.kind)

            local invalid_transport = Client.new({ base_url = "https://host" },
                { transport = "not a function" })
            data, err = invalid_transport:graphql("query { x }")
            assert.is_nil(data)
            assert.are.equal("malformed", err.kind)
        end)
    end)

    describe("client download", function()
        it("downloads a relative path and creates parent directories", function()
            local requests = {}
            local transport = function(request)
                requests[#requests + 1] = request
                return { status = 200, headers = {}, body = "JPEG-BYTES" }
            end
            local client = Client.new({
                base_url = "http://192.168.1.10:4567/",
                auth_mode = "basic_auth",
                username = "zenos",
            }, {
                transport = transport,
                password_getter = function() return "secret" end,
            })
            temp_root = make_temp_dir()
            local destination = temp_root .. "/nested/covers/cover.jpg"
            local saved, err = client:download("/api/v1/manga/190/thumbnail", destination)
            assert.is_nil(err)
            assert.are.equal(destination, saved)
            assert.are.equal("directory",
                lfs.attributes(temp_root .. "/nested/covers", "mode"))
            local file = assert(io.open(destination, "rb"))
            assert.are.equal("JPEG-BYTES", file:read("*a"))
            file:close()

            assert.are.equal(1, #requests)
            local request = requests[1]
            assert.are.equal("GET", request.method)
            assert.are.equal("http://192.168.1.10:4567/api/v1/manga/190/thumbnail",
                request.url)
            assert.are.equal("http", request.scheme)
            assert.are.equal("192.168.1.10", request.host)
            assert.are.equal(4567, request.port)
            assert.are.equal("ZenOS/0.1 (KOReader)", request.headers["User-Agent"])
            assert.are.equal("Basic emVub3M6c2VjcmV0",
                request.headers["Authorization"])
            assert.are.equal(12 * 1024 * 1024, request.max_bytes)
        end)

        it("stores AVIF bytes without decoding them", function()
            local avif = "\0\0\0\24ftypavif\0\0\0\0avifmif1"
            local client = Client.new({ base_url = "https://host" }, {
                transport = function()
                    return { status = 200, headers = {}, body = avif }
                end,
            })
            temp_root = make_temp_dir()
            local destination = temp_root .. "/cover.bin"
            local saved, err = client:download("/api/v1/manga/190/thumbnail", destination)
            assert.is_nil(err)
            assert.are.equal(destination, saved)
            local file = assert(io.open(destination, "rb"))
            assert.are.equal(avif, file:read("*a"))
            file:close()
        end)

        it("maps image HTTP errors including auth-404", function()
            temp_root = make_temp_dir()
            local cases = {
                { auth = true, status = 401, kind = "unauthorized" },
                { auth = true, status = 404, kind = "unauthorized" },
                { auth = false, status = 404, kind = "not_found" },
                { auth = false, status = 401, kind = "unauthorized" },
                { auth = true, status = 403, kind = "forbidden" },
                { auth = true, status = 429, kind = "rate_limited" },
                { auth = true, status = 500, kind = "server" },
                { auth = true, status = 400, kind = "malformed" },
                { auth = true, status = 418, kind = "network" },
            }
            for index, case in ipairs(cases) do
                local destination = temp_root .. "/fail-" .. index .. ".jpg"
                local client = Client.new({
                    base_url = "https://host",
                    auth_mode = case.auth and "basic_auth" or "none",
                    username = "zenos",
                }, {
                    transport = function()
                        return { status = case.status, headers = {}, body = "error body" }
                    end,
                    password_getter = function() return "secret" end,
                })
                local saved, err = client:download("/api/v1/manga/1/page/1", destination)
                assert.is_nil(saved, "status " .. case.status)
                assert.are.equal(case.kind, err.kind, "status " .. case.status)
                assert.are.equal(case.status, err.status)
                assert.is_nil(lfs.attributes(destination),
                    "partial file must be removed for status " .. case.status)
            end
        end)

        it("rejects empty bodies and preserves offline/network failures", function()
            temp_root = make_temp_dir()
            local destination = temp_root .. "/empty.jpg"
            local client = Client.new({ base_url = "https://host" }, {
                transport = function()
                    return { status = 200, headers = {}, body = "" }
                end,
            })
            local saved, err = client:download("/api/v1/manga/1/page/1", destination)
            assert.is_nil(saved)
            assert.are.equal("malformed", err.kind)
            assert.are.equal(200, err.status)
            assert.is_nil(lfs.attributes(destination))

            local offline = Client.new({ base_url = "https://host" }, {
                transport = function() return nil, { kind = "offline" } end,
            })
            saved, err = offline:download("/api/v1/manga/1/page/1",
                temp_root .. "/offline.jpg")
            assert.is_nil(saved)
            assert.are.equal("offline", err.kind)

            local crashing = Client.new({ base_url = "https://host" }, {
                transport = function() error("boom") end,
            })
            saved, err = crashing:download("/api/v1/manga/1/page/1",
                temp_root .. "/crash.jpg")
            assert.is_nil(saved)
            assert.are.equal("network", err.kind)
        end)

        it("rejects malformed paths and destinations before transport", function()
            local calls = 0
            local transport = function()
                calls = calls + 1
                return { status = 200, headers = {}, body = "data" }
            end
            temp_root = make_temp_dir()
            local client = Client.new({ base_url = "https://host" }, { transport = transport })
            local bad_destination = temp_root .. "/x.jpg"
            local saved, err = client:download(nil, bad_destination)
            assert.is_nil(saved)
            assert.are.equal("malformed", err.kind)
            local paths = {
                "",
                "relative/path.jpg",
                "http://evil.example/x.jpg",
                "//evil.example/x.jpg",
                "/has space.jpg",
                "/line\r\nbreak.jpg",
                "\\windows\\path.jpg",
            }
            for _i, path in ipairs(paths) do
                saved, err = client:download(path, bad_destination)
                assert.is_nil(saved, path)
                assert.are.equal("malformed", err.kind, path)
            end
            saved, err = client:download("/api/v1/x", "")
            assert.is_nil(saved)
            assert.are.equal("malformed", err.kind)
            saved, err = client:download("/api/v1/x", nil)
            assert.is_nil(saved)
            assert.are.equal("malformed", err.kind)
            assert.are.equal(0, calls)
        end)
    end)

    describe("default transport selection", function()
        it("reuses the shared metadata transport for default-port https", function()
            local saved = package.loaded["modules/filebrowser/metadata/http"]
            saved_http_module = { value = saved }
            local calls = {}
            package.loaded["modules/filebrowser/metadata/http"] = {
                request = function(options)
                    calls[#calls + 1] = { kind = "request", options = options }
                    return json_response({
                        data = { aboutServer = { version = "2.4.2373" } },
                    })
                end,
                download = function(url, destination, host, headers)
                    calls[#calls + 1] = {
                        kind = "download",
                        url = url,
                        destination = destination,
                        host = host,
                        headers = headers,
                    }
                    local file = assert(io.open(destination, "wb"))
                    file:write("JPEGDATA")
                    file:close()
                    return destination
                end,
            }
            ZenSpec.unload("modules/manga/api/client")
            Client = require("modules/manga/api/client")
            local client = Client.new({ base_url = "https://suwayomi.example.com/" })
            local data, err = client:graphql(queries.aboutServer())
            assert.is_nil(err)
            assert.are.same({ aboutServer = { version = "2.4.2373" } }, data)
            assert.are.equal(1, #calls)
            local request = calls[1]
            assert.are.equal("request", request.kind)
            assert.are.equal("https://suwayomi.example.com/api/graphql",
                request.options.url)
            assert.are.equal("suwayomi.example.com", request.options.host)
            assert.are.equal("POST", request.options.method)
            assert.are.equal("ZenOS/0.1 (KOReader)",
                request.options.headers["User-Agent"])
            assert.are.equal("application/json",
                request.options.headers["Content-Type"])
            assert.is_truthy(request.options.body:find("aboutServer", 1, true))

            temp_root = make_temp_dir()
            local destination = temp_root .. "/cover.jpg"
            local saved_path, download_err = client:download(
                "/api/v1/manga/190/thumbnail", destination)
            assert.is_nil(download_err)
            assert.are.equal(destination, saved_path)
            assert.are.equal(2, #calls)
            local download = calls[2]
            assert.are.equal("download", download.kind)
            assert.are.equal("https://suwayomi.example.com/api/v1/manga/190/thumbnail",
                download.url)
            assert.are.equal(destination, download.destination)
            assert.are.equal("suwayomi.example.com", download.host)
            assert.are.equal("ZenOS/0.1 (KOReader)",
                download.headers["User-Agent"])
            assert.is_nil(download.headers["Authorization"])
            local file = assert(io.open(destination, "rb"))
            assert.are.equal("JPEGDATA", file:read("*a"))
            file:close()
        end)
    end)
end)
