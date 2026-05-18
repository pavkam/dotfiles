-- Splitter: manages multiple FramedWindows in a tiled layout.
-- Handles horizontal and vertical splits, resize, and focus cycling.
-- This is the foundation for multi-window support in the FramedWindow system.

local FramedWindow = require 'ide.FramedWindow'
local Window = require 'ide.Window'

local Splitter = Class('Splitter')

---@class SplitterOpts
---@field direction 'horizontal'|'vertical'
---@field ratio? number # 0-1, split ratio (default 0.5)

---@param opts? SplitterOpts
function Splitter:init(opts)
    opts = opts or {}
    self._direction = opts.direction or 'vertical'
    self._ratio = opts.ratio or 0.5
    self._frames = {} ---@type FramedWindow[]
    self._active = 1
end

--- Add a FramedWindow to the splitter.
---@param frame FramedWindow
function Splitter:add(frame)
    self._frames[#self._frames + 1] = frame
    frame:set_number(#self._frames)
end

--- Get the active frame.
---@return FramedWindow|nil
function Splitter:active_frame()
    return self._frames[self._active]
end

--- Cycle focus to the next frame.
function Splitter:cycle(dir)
    if #self._frames <= 1 then return end
    self._active = self._active + (dir or 1)
    if self._active > #self._frames then self._active = 1 end
    if self._active < 1 then self._active = #self._frames end

    local frame = self._frames[self._active]
    if frame and frame:is_valid() then
        local win = Window.get(frame:window_id())
        if win then win:focus() end
    end
end

--- Layout all frames within a given area.
---@param row integer
---@param col integer
---@param width integer
---@param height integer
function Splitter:layout(row, col, width, height)
    if #self._frames == 0 then return end

    if #self._frames == 1 then
        self._frames[1]:set_layout(row, col, width, height)
        return
    end

    local n = #self._frames
    if self._direction == 'vertical' then
        -- Distribute width evenly across all frames (#810: was only handling 2)
        -- Each frame has a 2-col border; total available = width - 2*(n-1) guard cols
        local frame_w = math.floor((width - 2 * (n - 1)) / n)
        local offset = col
        for i, frame in ipairs(self._frames) do
            -- Last frame gets remainder to fill exactly
            local fw = (i == n) and (col + width - offset - 2) or frame_w
            frame:set_layout(row, offset, fw, height)
            offset = offset + fw + 2
        end
    else
        -- Distribute height evenly across all frames
        local frame_h = math.floor((height - 2 * (n - 1)) / n)
        local offset = row
        for i, frame in ipairs(self._frames) do
            local fh = (i == n) and (row + height - offset - 2) or frame_h
            frame:set_layout(offset, col, width, fh)
            offset = offset + fh + 2
        end
    end
end

--- Set the split ratio.
---@param ratio number # 0-1
function Splitter:set_ratio(ratio)
    self._ratio = math.max(0.1, math.min(0.9, ratio))
end

--- Resize by delta.
---@param delta number # positive = grow first pane, negative = shrink
function Splitter:resize(delta)
    self:set_ratio(self._ratio + delta)
end

--- Close a specific frame.
---@param index integer
function Splitter:close_frame(index)
    local frame = self._frames[index]
    if frame then
        frame:close()
        table.remove(self._frames, index)
        -- Re-number remaining frames
        for i, f in ipairs(self._frames) do
            f:set_number(i)
        end
        if self._active > #self._frames then
            self._active = math.max(1, #self._frames)
        end
    end
end

--- Close all frames.
function Splitter:close_all()
    for _, frame in ipairs(self._frames) do
        frame:close()
    end
    self._frames = {}
    self._active = 1
end

--- Get frame count.
function Splitter:count()
    return #self._frames
end

function Splitter:__tostring()
    return string.format('Splitter(%s, %d frames, ratio=%.2f)',
        self._direction, #self._frames, self._ratio)
end

return Splitter
