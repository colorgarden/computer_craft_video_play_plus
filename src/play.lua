--[[- play.lua —— ComputerCraft 视频播放器（HTTP Range 取帧与音频）

与上游 computer_craft_video_play 的关系
--------------------------------------
**客户端语义保持一致，数据通道换成标准 HTTP Range。**

上游：play.lua 把视频 URL 发给 Python 后端 -> 后端 yt-dlp 下载 + ffmpeg 拆帧 ->
      前端轮询任务 -> 按 10 帧一包 `GET /api/framepack` 取 FramePack ->
      整条音轨交给 speakerlib -> tm_gpu 解码渲染。

本版：后端换成 Go（ccvp，见 server 分支），数据通道换成
      「静态资源 + RFC 7233 Range」：
          * 索引   GET frames.idx   Range: bytes=(first-1)*12 ..
          * 帧数据 GET frames.pak   Range: bytes=<offset> ..
          * 音频   GET audio.dfpwm  Range: bytes=t*6000 ..
      也支持纯静态托管（tools/pack.py 产物），此时不需要任何后端。
      解码与渲染仍是 DirectGPU / tm_gpu + speakerlib，
      参数、调试输出、预缓存策略、10 帧一批、边播边缓冲、追帧同步保持一致。

为什么必须逐帧取
----------------
CC 的 Lua 没有 H.264/VP9 解码器，也没有 ffmpeg，所以「转码」只能在后端或
打包阶段完成。运行时 CC 只做三件它真能做的事：
    1. HTTP Range 取字节        （rangehttp.lua，超 16MiB 回退 cc_big_http）
    2. JPEG/PNG 交给图形外设解码 （DirectGPU / tm_gpu 的 STBImage）
    3. DFPWM 交给 speaker 播放   （cc.audio.dfpwm / speakerlib）

重要约束：CC 的 http.get 会丢弃所有 URL 不匹配的事件，
多个协程并发请求必然死锁。rangehttp.lua 用全局锁串行化所有请求。

静态资源布局（ccvp 或 tools/pack.py 产出）
------------------------------------------
    manifest.json        元信息（fps / 尺寸 / 帧数 / 音轨）
    frames.idx           每帧 12 字节，大端 offset u64 + length u32
    frames.pak           帧连续流（JPEG 或 PNG，由 manifest.format 决定）
    audio.dfpwm          DFPWM 混音轨（48000Hz 单声道，6000 字节/秒）
    audio_left.dfpwm     左声道
    audio_right.dfpwm    右声道

图形后端（自动探测）
--------------------
    DirectGPU   JPEG 在 Java 侧原生解码，Lua 只传二进制 → 首选
    tm_gpu      PNG 需要 Lua 展开成数字表，每帧有装箱成本 → 回退

支持库（首次运行自动下载，与上游一致）
--------------------------------------
    speakerlib.lua    https://git.liulikeji.cn/xingluo/cc_speakerlib/raw/branch/main/speakerlib.lua
    cc_big_http.lua   https://git.liulikeji.cn/xingluo/cc_big_http/raw/branch/main/cc_big_http.lua

用法（与上游一致）
------------------
    play <视频URL | task_id | 静态包目录> [options]

    play http://example.com/video.mp4              # 走默认后端转码
    play a87dc1002                                 # 播放已有任务
    play http://example.com/demo/                  # 静态包目录
    play "https://www.bilibili.com/video/BV..."    # CC 端解析直链，后端转码

Options:
    -server <url>   后端地址（默认 http://colorgarden.top:8437）
    -debug          调试信息（帧进度 / FPS / 渲染耗时 / 分辨率 / ID）
    -backend <kind> directgpu（默认）| tmgpu
    -res <N>        DirectGPU 分辨率倍率（0=自动）
    -auto           按 640x360 目标自动选 GPU Size（tm_gpu）
    -h / -high      rgb24 高彩模式（tm_gpu，默认 pal8）
    -size <N>       GPU Size，16-64（tm_gpu）
    -gpu <id>       指定外设
    -t <sec>        从第 N 秒开始
    -fps <N>        请求后端打包的帧率（默认 20）
    -batch <N>      单次 Range 取帧数（默认 10）
    -pack-size WxH  后端打包尺寸（默认跟随显示尺寸，如 320x180）
    -cookie <SESSDATA>  B站登录 Cookie（未登录最高 480P）
    -audio <mode>   speakerlib（默认）| range | off
    -page <N>       B 站分 P 序号
    -height <N>     B 站优先清晰度高度
    -loop           循环
    -help           帮助
]]

local VERSION = "2.0.0"
local mypath = "/" .. fs.getDir(shell.getRunningProgram())
package.path = mypath .. "/?.lua;" .. package.path

-- ---------------------------------------------------------------------
-- 支持库与模块
-- ---------------------------------------------------------------------
local SUPPORT_LIBS = {
    {
        name = "speakerlib",
        url = "https://git.liulikeji.cn/xingluo/cc_speakerlib/raw/branch/main/speakerlib.lua",
    },
    {
        name = "cc_big_http",
        url = "https://git.liulikeji.cn/xingluo/cc_big_http/raw/branch/main/cc_big_http.lua",
    },
}

local MODULES = { "util", "clock", "rangehttp", "framesource", "audiosource", "renderer" }

local function file_exists(p)
    return fs.exists(p) and not fs.isDir(p)
end

local function ensure_file(name, url)
    local path = mypath .. "/" .. name .. ".lua"
    if file_exists(path) then return true end
    if not url then return false end
    print(("[setup] 下载 %s.lua"):format(name))
    local ok = shell.run("wget", url, path)
    return ok and file_exists(path)
end

local missing_self = {}
for _, lib in ipairs(SUPPORT_LIBS) do
    ensure_file(lib.name, lib.url)   -- 失败不致命，后续会回退
end
for _, name in ipairs(MODULES) do
    if not file_exists(mypath .. "/" .. name .. ".lua") then
        missing_self[#missing_self + 1] = name
    end
end
if #missing_self > 0 then
    error(("缺少模块: %s\n请把它们放到 %s"):format(table.concat(missing_self, ", "), mypath), 0)
end

-- 清掉可能残留的 HTTP 串行锁。
-- _G 在同一个电脑内跨程序运行保留，package.loaded 也会缓存已加载的模块，
-- 所以仅靠 rangehttp 模块加载时清锁并不可靠：若上一次 play 崩在
-- acquire 与 release 之间，锁会一直是 true，导致本次卡在第一个请求上
-- （症状：停在 "Reading frame index..." 一动不动）。这里每次启动都清一次。
local LOCK_KEY = "__ccvp_http_lock"
if _G[LOCK_KEY] then
    print("[W] 检测到上次运行残留的 HTTP 锁，已清理")
    _G[LOCK_KEY] = nil
end

local util = require("util")
local clock = require("clock")
local rangehttp = require("rangehttp")
local framesource = require("framesource")
local audiosource = require("audiosource")
local renderer = require("renderer")

-- ---------------------------------------------------------------------
-- 参数（保持上游命名与语义）
-- ---------------------------------------------------------------------
local HELP = [[
Usage: play <video_url | task_id | pack_dir> [options]

  video_url   视频地址（http/https）或 B 站地址，配合 -server 由后端转码
  task_id     已有任务 ID（纯数字或十六进制），直接播放
  pack_dir    静态包目录（含 manifest.json），无后端时使用

Options:
  -server <url>    ccvp 后端地址（默认 http://colorgarden.top:8437 见 DEFAULT_SERVER）
  -debug           Enable debug mode with performance metrics
  -backend <kind>  directgpu (default) | tmgpu
  -res <N>         DirectGPU resolution multiplier (0=auto)
  -auto            Automatically adjust resolution for best quality
  -h/-high         Use high color mode (rgb24) instead of palette (pal8)
  -size <N>        Set GPU size to NxN (16-64)   [tm_gpu only]
  -gpu <id>        Specify GPU peripheral ID to use
  -t <sec>         Start from N seconds
  -page <N>        Bilibili part number
  -height <N>      Bilibili preferred quality height
  -audio <mode>    speakerlib (default) | range | off
  -fps <N>         Target fps for backend packing (default 20)
  -batch <N>       Frames per Range request (default 10)
  -pack-size WxH   Backend packing size (default: display size, e.g. 320x180)
  -cookie <SESSDATA> Bilibili login cookie (480p max without it)
  -loop            Loop playback
  -help            Show this help
]]

-- 默认后端地址。上游是写死的 newgmapi.liulikeji.cn，这里换成本项目的部署。
local DEFAULT_SERVER = "http://colorgarden.top:8437"

local opts = {
    input = nil,          -- 第一个位置参数（视频源 / task_id / 包目录）
    server = nil,         -- 后端地址，nil 表示用 DEFAULT_SERVER
    debug = false,
    auto = false,
    pix_fmt = "pal8",
    size = 64,
    gpu_id = nil,
    start = 0,
    audio_mode = "speakerlib",
    loop = false,
    timeout = 20,
    backend = nil,
    resolution = nil,
    page = 1,
    prefer_height = 360,
    fps = 20,
    batch = 10,
}

do
    local argv = { ... }
    local i = 1
    while i <= #argv do
        local a = argv[i]
        local nxt = argv[i + 1]
        if a == "-debug" then
            opts.debug = true
        elseif a == "-auto" then
            opts.auto = true
        elseif a == "-h" or a == "-high" then
            opts.pix_fmt = "rgb24"
        elseif a == "-size" and nxt then
            local n = tonumber(nxt)
            if not n or n < 16 or n > 64 then
                error("Invalid gpu_Size value. Must be a number between 16 and 64.", 0)
            end
            opts.size = math.floor(n)
            i = i + 1
        elseif a == "-gpu" and nxt then
            opts.gpu_id = nxt
            i = i + 1
        elseif a == "-backend" and nxt then
            if nxt ~= "directgpu" and nxt ~= "tmgpu" then
                error("-backend must be directgpu / tmgpu", 0)
            end
            opts.backend = nxt
            i = i + 1
        elseif a == "-res" and nxt then
            opts.resolution = tonumber(nxt)
            i = i + 1
        elseif a == "-server" and nxt then
            opts.server = nxt
            i = i + 1
        elseif a == "-fps" and nxt then
            opts.fps = math.max(1, math.min(60, tonumber(nxt) or 20))
            i = i + 1
        elseif a == "-batch" and nxt then
            opts.batch = math.max(1, math.min(32, tonumber(nxt) or 10))
            i = i + 1
        elseif a == "-pack-size" and nxt then
            opts.pack_size = nxt
            i = i + 1
        elseif a == "-cookie" and nxt then
            -- B 站登录 Cookie（SESSDATA）。未登录只给到 480P。
            opts.cookie = nxt
            i = i + 1
        elseif a == "-t" and nxt then
            opts.start = math.max(0, tonumber(nxt) or 0)
            i = i + 1
        elseif a == "-audio" and nxt then
            if nxt ~= "speakerlib" and nxt ~= "range" and nxt ~= "off" then
                error("-audio must be speakerlib / range / off", 0)
            end
            opts.audio_mode = nxt
            i = i + 1
        elseif a == "-loop" then
            opts.loop = true
        elseif a == "-page" and nxt then
            opts.page = math.max(1, tonumber(nxt) or 1)
            i = i + 1
        elseif a == "-height" and nxt then
            opts.prefer_height = math.max(144, tonumber(nxt) or 360)
            i = i + 1
        elseif a == "-help" then
            print(HELP)
            error("Help requested", 0)
        elseif a:sub(1, 1) ~= "-" and not opts.input then
            opts.input = a
        end
        i = i + 1
    end
end

if not opts.input then
    print(HELP)
    return
end

-- ---------------------------------------------------------------------
-- 输入判定（对齐上游语义）
-- ---------------------------------------------------------------------
-- 上游：play <视频URL> 或 play <task_id>，服务端由 -server 指定。
-- 本版保持这个约定，额外支持「静态包目录」作为无后端时的退路。
--
-- 判定顺序（不靠猜）：
--   1. 纯数字 / 短十六进制    -> task_id
--   2. B 站地址              -> 解析直链，交给后端
--   3. http(s) 地址          -> 视频源，交给后端
--   4. 其它                  -> 本地/相对路径的静态包
--
-- 「是不是服务端地址」不再是判据：服务端只来自 -server 或 DEFAULT_SERVER。
local input = opts.input
local server_url = opts.server or DEFAULT_SERVER
if server_url:sub(-1) == "/" then server_url = server_url:sub(1, -2) end

--- 安全 GET：无论成功失败都关闭句柄。
---
--- 为什么必须这样做：CC 的 http.get 在 HTTP 错误（404/403/416…）时不返回
--- handle，而是返回 (nil, reasonPhrase, errorResponseHandle)。
--- 那个 errorResponseHandle 若不一并关闭，就永久占着一个 HTTP 资源槽；
--- 泄漏满 CoreConfig.httpMaxRequests（默认 16）之后，所有 http.request
--- 都会抛 "Too many ongoing HTTP requests"。
--- 返回 (body, code) 或 (nil, code, errMessage)
local function safe_get(url, accept, binary)
    local handle, err, errResponse = http.get(url, accept, binary)
    if handle then
        local okCode, code = pcall(function() return handle.getResponseCode() end)
        local okRead, body = pcall(function() return handle.readAll() end)
        pcall(function() handle.close() end)
        return (okRead and body) or nil, okCode and code or nil, nil
    end
    local code, msg
    if errResponse then
        pcall(function() code, msg = errResponse.getResponseCode() end)
        pcall(function() errResponse.close() end)
    end
    return nil, code, tostring(msg or err or "request failed")
end

local function probe_server(url)
    if type(url) ~= "string" or url == "" then return false end
    local body, code = safe_get(url .. "/health", { ["Accept"] = "text/plain" }, false)
    return code == 200 and type(body) == "string" and body:sub(1, 2) == "ok"
end

-- 分类输入
local kind = nil          -- "task" | "video" | "pack"
local task_id = nil
local video_src = nil
local audio_src = nil   -- B 站 dash 的独立音频轨（可为空）

local function looks_like_task_id(s)
    -- 上游 task_id 是 uuid4 的前 8 位十六进制；
    -- 本版 ccvp 的 job id 是 fmt("%06x%03x")，9 位十六进制。
    -- 两者都接受，长度限制 6..16 避免把短词误判成 id。
    if #s < 6 or #s > 16 then return false end
    return s:match("^%x+$") ~= nil
end

--- 探测某个目录下是否有可解析的 manifest.json
--- 静态包目录和视频 URL 都可能以 http(s) 开头，只能靠这个区分
local function has_manifest(dir)
    local url = dir:gsub("/+$", "") .. "/manifest.json"
    local body, code = safe_get(url, { ["Accept"] = "application/json" }, false)
    if code ~= 200 or type(body) ~= "string" or #body == 0 then return false end
    local okj, data = pcall(textutils.unserializeJSON, body)
    return okj and type(data) == "table" and type(data.frames) == "number"
end

do
    -- 1. task_id
    if looks_like_task_id(input) then
        kind = "task"
        task_id = input

    -- 2. B 站
    else
        local ok_bili, bili = pcall(require, "bilibili")
        local parsed = ok_bili and bili and bili.parse_url(input) or nil
        if parsed then
            print("Detected Bilibili URL: " .. input)
            -- Cookie（SESSDATA）决定清晰度上限：未登录 B 站只给到 480P。
            if opts.cookie and bili.set_cookie then
                bili.set_cookie(opts.cookie)
                print("Using login cookie (higher qualities unlocked)")
            end
            local want_h = opts.prefer_height or 360
            print(("Resolving direct stream URLs (wbi signed, target %dp)..."):format(want_h))
            local stream, err = bili.resolve(input, {
                page = opts.page or 1,
                prefer_height = want_h,
                timeout = 20,
            })
            if not stream then
                print("Bilibili resolve failed: " .. tostring(err))
                return
            end
            print(("  %s  %s  %s"):format(
                tostring(stream.title or "?"),
                tostring(stream.quality_name or stream.quality or "?"),
                stream.height and (tostring(stream.width) .. "x" .. tostring(stream.height)) or ""))
            -- 没拿到目标清晰度时说清原因，避免以为参数没生效
            local got_h = tonumber(stream.height) or 0
            if got_h > 0 and got_h < want_h then
                local av = stream.available_heights or {}
                local maxh = av[1] or got_h
                print(("  [W] requested %dp but got %dp (max available %dp)")
                    :format(want_h, got_h, maxh))
                if not stream.logged_in then
                    print("      not logged in: Bilibili caps unauthenticated at 480p")
                    print("      pass -cookie <SESSDATA> to unlock 720p/1080p")
                end
            end
            kind = "video"
            video_src = stream.video_url
            -- B 站 dash 的音视频是**分开的两条 URL**：video_url 只是纯视频轨，
            -- 里面没有音轨。必须把 audio_url 一起交给后端，否则后端 ffprobe
            -- 得到「音频=false」，产出的 job 没有 audio.dfpwm，播放时必然静音。
            audio_src = stream.audio_url
            if audio_src and opts.audio_mode ~= "off" then
                print("  audio track: separate dash stream")
            end

        -- 3/4. URL 或本地路径：先看是不是静态包目录
        elseif has_manifest(input) then
            kind = "pack"

        elseif input:match("^https?://") then
            kind = "video"
            video_src = input

        else
            -- 既不是 URL 也没有 manifest.json
            kind = "pack"   -- 交给下面的 manifest 读取去报错，信息更具体
        end
    end
end

-- 服务端可用性
local server_ok = probe_server(server_url)
if kind == "video" and not server_ok then
    print("No ccvp backend at " .. server_url)
    print("A backend is required to transcode video URLs.")
    print("Start one with: ccvp serve -addr :8437")
    print("Or point -server at an existing instance.")
    return
end
if kind == "task" and not server_ok then
    print("No ccvp backend at " .. server_url .. " (needed to resolve task ids)")
    return
end

-- 防呆：把服务端地址当视频源是最常见的误用
if kind == "video" and video_src then
    local norm_src = video_src:gsub("/+$", "")
    if norm_src == server_url then
        print("That URL is the backend itself: " .. server_url)
        print("Pass a video URL instead, e.g.:")
        print("  play http://example.com/video.mp4 -server " .. server_url)
        print("  play " .. server_url .. "/sources/demo.mp4 -server " .. server_url)
        return
    end
end

local base = nil
local job_id = nil

-- ---------------------------------------------------------------------
-- 后端模式：创建/复用任务
-- ---------------------------------------------------------------------
if kind == "task" then
    job_id = task_id
    print("Playing existing job: " .. job_id)
    base = server_url .. "/stream/" .. job_id

elseif kind == "video" then
    -- 分辨率对齐当前显示后端
    local pre_backend = renderer.detect({ debug = false, prefer = opts.backend or "directgpu" })
    local want_format = "jpg"
    local want_w, want_h = 64, 36
    if pre_backend then
        want_format = renderer.expected_format(pre_backend.kind)
        want_w, want_h = pre_backend.width, pre_backend.height
        pre_backend:teardown()
    end

    -- -pack-size WxH：控制后端打包尺寸，与显示尺寸解耦。
    --
    -- 为什么需要：DirectGPU 的显示尺寸往往很大（实测 984x656），
    -- 按显示尺寸打包会得到 40KB/帧的 JPEG，单帧绘制约 200ms，
    -- 20fps 需要 800KB/s 吞吐且帧预算只有 50ms —— CC 根本做不到。
    -- 用 320x180 之类的尺寸打包，DirectGPU 会缩放显示，帧数据小 10 倍以上。
    if opts.pack_size then
        local pw, ph = tostring(opts.pack_size):match("^(%d+)[xX*](%d+)$")
        if pw and ph then
            want_w, want_h = tonumber(pw), tonumber(ph)
            if want_w and want_h and want_w > 0 and want_h > 0 then
                print(("Pack size overridden: %dx%d (display %s)")
                    :format(want_w, want_h, tostring(pre_backend and pre_backend.width or "?")))
            else
                want_w, want_h = 64, 36
            end
        else
            print("[W] -pack-size 需要 WxH 格式，例如 -pack-size 320x180")
        end
    end

    local req_body = textutils.serializeJSON({
        video_url = video_src,
        -- B 站 dash 的独立音频轨。后端会用第二条输入转 DFPWM。
        audio_url = audio_src,
        -- 登录 Cookie：有些 CDN（尤其高清晰度）对未登录请求返回 403，
        -- 后端会把它一起传给 ffmpeg。只在用户显式给了 -cookie 时才发送。
        cookie = opts.cookie,
        w = want_w,
        h = want_h,
        fps = opts.fps or 20,
        format = want_format,
        audio = opts.audio_mode ~= "off",
    })

    print(("Requesting job: %dx%d @%dfps %s")
        :format(want_w, want_h, opts.fps or 20, want_format))
    local handle, err, errResponse = http.post(server_url .. "/api/jobs", req_body)
    if not handle then
        local code, msg
        if errResponse then
            pcall(function() code, msg = errResponse.getResponseCode() end)
            pcall(function() errResponse.close() end)
        end
        print(("Job creation failed: HTTP %s %s")
            :format(tostring(code or "?"), tostring(msg or err)))
        return
    end
    local body = handle.readAll()
    handle.close()

    local okj, resp = pcall(textutils.unserializeJSON, body)
    if not okj or type(resp) ~= "table" or not resp.job_id then
        print("Bad response from server: " .. tostring(body):sub(1, 200))
        return
    end
    job_id = resp.job_id
    print(("Job %s%s"):format(job_id, resp.cache_hit and " (reused)" or ""))

    -- 轮询到首批帧就绪
    local waited = 0
    while waited < 90 do
        local sbody, scode = safe_get(server_url .. "/api/jobs/" .. job_id,
            { ["Accept"] = "application/json" }, false)
        if sbody and scode == 200 then
            local ok2, snap = pcall(textutils.unserializeJSON, sbody)
            if ok2 and type(snap) == "table" then
                if snap.status == "error" then
                    print("Job failed: " .. tostring(snap.error))
                    return
                end
                local ready = tonumber(snap.frames_ready) or 0
                if ready >= (opts.batch or 10) or snap.status == "completed" then
                    local total = tonumber(snap.progress and snap.progress.frames_total) or 0
                    print(("Ready: %d/%d frames"):format(ready, total))
                    break
                end
            end
        end
        sleep(0.5)
        waited = waited + 0.5
    end

    -- 任务模式下，数据根目录是 /stream/<id>
    base = server_url .. "/stream/" .. job_id
    print("Stream base: " .. base)
end

-- ---------------------------------------------------------------------
-- LOGO（上游资源，行为一致）
-- ---------------------------------------------------------------------
if file_exists(mypath .. "/logo.lua") then
    pcall(shell.run, mypath .. "/logo.lua")
end

-- ---------------------------------------------------------------------
-- manifest（静态包模式）
-- ---------------------------------------------------------------------
local function fetch_json(url)
    local body, code, err = safe_get(url, { ["Accept"] = "application/json" }, false)
    if not body then
        if code then
            return nil, ("HTTP %d %s"):format(code, tostring(err or ""))
        end
        return nil, err or "无法连接"
    end
    if #body == 0 then return nil, "响应为空" end
    local ok, data = pcall(textutils.unserializeJSON, body)
    if not ok or type(data) ~= "table" then return nil, "JSON 解析失败" end
    return data
end

term.clear()
term.setCursorPos(1, 1)

-- 服务端模式下没有静态 manifest.json，用任务快照合成一份等价结构，
-- 这样下游代码（帧源、音频、HUD）完全不用区分两种模式。
local manifest, merr
local job_status = nil   -- 开播时的任务状态，用于判断是否还需要边转边播

if kind == "task" or kind == "video" then
    -- 后端模式：没有静态 manifest.json，用任务快照合成等价结构，
    -- 下游代码（帧源、音频、HUD）完全不区分两种模式。
    local sbody, scode2 = safe_get(server_url .. "/api/jobs/" .. job_id,
        { ["Accept"] = "application/json" }, false)
    if sbody and scode2 == 200 then
        local ok, snap = pcall(textutils.unserializeJSON, sbody)
        if ok and type(snap) == "table" then
            job_status = tostring(snap.status or "")
            manifest = {
                name = "job-" .. job_id,
                fps = tonumber(snap.fps) or 20,
                width = tonumber(snap.width) or 64,
                height = tonumber(snap.height) or 36,
                frames = tonumber(snap.progress and snap.progress.frames_total) or 0,
                duration = tonumber(snap.duration) or 0,
                format = tostring(snap.format or "jpg"),
                frames_file = "frames",
                audio = (opts.audio_mode ~= "off") and {
                    bytes_per_second = 6000,
                    tracks = {
                        mix = "audio.dfpwm",
                        left = "audio_left.dfpwm",
                        right = "audio_right.dfpwm",
                    },
                } or nil,
            }
            -- 总帧数优先用实际产出（转码中 total 可能还在变）
            if tonumber(snap.frames_ready) and snap.frames_ready > 0 then
                manifest.frames = math.max(manifest.frames, snap.frames_ready)
            end
            if snap.status == "error" then
                merr = "job error: " .. tostring(snap.error)
            end
        end
    end
    if not manifest then
        merr = merr or "无法读取任务状态"
    end
else
    -- 静态包：base 是包目录
    base = input
    if base:match("manifest%.json$") then
        base = base:gsub("manifest%.json$", "")
    end
    if base:sub(-1) == "/" then base = base:sub(1, -2) end
    manifest, merr = fetch_json(base .. "/manifest.json")
end

if not manifest then
    print("Failed to read manifest: " .. tostring(merr))
    if kind == "pack" then
        print("Expected manifest.json under: " .. tostring(base))
        print("Point at a ccvp backend instead with -server <url>")
    else
        print("Job " .. tostring(job_id) .. " on " .. server_url)
    end
    return
end

local fps = tonumber(manifest.fps) or 20
local frame_w = tonumber(manifest.width) or 64
local frame_h = tonumber(manifest.height) or 36
local total_frames = tonumber(manifest.frames) or 0
local duration = tonumber(manifest.duration) or (total_frames / fps)

-- 上游把 pix_fmt 作为请求参数发给后端；这里它已在打包时固化，只能校验
local packed_fmt = tostring(manifest.pix_fmt or "pal8")
local frame_format = tostring(manifest.format or "png")

print(("Video: %s  %dx%d @%dfps  %d frames / %s  (%s)")
    :format(tostring(manifest.name or "?"), frame_w, frame_h, fps, total_frames,
        util.hms(duration), frame_format))

-- ---------------------------------------------------------------------
-- 图形后端（DirectGPU 优先，回退 tm_gpu）
-- ---------------------------------------------------------------------
-- DirectGPU 把 JPEG 解码放在 Java 侧，Lua 只传二进制，是视频场景的首选；
-- tm_gpu 需要 Lua 把 PNG 字节展开成数字表，每帧都有装箱成本。
local rend, backend_kind, backend_err = renderer.detect({
    debug = opts.debug,
    prefer = opts.backend or "directgpu",
    gpu_size = opts.auto and nil or opts.size,
    resolution = opts.resolution,
})
if not rend then
    print("No supported graphics peripheral.")
    print(tostring(backend_err))
    return
end
print(("Backend: %s  %dx%d"):format(backend_kind, rend.width, rend.height))

-- 后端与打包格式必须匹配，否则每帧都会解码失败
local need_fmt = renderer.expected_format(backend_kind)
if frame_format ~= need_fmt then
    print(("[W] pack format is '%s' but %s wants '%s'")
        :format(frame_format, backend_kind, need_fmt))
    if backend_kind == "directgpu" then
        print("    DirectGPU can still decode PNG, but JPEG is far cheaper.")
        print("    re-pack with: pack.py --format jpg")
    else
        print("    re-pack with: pack.py --format png")
    end
end

local gpu = rend.gpu
local gpu_w, gpu_h = rend.width, rend.height
local Size = rend.size or 0

if frame_w ~= gpu_w or frame_h ~= gpu_h then
    print(("[W] frame %dx%d != display %dx%d, image will be scaled")
        :format(frame_w, frame_h, gpu_w, gpu_h))
end

-- ---------------------------------------------------------------------
-- 扬声器分组（沿用上游 speaker_groups.cfg 语义）
-- ---------------------------------------------------------------------
local function load_speakers()
    local groups = { main = {}, left = {}, right = {} }
    local names = { main = {}, left = {}, right = {} }

    local cfg = mypath .. "/speaker_groups.cfg"
    if fs.exists(cfg) then
        local fh = fs.open(cfg, "r")
        local raw = fh and fh.readAll() or ""
        if fh then fh.close() end
        local ok, data = pcall(textutils.unserialize, raw)
        if ok and type(data) == "table" then
            for _, g in ipairs({ "main", "left", "right" }) do
                for _, name in ipairs(data[g] or {}) do
                    local p = peripheral.wrap(name)
                    if p then
                        groups[g][#groups[g] + 1] = p
                        names[g][#names[g] + 1] = name
                    end
                end
            end
        end
    end

    if #groups.main == 0 and #groups.left == 0 and #groups.right == 0 then
        for _, name in ipairs(peripheral.getNames()) do
            if peripheral.getType(name) == "speaker" then
                local p = peripheral.wrap(name)
                if p then
                    groups.main[#groups.main + 1] = p
                    names.main[#names.main + 1] = name
                end
            end
        end
    end
    return groups, names
end

local speakers, speaker_names = load_speakers()
local speaker_count = #speakers.main + #speakers.left + #speakers.right

-- ---------------------------------------------------------------------
-- 帧源（Range）
-- ---------------------------------------------------------------------
-- 上游：每批 10 帧、预缓存 20 秒
local BATCH_SIZE = 10
local PRECACHE_SECONDS = 20
local CACHE_WINDOW_SECONDS = 20

local fsrc = framesource.new({
    base = base,
    name = manifest.frames_file or "frames",
    timeout = opts.timeout,
    cache_frames = math.max(64, fps * CACHE_WINDOW_SECONDS + BATCH_SIZE * 2),
    format = frame_format,
})

print("Reading frame index...")
local ready, rerr = fsrc:refresh()
if not ready then
    print("Failed to read frame index: " .. tostring(rerr))
    return
end
print(("Index ready: %d frames"):format(ready))
if ready <= 0 then
    print("Frame index is empty, check frames.idx")
    return
end
if total_frames > ready then
    print(("[W] manifest %d > index %d, truncated"):format(total_frames, ready))
    total_frames = ready
elseif total_frames <= 0 then
    total_frames = ready
end

-- ---------------------------------------------------------------------
-- 音频
-- ---------------------------------------------------------------------
local audio_engine = nil
local speakerlib_id = nil
local audio_player = nil
local audio_bps = audiosource.BYTES_PER_SECOND
local audio_total = nil
local audio_cfg = manifest.audio

-- range 模式播放器：直接按字节窗口拉我们后端 ffmpeg 转出的 DFPWM。
-- 抽成函数是为了在 speakerlib 握手失败时能随时回落。
local function build_range_player()
    if not audio_cfg or speaker_count == 0 then return false end
    local tracks = audio_cfg.tracks or {}
    local built = {}
    for group, fname in pairs(tracks) do
        built[group] = audiosource.track({
            url = base .. "/" .. fname,
            bytes_per_second = audio_bps,
            timeout = opts.timeout,
        })
    end
    local p = audiosource.player({
        tracks = built,
        speakers = speakers,
        window_seconds = 2,
        start_time = opts.start,
        debug = opts.debug,
    })
    if not p:has_audio() then return false end
    audio_player = p
    audio_engine = "range"
    return true
end

if opts.audio_mode ~= "off" and speaker_count > 0 and audio_cfg then
    local tracks = audio_cfg.tracks or {}
    audio_bps = tonumber(audio_cfg.bytes_per_second) or audiosource.BYTES_PER_SECOND
    local main_fname = tracks.mix or tracks.left or "audio.dfpwm"

    if opts.audio_mode == "speakerlib" and file_exists(mypath .. "/speakerlib.lua") then
        audio_engine = "speakerlib"
    else
        if opts.audio_mode == "speakerlib" then
            print("[W] speakerlib missing, fallback to range mode")
        end
        build_range_player()
    end

    local probe = audiosource.track({
        url = base .. "/" .. main_fname,
        bytes_per_second = audio_bps,
        timeout = opts.timeout,
    })
    local sz = probe:probe()
    if sz then
        audio_total = sz / audio_bps
        print(("Audio: %s / %s (%s)"):format(util.human(sz), util.hms(audio_total), audio_engine))
    else
        -- probe 失败时不能静默：要么后端没产出音轨，要么 URL 404，
        -- 这直接决定「没声音」该往哪查。
        print(("[W] audio probe failed: %s"):format(tostring(base .. "/" .. main_fname)))
        print("    DFPWM track may be missing (job packed without audio_url)")
    end
elseif opts.audio_mode ~= "off" and not audio_cfg then
    print("No audio track in this video (job has no audio.dfpwm)")
elseif opts.audio_mode ~= "off" then
    print("No speakers, playing muted")
end

-- ---------------------------------------------------------------------
-- speakerlib 启动（与上游一致：独立 tab + 事件握手）
-- ---------------------------------------------------------------------
local function launch_speakerlib()
    if audio_engine ~= "speakerlib" then return true end
    local tracks = audio_cfg.tracks or {}
    local main_url = base .. "/" .. (tracks.mix or tracks.left or "audio.dfpwm")
    speakerlib_id = "ccvp_" .. tostring(os.epoch and os.epoch("utc") or os.time())

    local argv = {
        mypath .. "/speakerlib.lua",
        main_url,
        "-noui",
        "-pause",
        "-id", speakerlib_id,
    }
    if tracks.left then
        argv[#argv + 1] = "-lefturl"
        argv[#argv + 1] = base .. "/" .. tracks.left
    end
    if tracks.right then
        argv[#argv + 1] = "-righturl"
        argv[#argv + 1] = base .. "/" .. tracks.right
    end

    local ok, tab = pcall(shell.openTab, util.unpack(argv))
    if not ok or not tab then
        print("[W] speakerlib launch failed: " .. tostring(tab))
        print("    shell.openTab unavailable? (needs multishell)")
        return false
    end

    print(("Speakerlib: tab %s, url %s"):format(tostring(tab), main_url))

    local here = multishell.getCurrent()
    multishell.setFocus(tab)
    multishell.setFocus(here)
    return true
end

local function wait_speakerlib_ready(timeout)
    if audio_engine ~= "speakerlib" then return true end
    timeout = timeout or 60
    local timer = os.startTimer(timeout)
    local waited = 0
    while true do
        local ev, a, b, c = os.pullEvent()
        if ev == "speakerlib_ready" and a == speakerlib_id then
            os.cancelTimer(timer)
            -- 第 2 参是格式（dfpwm/ogg/audio），第 3 参是总长度
            print(("Speakerlib ready: format=%s len=%s")
                :format(tostring(b), tostring(c)))
            return true
        elseif ev == "speakerlib_state" then
            -- speakerlib 会推状态事件；收到就说明它活着，只是还没 ready
            if opts.debug then
                print(("  speakerlib_state: %s"):format(tostring(b)))
            end
        elseif ev == "timer" and a == timer then
            print(("[W] speakerlib not ready after %ds (id=%s)")
                :format(timeout, tostring(speakerlib_id)))
            print("    check the speakerlib tab for errors; audio stays muted")
            return false
        elseif ev == "terminate" then
            error("terminated", 0)
        end
    end
end

-- ---------------------------------------------------------------------
-- 预缓存
-- ---------------------------------------------------------------------
-- 上游策略：最多前 20 秒（fps*20 帧），10 帧一批，并发下载。
--
-- 问题：分辨率高时单帧很大（984x656 约 40 KB/帧），400 帧就是 16 MB，
-- CC 的 http 要跑很久，看起来像卡死。所以这里加两道保护：
--   1. 字节预算：总量超过 PRECACHE_BUDGET 就按比例裁帧（至少保留 3 秒）
--   2. 并发上限：CC 的 httpMaxRequests 是 16，再多会排队，反而更慢
local start_frame = util.timeToFrame(opts.start, fps)
if start_frame > total_frames then start_frame = 1 end

local PRECACHE_BUDGET = 3 * 1024 * 1024   -- 3 MiB，留足余量给后续缓冲

--- 采样若干帧估算平均帧大小
local function estimate_frame_size()
    local probe = math.min(8, total_frames - start_frame + 1)
    if probe <= 0 then return 0 end
    print("Sampling frame size...")
    local t_s = clock.seconds()
    local frames = fsrc:fetch(start_frame, probe)
    if not frames then
        print("[W] 采样失败，按 0 处理（不做字节预算裁剪）")
        return 0
    end
    local total = 0
    for i = 1, #frames do total = total + #frames[i] end
    print(("  sampled %d frames in %.2fs"):format(#frames, clock.seconds() - t_s))
    return total / #frames
end

local avg_frame = estimate_frame_size()
local wanted = math.min(total_frames - start_frame + 1, fps * PRECACHE_SECONDS)
local precache_frames = wanted
if avg_frame > 0 then
    local affordable = math.floor(PRECACHE_BUDGET / avg_frame)
    -- 至少保留 3 秒，否则起播立刻饥饿
    local floor_frames = math.min(wanted, fps * 3)
    if affordable < floor_frames then
        affordable = floor_frames
    end
    if affordable < precache_frames then
        print(("Precache trimmed: %.1f KB/frame, budget %d MiB -> %d frames (was %d)")
            :format(avg_frame / 1024, PRECACHE_BUDGET / 1024 / 1024, affordable, wanted))
        precache_frames = affordable
    else
        print(("Precache: %.1f KB/frame, %d frames (%.1f MB)")
            :format(avg_frame / 1024, precache_frames, avg_frame * precache_frames / 1024 / 1024))
    end
end

local batches = {}
for first = start_frame, start_frame + precache_frames - 1, BATCH_SIZE do
    batches[#batches + 1] = {
        first = first,
        count = math.min(BATCH_SIZE, start_frame + precache_frames - first),
    }
end

print(("Pre-caching %d frames (%d batches, %d parallel)...")
    :format(precache_frames, #batches, rangehttp.MAX_PARALLEL))
local t_pre = clock.seconds()
local pre_fail = 0
local pre_done = 0

-- 进度输出：每收到一个响应就报一次。
-- 这一步在真机上可能耗时几十秒，没有输出会让人以为卡死。
local last_report = -1
local phase_counts = { index = { 0, 0 }, data = { 0, 0 } }
fsrc.onProgress = function(phase, done, total)
    local c = phase_counts[phase]
    if not c then return end
    c[1], c[2] = done, total
    -- 每 8 个报一次，减少刷屏
    if done - last_report < 8 and done < total then return end
    last_report = done
    print(("  %s %d/%d  (%.1fs)")
        :format(phase == "index" and "index" or "data ", done, total,
            clock.seconds() - t_pre))
end

-- 并行预取。
--
-- CC 的 http.get 会丢弃所有不匹配的事件，多协程并发必然死锁；
-- 但 http.request 是异步的，可以同时发起多个。framesource:fetch_multi
-- 用两轮 http.request（先索引、后数据）+ 一个集中收事件循环实现真并行。
--
-- 注意：这段期间不能有其它协程在等事件，所以放在播放循环之前。
local pre_ok, pre_err = pcall(function()
    local filled, failed, merr = fsrc:fetch_multi(batches)
    pre_done = filled
    pre_fail = failed
    if merr then
        print(("[E] %s"):format(tostring(merr)))
    end
end)
fsrc.onProgress = nil
if not pre_ok then
    print(("[E] precache crashed: %s"):format(tostring(pre_err)))
end

print(("  cached %d/%d (%d%%) %.1fs")
    :format(pre_done, precache_frames,
        math.floor(pre_done * 100 / math.max(1, precache_frames)),
        (clock.seconds() - t_pre)))

print(("Initial caching completed in %.2fs%s")
    :format(clock.seconds() - t_pre, pre_fail > 0 and (" (" .. pre_fail .. " failed)") or ""))

-- ---------------------------------------------------------------------
-- 状态
-- ---------------------------------------------------------------------
local state = {
    frame = start_frame,
    running = true,
    stop_reason = nil,
    drawn = 0,
    skipped = 0,
    decode_fail = 0,
    draw_ms_sum = 0,
    draw_ms_max = 0,
    draw_samples = 0,
    fps_display = 0,
    latency_display = 0,
    last_stat = clock.seconds(),
    nil_count = 0,
    last_draw_at = nil,
    last_miss_frame = nil,
    last_decode_err = nil,
}

-- 播放时钟基准。注意这是 var 不是 const：playback_loop 开始时会重置，
-- 因为从初始化到真正开播之间可能隔着十几秒（speakerlib 等待等）。
local t_start = clock.seconds()

-- 连续多久没有任何一帧画成功就判定饿死。按墙钟而不是次数，
-- 因为每次失败本身的耗时不确定（200ms 的绘制 vs 立即 miss）。
local STARVE_TIMEOUT = 15

-- 播放期间进度日志的间隔（秒）。用户明确要求「不要干等」，
-- 所以非 -debug 模式也每 2 秒打一行。
local LOG_INTERVAL = 2

-- 任务是否还在转码（决定播到末尾时该收尾还是该等）
local job_done = (kind == "pack")
    or (job_status == "completed")
    or (job_status == "error")

--- 刷新任务状态，返回**可播放的**总帧数。
---
--- 关键：转码中 `progress.frames_total` 只是估算值（duration*fps），
--- 实际索引里可能还没有那么多帧。之前直接把它当成播放上限，结果把
--- 播放头甩到根本不存在的帧上（真机出现 state.frame 冲到 13997，
--- 而索引只有 1355 帧），然后必然饿死。
---
--- 所以：
---   * 转码中 —— 只按已就绪帧数（索引长度，硬事实）推进
---   * 已完成 —— 以 frames_total 为权威值
local function refresh_horizon()
    local body, code = safe_get(server_url .. "/api/jobs/" .. tostring(job_id),
        { ["Accept"] = "application/json" }, false)
    if not body or code ~= 200 then return nil end
    local ok, snap = pcall(textutils.unserializeJSON, body)
    if not ok or type(snap) ~= "table" then return nil end

    local finished = (snap.status == "completed") or (snap.status == "error")
    if finished then
        job_done = true
    end

    local total = tonumber(snap.progress and snap.progress.frames_total) or 0
    local ready = tonumber(snap.frames_ready) or 0
    if ready > (fsrc.ready or 0) then
        fsrc.ready = ready
    end

    if finished then
        -- 完成时 frames_total 才是可信的，两者取大
        local best = math.max(total, ready)
        if best <= 0 then return nil end
        return best
    end
    -- 转码中：只报已经能在索引里读到的帧数
    if ready <= 0 then return nil end
    return ready
end

local function job_still_encoding()
    return not job_done
end

--- 播放时钟。
---
--- range 模式下音频是主时钟（音画同步的基础），但有两个必须处理的偏差：
---
--- 1. **音频时钟天然领先**：它统计的是「已排入扬声器的字节量」，
---    而我们一次喂一整个窗口（2 秒）。所以它比真实播放位置快最多一个窗口。
---    不设上限的话，视频会跟着它飞——实测 0.3 秒内 target 从 1 跳到 41，
---    一路冲到末尾直接「播完」。所以用墙钟做上限。
---
--- 2. **音频可能卡住**：还没喂上数据或扬声器阻塞时，字节量不再增长。
---    这时必须退回墙钟，否则整个播放停摆（画面卡死、Drawn 个位数）。
local AUDIO_CLOCK_MAX_LAG = 1.5   -- 秒，音频落后这么多就认为它卡住了

local function video_clock()
    local wall = opts.start + (clock.seconds() - t_start)
    if audio_engine == "range" and audio_player then
        local ac = audio_player:clock() or wall
        if wall - ac > AUDIO_CLOCK_MAX_LAG then
            state.audio_stalled = true
            return wall                 -- 音频停摆，用墙钟兜住
        end
        state.audio_stalled = false
        if ac > wall then
            return wall                 -- 音频超前（窗口预喂），压回墙钟
        end
        return ac
    end
    return wall
end

-- ---------------------------------------------------------------------
-- 播放引擎：单协程事件循环
-- ---------------------------------------------------------------------
-- CC 只有**一个共享事件队列**，而 os.pullEvent(filter) 会丢弃不匹配的事件。
-- 所以「一个协程等 timer、另一个协程等 http_success」这种写法必然死锁：
--   * renderVideo 里 os.pullEvent("timer") 会吃掉 cacheAhead 的 http_success
--   * 反之 sleep(n) 也会吃掉等待中的 http_success
--
-- 正确架构（也是上游 play.lua 的做法）：
--   一个 while 循环，用 os.pullEvent() 不带 filter 收所有事件，按类型分发。
--   HTTP 全部走异步 http.request，结果回来时再处理。
--
-- 本引擎的职责：
--   * 按 video_clock 决定该画哪一帧（追帧）
--   * 维护「当前帧后 N 秒」的缓存窗口，缺哪批发哪批（并行，最多 14 个在飞）
--   * range 音频模式：按时间窗口拉 DFPWM 并喂给扬声器
--   * HUD 每秒刷新一次

local function frame_delay()
    return 1 / fps
end

-- 在飞请求：token -> {kind="frame"|"index"|"audio", ...}
local inflight = {}
local inflightCount = 0
local MAX_INFLIGHT = rangehttp.MAX_PARALLEL or 14
local tokenSeq = 0

local function startRequest(url, headers, meta)
    tokenSeq = tokenSeq + 1
    local token = tokenSeq
    local sep = url:find("?", 1, true) and "&" or "?"
    local fullURL = url .. sep .. "_ccvp=" .. token

    -- http.request 在并发超限时会**抛异常**（HTTPAPI: "Too many ongoing
    -- HTTP requests"），不是返回 false。主循环里必须兜住，否则一次抛出
    -- 就会中断整个播放。
    local okCall, ok, err = pcall(http.request, {
        url = fullURL,
        headers = headers,
        binary = true,
        method = "GET",
        redirect = true,
        timeout = opts.timeout or 20,
    })
    if not okCall then
        return nil, "http.request threw: " .. tostring(ok)
    end
    if not ok then
        return nil, tostring(err)
    end
    meta.token = token
    inflight[token] = meta
    inflightCount = inflightCount + 1
    return token
end

-- 缓存窗口内待取的批次（队列）
local pendingBatches = {}

local function buildHeaders(byteStart, byteLen, extra)
    local h = {}
    if extra then
        for k, v in pairs(extra) do h[k] = v end
    end
    h["Accept-Encoding"] = "identity"
    if byteStart then
        if byteLen and byteLen > 0 then
            h["Range"] = ("bytes=%d-%d"):format(byteStart, byteStart + byteLen - 1)
        else
            h["Range"] = ("bytes=%d-"):format(byteStart)
        end
    end
    return h
end

-- 把索引解析出的条目转成帧并塞进缓存
local function absorbFrames(first, entries, blob, pakStart, pakLen)
    if not blob or #blob < pakLen then return 0 end
    local n = 0
    for k, e in ipairs(entries) do
        local rel = e.offset - pakStart
        if rel < 0 or rel + e.length > #blob then break end
        local frame = blob:sub(rel + 1, rel + e.length)
        if #frame ~= e.length then break end
        if not fsrc:_looks_valid(frame) then break end
        fsrc.cache[first + k - 1] = frame
        n = n + 1
    end
    if n > 0 then
        local lo = first
        local hi = first + n - 1
        if not fsrc.cache_lo or lo < fsrc.cache_lo then fsrc.cache_lo = lo end
        if not fsrc.cache_hi or hi > fsrc.cache_hi then fsrc.cache_hi = hi end
        fsrc:_trim_cache()
    end
    return n
end

-- 补满缓存窗口
--
-- 效率关键：一定要把连续帧**合并成一个 Range 请求**。
-- 早先的实现一次只请求一帧（40KB），10 帧就是 10 个请求，
-- 每个请求一轮往返，补帧吞吐直接掉到个位数帧/秒 —— 播到中途必然饿死。
-- 现在按「索引已知 + pak 内连续」聚合成一批，和预取用的是同一个思路。
local function pumpCache()
    local window_frames = fps * CACHE_WINDOW_SECONDS
    local limit = math.min(state.frame + window_frames - 1, total_frames)
    local cursor = state.frame

    while cursor <= limit and inflightCount < MAX_INFLIGHT do
        if fsrc.cache[cursor] then
            cursor = cursor + 1
        else
            local e1 = fsrc.index[cursor]
            if not e1 then
                -- 索引缺失：一次取 BATCH_SIZE 条（索引只有 12 字节/帧，很便宜）
                local n = math.min(BATCH_SIZE, limit - cursor + 1)
                startRequest(fsrc.idx_url, buildHeaders((cursor - 1) * 12, n * 12), {
                    kind = "index",
                    first = cursor,
                    count = n,
                })
                cursor = cursor + n
            else
                -- 索引已知：向后聚合尽可能多的「pak 内连续」帧
                local group = { e1 }
                local nextNo = cursor + 1
                local endByte = e1.offset + e1.length
                while nextNo <= limit and #group < BATCH_SIZE do
                    if fsrc.cache[nextNo] then break end
                    local e = fsrc.index[nextNo]
                    if not e or e.offset ~= endByte then break end
                    group[#group + 1] = e
                    endByte = e.offset + e.length
                    nextNo = nextNo + 1
                end

                local pakStart = e1.offset
                local pakLen = endByte - pakStart
                startRequest(fsrc.pak_url, buildHeaders(pakStart, pakLen), {
                    kind = "frame",
                    first = cursor,
                    entries = group,
                    pakStart = pakStart,
                    pakLen = pakLen,
                })
                cursor = cursor + #group
            end
        end
    end
end

-- 处理一个 http 结果
local function handleResult(token, handle)
    local meta = inflight[token]
    if not meta then
        pcall(function() handle.close() end)
        return
    end
    inflight[token] = nil
    inflightCount = inflightCount - 1

    local code, body
    pcall(function() code = select(1, handle.getResponseCode()) end)
    pcall(function() body = handle.readAll() end)
    pcall(function() handle.close() end)

    if not body or (code ~= 200 and code ~= 206) then
        if opts.debug then
            print(("[E] %s code=%s"):format(tostring(meta.kind), tostring(code)))
        end
        return
    end

    if meta.kind == "index" then
        local entries = framesource.parse_index(body)
        if #entries == 0 then return end
        for i, e in ipairs(entries) do
            fsrc.index[meta.first + i - 1] = e
        end
        if not fsrc.index_lo or meta.first < fsrc.index_lo then fsrc.index_lo = meta.first end
        local hi = meta.first + #entries - 1
        if not fsrc.index_hi or hi > fsrc.index_hi then fsrc.index_hi = hi end

        -- 立刻接着取这批的数据
        local s = entries[1].offset
        local last = entries[#entries]
        local len = (last.offset + last.length) - s
        if len > 0 and inflightCount < MAX_INFLIGHT then
            startRequest(fsrc.pak_url, buildHeaders(s, len), {
                kind = "frame",
                first = meta.first,
                entries = entries,
                pakStart = s,
                pakLen = len,
            })
        end

    elseif meta.kind == "frame" then
        local n = absorbFrames(meta.first, meta.entries, body, meta.pakStart, meta.pakLen)
        fsrc.stats.bytes = fsrc.stats.bytes + #body
        if n > 0 then fsrc.cache_hits = (fsrc.cache_hits or 0) + n end

    elseif meta.kind == "audio" then
        if audio_player and audio_player.absorb then
            audio_player:absorb(meta.request, body)
        end
    end
end

-- 画一帧。返回 "ok" | "miss"（没缓存）| "fail"（解码失败）
--
-- 必须区分 miss 和 fail：前者是网络/预取问题，后者是格式/解码问题，
-- 两者的处置完全不同。之前统一返回 false，导致饿死时无法判断原因。
local function drawFrame(n)
    local data = fsrc.cache[n]
    if not data then
        state.last_miss_frame = n
        return "miss"
    end
    -- 用毫秒时间源：os.clock 精度 50ms，对单帧绘制耗时的测量毫无意义
    local t0 = clock.millis()
    local ok, err = rend:present(data)
    local dtMs = clock.millis() - t0
    fsrc.cache[n] = nil

    if ok then
        state.drawn = state.drawn + 1
        state.drawn_total = (state.drawn_total or 0) + 1
        state.draw_ms_sum = state.draw_ms_sum + dtMs
        -- 累计值：HUD 每秒会把上面三个清零用来算瞬时 FPS，
        -- 所以总结里的平均值必须用这一组永不清零的计数器。
        state.draw_ms_total = (state.draw_ms_total or 0) + dtMs
        state.draw_count = (state.draw_count or 0) + 1
        state.draw_samples = state.draw_samples + 1
        if dtMs > state.draw_ms_max then state.draw_ms_max = dtMs end
        state.nil_count = 0
        state.last_draw_at = clock.seconds()
        return "ok"
    end
    state.decode_fail = state.decode_fail + 1
    state.last_decode_err = tostring(err)
    if opts.debug then
        print("Decode failed frame " .. n .. ": " .. tostring(err))
    end
    return "fail"
end

--- 统计缓存里的帧数与范围（用于诊断）
local function cache_stats()
    local n, lo, hi = 0, nil, nil
    for k in pairs(fsrc.cache) do
        n = n + 1
        if not lo or k < lo then lo = k end
        if not hi or k > hi then hi = k end
    end
    return n, lo, hi
end

--- 从 from 开始向后找第一个已缓存的帧号，最多找 limit 帧。
--- 找不到返回 nil。
local function next_cached(from, limit)
    local stop = math.min(from + limit, fsrc.ready or total_frames)
    for n = from, stop do
        if fsrc.cache[n] then return n end
    end
    return nil
end

--- 选出这一拍该画哪一帧。
---
--- 关键设计：CC 上单帧绘制可能远慢于帧间隔（984x656 实测约 200ms，
--- 而 20fps 的预算是 50ms）。如果无条件按墙上时钟追帧，target 会一路
--- 甩到已缓存窗口之外，秒级内就饿死。
---
--- 所以策略是：
---   1. 目标帧已缓存      -> 用它（正常追帧，画质优先）
---   2. 否则从当前帧往后找最近的已缓存帧 -> 用它（退化为慢动作，不饿死）
---   3. 往后一个都没有    -> 才是真的 miss，需要等网络
local function pickFrame(target)
    if fsrc.cache[target] then return target end
    local n = next_cached(state.frame, fps * 5)
    if n then return n end
    -- 当前帧之后没有，但目标帧前后可能有（例如刚跳到别处）
    if fsrc.cache[target + 1] then return target + 1 end
    n = next_cached(target, fps * 3)
    if n then return n end
    return nil
end

-- ---------------------------------------------------------------------
-- 主事件循环
-- ---------------------------------------------------------------------
-- 注意：这里只**定义**函数，不能就地执行。
-- 之前写成 pcall(function() while ... end end) 直接运行，
-- 导致播放循环在 speakerlib 启动和 "Starting playback" 打印之前就跑完了，
-- 屏幕上的输出顺序完全是错的，且 t_start 与真正开播时间相差整段启动耗时。
local function playback_loop()
    local frame_timer = os.startTimer(frame_delay())
    local hud_timer = os.startTimer(0.5)
    local audio_timer = nil
    if audio_engine == "range" and audio_player then
        audio_timer = os.startTimer(0)
    end

    -- 时钟基准必须在这里重置：从 t_start 到真正开播之间可能隔了
    -- 几十秒（speakerlib 等待、音频准备），不重置会让 video_clock()
    -- 一开始就领先一大截，追帧逻辑直接把 state.frame 甩到很后面。
    t_start = clock.seconds()
    state.last_draw_at = t_start
    state.last_miss_frame = nil
    state.last_decode_err = nil

    local buffered, lo, hi = cache_stats()
    print(("Playback start: frame=%d cached=%d [%s..%s] total=%d job=%s%s")
        :format(state.frame, buffered, tostring(lo), tostring(hi),
            total_frames,
            tostring(job_status or "?"),
            job_done and " (final)" or " (will extend while encoding)"))

    while state.running do
        local ev, a, b = os.pullEvent()

        if ev == "timer" and a == frame_timer then
            local target = util.timeToFrame(video_clock(), fps)

            -- 边转边播的关键：播到「当前已知末尾」时，若任务仍在转码，
            -- 就刷新任务状态把 horizon 往前推，而不是判定结束。
            -- total_frames 只是开播那一刻的快照。
            if target > total_frames then
                if job_still_encoding() then
                    local newtotal = refresh_horizon()
                    if newtotal and newtotal > total_frames then
                        print(("  transcoding: horizon %d -> %d (+%.1fs)")
                            :format(total_frames, newtotal,
                                (newtotal - total_frames) / fps))
                        total_frames = newtotal
                        duration = total_frames / fps
                    else
                        -- 还没有新帧产出：原地等，不推进播放时钟判定
                        state.skipped = state.skipped + 1
                        pumpCache()
                        frame_timer = os.startTimer(frame_delay())
                        target = nil
                    end
                else
                    state.running = false
                    state.stop_reason = "finished"
                    break
                end
            end

            if target then
                if target > total_frames then
                    state.running = false
                    state.stop_reason = "finished"
                    break
                end
                if target < 1 then target = 1 end

                -- 追帧：落后超过 3 帧直接跳
                if target > state.frame + 3 then
                    state.skipped = state.skipped + (target - state.frame)
                    state.frame = target
                end

                -- 选帧：优先目标帧，其次最近的已缓存帧（慢绘制退化为慢动作）
                local chosen = pickFrame(target)
                if chosen then
                    if chosen > state.frame then
                        state.skipped = state.skipped + (chosen - state.frame)
                    end
                    state.frame = chosen

                    local result = drawFrame(chosen)
                    if result == "ok" then
                        if state.frame < total_frames then
                            state.frame = state.frame + 1
                        end
                    elseif result == "fail" then
                        state.skipped = state.skipped + 1
                        if state.frame < total_frames then
                            state.frame = state.frame + 1
                        end
                    end
                else
                    -- 一个可用帧都没有：等网络
                    state.skipped = state.skipped + 1
                    state.nil_count = state.nil_count + 1
                    if opts.debug and state.nil_count <= 3 then
                        local bn, blo, bhi = cache_stats()
                        print(("[miss] target=%d frame=%d cached=%d [%s..%s] ready=%s")
                            :format(target, state.frame, bn, tostring(blo),
                                tostring(bhi), tostring(fsrc.ready)))
                    end
                    local stalled = clock.seconds() - (state.last_draw_at or t_start)
                    if stalled > STARVE_TIMEOUT then
                        state.running = false
                        state.stop_reason = "starvation"
                        break
                    end
                end
            end

            pumpCache()

            -- 进度日志：每 2 秒一行，让等待可见（不看 -debug 也有）
            local nowS = clock.seconds()
            if nowS - (state.last_log or 0) >= LOG_INTERVAL then
                state.last_log = nowS
                local bn, blo, bhi = cache_stats()
                local wall = nowS - t_start
                print(("  %s/%s  frame %d/%d  cache %d [%s..%s]  %d fps  %.0fs")
                    :format(util.hms(wall), util.hms(duration),
                        state.frame, total_frames, bn, tostring(blo), tostring(bhi),
                        math.floor(state.fps_display or 0), wall))
            end

            frame_timer = os.startTimer(frame_delay())


        elseif ev == "timer" and a == hud_timer then
            -- HUD 每秒刷新
            local now = clock.seconds()
            local dt = now - state.last_stat
            if dt >= 1.0 then
                state.fps_display = state.drawn / dt
                state.latency_display = state.draw_samples > 0
                    and (state.draw_ms_sum / state.draw_samples) or 0
                state.drawn = 0
                state.draw_ms_sum = 0
                state.draw_samples = 0
                state.last_stat = now
            end
            if opts.debug then
                local buffered = 0
                for _ in pairs(fsrc.cache) do buffered = buffered + 1 end
                rend:text(1, 1, ("%d/%d A:%d(%dms) B:%d S:%d")
                    :format(state.frame, total_frames,
                        math.floor(state.fps_display),
                        math.floor(state.latency_display),
                        buffered, state.skipped))
                rend:text(1, 12, ("t=%s/%s %dx%d")
                    :format(util.hms(video_clock()), util.hms(duration), frame_w, frame_h))
                if backend_kind == "tm_gpu" then
                    pcall(function() gpu.sync() end)
                else
                    pcall(function() gpu.updateDisplay(rend.display_id) end)
                end
            else
                rend:text(2, 2, tostring(manifest.name or "ccvp"))
            end
            hud_timer = os.startTimer(0.5)

        elseif ev == "speaker_audio_empty" then
            -- 扬声器腾出空位：把积压的音频补推出去。
            -- 绝不能在这个处理里阻塞等待，否则会吞掉主循环的 timer。
            if audio_player and audio_player.flush then
                audio_player:flush()
            end

        elseif ev == "timer" and audio_timer and a == audio_timer then
            -- 音频：按时间窗口拉 DFPWM（单窗口在飞）
            if audio_player and audio_player.pump then
                local req = audio_player:pump()
                if req then
                    local h = {}
                    h["Accept-Encoding"] = "identity"
                    h["Range"] = ("bytes=%d-%d"):format(req.start, req.start + req.length - 1)
                    startRequest(req.track.url, h, {
                        kind = "audio",
                        request = req,
                    })
                end
            end
            audio_timer = os.startTimer(0.05)

        elseif ev == "http_success" then
            local token = tostring(a or ""):match("_ccvp=(%d+)")
            if token and b then
                handleResult(tonumber(token), b)
                pumpCache()
            else
                pcall(function() b.close() end)
            end

        elseif ev == "http_failure" then
            local token = tostring(a or ""):match("_ccvp=(%d+)")
            if token then
                local meta = inflight[tonumber(token)]
                if meta then
                    inflight[tonumber(token)] = nil
                    inflightCount = inflightCount - 1
                end
            end
            pumpCache()

        elseif ev == "terminate" or ev == "ccvp_stop" then
            state.running = false
            state.stop_reason = "terminated"
            break
        end
    end
end

-- ---------------------------------------------------------------------
-- 启动（必须先启动音频，再进入播放循环）
-- ---------------------------------------------------------------------
if audio_engine == "speakerlib" then
    -- 握手等待不要太长：等不到就立刻回落到 range 模式，
    -- 保证一定有声音（两者播的都是我们后端 ffmpeg 转出的 DFPWM）。
    local launched = launch_speakerlib()
    if not launched then
        print("[W] speakerlib launch failed, falling back to range mode")
        audio_engine = nil
        build_range_player()
    elseif not wait_speakerlib_ready(10) then
        print("[W] speakerlib handshake timeout, falling back to range mode")
        audio_engine = nil
        if not build_range_player() then
            print("[W] no speakers or no audio track, playing muted")
        end
    else
        os.queueEvent("speakerlib_resume", speakerlib_id)
    end
end

print(("Starting playback (FPS: %d, audio: %s)")
    :format(fps, tostring(audio_engine or "muted")))
state.running = true

local ok, err = pcall(playback_loop)

state.running = false
if audio_player then audio_player:stop() end
if speakerlib_id then os.queueEvent("speakerlib_stop", speakerlib_id) end

local elapsed = clock.seconds() - t_start

print("")
if not ok then
    print("Interrupted: " .. tostring(err))
elseif state.stop_reason == "starvation" then    print("No available video data.")
    print("Network too slow or frame size too large, try a smaller -size.")
    -- 诊断：区分"没取到帧"和"取到了但画不出来"
    local buffered, lo, hi = cache_stats()
    print(("  stalled at frame %s (target %s), cached %d [%s..%s]")
        :format(tostring(state.last_miss_frame), tostring(state.frame),
            buffered, tostring(lo), tostring(hi)))
    if state.last_decode_err then
        print(("  last decode error: %s"):format(state.last_decode_err))
    end
    local avg = state.draw_samples > 0 and (state.draw_ms_sum / state.draw_samples) or 0
    if avg > 1000 / math.max(1, fps) then
        print(("  draw avg %.0f ms > frame budget %.0f ms: resolution too high")
            :format(avg, 1000 / math.max(1, fps)))
    end
else
    print(("Playback finished (%s)"):format(tostring(state.stop_reason or "?")))
end

print("Play_Time: " .. util.hms(elapsed))
print(("Drawn: %d  Skipped: %d  DecodeFail: %d")
    :format(state.drawn_total or 0, state.skipped, state.decode_fail))

-- 绘制成本与吞吐：这两个数字决定能不能达到目标帧率，必须可核查。
local samples = state.draw_count or 0
if samples > 0 then
    local avg = (state.draw_ms_total or 0) / samples
    local budget = 1000 / math.max(1, fps)
    print(("Draw: avg %.1f ms / peak %.1f ms  (%d samples, budget %.0f ms)")
        :format(avg, state.draw_ms_max, samples, budget))
    if avg > budget then
        print(("  -> draw-limited: max reachable %.1f fps at this resolution")
            :format(1000 / avg))
        print(("  -> display %dx%d = %d px; try a lower -res or -pack-size")
            :format(frame_w, frame_h, frame_w * frame_h))
    end
end

-- 实际吞吐（字节/秒）与目标需求的对比
local bytes = tonumber(fsrc.stats.bytes) or 0
if elapsed > 0 and bytes > 0 then
    local bps = bytes / elapsed
    local need = bps
    if (state.drawn_total or 0) > 0 then
        need = bytes / state.drawn_total * fps
    end
    print(("Net: %s/s actual, %s/s needed for %dfps")
        :format(util.human(bps), util.human(need), fps))
    if bps < need then
        print(("  -> bandwidth-limited: use a smaller -pack-size"))
    end
end

print(("Range: index %d req / frames %d req / %s")
    :format(fsrc.stats.idx, fsrc.stats.pak, util.human(fsrc.stats.bytes)))
if audio_player and audio_player.active.mix then
    local s = audio_player.active.mix.stats
    print(("Audio Range: %d req / %s"):format(s.requests, util.human(s.bytes)))
end
print("The name for playing this video is " .. tostring(manifest.name or "?"))
print('You can replay with: "play ' .. base .. '"')

if opts.loop then
    print("Looping in 2s...")
    sleep(2)
    shell.run(shell.getRunningProgram(), util.unpack({ ... }))
end
