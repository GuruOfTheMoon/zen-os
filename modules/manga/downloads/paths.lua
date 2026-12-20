-- modules/manga/downloads/paths.lua
-- Download destinations (library folder), temporary page/status files and
-- small filesystem helpers shared by the download job and queue manager.

local lfs = require("libs/libkoreader-lfs")
local util = require("util")
local md5 = require("ffi/sha2").md5

local M = {}

local CACHE_DIR_NAME = "zen-manga-downloads"

local function trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
end

local function normalize_dir(path)
    if type(path) ~= "string" then return nil end
    path = trim(path):gsub("/+$", "")
    if path == "" then return nil end
    return path
end

-- The KOReader library root (configured home_dir or the device default).
function M.home_dir()
    local ok_paths, paths = pcall(require, "common/paths")
    if ok_paths and type(paths) == "table" and type(paths.getHomeDir) == "function" then
        local ok_home, home = pcall(paths.getHomeDir)
        if ok_home then
            home = normalize_dir(home)
            if home then return home end
        end
    end
    local ok_device, Device = pcall(require, "device")
    if ok_device and type(Device) == "table" then
        local home = normalize_dir(Device.home_dir)
        if home then return home end
    end
end

-- Configured downloads folder ("" means the default <library>/Manga).
function M.configured_dir(config)
    local manga = type(config) == "table" and config.manga or nil
    local downloads = type(manga) == "table" and manga.downloads or nil
    local directory = type(downloads) == "table" and downloads.directory or nil
    return type(directory) == "string" and trim(directory) or ""
end

function M.download_dir(config)
    local custom = M.configured_dir(config)
    local home = M.home_dir()
    if custom ~= "" then
        if custom:sub(1, 1) ~= "/" then
            if not home then return nil, "library folder unavailable" end
            custom = home .. "/" .. custom
        end
        return normalize_dir(custom)
    end
    if not home then return nil, "library folder unavailable" end
    return home .. "/Manga"
end

function M.ensure_dir(path)
    if type(path) ~= "string" or path == "" then return nil, "invalid folder" end
    if lfs.attributes(path, "mode") == "directory" then return true end
    local ok, _, err = pcall(util.makePath, path)
    if not ok then return nil, "could not create folder" end
    if lfs.attributes(path, "mode") ~= "directory" then
        return nil, tostring(err or "could not create folder")
    end
    return true
end

local function safe_id(value)
    -- Hash so ids that differ only in punctuation cannot share temp/status
    -- files, and no raw id can escape the cache dir.
    return md5(tostring(value or ""))
end

function M.cache_root()
    local DataStorage = require("datastorage")
    return DataStorage:getDataDir() .. "/cache/" .. CACHE_DIR_NAME
end

function M.temp_dir(chapter_id)
    return M.cache_root() .. "/" .. safe_id(chapter_id)
end

function M.status_path(chapter_id)
    return M.cache_root() .. "/" .. safe_id(chapter_id) .. ".status"
end

function M.remove_tree(path)
    local mode = lfs.attributes(path, "mode")
    if mode == "directory" then
        for name in lfs.dir(path) do
            if name ~= "." and name ~= ".." then
                M.remove_tree(path .. "/" .. name)
            end
        end
        lfs.rmdir(path)
    elseif mode then
        os.remove(path)
    end
end

-- Removes the temporary page directory and status file for one chapter.
function M.cleanup(chapter_id)
    M.remove_tree(M.temp_dir(chapter_id))
    os.remove(M.status_path(chapter_id))
end

-- Removes every temporary download directory/status file (startup recovery).
function M.cleanup_all()
    M.remove_tree(M.cache_root())
end

function M.is_cbz_path(path)
    return type(path) == "string" and path:lower():sub(-4) == ".cbz"
end

return M
