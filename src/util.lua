--[[- util.lua —— CC 端通用小工具

兼容目标：CC:T 的 Cobalt（Lua 5.1 语义 + bit32 + table.unpack），
同时能在标准 Lua 5.2 下跑单测。
]]

local M = {}

M.unpack = table.unpack or unpack

--- 大端 u32
function M.u32(s, pos)
    local b1, b2, b3, b4 = s:byte(pos, pos + 3)
    if not b4 then return nil end
    return ((b1 * 256 + b2) * 256 + b3) * 256 + b4
end

--- 大端 u64（Lua number 是 double，53 位精度足够到 8PB）
function M.u64(s, pos)
    local hi = M.u32(s, pos)
    local lo = M.u32(s, pos + 4)
    if not lo then return nil end
    return hi * 4294967296 + lo
end

--- 小端 u16
function M.u16le(s, pos)
    local b1, b2 = s:byte(pos, pos + 1)
    if not b2 then return nil end
    return b1 + b2 * 256
end

--- 小端 u32
function M.u32le(s, pos)
    local b1, b2, b3, b4 = s:byte(pos, pos + 3)
    if not b4 then return nil end
    return b1 + b2 * 256 + b3 * 65536 + b4 * 16777216
end

--- 字符串 -> 数字表（给 decodeImage / buffer.write 用）
---
--- **必须用 s:byte(1, -1) 一次性展开。**
---
--- 原来写成 for i = 1, #s do t[i] = s:byte(i) end，看似等价，实则是
--- 每字节一次独立的 Lua→C 调用边界。一帧 656x492 的 PNG 约 85 KB，
--- 就是每帧 85,500 次调用；20fps 等于每秒 170 万次，tm_gpu 实测因此
--- 只有 7fps。原版 computer_craft_video_play 在同一分辨率、同一格式
--- 下稳定 20fps，差别就在它用的是 { data:byte(1, #data) }。
function M.bytes(s)
    if type(s) ~= "string" or #s == 0 then return {} end
    return { s:byte(1, -1) }
end

--- 人类可读字节数
function M.human(n)
    if not n then return "?" end
    if n < 1024 then return ("%dB"):format(n) end
    if n < 1024 * 1024 then return ("%.1fKiB"):format(n / 1024) end
    return ("%.2fMiB"):format(n / 1048576)
end

--- 秒 -> HH:MM:SS
function M.hms(sec)
    sec = math.max(0, math.floor(sec or 0))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    return ("%02d:%02d:%02d"):format(h, m, sec % 60)
end

--- 带颜色打印（CC 终端）
local COLOURS = {
    red = 2 ^ 14, orange = 2 ^ 1, yellow = 2 ^ 5, green = 2 ^ 13,
    cyan = 2 ^ 12, blue = 2 ^ 11, gray = 2 ^ 7, white = 2 ^ 0,
}

function M.print(msg, colour)
    if colour and term and term.setTextColour then
        term.setTextColour(COLOURS[colour] or COLOURS.white)
        print(msg)
        term.setTextColour(COLOURS.white)
    else
        print(msg)
    end
end

--- 安全调用，失败返回 nil + 错误串
function M.try(fn, ...)
    local ok, res = pcall(fn, ...)
    if ok then return res end
    return nil, tostring(res)
end

--- 深拷贝（仅用于简单配置表）
function M.copy(t)
    if type(t) ~= "table" then return t end
    local o = {}
    for k, v in pairs(t) do o[k] = M.copy(v) end
    return o
end

--- 把秒对齐到帧号（1 起）
function M.timeToFrame(t, fps)
    return math.max(1, math.floor(t * fps + 0.5) + 1)
end

function M.frameToTime(frame, fps)
    return (frame - 1) / fps
end

return M
