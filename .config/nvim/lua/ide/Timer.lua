-- Timer: periodic and delayed execution abstraction.
-- Wraps vim.uv timers into a clean API.
--
-- Usage:
--   local t = Timer.interval(1000, function() print('tick') end)
--   t:stop()
--
--   Timer.delay(500, function() print('delayed') end)

local Timer = Class('Timer')

---@param handle uv_timer_t
---@param desc string|nil
function Timer:init(handle, desc)
    self._handle = handle
    self._desc = desc or 'timer'
    self._active = true
end

--- Stop the timer and release the libuv handle (#1127).
--- handle:stop() pauses the timer but the handle stays open (event loop ref).
--- handle:close() releases the handle entirely — required for clean :qa.
function Timer:stop()
    if self._active and self._handle then
        self._handle:stop()
        -- Close the handle to release the libuv reference (#1127).
        -- pcall guards against double-close.
        pcall(self._handle.close, self._handle, function() end)
        self._active = false
    end
end

--- Whether the timer is still running.
---@return boolean
function Timer:is_active()
    return self._active
end

---@return string
function Timer:__tostring()
    return string.format('Timer(%s, %s)', self._desc, self._active and 'active' or 'stopped')
end

-- Class methods

--- Defer a function to the next event loop iteration.
---@param fn function
function Timer.defer(fn)
    vim.schedule(fn)
end


--- Create a repeating timer.
---@param interval_ms integer
---@param fn function
---@param desc string|nil
---@return Timer
function Timer.interval(interval_ms, fn, desc)
    local handle = vim.uv.new_timer()
    handle:start(interval_ms, interval_ms, vim.schedule_wrap(fn))
    return Timer(handle, desc)
end

--- Create a one-shot delayed timer.
---@param delay_ms integer
---@param fn function
---@param desc string|nil
---@return Timer
function Timer.delay(delay_ms, fn, desc)
    local handle = vim.uv.new_timer()
    local timer
    handle:start(delay_ms, 0, vim.schedule_wrap(function()
        fn()
        if timer then timer._active = false end
        handle:stop()
        -- Release the handle after a one-shot delay fires (#1127).
        pcall(handle.close, handle, function() end)
    end))
    timer = Timer(handle, desc)
    return timer
end

--- Create a debounced function with a cancel() method (#1080).
--- The returned object is callable (via __call) for backwards compatibility.
--- Call :cancel() or :stop() to discard a pending invocation and release the uv handle.
---@param wait_ms integer
---@param fn function
---@return table # callable debounce handle with cancel()/stop()/is_active() methods
function Timer.debounce(wait_ms, fn)
    local handle = vim.uv.new_timer()
    local active = true
    local obj
    obj = setmetatable({
        --- Cancel any pending invocation and release the underlying handle.
        cancel = function()
            if active then
                handle:stop()
                -- Release the handle to let the event loop drain (#1127).
                pcall(handle.close, handle, function() end)
                active = false
            end
        end,
        --- Alias for cancel() — matches Timer:stop() API.
        stop = function() obj:cancel() end,
        --- Whether a pending call may still fire.
        is_active = function() return active end,
    }, {
        __call = function(_, ...)
            if not active then return end
            local args = { ... }
            handle:stop()
            handle:start(wait_ms, 0, vim.schedule_wrap(function()
                handle:stop()
                fn(unpack(args))
            end))
        end,
    })
    return obj
end

return Timer
