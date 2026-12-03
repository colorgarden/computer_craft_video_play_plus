--[[- clock.lua —— 高精度时间源

为什么不能用 os.clock
--------------------
CC: Tweaked 的 os.clock 实现是（OSAPI.java:273）：

    return clock * 0.05;

它按服务器 tick 计数，**精度只有 50ms**。而本项目默认 20fps，
每帧间隔就是 50ms —— 用 os.clock 算播放进度，误差和帧长同量级，
追帧逻辑会剧烈抖动（该画第 N 帧时算出来是 N±1）。

用 os.epoch("utc")
------------------
os.epoch("utc") 返回 Unix 毫秒时间戳（long），精度是 1ms。
用它算播放进度，20fps 下每帧有 50 个时间采样点，足够稳定。

注意：
  * os.epoch 可能在服务端时间跳变（NTP 校时）时倒退，所以这里做了
    单调化处理：记录上次返回值，若倒退就用上次值。
  * 启动时把毫秒时间戳缓存成基准，避免每次调用 os.epoch（有微小开销）。
]]

local M = {}

-- 毫秒时间源
local function rawMillis()
    if os.epoch then
        local ok, ms = pcall(os.epoch, "utc")
        if ok and type(ms) == "number" then
            return ms
        end
    end
    -- 退化：os.clock 精度低，但至少能工作
    return os.clock() * 1000
end

local lastRaw = rawMillis()
local monotonicOffset = 0

--- 单调递增的毫秒时间
function M.millis()
    local raw = rawMillis()
    if raw < lastRaw then
        -- 时间倒退（NTP 校时 / 服务器重启），用偏移补偿
        monotonicOffset = monotonicOffset + (lastRaw - raw)
    end
    lastRaw = raw
    return raw + monotonicOffset
end

--- 单调递增的秒（浮点）
function M.seconds()
    return M.millis() / 1000
end

--- 创建一个秒表：调用 stopwatch() 返回一个函数，每次调用返回经过的秒数
function M.stopwatch()
    local t0 = M.millis()
    return function()
        return (M.millis() - t0) / 1000
    end
end

--- 便于测试注入：替换毫秒时间源（传 nil 恢复默认）
--- 注意：不重置 lastRaw / monotonicOffset —— 单调性必须跨源保持，
--- 否则「时间倒退补偿」在源切换时就失效了。
function M._setSource(fn)
    if fn then
        rawMillis = fn
    else
        rawMillis = function()
            if os.epoch then
                local ok, ms = pcall(os.epoch, "utc")
                if ok and type(ms) == "number" then return ms end
            end
            return os.clock() * 1000
        end
    end
end

return M
