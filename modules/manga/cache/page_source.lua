-- modules/manga/cache/page_source.lua
-- One interface for page images whether they come from the server or a
-- downloaded CBZ. Indexes are 1-based; get() returns a local decodable path.

local md5 = require("ffi/sha2").md5
local lfs = require("libs/libkoreader-lfs")
local util = require("util")

local Cbz = require("modules/manga/cache/cbz")
local PageCache = require("modules/manga/cache/pages")

local M = {}

local Source = {}
Source.__index = Source

local function malformed(message)
    return { kind = "malformed", message = message }
end

function Source:count()
    if self.kind == "cbz" then return #self.entries end
    return #self.pages
end

function Source:is_offline()
    return self.kind == "cbz"
end

function Source:get(index)
    index = tonumber(index)
    if not index then return nil, malformed("invalid page index") end
    index = math.floor(index)
    if index < 1 or index > self:count() then
        return nil, malformed("page index out of range")
    end
    if self.kind == "online" then
        local url = self.pages[index]
        if type(url) ~= "string" or url == "" then
            return nil, malformed("missing page url")
        end
        return PageCache.get(self.client, self.server, self.chapter_id, url)
    end

    local entry = self.entries[index]
    local directory = PageCache.chapter_dir(self.server, self.chapter_id)
    util.makePath(directory)
    local key = md5(self.path .. "\0" .. entry.name .. "\0" .. tostring(entry.size or ""))
    local destination = directory .. "/" .. key .. entry.ext
    if lfs.attributes(destination, "mode") == "file" then
        pcall(lfs.touch, destination)
        return destination
    end
    local ok, err = Cbz.extract(self.path, entry.name, destination)
    if not ok then return nil, err end
    return destination
end

function M.online(client, server, chapter_id, pages)
    return setmetatable({
        kind = "online",
        client = client,
        server = server,
        chapter_id = tostring(chapter_id),
        pages = type(pages) == "table" and pages or {},
    }, Source)
end

function M.cbz(path, server, chapter_id)
    local entries, err = Cbz.pages(path)
    if not entries then return nil, err end
    return setmetatable({
        kind = "cbz",
        path = path,
        server = server,
        chapter_id = tostring(chapter_id),
        entries = entries,
    }, Source)
end

return M
