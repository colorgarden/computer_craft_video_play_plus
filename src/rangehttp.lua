--[[- rangehttp.lua —— 纯 CC:T 的 HTTP Range 客户端

上游 `cc_big_http.lua` 只能「整文件分块下载」，本模块改成**任意字节窗口读取**，
这是本项目「按帧 / 按时间取数据」的基础。

核心能力
--------
* `get(url, {range={start,length}})`   读 [start, start+length) 字节，返回二进制串
* `head(url)`                          只取响应头（1 字节探测），用于拿 Content-Range 总长
* `probe(url)`                         返回 {size, acceptRanges, contentType, code}
* 自动处理：206 / 200 回退 / 416 / If-Range / 断线重试 / 16MiB 响应上限

CC 限制
-------
* 单次响应体上限 16MiB（AddressRule.MAX_DOWNLOAD），本模块默认单次窗口 1MiB，
  并且拒绝超出 `MAX_WINDOW` 的请求，避免 "Response is too large"。
* `http.request` 的 timeout 上限 60 秒，默认 30。
]]

local M = {}

local DEFAULT_WINDOW = 512 * 1024
local MAX_WINDOW = 4 * 1024 * 1024
local DEFAULT_TIMEOUT = 20
local DEFAULT_RETRIES = 3

-- CC 单次响应上限是 16MiB（AddressRule.MAX_DOWNLOAD），超过会报
-- "Response is too large"。需要整文件读取时回退到 cc_big_http（15MiB 分块拼装）。
local CC_RESPONSE_LIMIT = 16 * 1024 * 1024

-- ======================================================================
-- 全局串行化锁
-- ======================================================================
-- CC 的 http.get 内部是：
--     nativeHTTPRequest(...)
--     while true do
--         local ev, url, h = os.pullEvent()
--         if ev == "http_success" and url == _url then return h end
--         -- 其它事件全部丢弃
--     end
--
-- 这意味着**两个协程同时调用 http.get 必然互相吃掉对方的事件**，
-- 后者的 http_success 被前者丢弃，于是永久阻塞。
--
-- 本项目的 fetch 会同时被 cacheAhead 和 audio 播放协程调用，
-- 所以必须在应用层加锁：同一时刻只允许一个 http.get 在飞。
--
-- 用 _G 保存，避免 dofile / require 产生多份模块实例导致锁失效。
local GLOBAL_LOCK_KEY = "__ccvp_http_lock"
local held = _G[GLOBAL_LOCK_KEY] or false

local function acquire()
    while _G[GLOBAL_LOCK_KEY] do
        -- 让出执行权，等持锁者释放（sleep(0) 在 CC 里是标准让出方式）
        sleep(0)
    end
    _G[GLOBAL_LOCK_KEY] = true
end

local function release()
    _G[GLOBAL_LOCK_KEY] = false
end

--- 在锁保护下执行 fn(...)，返回其全部返回值。
function M.with_lock(fn, ...)
    acquire()
    local ok, a, b, c, d = pcall(fn, ...)
    release()
    if not ok then
        return nil, nil, nil, tostring(a)
    end
    return a, b, c, d
end

M._lock_held = function() return held end

local big_http = nil
do
    local here = "/" .. fs.getDir(shell.getRunningProgram())
    local path = here .. "/cc_big_http.lua"
    if fs.exists(path) then
        local ok, mod = pcall(dofile, path)
        if ok and type(mod) == "table" and mod.get then
            big_http = mod
        end
    end
end
M.big_http = big_http

local function lower(s)
    return (tostring(s or ""):gsub("%%", "%%"):lower())
end

-- 响应头大小写不敏感查找
local function hget(headers, name)
    if not headers then return nil end
    local want = name:lower()
    for k, v in pairs(headers) do
        if lower(k) == want then
            return v
        end
    end
    return nil
end
M.hget = hget

-- 解析 "bytes 0-1023/65536"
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

local function read_and_close(handle)
    local ok, data = pcall(function() return handle.readAll() end)
    pcall(function() handle.close() end)
    if not ok then return nil end
    return data or ""
end

--- 单次请求，返回 (body, code, headers, err)
local function request_once(url, opts)
    local headers = {}
    if type(opts.headers) == "table" then
        for k, v in pairs(opts.headers) do headers[k] = v end
    end
    -- 关掉压缩，否则 Range 的字节位置不可信
    headers["Accept-Encoding"] = "identity"
    if opts.range then
        local start = opts.range[1]
        local length = opts.range[2]
        if length and length > 0 then
            headers["Range"] = ("bytes=%d-%d"):format(start, start + length - 1)
        else
            headers["Range"] = ("bytes=%d-"):format(start)
        end
    end
    if opts.ifRange then
        headers["If-Range"] = tostring(opts.ifRange)
    end

    local request = {
        url = url,
        headers = headers,
        binary = true,
        method = "GET",
        redirect = opts.redirect ~= false,
        timeout = opts.timeout or DEFAULT_TIMEOUT,
    }

    -- 关键：CC:T 的 http.request 是**异步**的，返回 true 而不是句柄；
    -- 只有 http.get / http.post 会阻塞到 http_success 并返回 response handle。
    --
    -- 又因为 http.get 会丢弃所有 URL 不匹配的事件，多个协程并发调用会死锁，
    -- 所以整个请求必须包在全局锁里（见文件顶部说明）。
    acquire()
    local handle, err = http.get(request)
    release()

    if not handle then
        return nil, nil, nil, err or "request failed"
    end

    local code, message = handle.getResponseCode()
    local respHeaders = handle.getResponseHeaders and handle.getResponseHeaders() or {}
    local body = read_and_close(handle)
    if body == nil then
        return nil, code, respHeaders, "read failed"
    end
    return body, code, respHeaders, message
end

--- 读取字节窗口。返回 (data, meta, err)
--- meta = {code=, total=, start=, length=, partial=}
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
            -- 服务器忽略 Range，返回整个文件
            if not range then
                return body, { code = code, total = #body, start = 0, length = #body, partial = false }
            end
            local start = range[1]
            local want = range[2]
            if start == 0 and (not want or want >= #body) then
                return body, { code = code, total = #body, start = 0, length = #body, partial = false }
            end
            -- 只能自己截取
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

--- 探测资源大小与能力。返回 (info, err)
--- info = {size=, acceptRanges=bool, contentType=, code=}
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

--- 整文件读取（自动超过 CC 上限时走 cc_big_http）。
--- 返回 (data, err)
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
    if not big_http then
        return nil, ("文件 %s 超过 16MiB 且缺少 cc_big_http.lua"):format(tostring(info.size))
    end
    local handle, err = big_http.get(url, opts.headers, true)
    if not handle then
        return nil, err or "cc_big_http 失败"
    end
    local data = handle.readAll()
    handle.close()
    return data
end

return M
