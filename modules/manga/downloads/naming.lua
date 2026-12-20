-- modules/manga/downloads/naming.lua
-- Pure CBZ filename helpers: safe for Kindle/exFAT, readable in the library.

local M = {}

local MAX_SERIES_BYTES = 60
local MAX_CHAPTER_BYTES = 100
local MAX_BASENAME_BYTES = 180

local function trim(value)
    return (tostring(value or ""):match("^%s*(.-)%s*$")) or ""
end

-- Keeps whole UTF-8 sequences when truncating by bytes.
local function utf8_truncate(value, max_bytes)
    if type(value) ~= "string" or #value <= max_bytes then return value end
    local limit = math.max(0, math.floor(max_bytes))
    while limit > 0 do
        local byte = value:byte(limit + 1)
        if not byte or byte < 0x80 or byte >= 0xC0 then break end
        limit = limit - 1
    end
    return value:sub(1, limit)
end

-- Removes path separators, reserved characters and control characters, and
-- trims dots/spaces (invalid or awkward at the end of Windows/Kindle names).
function M.sanitize(value, max_bytes)
    if type(value) ~= "string" then return "" end
    local clean = value:gsub("[%c]", " ")
        :gsub('[<>:"/\\|%?%*]', " ")
        :gsub("%s+", " ")
    clean = trim(clean)
    clean = clean:gsub("^[%.%s]+", ""):gsub("[%.%s]+$", "")
    if max_bytes then
        clean = utf8_truncate(clean, max_bytes)
        clean = clean:gsub("[%.%s]+$", "")
    end
    return clean
end

local function format_number(value)
    local number = tonumber(value)
    if not number or number ~= number then return nil end
    if number == math.floor(number) then return tostring(math.floor(number)) end
    return (string.format("%.2f", number):gsub("0+$", ""):gsub("%.$", ""))
end

-- <Series> - <Ch. N / chapter title>.cbz, e.g.
-- "The Former Pastor’s Otherworldly Life - Ch. 1.cbz".
function M.filename(meta)
    meta = type(meta) == "table" and meta or {}
    local series = M.sanitize(meta.series_title, MAX_SERIES_BYTES)
    if series == "" then series = "Manga" end
    local chapter = M.sanitize(meta.chapter_title, MAX_CHAPTER_BYTES)
    if chapter == "" then
        local number = format_number(meta.chapter_number)
        if number then
            chapter = "Ch. " .. number
        else
            local id = tostring(meta.chapter_id or "")
            chapter = id ~= "" and ("Chapter " .. id) or "Chapter"
        end
        chapter = M.sanitize(chapter, MAX_CHAPTER_BYTES)
    end
    local separator = " - "
    local room = MAX_BASENAME_BYTES - #series - #separator - 4
    if room < 16 then room = 16 end
    chapter = utf8_truncate(chapter, room):gsub("[%.%s]+$", "")
    if chapter == "" then chapter = "Chapter" end
    return series .. separator .. chapter .. ".cbz"
end

M.utf8_truncate = utf8_truncate

return M
