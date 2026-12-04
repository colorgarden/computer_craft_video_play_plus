--[[- tests/run_play_test.lua —— 跑通 play.lua 的完整启动路径

在 mock CC 环境里执行 play.lua，验证：
  * manifest 解析
  * 参数解析（-debug / -size / -t / -audio）
  * 预缓存（10 帧一批）
  * 渲染协程推进帧号
  * 音频窗口与主时钟
  * 收尾统计

运行： lua tests/run_play_test.lua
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

-- ----------------------------------------------------------------------
-- 构造打包产物
-- ----------------------------------------------------------------------
local function u32be(n)
    return string.char(
        math.floor(n / 16777216) % 256,
        math.floor(n / 65536) % 256,
        math.floor(n / 256) % 256,
        n % 256)
end

local function u64be(n)
    return u32be(math.floor(n / 4294967296)) .. u32be(n % 4294967296)
end

local FRAMES = 60
local FPS = 20
-- 模拟单帧绘制耗时（秒）。0 = 立即完成，0.2 = 真机 984x656 的实际水平。
local SLOW_DRAW = 0
local BASE = "http://test.local/demo"

local function build()
    mock.reset()
    local pngs, pak, idx = {}, {}, {}
    local offset = 0
    for i = 1, FRAMES do
        local png = "\137PNG\r\n\26\n" .. ("frame%04d"):format(i) .. string.rep("\0", 30)
        pngs[i] = png
        idx[#idx + 1] = u64be(offset) .. u32be(#png)
        pak[#pak + 1] = png
        offset = offset + #png
    end
    mock.add_resource(BASE .. "/frames.idx", table.concat(idx))
    mock.add_resource(BASE .. "/frames.pak", table.concat(pak))

    local seconds = math.ceil(FRAMES / FPS)
    local audio = string.rep("\128", seconds * 6000)
    mock.add_resource(BASE .. "/audio.dfpwm", audio)
    mock.add_resource(BASE .. "/audio_left.dfpwm", audio)
    mock.add_resource(BASE .. "/audio_right.dfpwm", audio)

    mock.add_resource(BASE .. "/manifest.json", textutils.serializeJSON({
        version = 1, name = "demo", fps = FPS, width = 64, height = 36,
        frames = FRAMES, duration = FRAMES / FPS, frames_file = "frames",
        format = "png", pix_fmt = "pal8", pak_bytes = #table.concat(pak),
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

-- ----------------------------------------------------------------------
-- 假 GPU / 扬声器
-- ----------------------------------------------------------------------
local gpu_calls = { decoded = 0, drawn = 0, synced = 0, texts = {} }

--- tm_gpu 假实现
local function make_gpu()
    return {
        refreshSize = function() end,
        setSize = function(n) gpu_calls.size = n end,
        getSize = function() return 64, 36, 8, 6, gpu_calls.size or 64 end,
        decodeImage = function(...)
            gpu_calls.decoded = gpu_calls.decoded + 1
            gpu_calls.last_argc = select("#", ...)
            return {
                ref = function() return "ref" .. gpu_calls.decoded end,
                free = function() end,
            }
        end,
        drawImage = function(x, y, ref)
            gpu_calls.drawn = gpu_calls.drawn + 1
            -- 可选：模拟真实解码/上传耗时，用于测「绘制太慢」的追帧行为
            if SLOW_DRAW and SLOW_DRAW > 0 then mock.advance(SLOW_DRAW) end
        end,
        sync = function() gpu_calls.synced = gpu_calls.synced + 1 end,
        drawText = function(x, y, t, c)
            gpu_calls.texts[#gpu_calls.texts + 1] = t
        end,
        fill = function() end,
    }
end

--- DirectGPU 假实现
local function make_directgpu()
    return {
        autoDetectAndCreateDisplay = function() return 1 end,
        autoDetectAndCreateDisplayWithResolution = function(r)
            gpu_calls.resolution = r
            return 1
        end,
        getDisplayInfo = function(id)
            return { id = id, pixelWidth = 64, pixelHeight = 36, resolutionMultiplier = 1 }
        end,
        loadJPEGRegion = function(id, data, x, y, w, h)
            gpu_calls.decoded = gpu_calls.decoded + 1
            gpu_calls.last_len = #data
            gpu_calls.region = { x, y, w, h }
        end,
        updateDisplay = function() gpu_calls.synced = gpu_calls.synced + 1 end,
        removeDisplay = function() gpu_calls.removed = true; return true end,
        drawText = function(id, t, x, y, r, g, b)
            gpu_calls.texts[#gpu_calls.texts + 1] = t
        end,
        clear = function() end,
    }
end

local audio_calls = { playAudio = 0 }

local function make_speaker()
    return {
        playAudio = function(pcm)
            audio_calls.playAudio = audio_calls.playAudio + 1
            audio_calls.last_samples = #pcm
            return true
        end,
    }
end


-- ----------------------------------------------------------------------
-- 环境
-- ----------------------------------------------------------------------
local function setup_env(backend)
    backend = backend or "tmgpu"
    local gpu = make_gpu()
    local dgpu = make_directgpu()
    local speaker = make_speaker()

    peripheral.getNames = function() return { "speaker_0" } end
    peripheral.getType = function(name)
        if name == "speaker_0" then return "speaker" end
        return nil
    end
    peripheral.wrap = function(name)
        if name == "speaker_0" then return speaker end
        if name == "gpu_0" then return gpu end
        if name == "dgpu_0" then return dgpu end
        return nil
    end
    peripheral.find = function(kind)
        if kind == "tm_gpu" and backend == "tmgpu" then return gpu end
        if kind == "directgpu" and backend == "directgpu" then return dgpu end
        if kind == "speaker" then return speaker end
        return nil
    end

    -- fs：src 目录下的文件都"存在"
    local existing = {}
    for _, name in ipairs({ "util", "clock", "rangehttp", "framesource", "audiosource",
                            "renderer", "logo", "speakerlib", "cc_big_http" }) do
        existing["/test/" .. name .. ".lua"] = true
    end
    existing["/test/play.lua"] = true

    fs.exists = function(p) return existing[p] == true end
    fs.isDir = function() return false end
    fs.getDir = function() return "test" end
    fs.open = function() return nil end

    shell.getRunningProgram = function() return "test/play.lua" end
    shell.run = function() return true end
    shell.openTab = function() return 2 end

    -- 屏蔽 print 噪音
    local real_print = print
    local captured = {}
    _G.print = function(...)
        local parts = {}
        for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
        captured[#captured + 1] = table.concat(parts, " ")
    end

    return gpu, speaker, captured, function() _G.print = real_print end
end

-- ----------------------------------------------------------------------
-- 跑 play.lua
-- ----------------------------------------------------------------------
local function run_play(args, backend)
    -- 必须先重置 gpu_calls 再建环境：假外设的闭包捕获的是这个表，
    -- 如果先 setup_env 再替换，闭包仍指向旧表，计数就看不到。
    gpu_calls = { decoded = 0, drawn = 0, synced = 0, texts = {} }
    audio_calls = { playAudio = 0 }
    local gpu, speaker, captured, restore = setup_env(backend)
    clock_value = 0
    step_counter = 0
    mock.virtual_time = 0
    mock.timers = {}
    mock.empty_pulls = 0

    -- play.lua 的主循环现在直接跑在 chunk 里（不再用 parallel），
    -- 所以要在协程里运行，由测试充当调度器：推进虚拟时钟 + resume。
    local chunk, err = loadfile("src/play.lua")
    if not chunk then
        restore()
        error(err, 0)
    end

    local finished = false
    local run_err = nil
    local co = coroutine.create(function()
        chunk(table.unpack(args))
        finished = true
    end)

    local step = 0
    local MAX_STEPS = 20000
    while not finished and step < MAX_STEPS do
        step = step + 1
        -- 推进虚拟时钟，让 timer 事件能到期
        mock.advance(0.05)
        clock_value = mock.virtual_time

        local okCo, e = coroutine.resume(co)
        if not okCo then
            run_err = e
            break
        end
        if coroutine.status(co) == "dead" then
            finished = true
        end
    end
    if not finished and not run_err then
        run_err = "play.lua 未在 " .. MAX_STEPS .. " 步内结束（可能死循环）"
    end

    restore()
    return (run_err == nil), run_err, captured, gpu_calls, audio_calls
end

-- ======================================================================
print("\n[1] 正常播放（默认参数）")
local pngs = build()
do
    local ok, err, out, calls, audio = run_play({ BASE })
    check("play.lua 正常退出", ok, err)
    check("解析出 60 帧", (table.concat(out, "\n"):find("60 frames") ~= nil))
    check("预缓存发生", (table.concat(out, "\n"):find("Pre%-caching") ~= nil))
    check("GPU 至少绘制若干帧", calls.drawn > 0, calls.drawn)
    check("decodeImage 收到完整字节",
        calls.last_argc == #pngs[1], calls.last_argc)
    check("sync 被调用", calls.synced > 0, calls.synced)
    check("播放结束提示", (table.concat(out, "\n"):find("Playback finished") ~= nil))
    check("打印可重播命令", (table.concat(out, "\n"):find("play http://test.local/demo") ~= nil))
end

print("\n[2] -debug")
do
    local ok, err, out, calls = run_play({ BASE, "-debug" })
    check("debug 模式正常", ok, err)
    local joined = table.concat(calls.texts, "|")
    check("HUD 显示帧进度", joined:find("%d+/%d+") ~= nil, "texts=[" .. joined .. "]")
    check("HUD 显示 FPS", joined:find("A:%d") ~= nil, joined)
    check("HUD 显示时间轴", joined:find("t=") ~= nil, joined)
end

print("\n[3] -size / -auto")
do
    local ok, err, out, calls = run_play({ BASE, "-size", "32" })
    check("size 生效", ok and gpu_calls.size == 32, gpu_calls.size)
end
do
    local ok, err = run_play({ BASE, "-auto" })
    check("-auto 不报错", ok, err)
    check("-auto 选出的 size 在范围内",
        gpu_calls.size and gpu_calls.size >= 16 and gpu_calls.size <= 64, gpu_calls.size)
end

print("\n[4] -t 起播偏移")
do
    local ok, err, out, calls = run_play({ BASE, "-t", "1" })
    check("-t 正常", ok, err)
    check("-t 后仍能绘制", calls.drawn > 0, calls.drawn)
end

print("\n[5] -audio off（静音）")
do
    local ok, err, out, calls, audio = run_play({ BASE, "-audio", "off" })
    check("静音模式正常", ok, err)
    check("没有调用扬声器", audio.playAudio == 0, audio.playAudio)
end

print("\n[6] -audio range（流式音频 + 音频主时钟）")
do
    local ok, err, out, calls, audio = run_play({ BASE, "-audio", "range" })
    check("range 音频模式正常", ok, err)
    check("调用了扬声器", audio.playAudio > 0, audio.playAudio)
    check("送出的样本数合理",
        audio.last_samples and audio.last_samples > 0, audio.last_samples)
end

print("\n[7] 错误路径")
do
    mock.reset()  -- 没有任何资源
    local ok, err, out = run_play({ BASE })
    check("缺 manifest 不崩溃", ok, err)
    local joined = table.concat(out, "\n")
    -- URL 且无 manifest.json -> 视为视频源，需要后端
    check("提示需要后端",
        joined:find("No ccvp backend") ~= nil or
        joined:find("Failed to read manifest") ~= nil, joined:sub(1, 300))
end

do
    -- 索引存在但为空
    mock.reset()
    mock.add_resource(BASE .. "/manifest.json", textutils.serializeJSON({
        version = 1, name = "empty", fps = 20, width = 64, height = 36,
        frames = 0, duration = 0, frames_file = "frames", pix_fmt = "pal8",
    }))
    mock.add_resource(BASE .. "/frames.idx", "")
    mock.add_resource(BASE .. "/frames.pak", "")
    local ok, err, out = run_play({ BASE })
    check("空索引不崩溃", ok, err)
    local joined = table.concat(out, "\n")
    check("提示索引为空或不可读",
        joined:find("index is empty") ~= nil or joined:find("Failed to read frame index") ~= nil,
        joined)
end

do
    local ok, err, out = run_play({})
    check("无参数打印帮助", ok, err)
    check("帮助含 Usage", (table.concat(out, "\n"):find("Usage:") ~= nil))
end

print("\n[8] DirectGPU 后端")
do
    -- DirectGPU 下帧格式应为 jpg
    mock.reset()
    local idx, pak, off = {}, {}, 0
    for i = 1, FRAMES do
        local jpeg = "\255\216" .. ("frame%04d"):format(i) .. string.rep("\0", 30) .. "\255\217"
        idx[#idx + 1] = u64be(off) .. u32be(#jpeg)
        pak[#pak + 1] = jpeg
        off = off + #jpeg
    end
    mock.add_resource(BASE .. "/frames.idx", table.concat(idx))
    mock.add_resource(BASE .. "/frames.pak", table.concat(pak))
    local seconds = math.ceil(FRAMES / FPS)
    local audio = string.rep("\128", seconds * 6000)
    mock.add_resource(BASE .. "/audio.dfpwm", audio)
    mock.add_resource(BASE .. "/audio_left.dfpwm", audio)
    mock.add_resource(BASE .. "/audio_right.dfpwm", audio)
    mock.add_resource(BASE .. "/manifest.json", textutils.serializeJSON({
        version = 1, name = "demo", fps = FPS, width = 64, height = 36,
        frames = FRAMES, duration = FRAMES / FPS, frames_file = "frames",
        format = "jpg", pak_bytes = #table.concat(pak),
        audio = {
            sample_rate = 48000, bytes_per_second = 6000,
            tracks = { mix = "audio.dfpwm", left = "audio_left.dfpwm", right = "audio_right.dfpwm" },
        },
    }))

    local ok, err, out, calls = run_play({ BASE }, "directgpu")
    check("DirectGPU 模式正常", ok, err)
    local joined = table.concat(out, "\n")
    check("报告后端为 directgpu", joined:find("Backend: directgpu") ~= nil,
        joined:sub(1, 300))
    check("loadJPEGRegion 被调用", calls.decoded > 0, calls.decoded)
    check("updateDisplay 被调用", calls.synced > 0, calls.synced)
    check("传入完整 JPEG", calls.last_len and calls.last_len > 0, calls.last_len)
    check("区域尺寸正确", calls.region and calls.region[3] == 64 and calls.region[4] == 36,
        calls.region and table.concat(calls.region, ","))
end

print("\n[9] 后端与格式不匹配时告警")
do
    -- manifest 说 png，但只有 directgpu
    mock.reset()
    local idx, pak, off = {}, {}, 0
    for i = 1, 20 do
        local png = "\137PNG\r\n\26\n" .. ("f%04d"):format(i) .. string.rep("\0", 30)
        idx[#idx + 1] = u64be(off) .. u32be(#png)
        pak[#pak + 1] = png
        off = off + #png
    end
    mock.add_resource(BASE .. "/frames.idx", table.concat(idx))
    mock.add_resource(BASE .. "/frames.pak", table.concat(pak))
    mock.add_resource(BASE .. "/manifest.json", textutils.serializeJSON({
        version = 1, name = "demo", fps = FPS, width = 64, height = 36,
        frames = 20, duration = 1, frames_file = "frames", format = "png",
        pix_fmt = "pal8",
    }))
    local ok, err, out = run_play({ BASE }, "directgpu")
    check("不崩溃", ok, err)
    local joined = table.concat(out, "\n")
    check("提示格式不匹配", joined:find("pack format is 'png'") ~= nil, joined:sub(1, 400))
    check("建议 --format jpg", joined:find("%-%-format jpg") ~= nil)
end

-- ======================================================================
print("\n[10] ccvp 服务端模式")
do
    local SRV = "http://ccvp.test"
    local JOB = "abc123"
    mock.reset()

    -- /health 返回 ok -> 识别为 ccvp 后端
    mock.add_resource(SRV .. "/health", "ok")

    -- 创建任务响应
    mock.add_resource(SRV .. "/api/jobs", textutils.serializeJSON({
        status = "success", job_id = JOB, cache_hit = false,
    }))

    -- 任务状态：已完成，120 帧 jpg
    mock.add_resource(SRV .. "/api/jobs/" .. JOB, textutils.serializeJSON({
        job_id = JOB, status = "completed", frames_ready = FRAMES,
        index_bytes = FRAMES * 12, pak_bytes = 9999, format = "jpg",
        width = 64, height = 36, fps = FPS, duration = FRAMES / FPS,
        progress = { frames_done = FRAMES, frames_total = FRAMES, stage = "done" },
    }))

    -- 流数据：jpg 帧
    local idx, pak, off = {}, {}, 0
    for i = 1, FRAMES do
        local jpeg = "\255\216" .. ("f%04d"):format(i) .. string.rep("\0", 30) .. "\255\217"
        idx[#idx + 1] = u64be(off) .. u32be(#jpeg)
        pak[#pak + 1] = jpeg
        off = off + #jpeg
    end
    local stream_base = SRV .. "/stream/" .. JOB
    mock.add_resource(stream_base .. "/frames.idx", table.concat(idx))
    mock.add_resource(stream_base .. "/frames.pak", table.concat(pak))

    local audio = string.rep("\128", 3 * 6000)
    mock.add_resource(stream_base .. "/audio.dfpwm", audio)
    mock.add_resource(stream_base .. "/audio_left.dfpwm", audio)
    mock.add_resource(stream_base .. "/audio_right.dfpwm", audio)

    local ok, err, out, calls = run_play(
        { "http://example.com/v.mp4", "-server", SRV }, "directgpu")
    check("服务端模式正常", ok, err)
    local joined = table.concat(out, "\n")
    check("创建了任务", joined:find("Job " .. JOB) ~= nil, joined:sub(1, 500))
    check("等待就绪", joined:find("Ready:") ~= nil, joined:sub(1, 600))
    check("Stream base 指向 /stream", joined:find("/stream/" .. JOB) ~= nil,
        joined:sub(1, 700))
    check("DirectGPU 收到 JPEG", calls.decoded > 0, calls.decoded)
    check("区域尺寸来自任务", calls.region and calls.region[3] == 64,
        calls.region and table.concat(calls.region, ","))
end

print("\n[11] -server 指定后端 + B 站源")
do
    local SRV = "http://ccvp.test2"
    mock.reset()
    mock.add_resource(SRV .. "/health", "ok")
    mock.add_resource(SRV .. "/api/jobs", textutils.serializeJSON({
        status = "success", job_id = "j2", cache_hit = true,
    }))
    mock.add_resource(SRV .. "/api/jobs/j2", textutils.serializeJSON({
        job_id = "j2", status = "completed", frames_ready = 20,
        format = "jpg", width = 64, height = 36, fps = FPS, duration = 1,
        progress = { frames_total = 20 },
    }))
    local idx, pak, off = {}, {}, 0
    for i = 1, 20 do
        local jpeg = "\255\216" .. ("g%04d"):format(i) .. string.rep("\0", 20) .. "\255\217"
        idx[#idx + 1] = u64be(off) .. u32be(#jpeg)
        pak[#pak + 1] = jpeg
        off = off + #jpeg
    end
    mock.add_resource(SRV .. "/stream/j2/frames.idx", table.concat(idx))
    mock.add_resource(SRV .. "/stream/j2/frames.pak", table.concat(pak))

    -- base 是一个普通 URL（会被当作视频源），-server 指定后端
    local ok, err, out = run_play({ "http://example.com/v.mp4", "-server", SRV }, "directgpu")
    check("-server 模式正常", ok, err)
    local joined = table.concat(out, "\n")
    check("命中复用", joined:find("reused") ~= nil, joined:sub(1, 500))
end

print("\n[11b] task_id 直接播放（上游语义）")
do
    local SRV = "http://ccvp.test3"
    local JOB = "a87dc1002"
    mock.reset()
    mock.add_resource(SRV .. "/health", "ok")
    mock.add_resource(SRV .. "/api/jobs/" .. JOB, textutils.serializeJSON({
        job_id = JOB, status = "completed", frames_ready = 20,
        format = "jpg", width = 64, height = 36, fps = FPS, duration = 1,
        progress = { frames_total = 20 },
    }))
    local idx, pak, off = {}, {}, 0
    for i = 1, 20 do
        local jpeg = "\255\216" .. ("t%04d"):format(i) .. string.rep("\0", 20) .. "\255\217"
        idx[#idx + 1] = u64be(off) .. u32be(#jpeg)
        pak[#pak + 1] = jpeg
        off = off + #jpeg
    end
    mock.add_resource(SRV .. "/stream/" .. JOB .. "/frames.idx", table.concat(idx))
    mock.add_resource(SRV .. "/stream/" .. JOB .. "/frames.pak", table.concat(pak))

    local ok, err, out = run_play({ JOB, "-server", SRV }, "directgpu")
    check("task_id 模式正常", ok, err)
    local joined = table.concat(out, "\n")
    check("提示播放已有任务", joined:find("Playing existing job") ~= nil,
        joined:sub(1, 400))
    check("没有创建新任务", joined:find("Requesting job") == nil, joined:sub(1, 400))
    check("走 /stream/", joined:find("/stream/" .. JOB) ~= nil, joined:sub(1, 500))
end

print("\n[11c] 把服务端地址当视频源时给出明确提示")
do
    local SRV = "http://ccvp.test4"
    mock.reset()
    mock.add_resource(SRV .. "/health", "ok")

    local ok, err, out = run_play({ SRV, "-server", SRV }, "directgpu")
    check("不崩溃", ok, err)
    local joined = table.concat(out, "\n")
    check("提示这是后端地址", joined:find("That URL is the backend itself") ~= nil,
        joined:sub(1, 400))
    check("给出正确示例", joined:find("Pass a video URL instead") ~= nil,
        joined:sub(1, 500))
    check("没有发起任务创建", joined:find("Requesting job") == nil, joined:sub(1, 300))
end

print("\n[12] /health 不匹配时回退静态模式")
do
    mock.reset()
    -- 没有 /health，只有 manifest.json
    local idx, pak, off = {}, {}, 0
    for i = 1, 20 do
        local png = "\137PNG\r\n\26\n" .. ("h%04d"):format(i) .. string.rep("\0", 20)
        idx[#idx + 1] = u64be(off) .. u32be(#png)
        pak[#pak + 1] = png
        off = off + #png
    end
    mock.add_resource(BASE .. "/frames.idx", table.concat(idx))
    mock.add_resource(BASE .. "/frames.pak", table.concat(pak))
    mock.add_resource(BASE .. "/manifest.json", textutils.serializeJSON({
        version = 1, name = "static", fps = FPS, width = 64, height = 36,
        frames = 20, duration = 1, frames_file = "frames", format = "png",
    }))

    local ok, err, out = run_play({ BASE }, "tmgpu")
    check("静态模式正常", ok, err)
    local joined = table.concat(out, "\n")
    check("没有误判为后端", joined:find("Detected ccvp backend") == nil, joined:sub(1, 300))
    check("读到静态 manifest", joined:find("static") ~= nil, joined:sub(1, 400))
end

-- ======================================================================
print("\n[11] 慢绘制（每帧 200ms，超出 20fps 的 50ms 预算）")
-- 真机现象：984x656 单帧绘制约 200ms，而 20fps 的帧预算是 50ms。
-- 追帧逻辑会让 state.frame 一路甩到预取窗口之外，然后报
-- "No available video data"。这里验证：不崩、不卡死，且诊断能区分
-- 「绘制太慢」和「网络太慢」。
do
    mock.reset()
    local total = 400
    local pak, idx = {}, {}
    local off = 0
    for i = 1, total do
        local png = "\137PNG\r\n\26\n" .. ("f%04d"):format(i) .. string.rep("\0", 30)
        idx[#idx + 1] = u64be(off) .. u32be(#png)
        pak[#pak + 1] = png
        off = off + #png
    end
    mock.add_resource(BASE .. "/frames.idx", table.concat(idx))
    mock.add_resource(BASE .. "/frames.pak", table.concat(pak))
    mock.add_resource(BASE .. "/manifest.json", textutils.serializeJSON({
        version = 1, name = "slow", fps = FPS, width = 64, height = 36,
        frames = total, duration = total / FPS, frames_file = "frames", format = "png",
    }))

    SLOW_DRAW = 0.2
    local ok, err, out = run_play({ BASE }, "tmgpu")
    SLOW_DRAW = 0

    check("慢绘制不崩溃", ok, err)
    local joined = table.concat(out, "\n")
    check("打印 Playback start 诊断", joined:find("Playback start:") ~= nil,
        joined:sub(1, 300))
    -- 关键断言：慢绘制时应该退化为「慢动作」并持续出画，
    -- 而不是画一帧就停（真机曾出现只有 1 帧然后饿死）。
    local drawn = tonumber(joined:match("Drawn: (%d+)"))
    check("慢绘制仍在持续出画", drawn ~= nil and drawn >= 20, tostring(drawn))
    -- 必须能自我诊断是「绘制受限」而不是笼统说网络慢
    check("报告平均绘制耗时", joined:find("Draw: avg") ~= nil, joined:sub(1, 400))
    check("识别为绘制受限", joined:find("draw%-limited") ~= nil, joined:sub(1, 400))
end

print("\n[11c] B 站 dash：audio_url 必须随请求发给后端")
-- 真机症状：B 站视频完全没声音，后端日志显示「音频=false」。
-- 原因：dash 的音视频是两条 URL，只发 video_url 就只有纯视频轨。
do
    local SRV = "http://ccvp.test5"
    mock.reset()

    -- 用桩替换 bilibili，返回分离的音视频两条 URL
    package.loaded["bilibili"] = {
        -- play.lua:351 先用 parse_url 判定输入是不是 B 站地址
        parse_url = function() return { bvid = "BV1xx411c7mD" } end,
        resolve = function()
            return {
                kind = "dash",
                video_url = "https://cdn.example.com/v.m4s",
                audio_url = "https://cdn.example.com/a.m4s",
                title = "dash clip", quality_name = "360P",
                width = 640, height = 360, duration = 5,
            }
        end,
    }

    mock.add_resource(SRV .. "/health", "ok")
    mock.add_resource(SRV .. "/api/jobs", textutils.serializeJSON({
        status = "success", job_id = "j5", cache_hit = false,
    }))
    mock.add_resource(SRV .. "/api/jobs/j5", textutils.serializeJSON({
        job_id = "j5", status = "completed", frames_ready = 20,
        format = "jpg", width = 64, height = 36, fps = FPS, duration = 1,
        progress = { frames_total = 20 },
    }))
    local idx5, pak5, off5 = {}, {}, 0
    for i = 1, 20 do
        local jpeg = "\255\216" .. ("h%04d"):format(i) .. string.rep("\0", 20) .. "\255\217"
        idx5[#idx5 + 1] = u64be(off5) .. u32be(#jpeg)
        pak5[#pak5 + 1] = jpeg
        off5 = off5 + #jpeg
    end
    mock.add_resource(SRV .. "/stream/j5/frames.idx", table.concat(idx5))
    mock.add_resource(SRV .. "/stream/j5/frames.pak", table.concat(pak5))

    local ok, err = run_play(
        { "https://www.bilibili.com/video/BV1xx411c7mD", "-server", SRV }, "directgpu")
    package.loaded["bilibili"] = nil

    check("B 站 dash 模式正常", ok, err)

    local jobBody = nil
    for _, rec in ipairs(mock.request_log) do
        local u = tostring(rec.url)
        if u:find("/api/jobs", 1, true) and not u:find("/api/jobs/", 1, true) then
            jobBody = rec.body
        end
    end
    check("发出了 /api/jobs 请求", jobBody ~= nil, tostring(#mock.request_log))
    check("请求体含 audio_url", jobBody ~= nil
        and jobBody:find("audio_url", 1, true) ~= nil, tostring(jobBody))
    check("audio_url 指向音轨", jobBody ~= nil
        and jobBody:find("a%.m4s") ~= nil, tostring(jobBody))
end

-- ======================================================================
os.clock = real_clock
print("\n" .. string.rep("=", 60))
print(("通过 %d 项, 失败 %d 项"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
