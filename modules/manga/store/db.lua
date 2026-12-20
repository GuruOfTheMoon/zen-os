-- modules/manga/store/db.lua
-- SQLite schema and connection helpers for the Manga tab (manga.sqlite3).
-- The store modules share one lazily opened connection for the settings-dir
-- database; tests (and migrations) can open an explicit path instead.

local logger = require("common/zen_logger").new("manga_store")

local M = {}

M.DB_FILENAME = "manga.sqlite3"

local SCHEMA = [[
CREATE TABLE IF NOT EXISTS manga_library (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    source_id TEXT NOT NULL,
    manga_id TEXT NOT NULL,
    title TEXT NOT NULL,
    author TEXT,
    artist TEXT,
    description TEXT,
    status TEXT,
    genres TEXT,
    cover_path TEXT,
    thumbnail_url TEXT,
    added_at INTEGER NOT NULL,
    last_chapter_id TEXT,
    last_read_at INTEGER,
    chapters_total INTEGER,
    chapters_read INTEGER,
    favorite INTEGER NOT NULL DEFAULT 1,
    UNIQUE(source_id, manga_id)
);

CREATE TABLE IF NOT EXISTS manga_progress (
    library_id INTEGER NOT NULL REFERENCES manga_library(id) ON DELETE CASCADE,
    chapter_id TEXT NOT NULL,
    page INTEGER DEFAULT 0,
    page_count INTEGER,
    completed INTEGER DEFAULT 0,
    read_at INTEGER,
    PRIMARY KEY(library_id, chapter_id)
);

CREATE TABLE IF NOT EXISTS manga_pending_push (
    chapter_id TEXT PRIMARY KEY,
    is_read INTEGER,
    page INTEGER,
    queued_at INTEGER
);

CREATE TABLE IF NOT EXISTS manga_reader_positions (
    chapter_id TEXT PRIMARY KEY,
    page INTEGER NOT NULL DEFAULT 0,
    offset INTEGER NOT NULL DEFAULT 0,
    page_count INTEGER,
    at_end INTEGER NOT NULL DEFAULT 0,
    read_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS manga_reader_settings (
    source_id TEXT NOT NULL,
    manga_id TEXT NOT NULL,
    mode TEXT,
    direction TEXT,
    fit TEXT,
    auto_advance INTEGER,
    updated_at INTEGER NOT NULL,
    PRIMARY KEY (source_id, manga_id)
);

CREATE TABLE IF NOT EXISTS manga_downloads (
    chapter_id TEXT PRIMARY KEY,
    library_id INTEGER,
    source_id TEXT,
    manga_id TEXT,
    series_title TEXT,
    chapter_title TEXT,
    chapter_number REAL,
    scanlator TEXT,
    author TEXT,
    language TEXT,
    state TEXT,
    percent INTEGER,
    path TEXT,
    bytes INTEGER,
    error TEXT,
    page_count INTEGER,
    created_at INTEGER,
    updated_at INTEGER,
    finished_at INTEGER
);

CREATE TABLE IF NOT EXISTS manga_sources (
    source_id TEXT PRIMARY KEY,
    name TEXT,
    lang TEXT,
    icon_url TEXT,
    supports_latest INTEGER,
    last_used_at INTEGER,
    filters_json TEXT,
    sort TEXT,
    display_name TEXT,
    is_configurable INTEGER,
    is_nsfw INTEGER
);

CREATE INDEX IF NOT EXISTS idx_manga_library_added_at
    ON manga_library(added_at);
CREATE INDEX IF NOT EXISTS idx_manga_pending_push_queued_at
    ON manga_pending_push(queued_at);
CREATE INDEX IF NOT EXISTS idx_manga_sources_last_used
    ON manga_sources(last_used_at);
CREATE INDEX IF NOT EXISTS idx_manga_downloads_library
    ON manga_downloads(library_id);
]]

-- Tables must be created/migrated before indexes (an index on a column that
-- an existing database lacks would fail before the column is added).
local TABLE_STATEMENTS, OTHER_STATEMENTS = {}, {}
for statement in SCHEMA:gmatch("([^;]+);") do
    local trimmed = statement:match("^%s*(.-)%s*$")
    if trimmed ~= "" then
        if trimmed:match("^CREATE TABLE") then
            TABLE_STATEMENTS[#TABLE_STATEMENTS + 1] = trimmed
        else
            OTHER_STATEMENTS[#OTHER_STATEMENTS + 1] = trimmed
        end
    end
end

-- Column definitions parsed from the table statements, used to add missing
-- columns to an existing database (CREATE TABLE IF NOT EXISTS never alters).
local function schema_columns()
    local tables = {}
    for _i, statement in ipairs(TABLE_STATEMENTS) do
        local name, body = statement:match(
            "^CREATE TABLE IF NOT EXISTS%s+([%w_]+)%s*%((.*)%)$")
        if name then
            local columns = {}
            for line in body:gmatch("[^\n]+") do
                local trimmed = line:match("^%s*(.-)%s*$")
                if trimmed ~= "" and not trimmed:match("^PRIMARY KEY")
                        and not trimmed:match("^UNIQUE") and not trimmed:match("^FOREIGN KEY")
                        and not trimmed:match("^CHECK") then
                    local column, definition = trimmed:match("^([%w_]+)%s+(.-),?$")
                    if column and definition then
                        definition = definition:gsub(",%s*$", "")
                        columns[#columns + 1] = { name = column, definition = definition }
                    end
                end
            end
            tables[name] = columns
        end
    end
    return tables
end

local SCHEMA_COLUMNS = schema_columns()

local function exec_statements(conn, statements)
    for _i, statement in ipairs(statements) do
        conn:exec(statement)
    end
end

-- Adds any column present in SCHEMA but missing from an existing table. New
-- NOT NULL columns get a type-appropriate default so old rows remain valid.
local function migrate_columns(conn)
    for table, columns in pairs(SCHEMA_COLUMNS) do
        local result = conn:exec("PRAGMA table_info(" .. table .. ")")
        local existing = {}
        if type(result) == "table" and type(result[2]) == "table" then
            for index = 1, #result[2] do
                existing[result[2][index]] = true
            end
        end
        for _i, column in ipairs(columns) do
            if not existing[column.name] then
                local definition = column.definition
                if definition:find("NOT NULL", 1, true)
                        and not definition:find("DEFAULT", 1, true) then
                    local default = " DEFAULT ''"
                    if definition:match("^INTEGER") or definition:match("^REAL") then
                        default = " DEFAULT 0"
                    end
                    definition = definition .. default
                end
                conn:exec("ALTER TABLE " .. table .. " ADD COLUMN "
                    .. column.name .. " " .. definition)
                logger.warn("manga database: added missing column",
                    table .. "." .. column.name)
            end
        end
    end
end

local cached_conn
local cached_path

local function close_connection(conn)
    if conn == nil then return end
    if conn._closed then return end
    local ok, err = pcall(function() conn:close() end)
    if not ok then logger.warn("failed to close manga database:", err) end
end

-- Resolves the path of the default database under the settings directory.
function M.path()
    local ok, DataStorage = pcall(require, "datastorage")
    if not ok or not DataStorage then
        return nil, "datastorage unavailable: " .. tostring(DataStorage)
    end
    local ok_dir, directory = pcall(function() return DataStorage:getSettingsDir() end)
    if not ok_dir then
        return nil, "could not resolve settings directory: " .. tostring(directory)
    end
    if type(directory) ~= "string" or directory == "" then
        return nil, "settings directory unavailable"
    end
    return directory .. "/" .. M.DB_FILENAME
end

local function ensure_parent_dir(path)
    local directory = path:match("^(.*)/[^/]+$")
    if not directory or directory == "" then return true end
    local ok_lfs, lfs = pcall(require, "libs/libkoreader-lfs")
    if ok_lfs and type(lfs) == "table" and type(lfs.attributes) == "function" then
        local ok_attr, mode = pcall(lfs.attributes, directory, "mode")
        if ok_attr and mode == "directory" then return true end
    end
    local ok_util, util = pcall(require, "util")
    if not ok_util or type(util) ~= "table" or type(util.makePath) ~= "function" then
        return nil, "file utilities unavailable"
    end
    local ok, created, err = pcall(util.makePath, directory)
    if not ok then
        return nil, "could not create directory " .. directory .. ": " .. tostring(created)
    end
    if not created then
        return nil, "could not create directory " .. directory .. ": " .. tostring(err)
    end
    return true
end

local function resolve_path(path_override)
    if path_override ~= nil then
        if type(path_override) ~= "string" or path_override == "" then
            return nil, "invalid database path"
        end
        return path_override
    end
    return M.path()
end

-- Opens a fresh connection to path_override (defaults to the settings-dir DB),
-- ensures the parent directory and schema exist, and returns conn, nil.
-- On failure returns nil, err; the connection is closed before returning.
function M.open(path_override)
    local path, path_err = resolve_path(path_override)
    if not path then return nil, path_err end
    local ok_dir, dir_err = ensure_parent_dir(path)
    if not ok_dir then
        logger.warn("cannot prepare manga database directory:", dir_err)
        return nil, dir_err
    end
    local ok_sqlite, SQ3 = pcall(require, "lua-ljsqlite3/init")
    if not ok_sqlite or type(SQ3) ~= "table" or type(SQ3.open) ~= "function" then
        logger.warn("SQLite runtime unavailable:", SQ3)
        return nil, "SQLite runtime unavailable: " .. tostring(SQ3)
    end
    local ok_open, conn = pcall(SQ3.open, path)
    if not ok_open or conn == nil then
        logger.warn("cannot open manga database", path, ":", conn)
        return nil, "cannot open database: " .. tostring(conn)
    end
    local ok_init, init_err = pcall(function()
        conn:exec("PRAGMA foreign_keys = ON")
        conn:exec("PRAGMA busy_timeout = 2000")
        exec_statements(conn, TABLE_STATEMENTS)
        migrate_columns(conn)
        exec_statements(conn, OTHER_STATEMENTS)
    end)
    if not ok_init then
        close_connection(conn)
        logger.warn("cannot initialise manga database", path, ":", init_err)
        return nil, "cannot initialise database: " .. tostring(init_err)
    end
    return conn, nil
end

-- Closes the shared connection (no argument) or a specific connection.
function M.close(conn)
    if conn ~= nil then
        if cached_conn == conn then
            cached_conn, cached_path = nil, nil
        end
        close_connection(conn)
        return true
    end
    if cached_conn then
        local open_conn = cached_conn
        cached_conn, cached_path = nil, nil
        close_connection(open_conn)
    end
    return true
end

-- Runs fn(conn) against the shared connection, opening it on demand and
-- reusing it for the same path. Returns the callback results; an unexpected
-- SQLite error is logged, the shared connection closed, and returned as
-- nil, err.
function M.withDB(fn, path_override)
    if type(fn) ~= "function" then
        return nil, "database callback must be a function"
    end
    local path, path_err = resolve_path(path_override)
    if not path then return nil, path_err end
    if not (cached_conn and cached_path == path and not cached_conn._closed) then
        if cached_conn then M.close() end
        local conn, open_err = M.open(path)
        if not conn then return nil, open_err end
        cached_conn, cached_path = conn, path
    end
    local ok, first, second = pcall(fn, cached_conn)
    if not ok then
        logger.warn("manga database operation failed:", first)
        M.close()
        return nil, tostring(first)
    end
    return first, second
end

-- Runs fn(conn) inside an immediate transaction on the shared connection.
-- A nil first callback result (or a raised error) rolls the transaction back.
function M.transaction(fn, path_override)
    if type(fn) ~= "function" then
        return nil, "transaction callback must be a function"
    end
    return M.withDB(function(conn)
        local ok_begin, begin_err = pcall(function() conn:exec("BEGIN IMMEDIATE") end)
        if not ok_begin then
            return nil, "cannot begin transaction: " .. tostring(begin_err)
        end
        local ok, first, second = pcall(fn, conn)
        if not ok then
            pcall(function() conn:exec("ROLLBACK") end)
            error(first, 0)
        end
        if first == nil then
            pcall(function() conn:exec("ROLLBACK") end)
            return nil, second or "transaction failed"
        end
        local ok_commit, commit_err = pcall(function() conn:exec("COMMIT") end)
        if not ok_commit then
            pcall(function() conn:exec("ROLLBACK") end)
            error(commit_err, 0)
        end
        return first, second
    end, path_override)
end

local function normalize_value(value)
    if type(value) == "cdata" then
        local number = tonumber(value)
        if number ~= nil then return number end
    end
    return value
end

-- Runs a parameterised statement and expects no returned rows.
-- Returns true or nil, err; the prepared statement is always closed.
function M.run(conn, sql, ...)
    if conn == nil then return nil, "database not open" end
    local ok_prepare, stmt = pcall(conn.prepare, conn, sql)
    if not ok_prepare then
        logger.warn("manga database prepare failed:", stmt)
        return nil, tostring(stmt)
    end
    local args = table.pack(...)
    local ok_run, run_err = pcall(function()
        if args.n > 0 then
            stmt:bind(table.unpack(args, 1, args.n))
        end
        stmt:step()
    end)
    local ok_close, close_err = pcall(stmt.close, stmt)
    if not ok_run then
        logger.warn("manga database statement failed:", run_err)
        return nil, tostring(run_err)
    end
    if not ok_close then
        logger.warn("manga database statement close failed:", close_err)
        return nil, tostring(close_err)
    end
    return true
end

-- Runs a parameterised SELECT and returns rows keyed by column name, with
-- SQLite INTEGER values normalised to Lua numbers. Returns nil, err on error.
function M.query(conn, sql, ...)
    if conn == nil then return nil, "database not open" end
    local ok_prepare, stmt = pcall(conn.prepare, conn, sql)
    if not ok_prepare then
        logger.warn("manga database prepare failed:", stmt)
        return nil, tostring(stmt)
    end
    local args = table.pack(...)
    local ok_query, result = pcall(function()
        if args.n > 0 then
            stmt:bind(table.unpack(args, 1, args.n))
        end
        local rows = {}
        local columns
        local first_step = true
        while true do
            local row, header
            if first_step then
                row, header = stmt:step(nil, {})
                if not row then break end
                columns = header
                first_step = false
            else
                row = stmt:step()
                if not row then break end
            end
            local record = {}
            for index = 1, #columns do
                record[columns[index]] = normalize_value(row[index])
            end
            rows[#rows + 1] = record
        end
        return rows
    end)
    local ok_close, close_err = pcall(stmt.close, stmt)
    if not ok_query then
        logger.warn("manga database query failed:", result)
        return nil, tostring(result)
    end
    if not ok_close then
        logger.warn("manga database statement close failed:", close_err)
        return nil, tostring(close_err)
    end
    return result
end

return M
