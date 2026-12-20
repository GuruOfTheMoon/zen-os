-- Two-line chapter row: title + read marker on top, scanlator/date/versions
-- below. Tap and hold callbacks receive the chapter group. An optional
-- download state/label sits at the right of the meta line; tapping it calls
-- on_download(group) instead of on_tap(group).
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local icons = require("common/inline_icon_map")
local _ = require("gettext")

local Screen = Device.screen

local ChapterRow = InputContainer:extend{}

local function download_label(download)
    if type(download) ~= "table" then return icons.download end
    if download.state == "queued" then return _("Queued") end
    if download.state == "downloading" then
        local percent = tonumber(download.percent) or 0
        return percent > 0 and (tostring(math.floor(percent)) .. "%") or _("Starting…")
    end
    if download.state == "done" then return _("Downloaded") end
    return _("Failed")
end

function ChapterRow:init()
    local width, height = self.width, self.height
    self.dimen = Geom:new{ x = 0, y = 0, w = width, h = height }
    local pad_x = Screen:scaleBySize(16)
    local gap = Screen:scaleBySize(10)
    local marker_w = Screen:scaleBySize(34)
    local content_w = math.max(1, width - pad_x * 2)
    self._pad_x = pad_x
    self._download = nil
    self._download_zone_w = 0
    if type(self.on_download) == "function" then
        self._download = TextWidget:new{
            text = download_label(self.download),
            face = Font:getFace("smallinfofont", 15),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            padding = 0,
        }
        local label_w = self._download:getSize().w
        self._download_zone_w = math.max(label_w + Screen:scaleBySize(16),
            Screen:scaleBySize(56))
    end
    self._title = TextWidget:new{
        text = self.title or "",
        face = Font:getFace("cfont", 19),
        bold = self.read == true,
        max_width = math.max(1, content_w - marker_w - gap),
        truncate_with_ellipsis = true,
        padding = 0,
    }
    self._marker = type(self.marker) == "string" and self.marker ~= ""
        and TextWidget:new{
            text = self.marker,
            face = Font:getFace("cfont", 18),
            bold = true,
            padding = 0,
        } or nil
    local meta_w = content_w
    if self._download_zone_w > 0 then
        meta_w = math.max(1, content_w - math.min(content_w - 1,
            self._download_zone_w + gap))
    end
    self._meta = TextWidget:new{
        text = self.meta or "",
        face = Font:getFace("smallinfofont", 14),
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        max_width = meta_w,
        truncate_with_ellipsis = true,
        padding = 0,
    }
    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
        Hold = { GestureRange:new{ ges = "hold", range = self.dimen } },
    }
end

function ChapterRow:paintTo(bb, x, y)
    self.dimen.x, self.dimen.y = x, y
    bb:paintRect(x, y, self.dimen.w, self.dimen.h, Blitbuffer.COLOR_WHITE)
    local pad_x = self._pad_x
    local title_size = self._title:getSize()
    local meta_size = self._meta:getSize()
    local inner_gap = Screen:scaleBySize(2)
    local block_h = title_size.h + inner_gap + meta_size.h
    local top = y + math.max(Screen:scaleBySize(4), math.floor((self.dimen.h - block_h) / 2))
    self._title:paintTo(bb, x + pad_x, top)
    if self._marker then
        local marker_size = self._marker:getSize()
        self._marker:paintTo(bb,
            x + self.dimen.w - pad_x - marker_size.w,
            top + math.floor((title_size.h - marker_size.h) / 2))
    end
    self._meta:paintTo(bb, x + pad_x, top + title_size.h + inner_gap)
    if self._download then
        local download_size = self._download:getSize()
        self._download:paintTo(bb,
            x + self.dimen.w - pad_x - download_size.w,
            top + title_size.h + inner_gap
                + math.floor((meta_size.h - download_size.h) / 2))
    end
    bb:paintRect(x + pad_x, y + self.dimen.h - 1,
        math.max(1, self.dimen.w - 2 * pad_x), 1, Blitbuffer.COLOR_LIGHT_GRAY)
end

function ChapterRow:onTap(_, ges)
    if self._download_zone_w > 0 and type(self.on_download) == "function"
            and ges and ges.pos and type(ges.pos.x) == "number" then
        local relative_x = ges.pos.x - (self.dimen.x or 0)
        if relative_x >= self.dimen.w - self._download_zone_w then
            self.on_download(self.group)
            return true
        end
    end
    if type(self.on_tap) == "function" then self.on_tap(self.group) end
    return true
end

function ChapterRow:onHold()
    if type(self.on_hold) == "function" then self.on_hold(self.group) end
    return true
end

return ChapterRow
