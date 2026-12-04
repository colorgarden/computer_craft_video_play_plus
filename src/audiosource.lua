--[[- audiosource.lua —— DFPWM 音轨的 Range 拉取与播放

DFPWM1a 是定长编码：48000Hz 单声道 = **6000 字节/秒**。
所以「第 t 秒起播 d 秒」= 精确的字节窗口 [t*6000, (t+d)*6000)。
这是本项目能「边下边播 + 任意 seek」的根本原因：音频偏移可以直接算出来。

上游做法是把整条音轨下载完再播；这里改成窗口流式：
* 内存只占一个窗口（默认 2 秒 = 12KB），长视频不会撑爆 CC 内存；
* 起播只等第一个窗口；
* seek 就是换 offset。

音频同时充当**主时钟**：`Player:clock()` 返回「已喂给扬声器的样本对应的时间」，
视频渲染以它为准，天然音画同步，不受服务器 TPS 抖动影响。
]]

local rangehttp = require("rangehttp")

local M = {}

M.SAMPLE_RATE = 48000
M.BYTES_PER_SECOND = 6000
M.MAX_SAMPLES_PER_PLAY = 128 * 1024

-- ======================================================================
-- 音轨（只负责字节窗口）
-- ======================================================================
local Track = {}
Track.__index = Track

function M.track(opts)
    local self = setmetatable({}, Track)
    self.url = opts.url
    self.bps = opts.bytes_per_second or M.BYTES_PER_SECOND
    self.timeout = opts.timeout or 20
    self.retries = opts.retries or 3
    self.size = opts.size
    self.stats = { requests = 0, bytes = 0 }
    return self
end

function Track:probe()
    local info, err = rangehttp.probe(self.url, { timeout = self.timeout })
    if not info then return nil, err end
    self.size = info.size
    return self.size
end

function Track:duration()
    if not self.size then return nil end
    return self.size / self.bps
end

--- 读 [t0, t0+dur) 的字节窗口
function Track:window(t0, dur)
    local start = math.floor(t0 * self.bps)
    local length = math.floor(dur * self.bps)
    if length <= 0 then return "", nil end
    local data, meta, err = rangehttp.get(self.url, {
        range = { start, length },
        timeout = self.timeout,
        retries = self.retries,
    })
    self.stats.requests = self.stats.requests + 1
    if not data then return nil, err end
    self.stats.bytes = self.stats.bytes + #data
    if meta and meta.total then self.size = meta.total end
    return data, nil, meta
end

M.Track = Track

-- ======================================================================
-- 播放器
-- ======================================================================
local Player = {}
Player.__index = Player

--- opts = {
---   tracks = { mix = Track, left = Track, right = Track },
---   speakers = { main = {peripheral...}, left = {...}, right = {...} },
---   window_seconds = 2, chunk_bytes = 6000,
---   start_time = 0, debug = false,
--- }
function M.player(opts)
    local self = setmetatable({}, Player)
    self.tracks = opts.tracks or {}
    self.speakers = opts.speakers or { main = {}, left = {}, right = {} }
    self.window_seconds = opts.window_seconds or 2
    self.start_time = opts.start_time or 0
    self.debug = opts.debug or false

    self.decoders = {}
    self.bytes_fed = 0        -- 已喂给扬声器的字节（主轨）
    self.finished = false
    self.error = nil
    self.running = false
    self.paused = false
    self.last_feed = nil

    -- 只对配置了扬声器的轨做解码
    self.active = {}
    if #(self.speakers.main or {}) > 0 and self.tracks.mix then
        self.active.mix = self.tracks.mix
    end
    if #(self.speakers.left or {}) > 0 and self.tracks.left then
        self.active.left = self.tracks.left
    end
    if #(self.speakers.right or {}) > 0 and self.tracks.right then
        self.active.right = self.tracks.right
    end
    -- 没有任何配置时，退化为「所有扬声器播主轨」
    if next(self.active) == nil and self.tracks.mix then
        self.active.mix = self.tracks.mix
        self.fallback_all = true
    end
    return self
end

function Player:has_audio()
    return next(self.active) ~= nil
end

--- 已播放秒数（主时钟）
function Player:clock()
    return self.start_time + self.bytes_fed / M.BYTES_PER_SECOND
end

--- 剩余时长（若已知）
function Player:remaining()
    local t = self.active.mix or self.active.left
    if not t then return nil end
    local d = t:duration()
    if not d then return nil end
    return math.max(0, d - (self:clock() - self.start_time))
end

--- 音轨组 -> 扬声器组的映射。
--- 混音轨走 main 组，左右声道各自走 left / right 组。
local GROUP_TO_SPEAKERS = { mix = "main", left = "left", right = "right" }

local function pick_speakers(self, group)
    local speaker_group = GROUP_TO_SPEAKERS[group] or group
    local list = self.speakers[speaker_group]
    if list and #list > 0 then return list end
    if self.fallback_all then
        local all = {}
        for _, g in ipairs({ "main", "left", "right" }) do
            for _, s in ipairs(self.speakers[g] or {}) do
                all[#all + 1] = s
            end
        end
        return all
    end
    -- 目标组为空时退回到任意有扬声器的组，避免整条音轨被静默丢弃
    for _, g in ipairs({ "main", "left", "right" }) do
        local alt = self.speakers[g]
        if alt and #alt > 0 then return alt end
    end
    return {}
end

--- 尝试把 PCM 推给一组扬声器。**绝不阻塞**。
---
--- 为什么不能等：CC 的 os.pullEvent() 无 filter 时会吞掉所有事件，
--- 包括主循环正在等的 timer 和 http_success。之前在扬声器满时
--- 进 while 等 speaker_audio_empty，会把 frame_timer 的事件吃掉，
--- 主循环随即永远等一个不会再触发的 timer —— 表现就是
--- 「播放一帧、放一小段音频、然后整个卡死」。
---
--- 现在只做一次尝试：推不进去就返回 false，由调用方把剩余数据
--- 留在待发队列里，等主循环收到 speaker_audio_empty 再补推。
local function try_push(list, pcm)
    if #list == 0 then return true end
    for _, sp in ipairs(list) do
        local ok = false
        pcall(function() ok = sp.playAudio(pcm) end)
        if ok then return true end
    end
    return false
end

--- 兼容旧接口：不再等待，失败即返回 false
local function push_pcm(list, pcm)
    return try_push(list, pcm)
end

--- 解码并喂一个窗口。返回喂入的字节数
function Player:feed_window(t0, dur)
    local total_fed = 0
    for group, track in pairs(self.active) do
        local data, err = track:window(t0, dur)
        if not data then
            self.error = err or "音轨读取失败"
            return nil, self.error
        end
        if #data == 0 then
            self.finished = true
        else
            local decoder = self.decoders[group]
            if not decoder then
                decoder = require("cc.audio.dfpwm").make_decoder()
                self.decoders[group] = decoder
            end
            local pcm = decoder(data)
            local list = pick_speakers(self, group)
            -- 分片推入，单片不超过扬声器上限
            local i = 1
            while i <= #pcm do
                local stop = math.min(i + M.MAX_SAMPLES_PER_PLAY - 1, #pcm)
                local slice = {}
                for j = i, stop do slice[#slice + 1] = pcm[j] end
                local ok = push_pcm(list, slice)
                if not ok and self.paused then break end
                i = stop + 1
            end
        end
        if group == "mix" or not self.active.mix then
            total_fed = math.max(total_fed, #data)
        end
    end
    self.bytes_fed = self.bytes_fed + total_fed
    return total_fed
end

--- 播放协程主体：按窗口循环拉取并喂给扬声器
---
--- 注意：这是**阻塞式**写法，内部用 http.get 拉窗口。
--- 在单一事件循环的架构里不要用它（会与主循环抢事件），
--- 改用 pump() + absorb()。
function Player:run()
    self.running = true
    local t = self.start_time
    local fail_count = 0
    while self.running do
        if self.paused then
            os.pullEvent("ccvp_resume")
        else
            local fed, err = self:feed_window(t, self.window_seconds)
            if fed == nil then
                fail_count = fail_count + 1
                if fail_count >= 3 then
                    self.error = err
                    self.finished = true
                    break
                end
                sleep(0.5)
            elseif fed == 0 then
                self.finished = true
                break
            else
                fail_count = 0
                t = t + fed / M.BYTES_PER_SECOND
            end
        end
    end
    self.running = false
end

function Player:stop()
    self.running = false
end

-- ======================================================================
-- 事件循环版：pump + absorb
-- ======================================================================
-- 单协程事件循环里不能阻塞等 HTTP，所以拆成两步：
--   pump()   根据播放进度决定要哪个窗口，把请求交给调用方发起
--   absorb() 拿到响应后解码并推给扬声器
-- 调用方负责用 http.request 发起、在 http_success 里调 absorb。

--- 初始化事件循环模式的字段
function Player:_ensureLoop()
    if self._loopReady then return end
    self._loopReady = true
    self.nextTime = self.start_time   -- 下一个要拉的窗口起点
    self.inflightTime = nil           -- 正在飞的窗口起点
    self.pendingCount = 0
    self.decoders = self.decoders or {}
end

--- 请求下一个音频窗口。
--- 返回 {url=, start=, length=, group=, t0=} 或 nil（不忙/已完成）
---
--- 注意：多条轨道时每次只返回一条，调用方循环调用直到 nil。
function Player:pump()
    self:_ensureLoop()
    if self.finished or self.pendingCount > 0 then return nil end

    local group, track = nil, nil
    for g, t in pairs(self.active) do
        group, track = g, t
        break
    end
    if not group then
        self.finished = true
        return nil
    end

    local bps = track.bps or M.BYTES_PER_SECOND
    local start = math.floor(self.nextTime * bps)
    local length = math.floor(self.window_seconds * bps)
    if length <= 0 then
        self.finished = true
        return nil
    end

    if track.size and start >= track.size then
        self.finished = true
        return nil
    end

    self.inflightTime = self.nextTime
    self.pendingCount = self.pendingCount + 1
    return {
        group = group,
        track = track,
        t0 = self.nextTime,
        start = start,
        length = length,
    }
end

--- 把 pump 返回的窗口对应的响应数据解码并推给扬声器。
--- request = pump() 的返回值，data = 原始 DFPWM 字节
function Player:absorb(request, data)
    self.pendingCount = math.max(0, (self.pendingCount or 1) - 1)
    if not request or not data or #data == 0 then
        self.finished = true
        return 0
    end

    local bps = (request.track and request.track.bps) or M.BYTES_PER_SECOND

    -- 只喂 request 指定的那条轨。之前对 self.active 里每条轨都喂同一份
    -- data，多轨时会把同一条音轨重复播到所有扬声器上。
    local group = request.group or "mix"
    local track = request.track or self.active[group]
    local decoder = self.decoders[group]
    if not decoder then
        decoder = require("cc.audio.dfpwm").make_decoder()
        self.decoders[group] = decoder
    end
    local pcm = decoder(data)

    -- 切片塞进待发队列，然后尽量推出去；推不动的留到 speaker_audio_empty 再补
    self.pending = self.pending or {}
    self.pending[group] = self.pending[group] or {}
    local q = self.pending[group]
    local i = 1
    while i <= #pcm do
        local stop = math.min(i + M.MAX_SAMPLES_PER_PLAY - 1, #pcm)
        local slice = {}
        for j = i, stop do slice[#slice + 1] = pcm[j] end
        q[#q + 1] = slice
        i = stop + 1
    end
    self:flush()

    self.bytes_fed = self.bytes_fed + #data
    self.nextTime = (self.inflightTime or self.nextTime) + #data / bps
    self.queued_bytes = self:queued()
    return #data
end

--- 待发队列里还剩多少片
function Player:queued()
    local n = 0
    for _, q in pairs(self.pending or {}) do n = n + #q end
    return n
end

--- 尽量把待发队列推给扬声器。**不阻塞**。
--- 主循环收到 speaker_audio_empty 时调它补推。
--- 返回是否全部推完。
function Player:flush()
    self.pending = self.pending or {}
    local all = true
    for group, q in pairs(self.pending) do
        local list = pick_speakers(self, group)
        while #q > 0 do
            if not try_push(list, q[1]) then
                all = false
                break
            end
            table.remove(q, 1)
        end
    end
    return all
end

M.Player = Player

return M
