-- Pure reader helpers: reading order, resume page, continue target, RTL tap
-- mapping and progress math. Keeping these out of the screen makes the page
-- and read-state rules testable without a UI runtime.
local _ = require("gettext")

local chapters_model = require("modules/manga/ui/chapters_model")

local M = {}

-- A single paged image is capped at ten screens tall so a webtoon-sized page
-- cannot exhaust RAM; M5 adds sliced long-strip rendering.
M.MAX_SCREEN_HEIGHTS = 10
-- The server's lastReadAt can land a few seconds after our local save when a
-- queued push flushes on close. On the same page, keep the exact local offset.
M.POSITION_CLOCK_TOLERANCE = 60

local function as_int(value)
    local number = tonumber(value)
    if number == nil or number ~= number then return nil end
    return math.floor(number)
end

function M.clamp_page(page, page_count)
    local current = as_int(page) or 0
    if current < 0 then current = 0 end
    local count = as_int(page_count)
    if count and count > 0 and current > count - 1 then current = count - 1 end
    return current
end

-- 0-based page to open. A read chapter starts over; an in-progress chapter
-- resumes at its saved page.
function M.resume_page(chapter, page_count)
    if type(chapter) ~= "table" or chapter.is_read then return 0 end
    return M.clamp_page(as_int(chapter.last_page_read) or 0,
        page_count or chapter.page_count)
end

-- Fit-width dimensions, capped at MAX_SCREEN_HEIGHTS screens tall (the width
-- shrinks only for those extreme pages). Returns nil for invalid sizes.
-- In "page" fit mode the whole image fits inside the screen instead.
function M.page_dimensions(orig_w, orig_h, max_w, max_h, fit)
    orig_w, orig_h = tonumber(orig_w) or 0, tonumber(orig_h) or 0
    max_w, max_h = tonumber(max_w) or 0, tonumber(max_h) or 0
    if orig_w <= 0 or orig_h <= 0 or max_w <= 0 or max_h <= 0 then return nil end
    if fit == "page" then
        local scale = math.min(max_w / orig_w, max_h / orig_h)
        return math.max(1, math.floor(orig_w * scale + 0.5)),
            math.max(1, math.floor(orig_h * scale + 0.5))
    end
    local scale = max_w / orig_w
    local target_w = math.max(1, math.floor(orig_w * scale + 0.5))
    local target_h = math.max(1, math.floor(orig_h * scale + 0.5))
    local cap = max_h * M.MAX_SCREEN_HEIGHTS
    if target_h > cap then
        local width_scale = cap / orig_h
        target_w = math.max(1, math.floor(orig_w * width_scale + 0.5))
        target_h = cap
    end
    return target_w, target_h
end

-- Exact position to open for a chapter: a read chapter restarts, a newer local
-- position (long-strip offset included) wins over the server page, otherwise
-- fall back to the server/pending resume page.
function M.resume_position(chapter, page_count, position)
    if type(chapter) ~= "table" or chapter.is_read then
        return { page = 0, offset = 0, source = "restart" }
    end
    local pos_at = type(position) == "table" and as_int(position.read_at) or nil
    local chapter_at = as_int(chapter.last_read_at) or 0
    local count = page_count or chapter.page_count
    local chapter_page = M.clamp_page(chapter.last_page_read, count)
    local local_page = type(position) == "table" and M.clamp_page(position.page, count) or 0
    local same_page = position ~= nil and local_page == chapter_page
    if pos_at and pos_at > 0 and (pos_at >= chapter_at
            or (same_page and pos_at >= chapter_at - M.POSITION_CLOCK_TOLERANCE)) then
        return {
            page = local_page,
            offset = math.max(0, as_int(position.offset) or 0),
            source = "position",
        }
    end
    return {
        page = M.resume_page(chapter, count),
        offset = 0,
        source = "chapter",
    }
end

-- Groups in reading order (oldest chapter first).
function M.ordered_groups(chapters)
    return chapters_model.groups(chapters, "oldest")
end

local function in_progress_version(group)
    local best, best_at
    for _i, chapter in ipairs(group.versions or {}) do
        if not chapter.is_read and ((as_int(chapter.last_page_read) or 0) > 0
                or (as_int(chapter.last_read_offset) or 0) > 0) then
            local at = as_int(chapter.last_read_at) or 0
            if not best or at > best_at then
                best, best_at = chapter, at
            end
        end
    end
    return best
end

-- Where tapping a chapter row should start. Prefers the in-progress version
-- of the group (newest last_read_at, primary wins ties), else the primary
-- version from page 0.
function M.group_target(group)
    if type(group) ~= "table" then return nil end
    local primary = group.primary or (group.versions and group.versions[1])
    if type(primary) ~= "table" then return nil end
    local in_progress = in_progress_version(group)
    -- An unread in-progress version wins even when another version of the
    -- group is already marked read; otherwise its resume position would be lost.
    if in_progress then
        return {
            chapter = in_progress,
            page = M.resume_page(in_progress),
            in_progress = true,
            last_read_at = as_int(in_progress.last_read_at) or 0,
        }
    end
    return { chapter = primary, page = 0, in_progress = false, last_read_at = 0 }
end

-- Picks the "Continue" target: the in-progress group with the newest
-- last_read_at. With nothing in progress it returns the first unread group
-- ("Read"), or the first chapter when everything is read.
function M.continue_target(chapters)
    local groups = M.ordered_groups(chapters)
    if #groups == 0 then return nil end

    local best, best_index, best_at
    for index, group in ipairs(groups) do
        local target = M.group_target(group)
        if target and target.in_progress then
            local at = target.last_read_at or 0
            if not best or at > best_at then
                best, best_index, best_at = target, index, at
            end
        end
    end
    if best then
        return {
            groups = groups,
            group_index = best_index,
            chapter = best.chapter,
            page = best.page,
            in_progress = true,
            label = _("Continue"),
        }
    end

    for index, group in ipairs(groups) do
        if not group.read then
            local target = M.group_target(group)
            return {
                groups = groups,
                group_index = index,
                chapter = target.chapter,
                page = 0,
                in_progress = false,
                label = _("Read"),
            }
        end
    end

    local target = M.group_target(groups[1])
    return {
        groups = groups,
        group_index = 1,
        chapter = target.chapter,
        page = 0,
        in_progress = false,
        label = _("Read"),
    }
end

-- Returns the group index containing chapter_id, or nil.
function M.find_group(groups, chapter_id)
    local wanted = tostring(chapter_id)
    for index, group in ipairs(groups or {}) do
        for _i, chapter in ipairs(group.versions or {}) do
            if tostring(chapter.id) == wanted then
                return index, group, chapter
            end
        end
    end
end

-- Step to an adjacent chapter in reading order; nil at either end.
function M.adjacent_group(groups, index, delta)
    if type(groups) ~= "table" or type(index) ~= "number" then return nil end
    local target = index + (tonumber(delta) or 0)
    if target < 1 or target > #groups then return nil end
    return target, groups[target]
end

-- tap_action(zone, rtl): left tap is "next" in RTL (manga) and "prev" in LTR.
function M.tap_action(zone, rtl)
    if zone == "middle" then return "hud" end
    if zone ~= "left" and zone ~= "right" then return nil end
    local forward = zone == "left"
    if rtl == false then forward = not forward end
    return forward and "next" or "prev"
end

-- Progress after the reader lands on page. Read state is sticky (re-reading a
-- finished chapter does not unmark it); reaching the last page marks it read.
function M.progress_after(chapter, page, page_count)
    local count = as_int(page_count)
    local current = M.clamp_page(page, count)
    local at_end = count ~= nil and count > 0 and current >= count - 1
    local was_read = type(chapter) == "table" and chapter.is_read == true
    local is_read = was_read or at_end
    return {
        page = current,
        is_read = is_read,
        completed = is_read,
        at_end = at_end,
    }
end

return M
