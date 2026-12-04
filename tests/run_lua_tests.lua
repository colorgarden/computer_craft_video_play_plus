--[[- tests/run_lua_tests.lua —— 客户端模块单测（无需 Minecraft）

运行： lua tests/run_lua_tests.lua
需要： Lua 5.2+（用到 bit32；5.1 由 mock_cc 提供兼容层）
]]

package.path = "./src/?.lua;./tests/?.lua;" .. package.path

local mock = require("mock_cc")

local pass, fail = 0, 0

local function check(name, cond, detail)
    if cond then
        pass = pass + 1
        print(("  [ok] %s"):format(name))
    else
        fail = fail + 1
        print(("  [FAIL] %s :: %s"):format(name, tostring(detail or "")))
    end
end

-- ======================================================================
-- 造一份打包产物（用 Python pack.py 的真实输出格式）
-- ======================================================================
local function u32be(n)
    return string.char(
        math.floor(n / 16777216) % 256,
        math.floor(n / 65536) % 256,
        math.floor(n / 256) % 256,
        n % 256
    )
end

local function u64be(n)
    local hi = math.floor(n / 4294967296)
    local lo = n % 4294967296
    return u32be(hi) .. u32be(lo)
end

local function make_png(tag)
    -- 只需要 PNG 魔数，客户端只校验前 4 字节
    return "\137PNG\r\n\26\n" .. tag .. string.rep("\0", 20)
end

local function build_pack(frame_count, opts)
    opts = opts or {}
    local pngs = {}
    for i = 1, frame_count do
        pngs[i] = make_png(("frame%03d"):format(i))
    end
    local pak = {}
    local idx = {}
    local offset = 0
    for i, png in ipairs(pngs) do
        idx[#idx + 1] = u64be(offset) .. u32be(#png)
        pak[#pak + 1] = png
        offset = offset + #png
    end
    return table.concat(idx), table.concat(pak), pngs
end

local BASE = "http://test.local/demo"

local function install_resources(frame_count)
    mock.reset()
    local idx, pak, pngs = build_pack(frame_count)
    mock.add_resource(BASE .. "/frames.idx", idx)
    mock.add_resource(BASE .. "/frames.pak", pak)

    -- 音频：1 秒 = 6000 字节
    local seconds = 3
    local audio = string.rep("\170", seconds * 6000)
    mock.add_resource(BASE .. "/audio.dfpwm", audio)
    mock.add_resource(BASE .. "/audio_left.dfpwm", audio)
    mock.add_resource(BASE .. "/audio_right.dfpwm", audio)

    mock.add_resource(BASE .. "/manifest.json", textutils.serializeJSON({
        version = 1, name = "demo", fps = 20, width = 64, height = 36,
        frames = frame_count, duration = frame_count / 20,
        frames_file = "frames", pak_bytes = #pak, index_bytes = #idx,
        audio = {
            sample_rate = 48000, bytes_per_second = 6000,
            tracks = {
                mix = "audio.dfpwm",
                left = "audio_left.dfpwm",
                right = "audio_right.dfpwm",
            },
        },
    }))
    return pngs
end

-- ======================================================================
print("\n[1] util")
local util = require("util")
check("u32 大端", util.u32("\0\0\1\2", 1) == 258, util.u32("\0\0\1\2", 1))
check("u64 大端", util.u64("\0\0\0\1\0\0\0\2", 1) == 4294967298,
    util.u64("\0\0\0\1\0\0\0\2", 1))
check("hms", util.hms(3661) == "01:01:01", util.hms(3661))
check("human", util.human(1536) == "1.5KiB", util.human(1536))
check("timeToFrame 0", util.timeToFrame(0, 20) == 1, util.timeToFrame(0, 20))
check("timeToFrame 1s", util.timeToFrame(1, 20) == 21, util.timeToFrame(1, 20))
check("bytes 表", #util.bytes("abc") == 3)

-- util.bytes 必须一次展开（s:byte(1,-1)），不能逐字节循环。
-- 逐字节版本在 85KB 帧上每帧 85,500 次 Lua→C 调用，tm_gpu 会掉到 7fps；
-- 原版用 { data:byte(1, #data) } 才跑到 20fps。
do
    local abc = util.bytes("ABC")
    check("bytes 内容正确", abc[1] == 65 and abc[2] == 66 and abc[3] == 67)
    check("bytes 空串返回空表", #util.bytes("") == 0)
    local s = {}
    for i = 0, 255 do s[#s + 1] = string.char(i) end
    local all = util.bytes(table.concat(s))
    check("bytes 覆盖 0-255", #all == 256, #all)
    local okAll = true
    for i = 1, 256 do
        if all[i] ~= i - 1 then okAll = false break end
    end
    check("bytes 全字节范围无损", okAll)

    -- 性能不做断言：os.clock() 在 Windows 上粒度 10ms，40KB 的差异测不出来，
    -- 强行断言会变成随机失败。一次性展开 vs 逐字节的差距已单独实测
    -- （桌面 Lua 8x，见 util.bytes 的注释）。
    local big = string.rep("\170", 40000)
    check("大字符串一次展开长度正确", #({ big:byte(1, -1) }) == 40000)
end

-- ======================================================================
print("\n[1b] clock —— 高精度时间源")
local clock = require("clock")

do
    -- os.clock 在 CC 里是 clock*0.05，精度 50ms，对 20fps 完全不够。
    -- 这里验证 clock.lua 走的是毫秒源且单调。
    local t1 = clock.millis()
    check("millis 是数字", type(t1) == "number", type(t1))
    check("millis 量级正确（>1e12）", t1 > 1e12, t1)

    -- 毫秒源必须能分辨 1 帧（50ms）内的差异
    local sw = clock.stopwatch()
    mock.advance(0.02)
    local d = sw()
    check("能测出 20ms 差异", math.abs(d - 0.02) < 0.005, d)
end

do
    -- 时间倒退（NTP 校时）时不能返回更小的值
    clock._setSource(function() return 1000 end)
    local a = clock.millis()
    clock._setSource(function() return 500 end)   -- 倒退
    local b = clock.millis()
    check("单调：倒退被补偿", b >= a, tostring(a) .. " -> " .. tostring(b))
    clock._setSource(nil)
end

-- ======================================================================
print("\n[2] rangehttp —— Range 语义")
local rangehttp = require("rangehttp")
install_resources(50)

-- 回归：CC 的 HTTP 语义有两个坑，这里各测一次。
do
    -- 回归 1：http.request 是异步的，返回 true 而不是 handle
    local ret = http.request({ url = BASE .. "/frames.idx", headers = { Range = "bytes=0-11" } })
    check("http.request 返回 true（异步）", ret == true, tostring(ret))

    local ev, url, h = os.pullEvent()
    check("拉到一个 http_success 事件", ev == "http_success", tostring(ev))
    check("事件带 URL", url ~= nil, tostring(url))
    check("事件带 handle", type(h) == "table", type(h))
    if h then h.close() end

    -- 回归 2：http.get 是同步的，能正确拿到 handle
    local h1 = http.get({ url = BASE .. "/frames.idx", headers = { Range = "bytes=0-11" } })
    local h2 = http.get({ url = BASE .. "/frames.pak", headers = { Range = "bytes=0-11" } })
    check("串行取两次 handle 都正常", h1 ~= nil and h2 ~= nil,
        tostring(h1) .. " / " .. tostring(h2))
    if h1 then h1.close() end
    if h2 then h2.close() end
end

-- 并行批量：两次窗口同时取，验证 fetch_batch 能收齐
do
    local windows = {
        { 0, 12 },
        { 12, 12 },
        { 24, 12 },
    }
    local results = rangehttp.fetch_batch(BASE .. "/frames.idx", windows, { timeout = 5 })
    check("fetch_batch 返回 3 项", #results == 3, #results)
    local allOK = true
    for i = 1, 3 do
        local r = results[i]
        if not r or not r.body or #r.body ~= 12 then allOK = false end
    end
    check("三窗口都拿到 12 字节", allOK)

    -- 进度回调必须每个响应一次，且 done 单调递增到 n
    local seen = {}
    local results2 = rangehttp.fetch_batch(BASE .. "/frames.idx", windows, {
        timeout = 5,
        onProgress = function(done, total)
            seen[#seen + 1] = { done, total }
        end,
    })
    check("onProgress 被调用 3 次", #seen == 3, #seen)
    local monotonic = true
    for i, s in ipairs(seen) do
        if s[1] ~= i or s[2] ~= 3 then monotonic = false end
    end
    check("onProgress done 从 1 递增到 n", monotonic)
end

-- 并发上限必须是安全值：CC 的 httpMaxRequests 是 16，超了会抛异常
do
    check("MAX_PARALLEL <= 16", rangehttp.MAX_PARALLEL <= 16, rangehttp.MAX_PARALLEL)
    check("MAX_PARALLEL >= 2", rangehttp.MAX_PARALLEL >= 2, rangehttp.MAX_PARALLEL)
end

do
    local data, meta, err = rangehttp.get(BASE .. "/frames.idx", { range = { 0, 12 } })
    check("单区间 206", data ~= nil, err)
    check("长度 12", data and #data == 12, data and #data)
    check("Content-Range 总长", meta and meta.total == 600, meta and meta.total)
    check("partial 标记", meta and meta.partial == true)
end

do
    local data, meta = rangehttp.get(BASE .. "/frames.pak", { range = { 10, 20 } })
    check("中间区间", data and #data == 20, data and #data)
    check("区间起点正确", meta and meta.start == 10, meta and meta.start)
end

do
    local info, err = rangehttp.probe(BASE .. "/frames.idx")
    check("probe 得到大小", info and info.size == 600, info and info.size or err)
    check("probe 支持 Range", info and info.acceptRanges == true)
end

do
    local data, meta, err = rangehttp.get(BASE .. "/frames.pak", { range = { 999999, 10 } })
    check("越界返回 nil", data == nil, data and #data)
    check("越界错误信息", type(err) == "string", err)
end

do
    local data, meta = rangehttp.get(BASE .. "/frames.pak", { range = { 0, 5 * 1024 * 1024 } })
    check("窗口过大被拒", data == nil, data and #data)
end

-- 服务器忽略 Range 时的回退
do
    local url = "http://test.local/norange.bin"
    mock.resources[url] = { body = "0123456789", size = 10 }
    -- rangehttp 现在走 http.get，替换它来模拟「服务器不支持 Range」
    local real_get = http.get
    http.get = function(u)
        local req = (type(u) == "table") and u or { url = u }
        local req2 = {}
        for k, v in pairs(req) do req2[k] = v end
        req2.headers = {}
        return real_get(req2)
    end
    local data, meta = rangehttp.get(url, { range = { 2, 3 } })
    http.get = real_get
    check("200 回退截取", data == "234", data)
    check("回退标记", meta and meta.fallback == true)
end

-- ======================================================================
print("\n[3] framesource —— 索引与批量取帧")
local framesource = require("framesource")
local pngs = install_resources(50)

do
    local src = framesource.new({ base = BASE, name = "frames", cache_frames = 10 })
    local ready = src:refresh()
    check("就绪帧数", ready == 50, ready)

    local frames, covered = src:fetch(1, 5)
    check("批量取 5 帧", covered == 5, covered)
    check("内容匹配", frames[1] == pngs[1] and frames[5] == pngs[5])
    check("只发 1 次 pak 请求", src.stats.pak == 1, src.stats.pak)
    check("只发 1 次 idx 请求", src.stats.idx == 1, src.stats.idx)
end

-- 回归：任务不存在（404）必须立刻报错，不能挂住或静默返回 0 帧。
-- 真机症状：停在 "Reading frame index..." 一动不动。
do
    local missing = BASE .. "-gone"
    mock.add_resource(missing .. "/frames.idx", "not found", 404)
    local src = framesource.new({ base = missing, name = "frames" })
    local ready, err = src:refresh()
    check("404 返回 nil", ready == nil, tostring(ready))
    check("404 错误可读", type(err) == "string" and err:find("404", 1, true) ~= nil,
        tostring(err))
    check("404 提示 job 过期或 id 错误",
        type(err) == "string" and (err:find("过期", 1, true) ~= nil
            or err:find("输错", 1, true) ~= nil), tostring(err))
end

-- 回归：http.get 抛异常时锁必须释放（否则下一次 play 永久卡死）
do
    local held_before = rangehttp._lock_held()
    check("开始前锁是空闲的", held_before == false)
    -- 正常请求后锁必须回到空闲
    rangehttp.get(BASE .. "/frames.idx", { range = { 0, 12 } })
    check("请求后锁已释放", rangehttp._lock_held() == false)
end

do
    local src = framesource.new({ base = BASE, name = "frames", cache_frames = 4 })
    src:refresh()
    local frames, covered = src:fetch(10, 3)
    check("中途取帧", covered == 3 and frames[1] == pngs[10], covered)

    local frames2, covered2 = src:fetch(10, 3)
    check("缓存命中不重发", covered2 == 3 and src.stats.pak == 1, src.stats.pak)

    -- 超出末尾
    local frames3, covered3 = src:fetch(49, 10)
    check("尾部截断", covered3 == 2, covered3)

    -- 完全越界
    local frames4, covered4 = src:fetch(60, 5)
    check("越界返回 0", covered4 == 0, covered4)
end

do
    local src = framesource.new({ base = BASE, name = "frames", cache_frames = 4 })
    src:refresh()
    for i = 1, 20 do
        src:fetch(i, 1)
    end
    local n = 0
    for _ in pairs(src.cache) do n = n + 1 end
    check("缓存上限生效", n <= 6, n)
end

do
    local blob = mock.resources[BASE .. "/frames.idx"].body
    local entries = framesource.parse_index(blob)
    check("parse_index 条目数", #entries == 50, #entries)
    check("首条 offset 0", entries[1].offset == 0, entries[1].offset)
    check("索引单调", entries[2].offset == entries[1].length)
end

-- ======================================================================
print("\n[4] audiosource —— 字节窗口与时钟")
local audiosource = require("audiosource")
install_resources(50)

do
    local track = audiosource.track({ url = BASE .. "/audio.dfpwm" })
    local size = track:probe()
    check("音轨大小", size == 18000, size)
    check("音轨时长", math.abs(track:duration() - 3) < 0.01, track:duration())

    local data = track:window(1, 0.5)
    check("窗口长度 = 0.5s * 6000", data and #data == 3000, data and #data)

    local d0 = track:window(0, 0.1)
    local d1 = track:window(1, 0.1)
    check("不同偏移内容可区分", d0 ~= nil and d1 ~= nil)

    local last = track:window(2.9, 0.5)
    check("窗口超出末尾被截断", last and #last == 600, last and #last)
end

do
    local fake_speakers = { main = { { playAudio = function() return true end } }, left = {}, right = {} }
    local tracks = {
        mix = audiosource.track({ url = BASE .. "/audio.dfpwm" }),
        left = audiosource.track({ url = BASE .. "/audio_left.dfpwm" }),
        right = audiosource.track({ url = BASE .. "/audio_right.dfpwm" }),
    }
    local p = audiosource.player({
        tracks = tracks, speakers = fake_speakers,
        window_seconds = 0.5, start_time = 0,
    })
    check("有音频", p:has_audio() == true)
    check("初始时钟", p:clock() == 0, p:clock())

    local fed = p:feed_window(0, 0.5)
    check("喂入 3000 字节", fed == 3000, fed)
    check("时钟推进 0.5s", math.abs(p:clock() - 0.5) < 1e-6, p:clock())

    fed = p:feed_window(0.5, 0.5)
    check("继续推进", math.abs(p:clock() - 1.0) < 1e-6, p:clock())
end

-- 回归：扬声器满时**绝不能阻塞**。
-- 真机症状：播放一帧、放一小段音频，然后整个卡死。
-- 原因：旧 push_pcm 在扬声器满时进 while os.pullEvent() 等
-- speaker_audio_empty，把主循环的 frame_timer 事件吃掉了，
-- 主循环于是永远等一个不会再触发的 timer。
do
    local full_speaker = { playAudio = function() return false end }
    local tracks = { mix = audiosource.track({ url = BASE .. "/audio.dfpwm" }) }
    local p = audiosource.player({
        tracks = tracks, speakers = { main = { full_speaker }, left = {}, right = {} },
        window_seconds = 0.5, start_time = 0,
    })

    -- absorb 必须立刻返回，不能卡住
    local req = p:pump()
    local t0 = os.clock()
    p:absorb(req, string.rep("\0", 3000))
    local dt = os.clock() - t0
    check("扬声器满时 absorb 立即返回", dt < 0.05, dt)
    check("未发出的数据进了待发队列", p:queued() > 0, p:queued())

    -- flush 不能阻塞
    local okFlush = p:flush()
    check("flush 不阻塞且返回 false", okFlush == false, tostring(okFlush))
    check("队列仍在", p:queued() > 0, p:queued())
end

-- ======================================================================
print("\n[5] renderer —— tm_gpu 后端")
local renderer = require("renderer")

do
    local calls = { argc = 0 }
    local fake_gpu = {
        refreshSize = function() end,
        getSize = function() return 64, 36, 8, 6, 8 end,
        setSize = function(n) calls.setSize = n end,
        decodeImage = function(...)
            local n = select("#", ...)
            calls.argc = n
            return { ref = function() return "imgref" end, free = function() calls.freed = true end }
        end,
        drawImage = function(x, y, ref) calls.draw = { x, y, ref } end,
        sync = function() calls.sync = (calls.sync or 0) + 1 end,
        drawText = function() end,
        fill = function() end,
    }
    local r = renderer.new_tmgpu(fake_gpu)
    r:setup()   -- 不传 size，避免 mock 需要 setSize 的完整语义
    check("尺寸读到", r.width == 64 and r.height == 36, r.width .. "x" .. r.height)
    local png = make_png("x")
    local ok, err = r:present(png)
    check("present 成功", ok == true, err)
    check("decodeImage 收到全部字节", calls.argc == #png, calls.argc)
    check("drawImage 坐标 1 起", calls.draw[1] == 1 and calls.draw[2] == 1)
    check("传入 ref", calls.draw[3] == "imgref", calls.draw[3])
    check("sync 被调用", calls.sync == 1, calls.sync)
    check("image 被释放", calls.freed == true)
    check("kind 为 tm_gpu", r.kind == "tm_gpu", r.kind)
    check("尺寸读到", r.width == 64 and r.height == 36, r.width .. "x" .. r.height)

    r:present(make_png("y"))
    check("两次绘制计数", r.frames_drawn == 2, r.frames_drawn)
end

-- ======================================================================
print("\n[5b] renderer —— DirectGPU 后端")
do
    local calls = { loads = 0, updates = 0, removes = 0 }
    local fake = {
        autoDetectAndCreateDisplay = function() return 7 end,
        getDisplayInfo = function(id)
            return { id = id, pixelWidth = 320, pixelHeight = 180, resolutionMultiplier = 1 }
        end,
        loadJPEGRegion = function(id, data, x, y, w, h)
            calls.loads = calls.loads + 1
            calls.last = { id = id, len = #data, x = x, y = y, w = w, h = h }
        end,
        updateDisplay = function() calls.updates = calls.updates + 1 end,
        removeDisplay = function() calls.removes = calls.removes + 1; return true end,
        drawText = function() end,
        clear = function() end,
    }
    local r = renderer.new_directgpu(fake)
    local w, h = r:setup(1)
    check("setup 返回尺寸", w == 320 and h == 180, tostring(w) .. "x" .. tostring(h))
    check("display_id 记录", r.display_id == 7, r.display_id)
    check("kind 为 directgpu", r.kind == "directgpu")

    local jpeg = "\255\216" .. string.rep("\0", 40) .. "\255\217"
    local ok, err = r:present(jpeg)
    check("present 成功", ok == true, err)
    check("loadJPEGRegion 被调用", calls.loads == 1, calls.loads)
    check("传入完整二进制", calls.last.len == #jpeg, calls.last.len)
    check("区域为 0,0,w,h", calls.last.x == 0 and calls.last.y == 0
        and calls.last.w == 320 and calls.last.h == 180)
    check("updateDisplay 被调用", calls.updates == 1, calls.updates)
    check("帧计数", r.frames_drawn == 1, r.frames_drawn)

    r:teardown()
    check("teardown 移除显示", calls.removes == 1, calls.removes)
end

print("\n[5c] renderer —— 后端探测与格式约定")
do
    check("directgpu 期望 jpg", renderer.expected_format("directgpu") == "jpg")
    check("tm_gpu 期望 png", renderer.expected_format("tm_gpu") == "png")

    -- 只有 directgpu 时，prefer=directgpu 选中它
    local dg = {
        autoDetectAndCreateDisplay = function() return 3 end,
        getDisplayInfo = function() return { pixelWidth = 160, pixelHeight = 90 } end,
        loadJPEGRegion = function() end, updateDisplay = function() end,
        removeDisplay = function() return true end, drawText = function() end, clear = function() end,
    }
    local real_find = peripheral.find
    peripheral.find = function(kind)
        if kind == "directgpu" then return dg end
        return nil
    end
    local be, kind = renderer.detect({})
    check("选中 directgpu", kind == "directgpu", kind)
    check("尺寸正确", be and be.width == 160 and be.height == 90)

    -- 只有 tm_gpu 时，回退
    local tg = {
        refreshSize = function() end, setSize = function() end,
        getSize = function() return 64, 36, 8, 6, 8 end,
        decodeImage = function() return { ref = function() return "r" end, free = function() end } end,
        drawImage = function() end, sync = function() end,
        drawText = function() end, fill = function() end,
    }
    peripheral.find = function(kind)
        if kind == "tm_gpu" then return tg end
        return nil
    end
    local be2, kind2 = renderer.detect({})
    check("回退到 tm_gpu", kind2 == "tm_gpu", kind2)

    -- 都没有时报错
    peripheral.find = function() return nil end
    local be3, kind3, err3 = renderer.detect({})
    check("无外设返回 nil", be3 == nil)
    check("错误信息含两种外设", type(err3) == "string"
        and err3:find("DirectGPU") ~= nil and err3:find("tm_gpu") ~= nil, err3)

    peripheral.find = real_find
end

-- ======================================================================
print("\n[8] rangehttp —— 并发串行化（CC 事件丢弃死锁防护）")
do
    install_resources(20)
    local rangehttp2 = require("rangehttp")

    -- 模拟两个协程并发调用：cacheAhead 取帧 + 音频取窗口
    -- 如果没有锁，mock 的 inflight 检测会抛错（真实 CC 会挂死）
    local ok, err = pcall(function()
        local co1 = coroutine.create(function()
            for _ = 1, 3 do
                local d = rangehttp2.get(BASE .. "/frames.pak", { range = { 0, 10 } })
                assert(d ~= nil, "co1 got nil")
                coroutine.yield()
            end
        end)
        local co2 = coroutine.create(function()
            for _ = 1, 3 do
                local d = rangehttp2.get(BASE .. "/audio.dfpwm", { range = { 0, 10 } })
                assert(d ~= nil, "co2 got nil")
                coroutine.yield()
            end
        end)
        local alive = 2
        local steps = 0
        while alive > 0 and steps < 100 do
            steps = steps + 1
            for _, co in ipairs({ co1, co2 }) do
                if coroutine.status(co) ~= "dead" then
                    local okc, errc = coroutine.resume(co)
                    if not okc then error(errc, 0) end
                    if coroutine.status(co) == "dead" then alive = alive - 1 end
                end
            end
        end
        if alive > 0 then error("协程未跑完") end
    end)
    check("并发调用不冲突", ok, err)
    check("锁已释放", rangehttp2._lock_held() == false)
end

-- ======================================================================
print("\n[9] 端到端：模拟播放主循环的时间轴推进")
install_resources(40)

do
    local src = framesource.new({ base = BASE, name = "frames", cache_frames = 16 })
    src:refresh()
    local fps = 20
    local drawn, missing = 0, 0

    -- 模拟：每帧时刻先取数据，再"绘制"
    for frame = 1, 40 do
        local frames, covered = src:fetch(frame, 4)
        if frames and frames[1] then
            drawn = drawn + 1
        else
            missing = missing + 1
        end
    end
    check("40 帧全部可绘制", drawn == 40, drawn)
    check("无缺帧", missing == 0, missing)

    -- 验证 Range 请求数远小于帧数（批量效果）
    check("请求数远小于帧数", src.stats.pak < 40, src.stats.pak)
    check("索引请求数很少", src.stats.idx < 40, src.stats.idx)
end

-- ======================================================================
print("\n[7] 错误路径")
do
    mock.reset()
    local src = framesource.new({ base = "http://nope/x", name = "frames" })
    local ready, err = src:refresh()
    check("缺失资源返回 nil", ready == nil, ready)
    check("有错误信息", type(err) == "string", err)

    local frames, covered = src:fetch(1, 4)
    check("取帧失败返回 nil", frames == nil, frames)
    check("covered 为 0", covered == 0, covered)
end

do
    -- pak 数据被截断：不能把坏帧交给 GPU
    mock.reset()
    local idx, pak = build_pack(10)
    mock.add_resource(BASE .. "/frames.idx", idx)
    mock.add_resource(BASE .. "/frames.pak", pak:sub(1, 60))
    local src = framesource.new({ base = BASE, name = "frames" })
    src:refresh()
    local frames, covered = src:fetch(1, 10)
    check("截断数据只返回完整部分", frames ~= nil and covered < 10, covered)
    check("返回的帧都是完整 PNG", frames and frames[1]:sub(1, 4) == "\137PNG")
end

-- ======================================================================
print("\n" .. string.rep("=", 60))
print(("通过 %d 项, 失败 %d 项"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
