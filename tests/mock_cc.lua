--[[- tests/mock_cc.lua —— 在标准 Lua 里模拟 CC 的运行环境

用来在没有 Minecraft 的情况下跑客户端模块的单测：
    lua tests/run_lua_tests.lua

模拟内容
--------
* http.request / http.get  -> 指向本地文件或内存中的资源，支持 Range 语义
* fs / term / peripheral / sleep / os.startTimer / parallel
* textutils.serializeJSON / unserializeJSON
* cc.audio.dfpwm 的 make_decoder（真实实现，从 CC:T ROM 复制算法）
* bit32（Lua 5.2 自带，5.1 需要兼容层）
]]

local M = {}

-- ---------------------------------------------------------------------
-- bit32 兼容（Lua 5.2+ 自带；5.1 用纯 Lua 实现）
-- ---------------------------------------------------------------------
if not bit32 then
    bit32 = {}
    function bit32.band(a, b)
        local r, bit = 0, 1
        for _ = 1, 32 do
            if a % 2 == 1 and b % 2 == 1 then r = r + bit end
            a, b, bit = math.floor(a / 2), math.floor(b / 2), bit * 2
        end
        return r
    end
    function bit32.rshift(a, n) return math.floor(a / 2 ^ n) end
    function bit32.lshift(a, n) return (a * 2 ^ n) % 4294967296 end
    function bit32.arshift(a, n)
        if a >= 2147483648 then a = a - 4294967296 end
        return math.floor(a / 2 ^ n)
    end
    function bit32.bor(a, b)
        local r, bit = 0, 1
        for _ = 1, 32 do
            local aa, bb = a % 2, b % 2
            if aa == 1 or bb == 1 then r = r + bit end
            a, b, bit = math.floor(a / 2), math.floor(b / 2), bit * 2
        end
        return r
    end
end

-- ---------------------------------------------------------------------
-- textutils
-- ---------------------------------------------------------------------
local function json_encode(v, out)
    local t = type(v)
    if t == "nil" then
        out[#out + 1] = "null"
    elseif t == "boolean" then
        out[#out + 1] = tostring(v)
    elseif t == "number" then
        out[#out + 1] = tostring(v)
    elseif t == "string" then
        out[#out + 1] = '"' .. v:gsub('[%c"\\]', function(c)
            local map = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t' }
            return map[c] or string.format("\\u%04x", c:byte())
        end) .. '"'
    elseif t == "table" then
        local is_array = #v > 0
        if is_array then
            out[#out + 1] = "["
            for i = 1, #v do
                if i > 1 then out[#out + 1] = "," end
                json_encode(v[i], out)
            end
            out[#out + 1] = "]"
        else
            out[#out + 1] = "{"
            local first = true
            for k, val in pairs(v) do
                if not first then out[#out + 1] = "," end
                first = false
                json_encode(tostring(k), out)
                out[#out + 1] = ":"
                json_encode(val, out)
            end
            out[#out + 1] = "}"
        end
    end
end

local function json_decode(str)
    local pos = 1

    local function skip()
        while pos <= #str and str:sub(pos, pos):match("%s") do pos = pos + 1 end
    end

    local parse_value

    local function parse_string()
        pos = pos + 1
        local buf = {}
        while pos <= #str do
            local c = str:sub(pos, pos)
            if c == '"' then
                pos = pos + 1
                return table.concat(buf)
            elseif c == "\\" then
                local n = str:sub(pos + 1, pos + 1)
                local map = { n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
                if map[n] then
                    buf[#buf + 1] = map[n]
                    pos = pos + 2
                elseif n == "u" then
                    local hex = str:sub(pos + 2, pos + 5)
                    buf[#buf + 1] = string.char(tonumber(hex, 16) % 256)
                    pos = pos + 6
                else
                    pos = pos + 2
                end
            else
                buf[#buf + 1] = c
                pos = pos + 1
            end
        end
        error("unterminated string")
    end

    local function parse_number()
        local s = str:match("^-?%d+%.?%d*[eE]?[-+]?%d*", pos)
        pos = pos + #s
        return tonumber(s)
    end

    function parse_value()
        skip()
        local c = str:sub(pos, pos)
        if c == "{" then
            pos = pos + 1
            local obj = {}
            skip()
            if str:sub(pos, pos) == "}" then pos = pos + 1 return obj end
            while true do
                skip()
                local k = parse_string()
                skip()
                pos = pos + 1 -- :
                obj[k] = parse_value()
                skip()
                local sep = str:sub(pos, pos)
                pos = pos + 1
                if sep == "}" then break end
            end
            return obj
        elseif c == "[" then
            pos = pos + 1
            local arr = {}
            skip()
            if str:sub(pos, pos) == "]" then pos = pos + 1 return arr end
            while true do
                arr[#arr + 1] = parse_value()
                skip()
                local sep = str:sub(pos, pos)
                pos = pos + 1
                if sep == "]" then break end
            end
            return arr
        elseif c == '"' then
            return parse_string()
        elseif str:sub(pos, pos + 3) == "true" then
            pos = pos + 4
            return true
        elseif str:sub(pos, pos + 4) == "false" then
            pos = pos + 5
            return false
        elseif str:sub(pos, pos + 3) == "null" then
            pos = pos + 4
            return nil
        else
            return parse_number()
        end
    end

    local ok, res = pcall(parse_value)
    if not ok then return nil end
    return res
end

textutils = {
    serializeJSON = function(v)
        local out = {}
        json_encode(v, out)
        return table.concat(out)
    end,
    unserializeJSON = function(s) return json_decode(s) end,
    serialize = function(v)
        if type(v) ~= "table" then return tostring(v) end
        local parts = {}
        for k, val in pairs(v) do
            parts[#parts + 1] = tostring(k) .. "=" .. textutils.serialize(val)
        end
        return "{" .. table.concat(parts, ",") .. "}"
    end,
    unserialize = function(s) return nil end,
}

-- ---------------------------------------------------------------------
-- 资源表：url -> { body = 字符串, size = n }
-- ---------------------------------------------------------------------
M.resources = {}
M.prefixes = {}
M.request_log = {}

function M.add_resource(url, body)
    M.resources[url] = { body = body, size = #body }
end

--- 前缀匹配的资源（用于带随机参数的 URL）
function M.add_prefix(prefix, body)
    M.prefixes[prefix] = { body = body, size = #body }
end

function M.reset()
    M.resources = {}
    M.prefixes = {}
    M.request_log = {}
    -- 清掉可能残留的在飞状态与锁（上一个测试用例中途 yield 掉的情况）
    M.inflight = nil
    M.pending_success = nil
    M.pending_failure = nil
    _G["__ccvp_http_lock"] = false
end

local function parse_range(header, total)
    if not header then return nil end
    local s, e = header:match("^bytes=(%d*)%-(%d*)$")
    if not s then return nil end
    if s == "" then
        local suffix = tonumber(e)
        if not suffix or suffix <= 0 then return nil end
        return math.max(0, total - suffix), total - 1
    end
    local start = tonumber(s)
    if start >= total then return false end
    local finish = (e ~= "" and tonumber(e)) or (total - 1)
    if finish < start then return false end
    return start, math.min(finish, total - 1)
end

local function make_handle(body, code, headers)
    local pos = 1
    local closed = false
    local h = {}
    function h.readAll()
        if closed then return nil end
        local rest = body:sub(pos)
        pos = #body + 1
        return rest
    end
    function h.read(n)
        if closed then return nil end
        if pos > #body then return nil end
        local chunk = body:sub(pos, pos + (n or 1) - 1)
        pos = pos + #chunk
        return chunk
    end
    function h.close() closed = true end
    function h.getResponseCode() return code, code == 206 and "Partial Content" or "OK" end
    function h.getResponseHeaders() return headers end
    return h
end

http = {}

-- CC:T 的 http.request 是异步的：立即返回 true，结果通过
-- http_success / http_failure 事件给出。这里如实模拟，防止再出现
-- 「把 true 当 handle 用」的 bug。
function http.request(req_or_url, maybe_body, maybe_headers, maybe_binary)
    local ok, res = pcall(do_request, req_or_url, maybe_body, maybe_headers, maybe_binary)
    if not ok then
        M.pending_failure = res
        return false, tostring(res)
    end
    M.pending_success = res
    return true
end

--- 同步取回上一次 http.request 的结果（供 mock 内部与测试用）
function http._drain()
    if M.pending_failure then
        local e = M.pending_failure
        M.pending_failure = nil
        return nil, e
    end
    local h = M.pending_success
    M.pending_success = nil
    return h
end

-- 模拟 CC 的 http.get：它内部会 while pullEvent() 直到匹配自己的 URL，
-- 期间**丢弃所有其它事件**。多个协程并发调用会互相吃掉事件从而死锁。
--
-- 这里用 M.inflight 记录当前在飞的 URL：如果已有别的 URL 在飞，
-- 说明调用方没有串行化，直接报错（让 bug 在测试里暴露，而不是挂死）。
function http.get(url, headers, binary)
    local req
    if type(url) == "table" then
        req = url
    else
        req = { url = url, headers = headers, binary = binary }
    end

    local myUrl = req.url
    if M.inflight and M.inflight ~= myUrl then
        error(("http.get 并发冲突：%q 在飞时又请求 %q（CC 会丢弃对方事件导致死锁）")
            :format(M.inflight, myUrl), 2)
    end
    M.inflight = myUrl
    -- 模拟网络等待：真实 CC 在这里 os.pullEvent()，会切换协程。
    -- 加 yield 让「并发调用」在测试里真的能重叠，否则串行化 bug 测不出来。
    local co, is_main = coroutine.running()
    if co and not is_main then coroutine.yield() end
    local ok, res = pcall(do_request, req)
    M.inflight = nil
    if not ok then
        return nil, tostring(res)
    end
    return res
end

function http.post(url, body, headers)
    local req
    if type(url) == "table" then
        req = url
    else
        req = { url = url, body = body, headers = headers, method = "POST" }
    end

    local myUrl = req.url
    if M.inflight and M.inflight ~= myUrl then
        error(("http.post 并发冲突：%q 在飞时又请求 %q"):format(M.inflight, myUrl), 2)
    end
    M.inflight = myUrl
    local ok, res = pcall(do_request, req)
    M.inflight = nil
    if not ok then
        return nil, tostring(res)
    end
    return res
end

--- 真正构造响应（原来的 request 逻辑）
function do_request(req_or_url, maybe_body, maybe_headers, maybe_binary)
    local url, headers
    if type(req_or_url) == "table" then
        url = req_or_url.url
        headers = req_or_url.headers or {}
    else
        url = req_or_url
        headers = maybe_headers or {}
    end

    table.insert(M.request_log, { url = url, range = headers["Range"] })

    local res = M.resources[url]
    if not res then
        -- 前缀匹配（带随机 query 的 URL）
        for prefix, body in pairs(M.prefixes) do
            if type(url) == "string" and url:sub(1, #prefix) == prefix then
                res = body
                break
            end
        end
    end
    if not res then
        return nil, "404"
    end

    local total = res.size
    local h = {}
    for k, v in pairs(headers) do h[k:lower()] = v end
    local range = h["range"]

    if not range then
        return make_handle(res.body, 200, {
            ["Content-Length"] = tostring(total),
            ["Accept-Ranges"] = "bytes",
            ["Content-Type"] = "application/octet-stream",
        })
    end

    local span_start, span_end = parse_range(range, total)
    if span_start == false then
        return make_handle("", 416, { ["Content-Range"] = "bytes */" .. total })
    end
    if span_start == nil then
        return make_handle(res.body, 200, { ["Content-Length"] = tostring(total) })
    end

    local s, e = span_start, span_end
    local chunk = res.body:sub(s + 1, e + 1)
    return make_handle(chunk, 206, {
        ["Content-Length"] = tostring(#chunk),
        ["Content-Range"] = ("bytes %d-%d/%d"):format(s, e, total),
        ["Accept-Ranges"] = "bytes",
    })
end

-- ---------------------------------------------------------------------
-- fs / shell / term / peripheral（只做最小可用模拟）
-- ---------------------------------------------------------------------
M.fs_files = {}

fs = {
    exists = function(p) return M.fs_files[p] ~= nil end,
    isDir = function() return false end,
    getDir = function() return "test" end,
    open = function(p, mode)
        if mode == "r" then
            local body = M.fs_files[p]
            if not body then return nil end
            local pos = 1
            return {
                readAll = function()
                    local rest = body:sub(pos)
                    pos = #body + 1
                    return rest
                end,
                readLine = function() return nil end,
                close = function() end,
            }
        end
        local buf = {}
        return {
            write = function(s) buf[#buf + 1] = s end,
            writeLine = function(s) buf[#buf + 1] = s .. "\n" end,
            close = function() M.fs_files[p] = table.concat(buf) end,
        }
    end,
}

shell = {
    getRunningProgram = function() return "test/play.lua" end,
    run = function() return false end,
    openTab = function() return 2 end,
}

term = {
    clear = function() end,
    setCursorPos = function() end,
    write = function() end,
    getSize = function() return 51, 19 end,
    setTextColour = function() end,
    setBackgroundColour = function() end,
}

-- CC 的 colors 表（只放 installer 用到的）
colors = {
    white = 1, orange = 2, magenta = 4, lightBlue = 8, yellow = 16,
    lime = 32, pink = 64, gray = 128, lightGray = 256, cyan = 512,
    purple = 1024, blue = 2048, brown = 4096, green = 8192, red = 16384,
    black = 32768,
}

peripheral = {
    getNames = function() return {} end,
    getType = function() return nil end,
    wrap = function() return nil end,
    find = function() return nil end,
}

multishell = {
    getCurrent = function() return 1 end,
    setFocus = function() end,
}

-- ---------------------------------------------------------------------
-- 其它 CC API
-- ---------------------------------------------------------------------
local sleep_queue = {}

--- 让出执行权。Lua 5.2 的 yield 不能跨 pcall，所以直接调；
--- 主线程（非协程）调用会报错，用 coroutine.running 判断。
local function yield_now()
    local co, is_main = coroutine.running()
    if co and not is_main then
        coroutine.yield()
    end
end
M.yield_now = yield_now

function sleep(sec)
    table.insert(sleep_queue, sec)
    yield_now()
end
M.sleeps = sleep_queue

-- 每个协程各自记录最后启动的定时器，避免协程之间互相干扰
local timers = {}
local timer_seq = 0

function os.startTimer(sec)
    timer_seq = timer_seq + 1
    local co = coroutine.running()
    timers[co or "main"] = timer_seq
    return timer_seq
end

function os.cancelTimer()
    return true
end

--- pullEvent：把「本协程最后启动的定时器」当作已到期事件返回。
--- 真实 CC 会阻塞到事件发生；这里让它立即返回，测试才能推进。
function os.pullEvent(name)
    yield_now()
    local co = coroutine.running()
    local last = timers[co or "main"]
    if name then
        return name, last
    end
    return "timer", last
end

function os.pullEventRaw(name)
    return os.pullEvent(name)
end

function os.queueEvent()
    return nil
end

function os.epoch()
    return 1700000000000
end

parallel = {}
function parallel.waitForAny(...)
    -- 顺序执行每个协程一次，避免无限循环
    local fns = { ... }
    for _, fn in ipairs(fns) do
        local co = coroutine.create(fn)
        local ok, err = coroutine.resume(co)
        if not ok then
            error(err, 0)
        end
    end
end

function parallel.waitForAll(...)
    parallel.waitForAny(...)
end

-- ---------------------------------------------------------------------
-- cc.audio.dfpwm（照抄 CC:T ROM 实现，保证解码行为一致）
-- ---------------------------------------------------------------------
package.preload["cc.audio.dfpwm"] = function()
    local char, byte, floor, band, rshift = string.char, string.byte, math.floor, bit32.band, bit32.arshift
    local PREC = 10
    local PREC_POW = 2 ^ PREC
    local PREC_POW_HALF = 2 ^ (PREC - 1)
    local STRENGTH_MIN = 2 ^ (PREC - 8 + 1)

    local function make_predictor()
        local charge, strength, previous_bit = 0, 0, false
        return function(current_bit)
            local target = current_bit and 127 or -128
            local next_charge = charge + floor((strength * (target - charge) + PREC_POW_HALF) / PREC_POW)
            if next_charge == charge and next_charge ~= target then
                next_charge = next_charge + (current_bit and 1 or -1)
            end
            local z = current_bit == previous_bit and PREC_POW - 1 or 0
            local next_strength = strength
            if next_strength ~= z then next_strength = next_strength + (current_bit == previous_bit and 1 or -1) end
            if next_strength < STRENGTH_MIN then next_strength = STRENGTH_MIN end
            charge, strength, previous_bit = next_charge, next_strength, current_bit
            return charge
        end
    end

    local function make_decoder()
        local predictor = make_predictor()
        local low_pass_charge = 0
        local previous_charge, previous_bit = 0, false
        return function(input)
            local output, n = {}, 0
            for i = 1, #input do
                local b = byte(input, i)
                for _ = 1, 8 do
                    local bit = band(b, 1) ~= 0
                    local charge = predictor(bit)
                    local antijerk = charge
                    if bit ~= previous_bit then
                        antijerk = floor((charge + previous_charge + 1) / 2)
                    end
                    previous_charge, previous_bit = charge, bit
                    low_pass_charge = low_pass_charge + floor(((antijerk - low_pass_charge) * 140 + 0x80) / 256)
                    n = n + 1
                    output[n] = low_pass_charge
                    b = rshift(b, 1)
                end
            end
            return output
        end
    end

    return { make_decoder = make_decoder, decode = function(s) return make_decoder()(s) end }
end

return M
