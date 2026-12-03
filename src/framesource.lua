--[[- framesource.lua —— 用 HTTP Range 按帧取 PNG（CC 端）

容器格式（tools/pack.py 产出，纯静态文件）
------------------------------------------
    frames.idx   每帧 12 字节，大端：offset u64 + length u32
    frames.pak   所有 PNG 首尾相接

取一帧 = 2 次 Range 请求；取一批 N 帧也只要 2 次：
    1) GET frames.idx   Range: bytes=(first-1)*12 .. +N*12-1
    2) GET frames.pak   Range: bytes=<首批offset> .. <末帧末尾>

为什么需要索引：PNG 是变长压缩，帧号无法直接算偏移。索引把变长变成长度
固定的查表，于是「一批帧」退化成一次连续 Range 读取。

内存策略：缓存最近 `cache_frames` 帧的 PNG，超出即淘汰。
]]

local rangehttp = require("rangehttp")
local util = require("util")

local M = {}

local RECORD = 12

--- 解析索引字节流，返回 {{offset=, length=}, ...}
function M.parse_index(blob)
    local out = {}
    local n = math.floor(#blob / RECORD)
    for i = 0, n - 1 do
        local base = i * RECORD + 1
        local offset = util.u64(blob, base)
        local length = util.u32(blob, base + 8)
        if not offset or not length or length <= 0 then break end
        out[#out + 1] = { offset = offset, length = length }
    end
    return out
end

-- ======================================================================
local FrameSource = {}
FrameSource.__index = FrameSource

--- opts = { base=, name="frames", timeout=, retries=, cache_frames=48 }
function M.new(opts)
    assert(type(opts) == "table", "framesource.new 需要参数表")
    local base = assert(opts.base, "缺少 base")
    if base:sub(-1) == "/" then base = base:sub(1, -2) end

    local self = setmetatable({}, FrameSource)
    self.base = base
    self.name = opts.name or "frames"
    self.idx_url = ("%s/%s.idx"):format(base, self.name)
    self.pak_url = ("%s/%s.pak"):format(base, self.name)
    self.timeout = opts.timeout or 20
    self.retries = opts.retries or 3
    self.cache_frames = opts.cache_frames or 48

    self.ready = 0
    self.pak_bytes = 0
    self.cache = {}          -- frame_no -> 帧字节（JPEG 或 PNG）
    self.cache_lo = nil      -- 缓存下界
    self.cache_hi = nil      -- 缓存上界
    self.index = {}          -- frame_no -> {offset, length}
    self.index_lo = nil
    self.index_hi = nil
    self.format = opts.format or "png"   -- "jpg" | "png"
    self.stats = { idx = 0, pak = 0, bytes = 0, hits = 0 }
    return self
end

--- 探测已就绪帧数（索引长度 / 12）
function FrameSource:refresh()
    local info, err = rangehttp.probe(self.idx_url, { timeout = self.timeout })
    if not info then
        -- 404 代表任务不存在（后端 TTL 过期 / job id 打错 / 已删除）。
        -- 这种情况必须明确报出来，不能让调用方等下去。
        if type(err) == "string" and err:find("404", 1, true) then
            return nil, "任务不存在（HTTP 404）: " .. tostring(self.idx_url)
                .. "\n  可能原因: job 已过期清理、id 输错、后端已重启"
        end
        return nil, err
    end
    if info.code ~= 200 and info.code ~= 206 then
        return nil, ("索引不可读 HTTP %s"):format(tostring(info.code))
    end
    if not info.size then
        return nil, "索引缺少长度信息"
    end
    self.ready = math.floor(info.size / RECORD)
    return self.ready
end

--- 读索引切片，返回 entries（会缓存已解析的索引，避免重复请求）
function FrameSource:index_slice(first, count)
    -- 索引命中：所需范围已被缓存
    if self.index_lo and self.index_hi then
        if first >= self.index_lo and (first + count - 1) <= self.index_hi then
            local out = {}
            for i = 0, count - 1 do
                out[i + 1] = self.index[first + i]
            end
            if out[1] then return out end
        end
    end

    -- 一次多读一些，减少后续请求（索引很小：12 字节/帧）
    local span = math.max(count, 256)
    local start = (first - 1) * RECORD
    local blob, _meta, err = rangehttp.get(self.idx_url, {
        range = { start, span * RECORD },
        timeout = self.timeout,
        retries = self.retries,
    })
    self.stats.idx = self.stats.idx + 1
    if not blob then return nil, err end

    local entries = M.parse_index(blob)
    if #entries == 0 then return nil, nil end

    for i = 1, #entries do
        self.index[first + i - 1] = entries[i]
    end
    if not self.index_lo or first < self.index_lo then self.index_lo = first end
    local hi = first + #entries - 1
    if not self.index_hi or hi > self.index_hi then self.index_hi = hi end

    local out = {}
    for i = 0, math.min(count, #entries) - 1 do
        out[i + 1] = entries[i + 1]
    end
    return out
end

--- 批量取帧。返回 (frames, covered, err)
--- frames[i] 对应帧号 first+i-1
function FrameSource:fetch(first, count)
    first = math.max(1, math.floor(first))
    count = math.max(1, math.floor(count))

    -- 缓存全命中则直接返回
    local frames = {}
    local all_cached = true
    for i = 1, count do
        local png = self.cache[first + i - 1]
        if png then
            frames[i] = png
        else
            all_cached = false
            break
        end
    end
    if all_cached then
        self.stats.hits = self.stats.hits + 1
        return frames, count
    end

    local entries, err = self:index_slice(first, count)
    if not entries then return nil, 0, err end
    if #entries == 0 then return nil, 0, "索引为空" end

    -- 找第一个未缓存的帧作为起点
    local from = 1
    while from <= #entries and self.cache[first + from - 1] do
        from = from + 1
    end
    if from > #entries then
        return frames, #entries
    end

    local span_start = entries[from].offset
    local last = entries[#entries]
    local span_len = (last.offset + last.length) - span_start
    if span_len <= 0 then return nil, 0, "索引区间非法" end

    local blob, _meta, rerr = rangehttp.get(self.pak_url, {
        range = { span_start, span_len },
        timeout = self.timeout,
        retries = self.retries,
    })
    self.stats.pak = self.stats.pak + 1
    if not blob then return nil, 0, rerr end
    self.stats.bytes = self.stats.bytes + #blob

    local covered = 0
    for i = from, #entries do
        local e = entries[i]
        local rel = e.offset - span_start
        if rel < 0 or rel + e.length > #blob then break end
        local frame = blob:sub(rel + 1, rel + e.length)
        if #frame ~= e.length then break end
        -- 按 manifest 的格式校验魔数，避免把错位数据喂给 GPU
        if not self:_looks_valid(frame) then break end
        frames[i] = frame
        self.cache[first + i - 1] = frame
        covered = i
    end

    if covered == 0 then return nil, 0, "帧数据不完整" end

    -- 更新缓存区间并淘汰
    if not self.cache_lo or first < self.cache_lo then self.cache_lo = first end
    if not self.cache_hi or (first + covered - 1) > self.cache_hi then
        self.cache_hi = first + covered - 1
    end
    self:_trim_cache()

    -- 尾部不足 count 是正常的（转码中）
    return frames, covered
end

--- 并行预取多批帧。
---
--- batches = { {first=, count=}, ... }
--- 返回 (填充帧数, 失败批次数, err)
---
--- 实现：先把所有批次的索引区间并行取回（一次 http.request 一批），
--- 解析出各自的 pak 区间后再并行取数据。两轮并行，请求数 = 2 × 批次数，
--- 但墙钟时间约为「最慢的一个」而不是「全部之和」。
---
--- 注意：本函数内部自己收 http 事件，调用期间不能有其它协程等待事件
--- （预缓存阶段满足这个条件）。
function FrameSource:fetch_multi(batches)
    if #batches == 0 then return 0, 0, nil end

    local retries = self.retries

    for attempt = 1, retries do
        -- ---- 第一轮：并行取所有索引区间 ----
        local idxWindows = {}
        for _, b in ipairs(batches) do
            idxWindows[#idxWindows + 1] = { (b.first - 1) * RECORD, b.count * RECORD }
        end

        local idxResults = rangehttp.fetch_batch(self.idx_url, idxWindows, {
            timeout = self.timeout,
            onProgress = function(done, total)
                if self.onProgress then
                    self.onProgress("index", done, total)
                end
            end,
        })
        self.stats.idx = self.stats.idx + #idxWindows

        -- 解析每批的索引，算出 pak 窗口
        local plans = {}   -- {first=, entries=, pakStart=, pakLen=}
        for i, b in ipairs(batches) do
            local r = idxResults[i]
            local ok = r and r.body and (r.code == 206 or r.code == 200)
            if ok then
                local entries = M.parse_index(r.body)
                if #entries > 0 then
                    -- 同时写入 self.index：播放期间 pumpCache 需要靠它把
                    -- 连续帧合并成一次请求；不写的话每个批次都要多跑一轮
                    -- 索引请求，补帧吞吐直接减半。
                    for k, e in ipairs(entries) do
                        self.index[b.first + k - 1] = e
                    end
                    local idx_lo = b.first
                    local idx_hi = b.first + #entries - 1
                    if not self.index_lo or idx_lo < self.index_lo then self.index_lo = idx_lo end
                    if not self.index_hi or idx_hi > self.index_hi then self.index_hi = idx_hi end

                    local s = entries[1].offset
                    local last = entries[#entries]
                    local e = last.offset + last.length
                    plans[#plans + 1] = {
                        first = b.first,
                        entries = entries,
                        pakStart = s,
                        pakLen = e - s,
                    }
                end
            end
        end

        if #plans > 0 then
            -- ---- 第二轮：并行取 pak 数据 ----
            local pakWindows = {}
            for i, p in ipairs(plans) do
                pakWindows[i] = { p.pakStart, p.pakLen }
            end
            local pakResults = rangehttp.fetch_batch(self.pak_url, pakWindows, {
                timeout = self.timeout,
                onProgress = function(done2, total2)
                    if self.onProgress then
                        self.onProgress("data", done2, total2)
                    end
                end,
            })
            self.stats.pak = self.stats.pak + #pakWindows

            local filled, failed = 0, 0
            for i, p in ipairs(plans) do
                local r = pakResults[i]
                local blob = r and r.body
                if not blob or #blob < p.pakLen then
                    failed = failed + 1
                else
                    self.stats.bytes = self.stats.bytes + #blob
                    for k, e in ipairs(p.entries) do
                        local rel = e.offset - p.pakStart
                        local frame = blob:sub(rel + 1, rel + e.length)
                        if #frame ~= e.length or not self:_looks_valid(frame) then
                            break
                        end
                        local frameNo = p.first + k - 1
                        self.cache[frameNo] = frame
                        filled = filled + 1
                    end
                end
            end

            -- 更新缓存区间
            for _, p in ipairs(plans) do
                local lo = p.first
                local hi = p.first + #p.entries - 1
                if not self.cache_lo or lo < self.cache_lo then self.cache_lo = lo end
                if not self.cache_hi or hi > self.cache_hi then self.cache_hi = hi end
            end
            self:_trim_cache()

            if filled > 0 then
                return filled, failed, nil
            end
        end

        if attempt < retries then
            sleep(0.3 * attempt)
        end
    end

    return 0, #batches, "所有批次都失败"
end

--- 校验帧魔数（按 manifest 声明的格式）
function FrameSource:_looks_valid(frame)
    if self.format == "jpg" then
        -- JPEG: FF D8 ... FF D9
        return frame:sub(1, 2) == "\255\216"
            and frame:sub(-2) == "\255\217"
    end
    -- PNG: 89 50 4E 47
    return frame:sub(1, 4) == "\137PNG"
end

function FrameSource:_trim_cache()
    if not self.cache_lo or not self.cache_hi then return end
    local span = self.cache_hi - self.cache_lo + 1
    if span <= self.cache_frames then return end
    local drop_to = self.cache_hi - self.cache_frames + 1
    if drop_to <= self.cache_lo then return end
    for i = self.cache_lo, drop_to - 1 do
        self.cache[i] = nil
    end
    self.cache_lo = drop_to
end

--- 单帧
function FrameSource:frame(n)
    local frames = self:fetch(n, 1)
    if not frames then return nil end
    return frames[1]
end

function FrameSource:clear_cache()
    self.cache = {}
    self.cache_lo = nil
    self.cache_hi = nil
end

M.FrameSource = FrameSource
M.RECORD = RECORD

return M
