local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")

local M = {}

-- Runs a blocking request behind a painted status message. M1 accepts the
-- short UI stall; later milestones can move this into a worker.
function M.run(text, fn)
    local message = InfoMessage:new{ text = text }
    UIManager:show(message)
    UIManager:forceRePaint()
    local ok, first, second = pcall(fn)
    UIManager:close(message)
    UIManager:forceRePaint()
    if not ok then error(first, 0) end
    return first, second
end

return M
