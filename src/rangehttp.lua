--[[- rangehttp.lua —— CC 端 HTTP Range 客户端（支持真并行）

CC 的 HTTP API 有两个坑：

  1. http.get(url)  —— 同步阻塞，内部
         while true do
             local ev, u, h = os.pullEvent()      -- 无 filter，会吃掉一切事件
             if ev == "http_success" and u == url then return h end
         end
     两个协程同时调用 → 互相吃掉对方的 http_success → 死锁。
     所以同步路径必须加锁串行。

  2. http.request(url) —— 异步，立即返回 true，结果以
     http_success / http_failure 事件给出。可以同时发起很多个
     （CoreConfig.httpMaxRequests = 16），只要由一个地方统一收事件。

本模块两条路径：

  * get(url, opts)                 单请求，内部串行（安全，慢）
  * fetch_batch(url, windows, opts) 并行批量，用 http.request + 一个集中
                                    收事件循环（快，最多 16 并发）

并行路径的关键设计：
- http_success 事件只带 URL，同 URL 的多个请求无法区分。
  所以每个请求追加唯一查询参数 `_ccvp=<n>`，服务端忽略未知参数。
- 收事件时**不加 filter**（os.pullEvent() 无参），这样不会误丢 http 事件。
  调用方应确保这段期间没有其它协程依赖事件（预缓存阶段满足）。
]]

local M = {}

local DEFAULT_WINDOW = 512 * 1024
local MAX_WINDOW = 4 * 1024 * 1024
local DEFAULT_TIMEOUT = 20
local DEFAULT_RETRIES = 3

-- CC 单次响应上限 16MiB（AddressRule.MAX_DOWNLOAD）
local CC_RESPONSE_LIMIT = 16 * 1024 * 1024

-- CC 的 httpMaxRequests 默认 16。超过的请求会被排队（ResourceQueue）。
-- 但并发太高会同时占满带宽、且集中收事件时要把每个响应 readAll 一遍，
-- 所以默认取 6，兼顾并行收益与内存/带宽压力。
local MAX_PARALLEL = 6

-- ======================================================================
-- 同步路径的串行锁
-- ======================================================================
-- 为什么需要锁：CC 的 http.get 内部会 while os.pullEvent() 直到匹配自己的
-- URL，期间丢弃所有其它事件。两个协程同时调用必然互相吃掉对方的事件。
--
-- 为什么锁必须能自愈：
--   锁存在 _G 里，而 _G 在同一个电脑内**跨程序运行保留**（play.lua 每次
--   运行只是新的协程，不是新的 Lua machine）。一旦某次调用在 acquire 和
--   release 之间抛了异常，锁就永久是 true，之后每次 play 都会卡死在第一个
--   请求上（表现为停在 "Reading frame index..." 一动不动）。
--
--   所以：1) acquire/release 之间一律 pcall 包住；
--        2) 模块加载时强制清锁（新进程一定没有在飞的请求）。
local GLOBAL_LOCK_KEY = "__ccvp_http_lock"

-- 模块加载即清锁：能走到这里说明是新一次程序运行，
-- 上一个进程留下的锁必然是脏的（旧协程已经不存在了）。
_G[GLOBAL_LOCK_KEY] = nil

local function acquire()
    local guard = 0
    while _G[GLOBAL_LOCK_KEY] do
        guard = guard + 1
        if guard > 300 then
            -- 30 秒还拿不到，说明持锁者已经死了，强行接管
            _G[GLOBAL_LOCK_KEY] = nil
            break
        end
        sleep(0.1)
    end
    _G[GLOBAL_LOCK_KEY] = true
end

local function release()
    _G[GLOBAL_LOCK_KEY] = nil
end

--- 在锁保护下执行 fn，保证无论如何都会释放锁。
local function locked(fn, ...)
    acquire()
    local ok, a, b, c, d = pcall(fn, ...)
    release()
    if not ok then
        return nil, nil, nil, tostring(a)
    end
    return a, b, c, d
end

function M._lock_held()
    return _G[GLOBAL_LOCK_KEY] == true
end

-- ======================================================================
-- 头部 / Range 解析
-- ======================================================================
local function hget(headers, name)
    if not headers then return nil end
    local want = name:lower()
    for k, v in pairs(headers) do
        if tostring(k):lower() == want then
            return v
        end
    end
    return nil
end
M.hget = hget

local function parse_content_range(value)
    if type(value) ~= "string" then return nil end
    local s, e, total = value:match("bytes%s+(%d+)%s*%-%s*(%d+)%s*/%s*(%d+)")
    if s then
        return { start = tonumber(s), finish = tonumber(e), total = tonumber(total) }
    end
    local total_only = value:match("bytes%s+%*%s*/%s*(%d+)")
    if total_only then
        return { start = nil, finish = nil, total = tonumber(total_only) }
    end
    return nil
end
M.parse_content_range = parse_content_range

-- ======================================================================
-- 内部工具
-- ======================================================================
local function build_headers(opts, byteStart, byteLength)
    local headers = {}
    if type(opts.headers) == "table" then
        for k, v in pairs(opts.headers) do headers[k] = v end
    end
    -- 关掉压缩，否则 Range 的字节位置不可信
    headers["Accept-Encoding"] = "identity"
    if byteStart then
        if byteLength and byteLength > 0 then
            headers["Range"] = ("bytes=%d-%d"):format(byteStart, byteStart + byteLength - 1)
        else
            headers["Range"] = ("bytes=%d-"):format(byteStart)
        end
    end
    if opts.ifRange then
        headers["If-Range"] = tostring(opts.ifRange)
    end
    return headers
end

local function read_handle(handle)
    local code, rh
    pcall(function() code = select(1, handle.getResponseCode()) end)
    pcall(function()
        local h = handle.getResponseHeaders()
        if type(h) == "table" then rh = h end
    end)
    local okR, body = pcall(function() return handle.readAll() end)
    pcall(function() handle.close() end)
    if not okR then return nil, code, rh end
    return body or "", code, rh
end

local function with_token(url, token)
    local sep = url:find("?", 1, true) and "&" or "?"
    return url .. sep .. "_ccvp=" .. tostring(token)
end

-- ======================================================================
-- 并行批量：http.request + 集中收事件
-- ======================================================================
--- 并行取多个字节窗口。
--- windows = { {start, len}, ... }
--- opts.onProgress(done, total) 每收到一个响应调一次（可选，用于打印进度）
--- 返回 results（与 windows 同序），每项 {body=, code=, headers=} 或 {error=}
function M.fetch_batch(url, windows, opts)
    opts = opts or {}
    local n = #windows
    if n == 0 then return {} end

    local timeout = opts.timeout or DEFAULT_TIMEOUT
    local redirect = opts.redirect ~= false
    local onProgress = opts.onProgress
    local maxParallel = opts.maxParallel or MAX_PARALLEL

    local results = {}
    local pending = {}     -- token -> index
    local inflight = 0
    local cursor = 1
    local tokenSeq = 0
    local done = 0

    -- 发起一个窗口的请求；返回 true 表示已成功入队
    local function launch(i)
        local w = windows[i]
        local len = w[2]
        if len and len > MAX_WINDOW then
            results[i] = { error = ("window too large: %d > %d"):format(len, MAX_WINDOW) }
            done = done + 1
            if onProgress then onProgress(done, n) end
            return false
        end

        tokenSeq = tokenSeq + 1
        local token = tokenSeq
        local full = with_token(url, token)
        local headers = build_headers(opts, w[1], len)

        -- http.request 在超出 CoreConfig.httpMaxRequests 时会**抛异常**
        -- （HTTPAPI.java: "Too many ongoing HTTP requests"），不是返回 false。
        -- 虽然有 ResourceQueue 排队，但异常路径必须兜住，否则整个批量会崩。
        local okReq, okRes, err = pcall(http.request, {
            url = full,
            headers = headers,
            binary = true,
            method = "GET",
            redirect = redirect,
            timeout = timeout,
        })
        if not okReq then
            results[i] = { error = "http.request 抛出: " .. tostring(okRes) }
            done = done + 1
            if onProgress then onProgress(done, n) end
            return false
        end
        if not okRes then
            results[i] = { error = tostring(err or "request failed") }
            done = done + 1
            if onProgress then onProgress(done, n) end
            return false
        end
        pending[token] = i
        inflight = inflight + 1
        return true
    end

    -- 初始填满并发窗口
    while cursor <= n and inflight < maxParallel do
        launch(cursor)
        cursor = cursor + 1
    end

    -- 集中收事件。这里不加 filter：http_success/http_failure 都收，
    -- 其它事件（timer 等）直接跳过——预缓存阶段没有别的协程依赖它们。
    while inflight > 0 do
        local ev, a, b = os.pullEvent()
        if ev == "http_success" or ev == "http_failure" then
            local token = a and tostring(a):match("_ccvp=(%d+)")
            local idx = token and pending[tonumber(token)]
            if idx then
                pending[tonumber(token)] = nil
                inflight = inflight - 1
                done = done + 1

                if ev == "http_success" then
                    local body, code, rh = read_handle(b)
                    results[idx] = { body = body, code = code, headers = rh }
                else
                    results[idx] = { error = tostring(b or "http_failure") }
                end

                if onProgress then onProgress(done, n) end

                -- 有空位就继续发
                if cursor <= n then
                    launch(cursor)
                    cursor = cursor + 1
                end
            end
        end
    end

    return results
end

-- ======================================================================
-- 同步单请求
-- ======================================================================
local function request_once(url, opts)
    local byteStart = opts.range and opts.range[1] or nil
    local byteLen = opts.range and opts.range[2] or nil
    local headers = build_headers(opts, byteStart, byteLen)

    local request = {
        url = url,
        headers = headers,
        binary = true,
        method = "GET",
        redirect = opts.redirect ~= false,
        timeout = opts.timeout or DEFAULT_TIMEOUT,
    }

    -- http.get 的返回值：
    --   成功(2xx/3xx)  -> handle
    --   网络错误        -> nil, message
    --   HTTP 错误(404等)-> nil, reasonPhrase, responseHandle
    --
    -- 注意 404 属于 http_failure（HttpRequestHandler.java: 只有 200<=code<400
    -- 才发 http_success）。第三个返回值是一个可读的 handle，**必须关闭**，
    -- 否则会占用一个 HTTP 资源槽；泄漏 16 个之后 http.request 直接抛
    -- "Too many ongoing HTTP requests"。
    local handle, err, errResponse, thrown = locked(function()
        return http.get(request)
    end)

    if thrown then
        -- http.get 自己抛了（例如 "Too many ongoing HTTP requests"），
        -- 这种情况锁已经在 locked() 里释放过了。
        return nil, nil, nil, "http.get error: " .. tostring(thrown)
    end

    if not handle then
        local code, msg
        if errResponse then
            pcall(function()
                code = errResponse.getResponseCode()
                msg = select(2, errResponse.getResponseCode())
            end)
            pcall(function() errResponse.close() end)
            local detail = msg or err or "request failed"
            if code then
                return nil, code, nil, ("HTTP %d %s"):format(code, tostring(detail))
            end
            return nil, nil, nil, tostring(detail)
        end
        return nil, nil, nil, tostring(err or "request failed")
    end

    local body, code, rh = read_handle(handle)
    if body == nil then
        return nil, code, rh, "read failed"
    end
    return body, code, rh, nil
end

--- 读取字节窗口（同步）。返回 (data, meta, err)
function M.get(url, opts)
    opts = opts or {}
    local range = opts.range
    local window = range and range[2] or nil
    if window and window > MAX_WINDOW then
        return nil, nil, ("window too large: %d > %d"):format(window, MAX_WINDOW)
    end

    local retries = opts.retries or DEFAULT_RETRIES
    local lastErr = "unknown"
    for attempt = 1, retries do
        local body, code, headers, err = request_once(url, opts)
        if body == nil then
            lastErr = err or "no response"
        elseif code == 206 then
            local cr = parse_content_range(hget(headers, "Content-Range"))
            return body, {
                code = code,
                total = cr and cr.total or nil,
                start = cr and cr.start or (range and range[1]),
                length = #body,
                partial = true,
            }
        elseif code == 200 then
            if not range then
                return body, { code = code, total = #body, start = 0, length = #body, partial = false }
            end
            local start = range[1]
            local want = range[2]
            if start == 0 and (not want or want >= #body) then
                return body, { code = code, total = #body, start = 0, length = #body, partial = false }
            end
            local slice = body:sub(start + 1, want and (start + want) or #body)
            return slice, {
                code = code, total = #body, start = start,
                length = #slice, partial = true, fallback = true,
            }
        elseif code == 416 then
            return nil, { code = code, total = nil }, "range not satisfiable"
        else
            lastErr = ("HTTP %s %s"):format(tostring(code), tostring(err or ""))
        end

        if attempt < retries then
            sleep(attempt * 0.3)
        end
    end
    return nil, nil, lastErr
end

--- 探测资源大小与能力
function M.probe(url, opts)
    opts = opts or {}
    local body, code, headers, err = request_once(url, {
        range = { 0, 1 },
        timeout = opts.timeout,
        headers = opts.headers,
        redirect = opts.redirect,
    })
    if body == nil then
        return nil, err or "probe failed"
    end
    local accept = hget(headers, "Accept-Ranges")
    local cr = parse_content_range(hget(headers, "Content-Range"))
    local size = cr and cr.total or tonumber(hget(headers, "Content-Length") or "")
    if code == 200 then
        size = tonumber(hget(headers, "Content-Length") or "") or #body
    end

    return {
        code = code,
        size = size,
        acceptRanges = (type(accept) == "string" and accept:lower():find("bytes")) ~= nil or cr ~= nil,
        contentType = hget(headers, "Content-Type"),
        etag = hget(headers, "ETag"),
        head = body:sub(1, 16),
    }
end

M.DEFAULT_WINDOW = DEFAULT_WINDOW
M.MAX_WINDOW = MAX_WINDOW
M.CC_RESPONSE_LIMIT = CC_RESPONSE_LIMIT
M.MAX_PARALLEL = MAX_PARALLEL

--- 整文件读取（超 CC 上限时回退 cc_big_http）
function M.get_all(url, opts)
    opts = opts or {}
    local info, perr = M.probe(url, { timeout = opts.timeout, headers = opts.headers })
    if not info then
        return nil, perr
    end
    if info.size and info.size <= CC_RESPONSE_LIMIT then
        local data, _meta, err = M.get(url, { timeout = opts.timeout, headers = opts.headers })
        return data, err
    end

    local here = "/" .. fs.getDir(shell.getRunningProgram())
    local path = here .. "/cc_big_http.lua"
    if not fs.exists(path) then
        return nil, ("文件 %s 超过 16MiB 且缺少 cc_big_http.lua"):format(tostring(info.size))
    end
    local ok, mod = pcall(dofile, path)
    if not ok or type(mod) ~= "table" or not mod.get then
        return nil, "cc_big_http.lua 加载失败"
    end
    local handle, err = mod.get(url, opts.headers, true)
    if not handle then
        return nil, err or "cc_big_http 失败"
    end
    local data = handle.readAll()
    handle.close()
    return data
end

return M
