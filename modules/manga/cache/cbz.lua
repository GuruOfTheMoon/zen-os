-- Stored (uncompressed) CBZ writer/reader for downloaded manga chapters.
-- Archives get a zip comment carrying {source_id, manga_id, chapter_id} (the
-- Rakuyomi-origin marker ZenOS already understands) and ComicInfo.xml with
-- series/chapter metadata for the main Library.
local Archiver = require("ffi/archiver")
local lfs = require("libs/libkoreader-lfs")

local M = {}

local MAX_COMMENT_BYTES = 65535
-- Downloaded pages are capped at 12 MB; keep a margin for archives produced by
-- other tools without letting a malformed entry allocate unbounded memory.
local MAX_ENTRY_BYTES = 32 * 1024 * 1024
local IMAGE_EXTENSIONS = {
    jpg = true, jpeg = true, png = true, webp = true, gif = true,
}

local function trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
end

local function xml_escape(value)
    return (tostring(value or "")
        :gsub("&", "&amp;")
        :gsub("<", "&lt;")
        :gsub(">", "&gt;")
        :gsub('"', "&quot;")
        :gsub("'", "&apos;"))
end

local function format_number(value)
    local number = tonumber(value)
    if not number or number ~= number then return nil end
    if number == math.floor(number) then return tostring(math.floor(number)) end
    return (string.format("%.2f", number):gsub("0+$", ""):gsub("%.$", ""))
end

local function image_extension(path)
    local extension = type(path) == "string" and path:lower():match("%.([%w]+)$") or nil
    if extension and IMAGE_EXTENSIONS[extension] then return "." .. extension end
end

local function read_file(path)
    local file, err = io.open(path, "rb")
    if not file then return nil, tostring(err or "could not open file") end
    local data = file:read("*a")
    file:close()
    if type(data) ~= "string" then return nil, "could not read file" end
    return data
end

-- Appends a ZIP archive comment to a freshly written archive by updating the
-- EOCD comment-length field. Our writer never produces an existing comment.
local function append_zip_comment(path, comment)
    if type(comment) ~= "string" or comment == "" then return true end
    if #comment > MAX_COMMENT_BYTES then return nil, "zip comment is too long" end
    local file, open_err = io.open(path, "r+b")
    if not file then return nil, tostring(open_err or "could not open archive") end
    local size = file:seek("end")
    if not size or size <= 0 then
        file:close()
        return nil, "archive is empty"
    end
    local tail_len = math.min(size, MAX_COMMENT_BYTES + 22)
    file:seek("set", size - tail_len)
    local tail = file:read(tail_len)
    if type(tail) ~= "string" or #tail ~= tail_len then
        file:close()
        return nil, "could not read archive tail"
    end
    local eocd
    for pos = #tail - 21, 1, -1 do
        if tail:sub(pos, pos + 3) == "PK\005\006" then
            local len = (tail:byte(pos + 20) or 0) + (tail:byte(pos + 21) or 0) * 256
            if len == 0 and pos + 21 == #tail then
                eocd = pos
                break
            end
        end
    end
    if not eocd then
        file:close()
        return nil, "zip end record not found"
    end
    local length = #comment
    file:seek("set", size - tail_len + eocd + 19)
    file:write(string.char(length % 256, math.floor(length / 256)))
    file:seek("end")
    local ok, write_err = file:write(comment)
    local closed = file:close()
    if not ok or closed == nil then
        return nil, tostring(write_err or "could not write zip comment")
    end
    return true
end

-- Builds ComicInfo.xml for fields { series, title, number, writer, language,
-- page_count }. Fields supported by common/comic_info.lua are listed first.
function M.comic_info(fields)
    fields = type(fields) == "table" and fields or {}
    local lines = {
        '<?xml version="1.0" encoding="utf-8"?>',
        '<ComicInfo xmlns:xsd="http://www.w3.org/2001/XMLSchema">',
    }
    local function add(tag, value)
        value = trim(value)
        if value ~= "" then
            lines[#lines + 1] = "  <" .. tag .. ">" .. xml_escape(value) .. "</" .. tag .. ">"
        end
    end
    add("Title", fields.title)
    add("Series", fields.series)
    add("Number", format_number(fields.number))
    add("Writer", fields.writer)
    add("LanguageISO", fields.language)
    local pages = tonumber(fields.page_count)
    if pages and pages > 0 and pages == math.floor(pages) then
        add("PageCount", tostring(math.floor(pages)))
    end
    lines[#lines + 1] = "</ComicInfo>"
    return table.concat(lines, "\n") .. "\n"
end

-- Writes pages (local image paths) as stored ZIP entries in order, then
-- ComicInfo.xml and the optional zip comment. Writes destination.part and
-- renames it only after the archive is complete.
function M.write(destination, pages, opts)
    opts = type(opts) == "table" and opts or {}
    if type(destination) ~= "string" or destination == "" then
        return nil, { kind = "storage", message = "invalid download path" }
    end
    if type(pages) ~= "table" or #pages == 0 then
        return nil, { kind = "malformed", message = "no pages to archive" }
    end
    local temporary = destination .. ".part"
    os.remove(temporary)
    local writer = Archiver.Writer:new()
    if not writer:open(temporary, "zip") then
        return nil, { kind = "storage", message = writer.err or "could not create archive" }
    end
    if not writer:setZipCompression("store") then
        local err = writer.err or "could not store archive uncompressed"
        writer:close()
        os.remove(temporary)
        return nil, { kind = "storage", message = err }
    end
    local failed
    local width = math.max(4, #tostring(#pages))
    for index, page in ipairs(pages) do
        local path = type(page) == "table" and page.path or page
        local extension = type(page) == "table" and page.ext or image_extension(path)
        if not extension or extension == "" then
            failed = { kind = "malformed", message = "unsupported page image" }
            break
        end
        local data, read_err = read_file(path)
        if not data then
            failed = { kind = "storage", message = read_err }
            break
        end
        local name = string.format("%0" .. tostring(width) .. "d", index) .. extension
        if not writer:addFileFromMemory(name, data) then
            failed = { kind = "storage", message = writer.err or "could not write archive entry" }
            break
        end
    end
    if not failed and type(opts.comic_info) == "string" and opts.comic_info ~= "" then
        if not writer:addFileFromMemory("ComicInfo.xml", opts.comic_info) then
            failed = { kind = "storage", message = writer.err or "could not write archive metadata" }
        end
    end
    writer:close()
    if failed then
        os.remove(temporary)
        return nil, failed
    end
    local ok_comment, comment_err = append_zip_comment(temporary, opts.comment)
    if not ok_comment then
        os.remove(temporary)
        return nil, { kind = "storage", message = comment_err }
    end
    if not os.rename(temporary, destination) then
        os.remove(destination)
        if not os.rename(temporary, destination) then
            os.remove(temporary)
            return nil, { kind = "storage", message = "could not move archive into place" }
        end
    end
    return true
end

-- Returns image entries in archive order: { name, ext, size, index }. Our
-- downloads store pages 0001, 0002, ... in order, so archive order is page
-- order for everything this module writes.
function M.pages(path)
    if type(path) ~= "string" or path == "" or lfs.attributes(path, "mode") ~= "file" then
        return nil, { kind = "not_found", message = "download file not found" }
    end
    local reader = Archiver.Reader:new()
    if not reader:open(path) then
        return nil, { kind = "malformed", message = reader.err or "could not open archive" }
    end
    local entries = {}
    local ok, err = pcall(function()
        for entry in reader:iterate() do
            if entry.mode == "file" then
                local name = entry.path
                local base = name:match("([^/]+)$") or name
                local extension = image_extension(name)
                if extension and base:sub(1, 2) ~= "._" and not name:find("__MACOSX/", 1, true) then
                    entries[#entries + 1] = {
                        name = name,
                        ext = extension,
                        size = tonumber(entry.size),
                        index = entry.index,
                    }
                end
            end
        end
    end)
    pcall(reader.close, reader)
    if not ok then
        return nil, { kind = "malformed", message = tostring(err) }
    end
    if #entries == 0 then
        return nil, { kind = "no_pages", message = "archive contains no page images" }
    end
    return entries
end

-- Extracts one archive entry to destination (atomic via destination.part).
function M.extract(path, entry_name, destination)
    if type(entry_name) ~= "string" or entry_name == "" then
        return nil, { kind = "malformed", message = "missing archive entry" }
    end
    if type(destination) ~= "string" or destination == "" then
        return nil, { kind = "storage", message = "invalid page destination" }
    end
    local reader = Archiver.Reader:new()
    if not reader:open(path) then
        return nil, { kind = "malformed", message = reader.err or "could not open archive" }
    end
    local entry
    local ok_scan = pcall(function()
        for item in reader:iterate() do
            if item.mode == "file" and item.path == entry_name then
                entry = item
                break
            end
        end
    end)
    if not ok_scan or not entry then
        pcall(reader.close, reader)
        return nil, { kind = "malformed", message = "page entry not found in archive" }
    end
    if tonumber(entry.size) and tonumber(entry.size) > MAX_ENTRY_BYTES then
        pcall(reader.close, reader)
        return nil, { kind = "too_large", message = "page image is too large" }
    end
    local ok_extract, data = pcall(reader.extractToMemory, reader, entry_name)
    pcall(reader.close, reader)
    if not ok_extract or type(data) ~= "string" or #data == 0 then
        return nil, { kind = "malformed", message = "could not extract page image" }
    end
    local temporary = destination .. ".part"
    local file, open_err = io.open(temporary, "wb")
    if not file then
        return nil, { kind = "storage", message = tostring(open_err or "could not save page image") }
    end
    local wrote, write_err = file:write(data)
    local closed = file:close()
    if not wrote or closed == nil or not os.rename(temporary, destination) then
        os.remove(temporary)
        return nil, { kind = "storage", message = tostring(write_err or "could not save page image") }
    end
    return true
end

-- Returns the trailing zip comment, or nil.
function M.comment(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local size = file:seek("end")
    if not size or size <= 0 then
        file:close()
        return nil
    end
    local tail_len = math.min(size, MAX_COMMENT_BYTES + 22)
    file:seek("set", size - tail_len)
    local tail = file:read(tail_len)
    file:close()
    if type(tail) ~= "string" then return nil end
    for pos = #tail - 21, 1, -1 do
        if tail:sub(pos, pos + 3) == "PK\005\006" then
            local len = (tail:byte(pos + 20) or 0) + (tail:byte(pos + 21) or 0) * 256
            if len > 0 and pos + 21 + len == #tail then
                return tail:sub(pos + 22, pos + 21 + len)
            end
        end
    end
end

return M
