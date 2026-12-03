--[[- installer.lua —— computer_craft_video_play_plus 在线安装器

思路
----
1. 维护一份**文件清单**（files.json，由 tools/gen_manifest.py 生成）：
   每个条目记录 `path` / `size` / `sha1`，以及要预先创建的目录。
2. 安装器先取清单，然后**逐个请求**每个文件，写到对应的路径下。
3. 每个文件下载后校验大小（CC 的 Lua 做 sha1 太慢，size 足以发现截断）；
   可选用 `-verify` 做 sha1 强校验。
4. 全部完成后打印入口命令。

用法
----
    installer                        安装到当前目录
    installer <目标目录>              安装到指定目录
    installer -base <url>            自定义清单所在目录
    installer -verify                额外做 sha1 校验
    installer -force                 覆盖已存在的文件
    installer -list                  只打印清单，不下载
    installer -help

    installer https://raw.githubusercontent.com/colorgarden/computer_craft_video_play_plus/main/src

清单格式（files.json）
---------------------
    {
      "name": "computer_craft_video_play_plus",
      "version": "2.0.0",
      "base": "https://.../src",
      "entry": "play.lua",
      "files": [ { "path": "play.lua", "size": 26289, "sha1": "abc..." }, ... ],
      "dirs": [],
      "support": [
        { "path": "speakerlib.lua", "url": "https://.../speakerlib.lua" },
        { "path": "cc_big_http.lua", "url": "https://.../cc_big_http.lua" }
      ],
      "total_bytes": 123456
    }
]]

local VERSION = "1.1.0"

-- ---------------------------------------------------------------------
-- 镜像源
-- ---------------------------------------------------------------------
-- 按顺序尝试，第一个成功的就用。可用 -mirror <n> 固定某一个，
-- 或 -base <url> 完全自定义。
--
-- 镜像判定标准：能取到 files.json 且条目数 > 0。取到清单后，
-- 用清单里的 base 字段作为**该镜像自己的**文件前缀，而不是回落到默认值，
-- 这样 Gitea 镜像的 raw 路径格式与 GitHub 不同也能正常工作。
local MIRRORS = {
    {
        name = "github",
        base = "https://raw.githubusercontent.com/colorgarden/computer_craft_video_play_plus/main/src",
    },
    {
        name = "liulikeji",
        -- Gitea 的 raw 路径是 /raw/branch/<branch>/<path>
        base = "https://git.liulikeji.cn/color_garden/computer_craft_video_play_plus/raw/branch/main/src",
    },
}

local MANIFEST_NAME = "files.json"

-- 清单取不到时的内置回退：保证离线/清单损坏也能装
local FALLBACK_FILES = {
    "util.lua", "md5.lua", "rangehttp.lua", "framesource.lua",
    "audiosource.lua", "renderer.lua", "bilibili.lua", "logo.lua", "play.lua",
}

-- 支持库（与上游一致，从花璃科技代码站拉）
local SUPPORT_LIBS = {
    {
        path = "speakerlib.lua",
        url = "https://git.liulikeji.cn/xingluo/cc_speakerlib/raw/branch/main/speakerlib.lua",
    },
    {
        path = "cc_big_http.lua",
        url = "https://git.liulikeji.cn/xingluo/cc_big_http/raw/branch/main/cc_big_http.lua",
    },
}

local HELP = [[
computer_craft_video_play_plus installer v]] .. VERSION .. [[

Usage: installer [target_dir] [options]

  target_dir      安装目标目录（默认：当前目录）
  或 <url>        直接给清单目录的 URL

Options:
  -mirror <n>     镜像序号或名字（1=github, 2=liulikeji），默认自动尝试
  -base <url>     清单目录（覆盖镜像列表）
  -verify         额外做 sha1 校验（较慢）
  -force          覆盖已存在的文件
  -list           只打印清单，不下载
  -no-support     不安装 speakerlib / cc_big_http
  -help           显示本帮助

Mirrors:
  1. github      raw.githubusercontent.com
  2. liulikeji   git.liulikeji.cn（国内加速）
]]

-- ---------------------------------------------------------------------
-- 参数
-- ---------------------------------------------------------------------
local opts = {
    target = nil,
    base = nil,            -- nil = 用镜像列表
    mirror = nil,          -- 指定镜像
    verify = false,
    force = false,
    list_only = false,
    skip_support = false,
}

do
    local argv = { ... }
    local i = 1
    while i <= #argv do
        local a = argv[i]
        local nxt = argv[i + 1]
        if a == "-help" or a == "--help" then
            print(HELP)
            return
        elseif a == "-base" and nxt then
            opts.base = nxt
            i = i + 1
        elseif a == "-mirror" and nxt then
            opts.mirror = nxt
            i = i + 1
        elseif a == "-verify" then
            opts.verify = true
        elseif a == "-force" then
            opts.force = true
        elseif a == "-list" then
            opts.list_only = true
        elseif a == "-no-support" then
            opts.skip_support = true
        elseif a:match("^https?://") then
            opts.base = a
        elseif a:sub(1, 1) ~= "-" and not opts.target then
            opts.target = a
        end
        i = i + 1
    end
end

if opts.base and opts.base:sub(-1) == "/" then
    opts.base = opts.base:sub(1, -2)
end

--- 根据 -mirror 生成待尝试的镜像列表
local function resolve_mirrors()
    if opts.base then
        return { { name = "custom", base = opts.base } }
    end
    if not opts.mirror then
        return MIRRORS
    end
    local want = tostring(opts.mirror):lower()
    for idx, m in ipairs(MIRRORS) do
        if want == tostring(idx) or want == m.name then
            return { m }
        end
    end
    -- 也接受完整 URL
    if opts.mirror:match("^https?://") then
        return { { name = "custom", base = opts.mirror } }
    end
    return MIRRORS
end

-- 目标目录：默认当前工作目录
local target = opts.target or "."
if target ~= "." and target:sub(-1) == "/" then
    target = target:sub(1, -2)
end
if target ~= "." and not fs.isDir(target) then
    fs.makeDir(target)
end

local function join(dir, name)
    if dir == "." then return name end
    return dir .. "/" .. name
end

-- ---------------------------------------------------------------------
-- 基础工具
-- ---------------------------------------------------------------------
-- 颜色常量：不依赖全局 colors（某些环境/单测里没有）
local C = {
    white = 1, orange = 2, cyan = 512, lime = 32, red = 16384,
}

local function say(msg, colour)
    if colour and term and term.setTextColour then
        pcall(term.setTextColour, colour)
        print(msg)
        pcall(term.setTextColour, C.white)
    else
        print(msg)
    end
end

local function human(n)
    if not n then return "?" end
    if n < 1024 then return n .. "B" end
    if n < 1024 * 1024 then return ("%.1fKiB"):format(n / 1024) end
    return ("%.2fMiB"):format(n / 1048576)
end

--- 带重试的 GET，返回 body 或 nil, err
local function fetch(url, timeout, retries)
    retries = retries or 3
    local last = "unknown"
    for attempt = 1, retries do
        local handle, err = http.get({
            url = url,
            binary = true,
            redirect = true,
            timeout = timeout or 20,
            headers = { ["Accept-Encoding"] = "identity" },
        })
        if handle then
            local code = handle.getResponseCode()
            local body = handle.readAll()
            handle.close()
            if code == 200 or code == 206 then
                return body
            end
            last = "HTTP " .. tostring(code)
        else
            last = tostring(err)
        end
        if attempt < retries then
            sleep(attempt * 0.4)
        end
    end
    return nil, last
end

local function parse_json(body)
    if type(body) ~= "string" or #body == 0 then return nil end
    local ok, data = pcall(textutils.unserializeJSON, body)
    if ok and type(data) == "table" then return data end
    return nil
end

local function sha1_hex(str)
    -- CC 的 Cobalt 提供 bit32；这里实现标准 SHA-1
    local band, bor, bxor = bit32.band, bit32.bor, bit32.bxor
    local bnot, lshift, rshift = bit32.bnot, bit32.lshift, bit32.rshift
    local rol = bit32.lrotate

    local msg = str
    local len = #msg
    local bits = len * 8
    local padlen = 64 - ((len + 9) % 64)
    if padlen == 64 then padlen = 0 end
    local lo = bits % 4294967296
    local hi = math.floor(bits / 4294967296)
    msg = msg .. "\128" .. string.rep("\0", padlen)
        .. string.char(band(rshift(hi, 24), 255), band(rshift(hi, 16), 255),
            band(rshift(hi, 8), 255), band(hi, 255),
            band(rshift(lo, 24), 255), band(rshift(lo, 16), 255),
            band(rshift(lo, 8), 255), band(lo, 255))

    local h0, h1, h2, h3, h4 =
        0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0

    local w = {}
    for chunk = 0, #msg / 64 - 1 do
        local base = chunk * 64
        for i = 0, 15 do
            local p = base + i * 4 + 1
            local b1, b2, b3, b4 = msg:byte(p, p + 3)
            w[i] = bor(lshift(b1, 24), lshift(b2, 16), lshift(b3, 8), b4)
        end
        for i = 16, 79 do
            w[i] = rol(bxor(w[i - 3], w[i - 8], w[i - 14], w[i - 16]), 1)
        end

        local a, b, c, d, e = h0, h1, h2, h3, h4
        for i = 0, 79 do
            local f, k
            if i < 20 then
                f = bor(band(b, c), band(bnot(b), d)); k = 0x5A827999
            elseif i < 40 then
                f = bxor(b, c, d); k = 0x6ED9EBA1
            elseif i < 60 then
                f = bor(band(b, c), band(b, d), band(c, d)); k = 0x8F1BBCDC
            else
                f = bxor(b, c, d); k = 0xCA62C1D6
            end
            local temp = (rol(a, 5) + f + e + k + w[i]) % 4294967296
            e = d; d = c; c = rol(b, 30); b = a; a = temp
        end

        h0 = (h0 + a) % 4294967296
        h1 = (h1 + b) % 4294967296
        h2 = (h2 + c) % 4294967296
        h3 = (h3 + d) % 4294967296
        h4 = (h4 + e) % 4294967296
    end

    return ("%08x%08x%08x%08x%08x"):format(h0, h1, h2, h3, h4)
end

-- ---------------------------------------------------------------------
-- 取清单（按镜像顺序尝试，第一个成功的就用）
-- ---------------------------------------------------------------------
-- 关键点：**文件必须从「取到清单的那个镜像」下载**，而不是清单里写的 base。
--
-- 原因：同一份 files.json 会同步到所有镜像，里面的 base 字段只能写一个地址
-- （通常是主源 GitHub）。如果无脑用清单的 base，走 Gitea 镜像时还是会去
-- GitHub 拉文件，镜像就白搭了。
--
-- 规则：
--   1. -base 显式指定时，清单 base 与 -base 一致才用清单的（用户说了算）
--   2. 否则一律用「当前正在用的镜像」的 base
--   3. 只有清单 base 与当前镜像同源时才采用清单值（保持向后兼容）
local manifest, manifest_base, used_mirror
local attempts = resolve_mirrors()

--- 判断两个 URL 是否同源（scheme + host）
local function same_origin(a, b)
    if type(a) ~= "string" or type(b) ~= "string" then return false end
    local function origin(u)
        local scheme, host = u:match("^(https?)://([^/]+)")
        return scheme and host and (scheme .. "://" .. host) or nil
    end
    local oa, ob = origin(a), origin(b)
    return oa ~= nil and oa == ob
end

for _, m in ipairs(attempts) do
    local url = m.base .. "/" .. MANIFEST_NAME
    print(("Fetching manifest [%s]: %s"):format(m.name, url))
    local body, err = fetch(url, 25, 2)
    local parsed = body and parse_json(body) or nil

    if parsed and type(parsed.files) == "table" and #parsed.files > 0 then
        manifest = parsed
        used_mirror = m.name

        local declared = parsed.base
        if type(declared) == "string" and declared:match("^https?://") then
            if same_origin(declared, m.base) then
                -- 清单 base 与当前镜像同源：用它（可能是镜像内的不同子路径）
                manifest_base = declared
            else
                -- 跨源：忽略清单的 base，改用当前镜像，否则镜像失效
                manifest_base = m.base
                print(("  note: manifest base points to another host, using mirror instead"))
            end
        else
            manifest_base = m.base
        end

        print(("  ok: %d files, mirror=%s"):format(#parsed.files, m.name))
        break
    end

    say(("  失败: %s"):format(tostring(err or "清单为空或格式错误")), C.orange)
end

if not manifest then
    say("所有镜像都取不到清单，回退到内置文件列表（不含 sha1 校验）", C.orange)
    local fallback_base = (attempts[1] and attempts[1].base) or ""
    manifest = {
        name = "computer_craft_video_play_plus",
        version = "unknown",
        base = fallback_base,
        entry = "play.lua",
        files = {},
        dirs = {},
        support = SUPPORT_LIBS,
    }
    for _, name in ipairs(FALLBACK_FILES) do
        manifest.files[#manifest.files + 1] = { path = name }
    end
    manifest_base = fallback_base
    used_mirror = "fallback"
end

local base = manifest_base
if base:sub(-1) == "/" then base = base:sub(1, -2) end

say(("Installing %s v%s"):format(tostring(manifest.name or "?"), tostring(manifest.version or "?")), C.cyan)
print(("  mirror: %s"):format(tostring(used_mirror)))
print(("  base: %s"):format(base))
print(("  files: %d (%s)"):format(#manifest.files, human(manifest.total_bytes or 0)))

-- ---------------------------------------------------------------------
-- -list：只打印
-- ---------------------------------------------------------------------
if opts.list_only then
    print("")
    for _, f in ipairs(manifest.files) do
        print(("  %-24s %8s  %s"):format(
            tostring(f.path),
            f.size and human(f.size) or "?",
            f.sha1 and f.sha1:sub(1, 12) or "-"))
    end
    if manifest.support then
        print("  -- support --")
        for _, s in ipairs(manifest.support) do
            print(("  %-24s (external)"):format(tostring(s.path)))
        end
    end
    return
end

-- ---------------------------------------------------------------------
-- 建目录
-- ---------------------------------------------------------------------
for _, d in ipairs(manifest.dirs or {}) do
    local p = join(target, d)
    if not fs.isDir(p) then
        fs.makeDir(p)
        print("  mkdir " .. p)
    end
end

-- ---------------------------------------------------------------------
-- 下载文件
-- ---------------------------------------------------------------------
local installed, skipped, failed = 0, 0, 0
local failed_list = {}

local function write_file(path, body)
    local fh = fs.open(path, "wb")
    if not fh then return false, "无法写入 " .. path end
    fh.write(body)
    fh.close()
    return true
end

local function install_one(entry, url, label)
    local dest = join(target, entry.path)

    if fs.exists(dest) and not opts.force then
        -- 已存在且大小一致就跳过
        local fh = fs.open(dest, "rb")
        local existing = fh and fh.readAll() or ""
        if fh then fh.close() end
        if not entry.size or #existing == entry.size then
            print(("  skip  %-24s (exists)"):format(entry.path))
            skipped = skipped + 1
            return true
        end
    end

    local body, err = fetch(url, 30, 3)
    if not body then
        say(("  FAIL  %-24s %s"):format(entry.path, tostring(err)), C.red)
        failed = failed + 1
        failed_list[#failed_list + 1] = entry.path
        return false
    end

    -- 大小校验（清单里给了 size 才校验）
    if entry.size and #body ~= entry.size then
        say(("  FAIL  %-24s size %d != %d"):format(entry.path, #body, entry.size), C.red)
        failed = failed + 1
        failed_list[#failed_list + 1] = entry.path
        return false
    end

    -- 可选 sha1 校验
    if opts.verify and entry.sha1 then
        local got = sha1_hex(body)
        if got ~= entry.sha1 then
            say(("  FAIL  %-24s sha1 %s != %s"):format(entry.path, got:sub(1, 12), entry.sha1:sub(1, 12)), C.red)
            failed = failed + 1
            failed_list[#failed_list + 1] = entry.path
            return false
        end
    end

    local ok, werr = write_file(dest, body)
    if not ok then
        say(("  FAIL  %-24s %s"):format(entry.path, tostring(werr)), C.red)
        failed = failed + 1
        failed_list[#failed_list + 1] = entry.path
        return false
    end

    print(("  ok    %-24s %s%s"):format(
        entry.path, human(#body), label or ""))
    installed = installed + 1
    return true
end

print("")
for _, entry in ipairs(manifest.files) do
    if type(entry) == "string" then entry = { path = entry } end
    local url = base .. "/" .. entry.path
    install_one(entry, url)
end

-- ---------------------------------------------------------------------
-- 支持库
-- ---------------------------------------------------------------------
if not opts.skip_support and manifest.support then
    print("")
    print("Support libraries:")
    for _, s in ipairs(manifest.support) do
        install_one({ path = s.path }, s.url, "  (support)")
    end
end

-- ---------------------------------------------------------------------
-- 收尾
-- ---------------------------------------------------------------------
print("")
if failed == 0 then
    say(("Done: %d installed, %d skipped"):format(installed, skipped), C.lime)
else
    say(("Done with errors: %d installed, %d skipped, %d failed")
        :format(installed, skipped, failed), C.orange)
    for _, name in ipairs(failed_list) do
        print("  missing: " .. name)
    end
end

local entry = manifest.entry or "play.lua"
local entry_path = join(target, entry)
if fs.exists(entry_path) then
    print("")
    print("Run it with:")
    if target == "." then
        print("  " .. entry)
    else
        print("  cd " .. target)
        print("  " .. entry)
    end
    print("")
    print("Example:")
    print("  " .. entry .. " https://www.bilibili.com/video/BV1xx411c7mD -debug")
    print("  " .. entry .. " https://your.server/demo/ -audio range")
end
