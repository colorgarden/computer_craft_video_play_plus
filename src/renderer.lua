--[[- renderer.lua —— 渲染后端抽象层

支持两种 CC 图形外设：

  1. **DirectGPU**（tiktop101/CC-DirectGPU-Mod）
     - JPEG 在 Java 侧原生解码（STBImage），Lua 只传二进制串
     - `loadJPEGRegion(displayId, data, x, y, w, h)` 直接吃二进制
     - 全 RGB，最高 656x324 像素/方块，目标 60 FPS
     - 每帧：loadJPEGRegion → updateDisplay

  2. **tm_gpu**（Tom's Peripherals）
     - `decodeImage(buf)` 需要把字节展开成数字表，Lua 侧开销大
     - 每帧：decodeImage → drawImage → sync → free

两者的差别不是「画得好不好」，而是「谁来解压」：
DirectGPU 把 JPEG 解压放在 Java，CC 的 Lua 完全不碰像素；
tm_gpu 要把 PNG 字节逐个传给 Lua 再进 Java，解码前的装箱成本很高。

本模块把两者统一成 `present(frame_bytes)`，上层不关心后端。
]]

local util = require("util")
-- 绘制耗时用毫秒时间源：os.clock 精度 50ms，单帧渲染耗时测不出来
local clock = require("clock")

local M = {}

-- ======================================================================
-- DirectGPU 后端
-- ======================================================================
local DirectGPU = {}
DirectGPU.__index = DirectGPU

function M.new_directgpu(peripheral_obj, opts)
    opts = opts or {}
    local self = setmetatable({}, DirectGPU)
    self.kind = "directgpu"
    self.gpu = peripheral_obj
    self.debug = opts.debug or false
    self.frames_drawn = 0
    self.decode_fail = 0
    self.last_error = nil
    self.last_draw_time = 0
    self.display_id = nil
    self.width = 0
    self.height = 0
    return self
end

--- 创建/接管显示。返回 w, h 或 nil, err
function DirectGPU:setup(resolution_multiplier)
    local id
    if resolution_multiplier and self.gpu.autoDetectAndCreateDisplayWithResolution then
        id = self.gpu.autoDetectAndCreateDisplayWithResolution(resolution_multiplier)
    else
        id = self.gpu.autoDetectAndCreateDisplay()
    end

    if not id or id == -1 then
        return nil, "DirectGPU 创建显示失败（附近没有显示器？）"
    end
    self.display_id = id

    local info = self.gpu.getDisplayInfo(id)
    if type(info) ~= "table" then
        return nil, "getDisplayInfo 返回异常"
    end
    self.width = tonumber(info.pixelWidth) or 0
    self.height = tonumber(info.pixelHeight) or 0
    if self.width <= 0 or self.height <= 0 then
        return nil, ("显示尺寸异常 %sx%s"):format(tostring(self.width), tostring(self.height))
    end
    return self.width, self.height
end

function DirectGPU:size()
    return self.width, self.height
end

--- 呈现一帧。data 是 JPEG/PNG 二进制。
--- DirectGPU 的 loadJPEGRegion 走 STBImage，两种格式都吃。
function DirectGPU:present(data)
    if not self.display_id then
        return false, "显示未初始化"
    end
    local t0 = clock.millis()
    local ok, err = pcall(function()
        self.gpu.loadJPEGRegion(self.display_id, data, 0, 0, self.width, self.height)
        self.gpu.updateDisplay(self.display_id)
    end)
    self.last_draw_time = (clock.millis() - t0) / 1000

    if not ok then
        self.decode_fail = self.decode_fail + 1
        self.last_error = tostring(err)
        return false, self.last_error
    end
    self.frames_drawn = self.frames_drawn + 1
    return true
end

--- 统一签名：text(x, y, msg)  —— 两个后端内部各自适配坐标与颜色
function DirectGPU:text(x, y, msg)
    pcall(function()
        self.gpu.drawText(self.display_id, tostring(msg), x, y, 255, 60, 40)
    end)
end

function DirectGPU:clear(r, g, b)
    pcall(function()
        self.gpu.clear(self.display_id, r or 0, g or 0, b or 0)
        self.gpu.updateDisplay(self.display_id)
    end)
end

function DirectGPU:teardown()
    if self.display_id then
        pcall(function() self.gpu.removeDisplay(self.display_id) end)
        self.display_id = nil
    end
end

function DirectGPU:benchmark(data, rounds)
    rounds = rounds or 3
    local t0 = clock.millis()
    for _ = 1, rounds do
        pcall(function()
            self.gpu.loadJPEGRegion(self.display_id, data, 0, 0, self.width, self.height)
        end)
    end
    return (clock.millis() - t0) / 1000 / rounds
end

M.DirectGPU = DirectGPU

-- ======================================================================
-- tm_gpu 后端
-- ======================================================================
local TmGpu = {}
TmGpu.__index = TmGpu

function M.new_tmgpu(peripheral_obj, opts)
    opts = opts or {}
    local self = setmetatable({}, TmGpu)
    self.kind = "tm_gpu"
    self.gpu = peripheral_obj
    self.debug = opts.debug or false
    self.frames_drawn = 0
    self.decode_fail = 0
    self.last_error = nil
    self.last_draw_time = 0
    self.width = 0
    self.height = 0
    self.size = 64
    return self
end

function TmGpu:setup(gpu_size)
    self.gpu.refreshSize()
    self.gpu.refreshSize()
    if gpu_size then
        self.gpu.setSize(gpu_size)
    end
    local w, h, wb, hb, sz = self.gpu.getSize()
    self.width, self.height, self.size = w, h, sz
    self.w_black, self.h_black = wb, hb
    return w, h, wb, hb, sz
end

function TmGpu:set_size(n)
    self.gpu.setSize(n)
    local w, h, wb, hb, sz = self.gpu.getSize()
    self.width, self.height, self.size = w, h, sz
    self.w_black, self.h_black = wb, hb
    return w, h
end

function TmGpu:size()
    return self.width, self.height
end

function TmGpu:present(png)
    local t0 = clock.millis()
    local ok, image = pcall(function()
        return self.gpu.decodeImage(util.unpack(util.bytes(png)))
    end)
    if not ok or image == nil then
        self.decode_fail = self.decode_fail + 1
        self.last_error = tostring(image)
        return false, self.last_error
    end

    local ok2, err2 = pcall(function()
        self.gpu.drawImage(1, 1, image:ref())
        self.gpu.sync()
    end)
    pcall(function() image:free() end)
    self.last_draw_time = (clock.millis() - t0) / 1000

    if not ok2 then
        self.decode_fail = self.decode_fail + 1
        self.last_error = tostring(err2)
        return false, self.last_error
    end
    self.frames_drawn = self.frames_drawn + 1
    return true
end

function TmGpu:text(x, y, msg)
    pcall(function()
        self.gpu.drawText(x, y, tostring(msg), 0xFD452A)
    end)
end

function TmGpu:clear(colour)
    pcall(function()
        self.gpu.fill(1, 1, self.width, self.height, colour or 0x000000)
        self.gpu.sync()
    end)
end

function TmGpu:teardown()
    -- tm_gpu 无需销毁显示
end

function TmGpu:benchmark(png, rounds)
    rounds = rounds or 3
    local t0 = clock.millis()
    for _ = 1, rounds do
        local ok, image = pcall(function()
            return self.gpu.decodeImage(util.unpack(util.bytes(png)))
        end)
        if ok and image then pcall(function() image:free() end) end
    end
    return (clock.millis() - t0) / 1000 / rounds
end

M.TmGpu = TmGpu

-- ======================================================================
-- 自动探测
-- ======================================================================
--- 探测可用后端。返回 backend, kind 或 nil, nil, err
--- opts = { debug=, prefer="directgpu"|"tmgpu", gpu_size=, resolution= }
function M.detect(opts)
    opts = opts or {}
    local prefer = opts.prefer or "directgpu"

    local function try_directgpu()
        local p = peripheral.find("directgpu")
        if not p then return nil, "未找到 directgpu 外设" end
        local be = M.new_directgpu(p, opts)
        local w, h = be:setup(opts.resolution)
        if not w then
            return nil, h
        end
        return be
    end

    local function try_tmgpu()
        local p = peripheral.find("tm_gpu")
        if not p then return nil, "未找到 tm_gpu 外设" end
        local be = M.new_tmgpu(p, opts)
        be:setup(opts.gpu_size)
        if not be.width or be.width <= 0 then
            return nil, "tm_gpu 尺寸读取失败"
        end
        return be
    end

    if prefer == "directgpu" then
        local be, err = try_directgpu()
        if be then return be, "directgpu" end
        local be2, err2 = try_tmgpu()
        if be2 then return be2, "tm_gpu" end
        return nil, nil, ("没有可用的图形外设\n  DirectGPU: %s\n  tm_gpu: %s"):format(
            tostring(err), tostring(err2))
    else
        local be, err = try_tmgpu()
        if be then return be, "tm_gpu" end
        local be2, err2 = try_directgpu()
        if be2 then return be2, "directgpu" end
        return nil, nil, ("没有可用的图形外设\n  tm_gpu: %s\n  DirectGPU: %s"):format(
            tostring(err), tostring(err2))
    end
end

--- 后端期望的帧格式（打包时要对齐）
---   directgpu -> "jpg"（Java 侧原生解码，Lua 零拷贝）
---   tm_gpu    -> "png"（需 Lua 展开成数字表）
function M.expected_format(kind)
    if kind == "directgpu" then return "jpg" end
    return "png"
end

return M
