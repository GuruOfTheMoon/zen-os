-- modules/manga/downloads/job.lua
-- One chapter download job: fetch the page list, download each page, pack a
-- stored CBZ and move it into the library folder. Runs in a child process
-- when started by the queue manager; tests inject a fake client.
local Client = require("modules/manga/api/client")
local queries = require("modules/manga/api/queries")
local models = require("modules/manga/api/models")
local Covers = require("modules/manga/cache/covers")
local Cbz = require("modules/manga/cache/cbz")
local pages = require("modules/manga/cache/pages")
local Paths = require("modules/manga/downloads/paths")
local ffiutil = require("ffi/util")

local M = {}

local function failure(kind, message)
    return { kind = kind, message = message }
end

-- opts: { server, client (optional, tests), chapter_id, destination,
--         comment, comic_info, temp_dir (optional) }
-- on_progress({ state = "downloading", percent, page, pages })
function M.run(opts, on_progress)
    opts = type(opts) == "table" and opts or {}
    local progress = type(on_progress) == "function" and on_progress or function() end
    local chapter_id = opts.chapter_id
    if chapter_id == nil or tostring(chapter_id) == "" then
        return nil, failure("malformed", "missing chapter id")
    end
    local destination = opts.destination
    if type(destination) ~= "string" or destination == ""
            or not Paths.is_cbz_path(destination) then
        return nil, failure("storage", "invalid download destination")
    end

    local client = opts.client
    if not client then
        local ok, created = pcall(Client.new, opts.server)
        if not ok or type(created) ~= "table" then
            return nil, failure("malformed", "missing manga client")
        end
        client = created
    end

    progress({ state = "downloading", percent = 0, page = 0, pages = 0 })
    local document, variables = queries.fetchChapterPages(chapter_id)
    local data, err = client:graphql(document, variables)
    if not data then return nil, err end
    local payload = models.chapter_pages_from_response(data)
    if not payload then return nil, failure("malformed", "unexpected page response") end
    if #payload.pages == 0 then return nil, failure("no_pages", "chapter has no pages") end
    local page_count = #payload.pages

    local temp_dir = opts.temp_dir or Paths.temp_dir(chapter_id)
    Paths.remove_tree(temp_dir)
    local ok_dir, dir_err = Paths.ensure_dir(temp_dir)
    if not ok_dir then
        return nil, failure("storage", dir_err or "could not create temporary folder")
    end
    local destination_dir = destination:match("^(.*)/[^/]+$")
    if destination_dir and destination_dir ~= "" then
        local ok_dest, dest_err = Paths.ensure_dir(destination_dir)
        if not ok_dest then
            Paths.remove_tree(temp_dir)
            return nil, failure("storage", dest_err or "could not create downloads folder")
        end
    end

    local function fail(job_err)
        Paths.remove_tree(temp_dir)
        return nil, job_err
    end

    progress({ state = "downloading", percent = 0, page = 0, pages = page_count })
    local width = math.max(4, #tostring(page_count))
    local files = {}
    for index, url in ipairs(payload.pages) do
        if type(url) ~= "string" or url == "" then
            return fail(failure("malformed", "missing page url"))
        end
        local base = temp_dir .. "/" .. string.format("%0" .. tostring(width) .. "d", index)
        local part = base .. ".part"
        os.remove(part)
        local page_path
        -- Pages already read online are in the page cache; copying them avoids
        -- downloading the chapter a second time.
        local cached = pages.cached_path(opts.server, tostring(chapter_id), url)
        local cached_ext = type(cached) == "string" and cached:match("%.[%w]+$") or nil
        if cached_ext then
            local candidate = base .. cached_ext
            if ffiutil.copyFile(cached, candidate) == nil then
                page_path = candidate
            end
        end
        if not page_path then
            local downloaded, download_err = client:download(url, part)
            if not downloaded then return fail(download_err) end
            local extension, why = Covers.image_extension(part)
            if not extension then
                if why == "unsupported" then
                    return fail(failure("unsupported", "unsupported page image"))
                end
                return fail(failure("malformed", "unrecognised page image"))
            end
            page_path = base .. extension
            if not os.rename(part, page_path) then
                os.remove(part)
                return fail(failure("storage", "could not store page image"))
            end
        end
        files[#files + 1] = page_path
        progress({
            state = "downloading",
            percent = math.floor(index * 100 / page_count),
            page = index,
            pages = page_count,
        })
    end

    local ok_write, write_err = Cbz.write(destination, files, {
        comment = opts.comment,
        comic_info = opts.comic_info,
    })
    if not ok_write then return fail(write_err) end
    local size = require("libs/libkoreader-lfs").attributes(destination, "size") or 0
    Paths.remove_tree(temp_dir)
    return {
        path = destination,
        bytes = tonumber(size) or 0,
        page_count = page_count,
    }
end

return M
