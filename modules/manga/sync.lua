-- modules/manga/sync.lua
-- Pushes queued chapter read-state changes to Suwayomi. Transport failures
-- keep the queue for the next attempt; GraphQL rejections (e.g. a chapter the
-- server no longer knows) are dropped so they cannot block later pushes.

local progress = require("modules/manga/store/progress")
local queries = require("modules/manga/api/queries")
local logger = require("common/zen_logger").new("manga_sync")

local M = {}

local function failure(message)
    return { kind = "malformed", message = message }
end

-- Pending entries with the same patch are sent in one updateChapters call, so
-- marking every version of a grouped chapter read is a single request.
local function batches(pushes)
    local order, by_key = {}, {}
    for _i, push in ipairs(pushes) do
        local page = math.max(0, math.floor(tonumber(push.page) or 0))
        local key = (push.is_read and "1" or "0") .. ":" .. tostring(page)
        local batch = by_key[key]
        if not batch then
            batch = { is_read = push.is_read == true, page = page, pushes = {} }
            by_key[key] = batch
            order[#order + 1] = batch
        end
        batch.pushes[#batch.pushes + 1] = push
    end
    return order
end

--- Pushes queued read-state changes, oldest batch first.
-- Returns pushed, remaining, err. `remaining` counts entries still queued;
-- `err` is the last error (transport failure or GraphQL rejection), if any.
function M.flush(client)
    if type(client) ~= "table" or type(client.graphql) ~= "function" then
        return 0, nil, failure("missing manga client")
    end
    local pushes, pending_err = progress.pending_pushes()
    if not pushes then
        return 0, nil, failure(tostring(pending_err))
    end
    local remaining = #pushes
    local pushed = 0
    local last_error
    for _i, batch in ipairs(batches(pushes)) do
        local ids = {}
        for _j, push in ipairs(batch.pushes) do
            local id = tonumber(push.chapter_id)
            if id then ids[#ids + 1] = math.floor(id) end
        end
        if #ids > 0 then
            local document, variables = queries.updateChapters(ids, {
                isRead = batch.is_read,
                lastPageRead = batch.page,
            })
            local data, err = client:graphql(document, variables)
            if data then
                for _j, push in ipairs(batch.pushes) do
                    local ok, clear_err = progress.clear_push(push.chapter_id)
                    if not ok then
                        return pushed, remaining, failure(tostring(clear_err))
                    end
                    remaining = remaining - 1
                    pushed = pushed + 1
                end
            elseif err and err.kind == "graphql" then
                logger.warn("dropping rejected read-state push:",
                    type(err.message) == "string" and err.message or "GraphQL error")
                last_error = err
                for _j, push in ipairs(batch.pushes) do
                    local ok = progress.clear_push(push.chapter_id)
                    if ok then remaining = remaining - 1 end
                end
            else
                return pushed, remaining, err
            end
        else
            -- Entries without a numeric chapter id can never be pushed.
            for _j, push in ipairs(batch.pushes) do
                local ok = progress.clear_push(push.chapter_id)
                if ok then remaining = remaining - 1 end
            end
        end
    end
    return pushed, remaining, last_error
end

return M
