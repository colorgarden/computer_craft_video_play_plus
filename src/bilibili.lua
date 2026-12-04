--[[- bilibili.lua —— 在 CC 端直接解析 B 站视频直链（移植自 yt-dlp）

这是本项目「转码播放」的第一段：拿到播放地址，再交给 rangehttp 按帧/按窗口
取数据。解析逻辑逐条对照 yt-dlp 的 `extractor/bilibili.py`：

  1. URL 解析            _VALID_URL（BV / av / bangumi ep / ss / md）
  2. 页面直取            window.__INITIAL_STATE__ / window.__playinfo__
  3. 分 P 列表           api.bilibili.com/x/player/pagelist
  4. wbi 签名            _get_wbi_key + _sign_wbi（md5(query + mixin_key)）
  5. 播放信息            x/player/wbi/playurl?fnval=4048
  6. 取流                dash.video[].baseUrl / dash.audio[].baseUrl / durl[]

关键约束（CC 端）
----------------
* CC 的 http 不能带自定义 Cookie 头以外的浏览器指纹，但 Referer 必须设
  `https://www.bilibili.com/`，否则 CDN 返回 403。
* wbi 签名需要 md5，CC 没有内置，用 src/md5.lua。
* 时间用 os.epoch("utc")/1000；CC 的 os.time() 是世界时间，不可靠。
* `__INITIAL_STATE__` 是 JS 对象字面量（不是 JSON），需要容错解析。

不做的事
--------
* 不做登录（SESSDATA）。CC 端无法安全保存凭证，1080P+ / 大会员内容只能拿
  到平台允许的清晰度（通常 360P/480P）。
* 不下载弹幕、字幕、封面。
]]

local md5 = require("md5")

local M = {}

local API = "https://api.bilibili.com"
local REFERER = "https://www.bilibili.com/"
local UA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 " ..
    "(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"

-- yt-dlp 的 getMixinKey 置换表（来自 B 站 vendor js）
local MIXIN_KEY_ENC_TAB = {
    46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35, 27, 43, 5, 49,
    33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13, 37, 48, 7, 16, 24, 55, 40,
    61, 26, 17, 0, 1, 60, 51, 30, 4, 22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11,
    36, 20, 34, 44, 52,
}

local B64_CHARS = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

-- ======================================================================
-- 基础 HTTP
-- ======================================================================
-- 登录 Cookie（SESSDATA）。没有它 B 站只给到 480P —— 实测未登录时
-- accept_description 虽然列着 1080P/720P，但 dash 实际返回的视频流
-- 最高只有 852x480。要 720P 及以上必须带登录态。
local active_cookie = nil

--- 设置/清除本次解析使用的 Cookie。
--- 接受 "SESSDATA=xxx" 完整形式，也接受裸值 "xxx"。
function M.set_cookie(v)
    if type(v) ~= "string" or v == "" then
        active_cookie = nil
        return
    end
    v = v:gsub("^%s+", ""):gsub("%s+$", "")
    if v:find("=", 1, true) then
        active_cookie = v            -- 已是 k=v 形式
    else
        active_cookie = "SESSDATA=" .. v
    end
end

function M.get_cookie()
    return active_cookie
end

local function default_headers(extra)
    local h = {
        ["User-Agent"] = UA,
        ["Referer"] = REFERER,
        ["Origin"] = "https://www.bilibili.com",
        ["Accept"] = "application/json, text/plain, */*",
        ["Accept-Encoding"] = "identity",
    }
    if active_cookie then
        h["Cookie"] = active_cookie
    end
    if extra then
        for k, v in pairs(extra) do h[k] = v end
    end
    return h
end

local function http_get(url, headers, timeout)
    local handle, err = http.get({
        url = url,
        headers = headers or default_headers(),
        binary = false,
        redirect = true,
        timeout = timeout or 20,
    })
    if not handle then
        return nil, err or "连接失败"
    end
    local code = handle.getResponseCode()
    local body = handle.readAll()
    handle.close()
    return body, nil, code
end

--- JSON 解码（CC 的 textutils 在异常输入上会抛错，这里包一层）
local function decode_json(body)
    if type(body) ~= "string" or #body == 0 then return nil end
    local ok, data = pcall(textutils.unserializeJSON, body)
    if not ok or type(data) ~= "table" then return nil end
    return data
end

local function api_json(url, timeout)
    local body, err, code = http_get(url, nil, timeout)
    if not body then return nil, err end
    local data = decode_json(body)
    if not data then
        return nil, ("JSON 解析失败 (HTTP %s, %d 字节)"):format(tostring(code), #body)
    end
    return data
end

-- ======================================================================
-- URL 解析（对应 yt-dlp 的 _VALID_URL）
-- ======================================================================
--- 解析 B 站 URL，返回 {kind="video", bvid=} / {kind="av", aid=} /
--- {kind="ep", id=} / {kind="ss", id=} / {kind="md", id=}
function M.parse_url(url)
    if type(url) ~= "string" then return nil end
    url = url:gsub("^%s+", ""):gsub("%s+$", "")

    -- 裸 BV 号
    local bv = url:match("^(BV[%w]+)$") or url:match("^(bv[%w]+)$")
    if bv then
        return { kind = "video", bvid = bv:sub(1, 2):upper() .. bv:sub(3) }
    end

    -- 裸 av 号
    local av = url:match("^av(%d+)$") or url:match("^AV(%d+)$")
    if av then
        return { kind = "av", aid = tonumber(av) }
    end

    -- 纯数字视为 ep（与上游 GMapiServer 的 task_id 习惯区分开，由调用方决定）
    local ep_only = url:match("^(%d+)$")
    if ep_only and #ep_only >= 4 then
        return { kind = "ep", id = tonumber(ep_only) }
    end

    -- /video/BVxxx 或 /festival/xxx?bvid=BVxxx
    local video_bv = url:match("bilibili%.com/video/([Bb][Vv][%w]+)")
        or url:match("[?&]bvid=([Bb][Vv][%w]+)")
    if video_bv then
        return { kind = "video", bvid = video_bv:sub(1, 2):upper() .. video_bv:sub(3) }
    end

    -- /video/av12345
    local video_av = url:match("bilibili%.com/video/[Aa][Vv](%d+)")
    if video_av then
        return { kind = "av", aid = tonumber(video_av) }
    end

    -- /bangumi/play/ep12345
    local ep = url:match("bilibili%.com/bangumi/play/ep(%d+)")
    if ep then
        return { kind = "ep", id = tonumber(ep) }
    end

    -- /bangumi/play/ss12345
    local ss = url:match("bilibili%.com/bangumi/play/ss(%d+)")
    if ss then
        return { kind = "ss", id = tonumber(ss) }
    end

    -- /bangumi/media/md12345
    local md = url:match("bilibili%.com/bangumi/media/md(%d+)")
    if md then
        return { kind = "md", id = tonumber(md) }
    end

    return nil
end

-- ======================================================================
-- JS 对象字面量解析（__INITIAL_STATE__ 不是合法 JSON）
-- ======================================================================
--- 在文本里找 `key=` 之后的平衡括号块，返回子串
local function extract_balanced(text, key, open, close)
    local s = text:find(key, 1, true)
    if not s then return nil end
    local i = text:find(open, s, true)
    if not i then return nil end

    local depth = 0
    local in_str = false
    local quote = nil
    local escape = false

    for pos = i, #text do
        local c = text:sub(pos, pos)
        if in_str then
            if escape then
                escape = false
            elseif c == "\\" then
                escape = true
            elseif c == quote then
                in_str = false
            end
        else
            if c == '"' or c == "'" then
                in_str = true
                quote = c
            elseif c == open then
                depth = depth + 1
            elseif c == close then
                depth = depth - 1
                if depth == 0 then
                    return text:sub(i, pos)
                end
            end
        end
    end
    return nil
end

--- 把 JS 字面量尽量转成 JSON
local function js_to_json(s)
    -- 去掉 undefined / NaN
    s = s:gsub(":%s*undefined", ":null")
    s = s:gsub(":%s*NaN", ":null")
    -- 单引号字符串 -> 双引号（简单情形，不做完整转义处理）
    s = s:gsub("'([^'\\]*)'", function(inner)
        return '"' .. inner:gsub('"', '\\"') .. '"'
    end)
    -- 裸 key -> 带引号 key
    s = s:gsub("([%{%[,]%s*)([%a_][%w_]*)%s*:", function(pre, key)
        return pre .. '"' .. key .. '":'
    end)
    -- 末尾多余逗号（只删「逗号 + 空白 + 右括号」，不能吞掉正常的逗号）
    s = s:gsub(",%s*([%]}])", "%1")
    return s
end

--- 从网页里取 __INITIAL_STATE__
function M.extract_initial_state(html)
    local raw = extract_balanced(html, "window.__INITIAL_STATE__", "{", "}")
    if not raw then return nil end
    local ok, data = pcall(textutils.unserializeJSON, js_to_json(raw))
    if ok and type(data) == "table" then return data end
    return nil
end

--- 从网页里取 __playinfo__
function M.extract_playinfo(html)
    local raw = extract_balanced(html, "window.__playinfo__", "{", "}")
    if not raw then return nil end
    local ok, data = pcall(textutils.unserializeJSON, raw)
    if ok and type(data) == "table" then return data end
    return nil
end

-- ======================================================================
-- wbi 签名（yt-dlp 的 _get_wbi_key / _sign_wbi）
-- ======================================================================
local wbi_cache = { key = nil, ts = 0 }
local WBI_TTL = 30

local function url_encode(s)
    return (tostring(s):gsub("[^%w%-%._~]", function(c)
        return ("%%%02X"):format(c:byte())
    end))
end

local function b64_url_stem(url)
    -- https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png
    -- -> 7cd084941338484aae1ad9425b84077c
    if type(url) ~= "string" then return nil end
    local stem = url:match("/([^/]+)%.%w+$")
    return stem
end

--- 取 wbi mixin key
function M.get_wbi_key(timeout)
    local now = os.epoch and (os.epoch("utc") / 1000) or os.time()
    if wbi_cache.key and (now < wbi_cache.ts + WBI_TTL) then
        return wbi_cache.key
    end

    local nav, err = api_json(API .. "/x/web-interface/nav", timeout)
    if not nav then return nil, err end

    local wbi = nav.data and nav.data.wbi_img
    if not wbi then return nil, "nav 响应缺少 wbi_img" end

    local img = b64_url_stem(wbi.img_url)
    local sub = b64_url_stem(wbi.sub_url)
    if not img or not sub then return nil, "wbi_img 地址格式异常" end

    local lookup = img .. sub
    local parts = {}
    for i = 1, #MIXIN_KEY_ENC_TAB do
        local idx = MIXIN_KEY_ENC_TAB[i] + 1
        parts[i] = lookup:sub(idx, idx)
    end
    local key = table.concat(parts):sub(1, 32)

    wbi_cache.key = key
    wbi_cache.ts = now
    return key
end

--- 对参数表签名，返回带 w_rid 的新表（不修改入参）
function M.sign_wbi(params, timeout)
    local key, err = M.get_wbi_key(timeout)
    if not key then return nil, err end

    local now = os.epoch and math.floor(os.epoch("utc") / 1000) or os.time()

    -- 收集并排序（yt-dlp: sorted(params.items())）
    local keys = {}
    for k in pairs(params) do keys[#keys + 1] = k end
    table.sort(keys)

    local query_parts = {}
    local signed = {}
    for _, k in ipairs(keys) do
        local v = tostring(params[k])
        -- yt-dlp: 过滤 "!'()*"
        v = v:gsub("[!'()%*]", "")
        signed[k] = v
        query_parts[#query_parts + 1] = url_encode(k) .. "=" .. url_encode(v)
    end
    signed["wts"] = tostring(now)
    query_parts[#query_parts + 1] = "wts=" .. tostring(now)

    local query = table.concat(query_parts, "&")
    signed["w_rid"] = md5.sum(query .. key)
    return signed
end

local function build_query(params)
    local keys = {}
    for k in pairs(params) do keys[#keys + 1] = k end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do
        parts[#parts + 1] = url_encode(k) .. "=" .. url_encode(params[k])
    end
    return table.concat(parts, "&")
end

-- ======================================================================
-- 设备指纹参数（yt-dlp 的 _dm_params）
-- ======================================================================
local function random_seed()
    local t = os.epoch and os.epoch("utc") or os.time() * 1000
    return (t + math.floor((os.clock() or 0) * 1000)) % 1000003
end

local function dm_params()
    local seed = random_seed()
    local function rnd(n) return seed % n end

    -- 屏幕尺寸：固定用 1920x1080（CC 端没必要随机）
    local w, h = 1920, 1080
    local r0 = rnd(114)
    local wh = {
        2 * w + 2 * h + 3 * r0,
        4 * w - h + r0,
        r0,
    }
    local r1 = rnd(514)
    local of = {
        3 * 10 + 2 * 10 + r1,
        4 * 10 - 4 * 10 + 2 * r1,
        r1,
    }

    -- dm_img_str / dm_cover_img_str 是 base64 的随机串（去掉末尾 "=="）
    local function fake_b64(n)
        local out = {}
        for i = 1, n do
            local idx = (seed + i * 37) % 64 + 1
            out[i] = B64_CHARS:sub(idx, idx)
        end
        return table.concat(out)
    end

    return {
        dm_img_list = "[]",
        dm_img_str = fake_b64(24),
        dm_cover_img_str = fake_b64(48),
        dm_img_inter = ('{"ds":[],"wh":[%d,%d,%d],"of":[%d,%d,%d]}'):format(
            wh[1], wh[2], wh[3], of[1], of[2], of[3]),
    }
end

-- ======================================================================
-- 播放信息
-- ======================================================================
--- 调 x/player/wbi/playurl（yt-dlp 的 _download_playinfo）
--- 返回 play_info（即 data 字段）
function M.download_playinfo(bvid, cid, opts)
    opts = opts or {}
    local params = {
        bvid = bvid,
        cid = tostring(cid),
        fnval = "4048",
        try_look = "1",
    }
    local dm = dm_params()
    for k, v in pairs(dm) do params[k] = v end
    if opts.qn then params.qn = tostring(opts.qn) end

    local signed, err = M.sign_wbi(params, opts.timeout)
    if not signed then return nil, err end

    local url = API .. "/x/player/wbi/playurl?" .. build_query(signed)
    local data, jerr = api_json(url, opts.timeout)
    if not data then return nil, jerr end

    if data.code ~= 0 then
        local msg = tostring(data.message or "unknown")
        if data.code == -404 then
            return nil, "视频不存在或已删除 (" .. msg .. ")"
        elseif data.code == -403 then
            return nil, "访问受限，可能需要登录或大会员 (" .. msg .. ")"
        elseif data.code == -352 then
            return nil, "风控拦截，请降低请求频率 (" .. msg .. ")"
        end
        return nil, ("playurl 失败 code=%s %s"):format(tostring(data.code), msg)
    end
    return data.data
end

--- 取分 P 列表
function M.pagelist(bvid, timeout)
    local url = API .. "/x/player/pagelist?" .. build_query({ bvid = bvid, jsonp = "jsonp" })
    local data = api_json(url, timeout)
    if not data or data.code ~= 0 then return {} end
    return data.data or {}
end

-- ======================================================================
-- 流选择
-- ======================================================================
local QUALITY_NAMES = {
    [127] = "8K", [126] = "Dolby", [125] = "HDR", [120] = "4K",
    [116] = "1080P60", [112] = "1080P+", [80] = "1080P",
    [74] = "720P60", [64] = "720P", [32] = "480P", [16] = "360P",
}

--- 从 play_info 里挑出视频/音频直链
--- opts = { prefer_height = 360, allow_dash = true }
--- 返回 { video_url=, audio_url=, width=, height=, quality=, duration=, kind="dash"|"durl" }
function M.select_stream(play_info, opts)
    opts = opts or {}
    if type(play_info) ~= "table" then return nil, "play_info 为空" end

    local dash = play_info.dash
    if opts.allow_dash ~= false and type(dash) == "table" then
        local videos = dash.video or {}
        if #videos == 0 then return nil, "dash 里没有视频流" end

        -- 按 height 选最接近目标、且不超过目标上限的；没有则取最小的
        local target = opts.prefer_height or 360
        local best, best_score = nil, nil
        for _, v in ipairs(videos) do
            local h = tonumber(v.height) or 0
            local url = v.baseUrl or v.base_url or v.url
            if url then
                local score
                if h <= target then
                    score = (target - h) * 2      -- 优先接近目标且不超
                else
                    score = 1000 + (h - target)   -- 超过目标扣分
                end
                if not best_score or score < best_score then
                    best, best_score = v, score
                end
            end
        end
        if not best then return nil, "dash 视频流都没有 baseUrl" end

        -- 音频：优先最高码率
        local audio_url, audio_id = nil, nil
        local audios = dash.audio or {}
        local best_bw = -1
        for _, a in ipairs(audios) do
            local url = a.baseUrl or a.base_url or a.url
            local bw = tonumber(a.bandwidth) or 0
            if url and bw > best_bw then
                audio_url, audio_id, best_bw = url, a.id, bw
            end
        end
        -- 杜比音轨兜底
        if not audio_url and type(dash.dolby) == "table" and type(dash.dolby.audio) == "table" then
            for _, a in ipairs(dash.dolby.audio) do
                local url = a.baseUrl or a.base_url or a.url
                if url then audio_url = url break end
            end
        end

        -- 收集实际拿到的所有高度，供调用方判断「为什么没到 720P」
        local heights, seen = {}, {}
        for _, v in ipairs(videos) do
            local h = tonumber(v.height) or 0
            if h > 0 and not seen[h] then
                seen[h] = true
                heights[#heights + 1] = h
            end
        end
        table.sort(heights, function(a, b) return a > b end)

        return {
            kind = "dash",
            video_url = best.baseUrl or best.base_url or best.url,
            audio_url = audio_url,
            width = tonumber(best.width),
            height = tonumber(best.height),
            quality = tonumber(best.id),
            quality_name = QUALITY_NAMES[tonumber(best.id) or 0],
            codec = best.codecs,
            available_heights = heights,
            logged_in = active_cookie ~= nil,
            duration = tonumber(play_info.timelength) and play_info.timelength / 1000 or nil,
        }
    end

    -- 兜底：durl（整段 mp4/flv，音视频合流）
    local durl = play_info.durl
    if type(durl) == "table" and #durl > 0 then
        local first = durl[1]
        local url = first.baseUrl or first.base_url or first.url
        if not url then return nil, "durl 缺少 url" end
        return {
            kind = "durl",
            video_url = url,
            audio_url = nil,
            quality = tonumber(play_info.quality),
            quality_name = QUALITY_NAMES[tonumber(play_info.quality) or 0],
            duration = tonumber(play_info.timelength) and play_info.timelength / 1000 or nil,
            segments = #durl,
        }
    end

    return nil, "play_info 里既没有 dash 也没有 durl"
end

-- ======================================================================
-- 主入口
-- ======================================================================
--- 解析一个 B 站地址，返回可直接播放的流信息
--- opts = { page = 1, prefer_height = 360, timeout = 20 }
--- 返回 {
---   bvid=, aid=, cid=, title=, page=, pages=,
---   video_url=, audio_url=, kind=, width=, height=,
---   quality=, quality_name=, duration=,
---   headers={ Referer=... }   -- 取流时必须带上
--- }
function M.resolve(url, opts)
    opts = opts or {}
    local timeout = opts.timeout or 20

    local parsed = M.parse_url(url)
    if not parsed then
        return nil, "无法识别的 B 站地址"
    end

    local bvid, aid, cid
    local title = "bilibili"
    local page = tonumber(opts.page) or 1

    if parsed.kind == "ep" or parsed.kind == "ss" or parsed.kind == "md" then
        return M._resolve_bangumi(parsed, opts)
    end

    if parsed.kind == "av" then
        -- av 号需要先换成 bvid
        local view = api_json(
            API .. "/x/web-interface/view?" .. build_query({ aid = tostring(parsed.aid) }),
            timeout)
        if not view or view.code ~= 0 then
            return nil, "无法通过 av 号获取视频信息"
        end
        bvid = view.data.bvid
        aid = view.data.aid
        title = view.data.title or title
        if not cid then
            local pages = view.data.pages or {}
            cid = pages[page] and pages[page].cid or view.data.cid
        end
    else
        bvid = parsed.bvid
    end

    if not bvid then
        return nil, "缺少 bvid"
    end

    -- 分 P 与 cid
    local pages = M.pagelist(bvid, timeout)
    if #pages > 0 then
        if page < 1 or page > #pages then page = 1 end
        cid = pages[page].cid
        if pages[page].part and #pages > 1 then
            title = title .. " p" .. page .. " " .. tostring(pages[page].part)
        end
    end

    if not cid then
        -- 没有分 P 时用 view 接口兜底
        local view = api_json(
            API .. "/x/web-interface/view?" .. build_query({ bvid = bvid }), timeout)
        if view and view.code == 0 then
            cid = view.data.cid
            aid = aid or view.data.aid
            title = view.data.title or title
        end
    end

    if not cid then
        return nil, "无法获取 cid"
    end

    local play_info, perr = M.download_playinfo(bvid, cid, {
        timeout = timeout,
        qn = opts.qn,
    })
    if not play_info then
        return nil, perr
    end

    local stream, serr = M.select_stream(play_info, {
        prefer_height = opts.prefer_height,
        allow_dash = opts.allow_dash,
    })
    if not stream then
        return nil, serr
    end

    stream.bvid = bvid
    stream.aid = aid
    stream.cid = cid
    stream.title = title
    stream.page = page
    stream.pages = #pages
    stream.headers = {
        ["Referer"] = "https://www.bilibili.com/video/" .. bvid,
        ["User-Agent"] = UA,
        ["Origin"] = "https://www.bilibili.com",
    }
    return stream
end

--- 番剧（ep / ss / md）：走 pgc 接口
function M._resolve_bangumi(parsed, opts)
    local timeout = opts.timeout or 20
    local ep_id = parsed.id

    if parsed.kind == "ss" or parsed.kind == "md" then
        local season_url
        if parsed.kind == "ss" then
            season_url = API .. "/pgc/view/web/season?" .. build_query({ season_id = tostring(parsed.id) })
        else
            season_url = API .. "/pgc/view/web/season?" .. build_query({ media_id = tostring(parsed.id) })
        end
        local season = api_json(season_url, timeout)
        if not season or season.code ~= 0 then
            return nil, "无法获取番剧信息"
        end
        local episodes = (season.result and season.result.episodes) or {}
        if #episodes == 0 then
            return nil, "番剧没有剧集"
        end
        local want = tonumber(opts.page) or 1
        if want < 1 or want > #episodes then want = 1 end
        ep_id = episodes[want].id
    end

    if not ep_id then
        return nil, "缺少 ep_id"
    end

    local url = API .. "/pgc/player/web/v2/playurl?" ..
        build_query({ fnval = "12240", ep_id = tostring(ep_id) })
    local data = api_json(url, timeout)
    if not data then
        return nil, "pgc playurl 请求失败"
    end

    -- 响应结构至少有三种（见 yt-dlp 注释），逐个尝试
    local info = nil
    if data.result and data.result.video_info then
        info = data.result
    elseif data.raw and data.raw.data and data.raw.data.video_info then
        info = data.raw.data
    elseif data.data and data.data.result and data.data.result.video_info then
        info = data.data.result
    elseif data.data and data.data.video_info then
        info = data.data
    end
    if not info then
        return nil, "pgc playurl 响应结构无法识别"
    end

    -- 番剧的流在 video_info.dash 里
    local play_info = {
        dash = info.dash,
        durl = info.durl,
        quality = info.quality,
        timelength = info.timelength,
    }
    local stream, serr = M.select_stream(play_info, {
        prefer_height = opts.prefer_height,
        allow_dash = opts.allow_dash,
    })
    if not stream then
        return nil, serr
    end

    stream.kind = "bangumi"
    stream.ep_id = ep_id
    stream.title = "bangumi ep" .. tostring(ep_id)
    stream.headers = {
        ["Referer"] = "https://www.bilibili.com/bangumi/play/ep" .. tostring(ep_id),
        ["User-Agent"] = UA,
        ["Origin"] = "https://www.bilibili.com",
    }
    return stream
end

M.QUALITY_NAMES = QUALITY_NAMES
M.REFERER = REFERER
M.UA = UA

--- 清空 wbi key 缓存（测试与切号时用）
function M._clear_wbi_cache()
    wbi_cache.key = nil
    wbi_cache.ts = 0
end

return M
