-- On-disk page cache for the Manga reader. Pages are stored per chapter and
-- keyed by their relative URL, so a resumed chapter avoids re-downloading.
local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
local md5 = require("ffi/sha2").md5
local util = require("util")

local Covers = require("modules/manga/cache/covers")
local Config = require("modules/manga/config")

local M = {}

local CACHE_DIR_NAME = "zen-manga-pages"
local IMAGE_EXTENSIONS = { ".jpg", ".png", ".webp", ".gif" }

-- Page turns stay snappy while the cache stays bounded; old chapters are
-- evicted before a new one is read.
M.MAX_BYTES = 200 * 1024 * 1024

function M.max_bytes()
    return Config.read().page_max_mb * 1024 * 1024
end

local function base_dir()
    local dir = DataStorage:getDataDir() .. "/cache/" .. CACHE_DIR_NAME
    util.makePath(dir)
    return dir
end

local function safe_id(value)
    return (tostring(value or ""):gsub("[^%w_-]", "_"))
end

local function chapter_key(server, chapter_id)
    return Covers.scope(server) .. "-" .. safe_id(chapter_id)
end

function M.cache_dir()
    return base_dir()
end

function M.chapter_dir(server, chapter_id)
    return base_dir() .. "/" .. chapter_key(server, chapter_id)
end

function M.cached_path(server, chapter_id, url)
    if type(url) ~= "string" or url == "" then return nil end
    local prefix = M.chapter_dir(server, chapter_id) .. "/" .. md5(url)
    for _i, extension in ipairs(IMAGE_EXTENSIONS) do
        local path = prefix .. extension
        if lfs.attributes(path, "mode") == "file" then return path end
    end
end

-- Returns a local, decodable path for url, downloading it when missing.
function M.get(client, server, chapter_id, url)
    if type(client) ~= "table" or type(client.download) ~= "function" then
        return nil, { kind = "malformed", message = "missing manga client" }
    end
    if chapter_id == nil or tostring(chapter_id) == "" then
        return nil, { kind = "malformed", message = "missing chapter id" }
    end
    if type(url) ~= "string" or url == "" then
        return nil, { kind = "malformed", message = "missing page url" }
    end
    local cached = M.cached_path(server, chapter_id, url)
    if cached then
        -- Refresh the mtime so a chapter being re-read is not pruned as LRU.
        pcall(lfs.touch, cached)
        return cached
    end

    local directory = M.chapter_dir(server, chapter_id)
    util.makePath(directory)
    local prefix = directory .. "/" .. md5(url)
    local temporary = prefix .. ".part"
    os.remove(temporary)
    local downloaded, err = client:download(url, temporary)
    if not downloaded then
        os.remove(temporary)
        return nil, err
    end
    local extension, why = Covers.image_extension(temporary)
    if not extension then
        os.remove(temporary)
        if why == "unsupported" then
            return nil, { kind = "unsupported", message = "unsupported image format" }
        end
        return nil, { kind = "malformed", message = "unrecognised page image" }
    end
    local destination = prefix .. extension
    if not os.rename(temporary, destination) then
        os.remove(temporary)
        return nil, { kind = "network", message = "could not store page" }
    end
    return destination
end

local function directory_stats(path)
    local total, newest = 0, 0
    for name in lfs.dir(path) do
        if name ~= "." and name ~= ".." then
            local file = path .. "/" .. name
            if lfs.attributes(file, "mode") == "file" then
                total = total + (lfs.attributes(file, "size") or 0)
                local modified = lfs.attributes(file, "modification") or 0
                if modified > newest then newest = modified end
            end
        end
    end
    return total, newest
end

local function remove_tree(path)
    if lfs.attributes(path, "mode") == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                remove_tree(path .. "/" .. name)
            end
        end
        lfs.rmdir(path)
    elseif lfs.attributes(path, "mode") then
        os.remove(path)
    end
end

local function collect_chapters(prefix, keep_key)
    local directory = base_dir()
    local entries, total = {}, 0
    for name in lfs.dir(directory) do
        if name ~= "." and name ~= ".."
                and (prefix == nil or name:sub(1, #prefix) == prefix)
                and lfs.attributes(directory .. "/" .. name, "mode") == "directory" then
            local size, modified = directory_stats(directory .. "/" .. name)
            total = total + size
            entries[#entries + 1] = {
                path = directory .. "/" .. name,
                size = size,
                modified = modified,
                name = name,
                keep = keep_key ~= nil and name == keep_key,
            }
        end
    end
    return entries, total
end

local function evict(entries, total, cap)
    table.sort(entries, function(a, b)
        if a.modified ~= b.modified then return a.modified < b.modified end
        return a.name < b.name
    end)
    local removed = 0
    for _i, entry in ipairs(entries) do
        if total <= cap then break end
        if not entry.keep then
            remove_tree(entry.path)
            total = total - entry.size
            removed = removed + entry.size
        end
    end
    return total, removed
end

-- Evicts least-recently-used chapter directories for this server until the
-- cache fits max_bytes. The chapter currently being read is never evicted.
-- Returns total bytes kept and bytes removed.
function M.prune(server, keep_chapter_id, max_bytes)
    local cap = tonumber(max_bytes) or M.max_bytes()
    local prefix = Covers.scope(server) .. "-"
    local keep_key = keep_chapter_id ~= nil
        and chapter_key(server, keep_chapter_id) or nil
    local entries, total = collect_chapters(prefix, keep_key)
    return evict(entries, total, cap)
end

-- Same LRU policy across every server's cache, for the global size limit set
-- in Manga settings. The open chapter (if any) is still kept.
function M.prune_all(server, keep_chapter_id, max_bytes)
    local cap = tonumber(max_bytes) or M.max_bytes()
    local keep_key = server ~= nil and keep_chapter_id ~= nil
        and chapter_key(server, keep_chapter_id) or nil
    local entries, total = collect_chapters(nil, keep_key)
    return evict(entries, total, cap)
end

-- Deletes every cached chapter for this server. Returns bytes removed.
function M.clear(server)
    local directory = base_dir()
    local prefix = Covers.scope(server) .. "-"
    local removed = 0
    for name in lfs.dir(directory) do
        if name:sub(1, #prefix) == prefix
                and lfs.attributes(directory .. "/" .. name, "mode") == "directory" then
            local size = directory_stats(directory .. "/" .. name)
            remove_tree(directory .. "/" .. name)
            removed = removed + size
        end
    end
    return removed
end

-- Deletes every cached chapter for every server. Returns bytes removed.
function M.clear_all()
    local directory = base_dir()
    local removed = 0
    for name in lfs.dir(directory) do
        if name ~= "." and name ~= ".." then
            local path = directory .. "/" .. name
            if lfs.attributes(path, "mode") == "directory" then
                local size = directory_stats(path)
                remove_tree(path)
                removed = removed + size
            end
        end
    end
    return removed
end

return M
