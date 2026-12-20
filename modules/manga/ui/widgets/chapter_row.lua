-- Two-line chapter row: title + read marker on top, scanlator/date/versions
-- below. Tap and hold callbacks receive the chapter group.
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")

local Screen = Device.screen

local ChapterRow = InputContainer:extend{}

function ChapterRow:init()
    local width, height = self.width, self.height
    self.dimen = Geom:new{ x = 0, y = 0, w = width, h = height }
    local pad_x = Screen:scaleBySize(16)
    local gap = Screen:scaleBySize(10)
    local marker_w = Screen:scaleBySize(34)
    local content_w = math.max(1, width - pad_x * 2)
    self._pad_x = pad_x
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
    self._meta = TextWidget:new{
        text = self.meta or "",
        face = Font:getFace("smallinfofont", 14),
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        max_width = content_w,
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
    bb:paintRect(x + pad_x, y + self.dimen.h - 1,
        math.max(1, self.dimen.w - 2 * pad_x), 1, Blitbuffer.COLOR_LIGHT_GRAY)
end

function ChapterRow:onTap()
    if type(self.on_tap) == "function" then self.on_tap(self.group) end
    return true
end

function ChapterRow:onHold()
    if type(self.on_hold) == "function" then self.on_hold(self.group) end
    return true
end

return ChapterRow
