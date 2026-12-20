-- On-disk cover cache for the Manga tab.
local DataStorage = require("datastorage")
local lfs = require("libs/libkoreader-lfs")
local md5 = require("ffi/sha2").md5
local util = require("util")
local Config = require("modules/manga/config")

local M = {}

local CACHE_DIR_NAME = "zen-manga-covers"
local IMAGE_EXTENSIONS = { ".jpg", ".png", ".webp", ".gif" }

local function cache_dir()
    local dir = DataStorage:getDataDir() .. "/cache/" .. CACHE_DIR_NAME
    util.makePath(dir)
    return dir
end

local function key(scope, url)
    return scope .. "-" .. md5(url)
end

local function image_extension(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local head = file:read(16) or ""
    file:close()
    if head:sub(1, 3) == "\255\216\255" then return ".jpg" end
    if head:sub(1, 8) == "\137PNG\r\n\26\n" then return ".png" end
    if head:sub(1, 6) == "GIF87a" or head:sub(1, 6) == "GIF89a" then return ".gif" end
    if head:sub(1, 4) == "RIFF" and head:sub(9, 12) == "WEBP" then return ".webp" end
    -- KOReader has no AVIF decoder; fail now instead of storing an unusable cover.
    if head:sub(5, 8) == "ftyp" and (head:sub(9, 12) == "avif" or head:sub(9, 12) == "avis") then
        return nil, "unsupported"
    end
    return nil
end

function M.scope(server)
    server = type(server) == "table" and server or {}
    return md5(table.concat({
        tostring(server.base_url or ""),
        tostring(server.auth_mode or ""),
        tostring(server.username or ""),
    }, "\0"))
end

function M.cached_path(server, url)
    if type(url) ~= "string" or url == "" then return nil end
    local prefix = cache_dir() .. "/" .. key(M.scope(server), url)
    for _i, extension in ipairs(IMAGE_EXTENSIONS) do
        local path = prefix .. extension
        if lfs.attributes(path, "mode") == "file" then
            -- Refresh the mtime so visible covers are not pruned as LRU.
            pcall(lfs.touch, path)
            return path
        end
    end
end

-- Returns a local, ImageWidget-usable path for url, downloading it when needed.
function M.get(client, server, url)
    if type(client) ~= "table" or type(client.download) ~= "function" then
        return nil, { kind = "malformed", message = "missing manga client" }
    end
    if type(url) ~= "string" or url == "" then
        return nil, { kind = "malformed", message = "missing cover url" }
    end
    local cached = M.cached_path(server, url)
    if cached then return cached end

    local directory = cache_dir()
    local prefix = directory .. "/" .. key(M.scope(server), url)
    local temporary = prefix .. ".part"
    os.remove(temporary)
    local downloaded, err = client:download(url, temporary)
    if not downloaded then
        os.remove(temporary)
        return nil, err
    end
    local extension, why = image_extension(temporary)
    if not extension then
        os.remove(temporary)
        if why == "unsupported" then
            return nil, { kind = "unsupported", message = "unsupported image format" }
        end
        return nil, { kind = "malformed", message = "unrecognised cover image" }
    end
    local destination = prefix .. extension
    if not os.rename(temporary, destination) then
        os.remove(temporary)
        return nil, { kind = "network", message = "could not store cover" }
    end
    pcall(M.prune)
    return destination
end

function M.max_bytes()
    return Config.read().cover_max_mb * 1024 * 1024
end

-- Evicts least-recently-used cover files until the cache fits max_bytes.
-- The newest file is never evicted, so a cover currently being shown survives
-- even when a single image is larger than the cap. Returns bytes kept and removed.
function M.prune(max_bytes)
    local cap = tonumber(max_bytes) or M.max_bytes()
    local directory = cache_dir()
    local entries, total = {}, 0
    for name in lfs.dir(directory) do
        if name ~= "." and name ~= ".." and not name:match("%.part$") then
            local path = directory .. "/" .. name
            if lfs.attributes(path, "mode") == "file" then
                local size = lfs.attributes(path, "size") or 0
                total = total + size
                entries[#entries + 1] = {
                    path = path,
                    size = size,
                    modified = lfs.attributes(path, "modification") or 0,
                }
            end
        end
    end
    table.sort(entries, function(a, b)
        if a.modified ~= b.modified then return a.modified < b.modified end
        return a.path < b.path
    end)
    local removed = 0
    for index = 1, #entries - 1 do
        if total <= cap then break end
        local entry = entries[index]
        os.remove(entry.path)
        total = total - entry.size
        removed = removed + entry.size
    end
    return total, removed
end

function M.clear(server)
    local directory = cache_dir()
    if lfs.attributes(directory, "mode") ~= "directory" then return end
    local prefix = M.scope(server) .. "-"
    for name in lfs.dir(directory) do
        if name:sub(1, #prefix) == prefix then
            os.remove(directory .. "/" .. name)
        end
    end
end

-- Deletes every cached cover for every server. Returns bytes removed.
function M.clear_all()
    local directory = cache_dir()
    local removed = 0
    if lfs.attributes(directory, "mode") ~= "directory" then return removed end
    for name in lfs.dir(directory) do
        if name ~= "." and name ~= ".." then
            local path = directory .. "/" .. name
            if lfs.attributes(path, "mode") == "file" then
                local size = lfs.attributes(path, "size") or 0
                if os.remove(path) then removed = removed + size end
            end
        end
    end
    return removed
end

-- Shared with the page cache so both accept the same decodable formats.
M.image_extension = image_extension

return M
