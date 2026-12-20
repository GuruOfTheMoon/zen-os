local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local ImageWidget = require("ui/widget/imagewidget")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local Screen = Device.screen

local CoverCell = InputContainer:extend{}

function CoverCell:init()
    self.dimen = Geom:new{ x = 0, y = 0, w = self.width, h = self.height }
    local cover_w, cover_h = self.cover_width, self.cover_height
    self._cover_w, self._cover_h = cover_w, cover_h

    local placeholder = FrameContainer:new{
        width = cover_w,
        height = cover_h,
        padding = 0,
        bordersize = 1,
        background = Blitbuffer.COLOR_LIGHT_GRAY,
        CenterContainer:new{
            dimen = Geom:new{ w = math.max(1, cover_w - 2), h = math.max(1, cover_h - 2) },
            TextWidget:new{
                text = "…",
                face = Font:getFace("smallinfofont", 18),
                padding = 0,
            },
        },
    }
    self._cover_box = CenterContainer:new{
        dimen = Geom:new{ w = cover_w, h = cover_h },
        placeholder,
    }
    local group = VerticalGroup:new{
        self._cover_box,
        VerticalSpan:new{ width = Screen:scaleBySize(4) },
        TextBoxWidget:new{
            text = self.title or "",
            face = Font:getFace("smallinfofont", 14),
            width = cover_w,
            height = self.title_height or Screen:scaleBySize(40),
            height_overflow_show_ellipsis = true,
        },
    }
    if type(self.subtitle) == "string" and self.subtitle ~= "" then
        group[#group + 1] = TextWidget:new{
            text = self.subtitle,
            face = Font:getFace("smallinfofont", 13),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = cover_w,
            truncate_with_ellipsis = true,
            padding = 0,
        }
    end
    self[1] = group
    self.ges_events = {
        Tap = { GestureRange:new{ ges = "tap", range = self.dimen } },
    }
end

function CoverCell:onTap()
    if type(self.on_tap) == "function" then self.on_tap() end
    return true
end

function CoverCell:setCover(path)
    if type(path) ~= "string" or path == "" then return end
    local old = self._cover_box[1]
    if old then old:free() end
    self._cover_box[1] = ImageWidget:new{
        file = path,
        file_do_cache = true,
        width = self._cover_w,
        height = self._cover_h,
        scale_factor = 0,
    }
end

return CoverCell
