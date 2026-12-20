-- modules/manga/store/library.lua
-- Local favorites library for the Manga tab (manga_library).

local json = require("json")
local db = require("modules/manga/store/db")

local M = {}

local COLUMNS = [[
    id, source_id, manga_id, title, author, artist, description, status,
    genres, cover_path, thumbnail_url, added_at, last_chapter_id,
    last_read_at, chapters_total, chapters_read
]]

local UPSERT_SQL = [[
INSERT INTO manga_library (
    source_id, manga_id, title, author, artist, description, status,
    genres, cover_path, thumbnail_url, added_at
) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
ON CONFLICT(source_id, manga_id) DO UPDATE SET
    title = excluded.title,
    author = excluded.author,
    artist = excluded.artist,
    description = excluded.description,
    status = excluded.status,
    genres = excluded.genres,
    cover_path = COALESCE(excluded.cover_path, manga_library.cover_path),
    thumbnail_url = excluded.thumbnail_url,
    added_at = CASE WHEN ? = 1 THEN excluded.added_at ELSE manga_library.added_at END
]]

local function as_id(value)
    if type(value) == "string" then
        if value == "" then return nil end
        return value
    end
    if type(value) == "number" then return tostring(value) end
    return nil
end

local function as_library_id(value)
    local number = tonumber(value)
    if not number or number <= 0 or number ~= math.floor(number) then return nil end
    return math.floor(number)
end

local function as_text(value)
    if type(value) == "string" then return value end
    if type(value) == "number" then return tostring(value) end
    return nil
end

local function as_time(value)
    if type(value) == "number" then return math.floor(value) end
    if type(value) == "string" then
        local number = tonumber(value)
        if number then return math.floor(number) end
    end
    return nil
end

local function normalize_genre_list(values)
    local list = {}
    if type(values) ~= "table" then return list end
    for _i, value in ipairs(values) do
        if type(value) == "string" then
            list[#list + 1] = value
        elseif type(value) == "number" then
            list[#list + 1] = tostring(value)
        end
    end
    return list
end

local function encode_genres(genres)
    if genres == nil then return "[]" end
    if type(genres) == "string" then
        if genres == "" then return "[]" end
        local ok, decoded = pcall(json.decode, genres)
        if not ok or type(decoded) ~= "table" then
            return nil, "genres must be a JSON array"
        end
        genres = decoded
    end
    if type(genres) ~= "table" then
        return nil, "genres must be a table or JSON string"
    end
    local list = normalize_genre_list(genres)
    if #list == 0 then return "[]" end
    local ok, encoded = pcall(json.encode, list)
    if not ok or type(encoded) ~= "string" then
        return nil, "could not encode genres: " .. tostring(encoded)
    end
    return encoded
end

local function decode_genres(raw)
    if type(raw) ~= "string" or raw == "" then return {} end
    local ok, decoded = pcall(json.decode, raw)
    if not ok or type(decoded) ~= "table" then return {} end
    return normalize_genre_list(decoded)
end

local function row_to_manga(row)
    return {
        id = row.id,
        source_id = as_text(row.source_id),
        manga_id = as_text(row.manga_id),
        title = row.title,
        author = row.author,
        artist = row.artist,
        description = row.description,
        status = row.status,
        genres = decode_genres(row.genres),
        cover_path = row.cover_path,
        thumbnail_url = row.thumbnail_url,
        added_at = row.added_at,
        last_chapter_id = row.last_chapter_id,
        last_read_at = row.last_read_at,
        chapters_total = row.chapters_total,
        chapters_read = row.chapters_read,
    }
end

-- Adds or updates a favorite. Returns the library row id on success, or
-- nil, err for malformed input or SQLite failures.
function M.add(manga)
    if type(manga) ~= "table" then
        return nil, "manga must be a table"
    end
    local source_id = as_id(manga.source_id) or as_id(manga.sourceId)
    if not source_id then return nil, "manga.source_id is required" end
    local manga_id = as_id(manga.manga_id) or as_id(manga.mangaId) or as_id(manga.id)
    if not manga_id then return nil, "manga.manga_id is required" end
    local title = as_text(manga.title)
    if not title or title == "" then return nil, "manga.title is required" end
    local raw_genres = manga.genres
    if raw_genres == nil and type(manga.genre) == "table" then raw_genres = manga.genre end
    local genres_json, genres_err = encode_genres(raw_genres)
    if not genres_json then return nil, genres_err end
    local explicit_added_at = as_time(manga.added_at)
    local added_at = explicit_added_at or os.time()
    local explicit_flag = explicit_added_at and 1 or 0
    local library_id, err = db.withDB(function(conn)
        local ok, run_err = db.run(conn, UPSERT_SQL,
            source_id,
            manga_id,
            title,
            as_text(manga.author),
            as_text(manga.artist),
            as_text(manga.description),
            as_text(manga.status),
            genres_json,
            as_text(manga.cover_path or manga.coverPath),
            as_text(manga.thumbnail_url or manga.thumbnailUrl),
            added_at,
            explicit_flag)
        if not ok then return nil, run_err end
        local rows, query_err = db.query(conn, [[
SELECT id FROM manga_library
WHERE source_id = ? AND manga_id = ? LIMIT 1
]], source_id, manga_id)
        if not rows then return nil, query_err end
        if #rows == 0 then return nil, "favorite was not stored" end
        return rows[1].id
    end)
    if not library_id then return nil, err end
    return library_id
end

-- Removes a favorite (and its progress rows via ON DELETE CASCADE).
function M.remove(source_id, manga_id)
    local sid = as_id(source_id)
    local mid = as_id(manga_id)
    if not sid or not mid then
        return nil, "source_id and manga_id are required"
    end
    local ok, err = db.withDB(function(conn)
        return db.run(conn,
            "DELETE FROM manga_library WHERE source_id = ? AND manga_id = ?",
            sid, mid)
    end)
    if not ok then return nil, err end
    return true
end

function M.is_favorite(source_id, manga_id)
    local sid = as_id(source_id)
    local mid = as_id(manga_id)
    if not sid or not mid then return false, "source_id and manga_id are required" end
    local rows, err = db.withDB(function(conn)
        return db.query(conn, [[
SELECT 1 AS found FROM manga_library
WHERE source_id = ? AND manga_id = ? LIMIT 1
]], sid, mid)
    end)
    if not rows then return false, err end
    return #rows > 0
end

-- Returns all favorites, most recently added first.
function M.list()
    local rows, err = db.withDB(function(conn)
        return db.query(conn, "SELECT " .. COLUMNS .. [[
FROM manga_library
ORDER BY added_at DESC, id DESC
]])
    end)
    if not rows then return nil, err end
    local favorites = {}
    for _i, row in ipairs(rows) do
        favorites[#favorites + 1] = row_to_manga(row)
    end
    return favorites
end

-- Returns one favorite by its library row id, or nil when it does not exist.
function M.get(library_id)
    local id = as_library_id(library_id)
    if not id then return nil, "invalid library id" end
    local rows, err = db.withDB(function(conn)
        return db.query(conn, "SELECT " .. COLUMNS .. [[
FROM manga_library WHERE id = ? LIMIT 1
]], id)
    end)
    if not rows then return nil, err end
    if #rows == 0 then return nil end
    return row_to_manga(rows[1])
end

-- Convenience lookup used when a screen only knows the source/manga ids.
function M.get_by_manga(source_id, manga_id)
    local sid = as_id(source_id)
    local mid = as_id(manga_id)
    if not sid or not mid then
        return nil, "source_id and manga_id are required"
    end
    local rows, err = db.withDB(function(conn)
        return db.query(conn, "SELECT " .. COLUMNS .. [[
FROM manga_library WHERE source_id = ? AND manga_id = ? LIMIT 1
]], sid, mid)
    end)
    if not rows then return nil, err end
    if #rows == 0 then return nil end
    return row_to_manga(rows[1])
end

return M
