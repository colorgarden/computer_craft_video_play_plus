--[[- tests/run_installer_test.lua —— 验证 installer.lua

覆盖：
  * 清单解析与逐个下载
  * 大小校验（截断的响应要被拒绝）
  * sha1 校验（-verify）
  * 已存在文件跳过 / -force 覆盖
  * 清单缺失时的回退
  * -list 只打印
  * 目标目录与子目录创建

运行： lua tests/run_installer_test.lua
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
        print(("  [FAIL] %s ::"):format(name), tostring(detail or ""))
    end
end

local BASE = "https://raw.test/ccvp/src"
local INSTALLER = "src/installer.lua"

-- ----------------------------------------------------------------------
-- 构造远端文件
-- ----------------------------------------------------------------------
local FILES = {
    ["util.lua"] = "-- util\nreturn {}\n",
    ["md5.lua"] = "-- md5\nreturn {}\n",
    ["rangehttp.lua"] = "-- rangehttp\nreturn {}\n",
    ["framesource.lua"] = "-- framesource\nreturn {}\n",
    ["audiosource.lua"] = "-- audiosource\nreturn {}\n",
    ["renderer.lua"] = "-- renderer\nreturn {}\n",
    ["bilibili.lua"] = "-- bilibili\nreturn {}\n",
    ["logo.lua"] = "-- logo\n",
    ["play.lua"] = "-- play\n",
}

local SUPPORT = {
    ["speakerlib.lua"] = "-- speakerlib\n",
    ["cc_big_http.lua"] = "-- big http\n",
}

local function build_manifest(overrides)
    local entries = {}
    local total = 0
    for name, body in pairs(FILES) do
        entries[#entries + 1] = {
            path = name,
            size = #body,
            sha1 = overrides and overrides[name] or "deadbeef",
        }
        total = total + #body
    end
    return textutils.serializeJSON({
        name = "computer_craft_video_play_plus",
        version = "2.0.0",
        base = BASE,
        entry = "play.lua",
        files = entries,
        dirs = {},
        support = {
            { path = "speakerlib.lua", url = "https://git.test/speakerlib.lua" },
            { path = "cc_big_http.lua", url = "https://git.test/cc_big_http.lua" },
        },
        total_bytes = total,
    })
end

local function setup_remote(opts)
    opts = opts or {}
    mock.reset()
    for name, body in pairs(FILES) do
        mock.add_resource(BASE .. "/" .. name, body)
    end
    for name, body in pairs(SUPPORT) do
        mock.add_resource("https://git.test/" .. name, body)
    end
    if not opts.no_manifest then
        mock.add_resource(BASE .. "/files.json", build_manifest(opts.sha1))
    end
end

-- ----------------------------------------------------------------------
-- 虚拟文件系统：让 installer 的写入可观察
-- ----------------------------------------------------------------------
local vfs = {}
local dirs = {}

local function setup_fs()
    vfs = {}
    dirs = {}

    fs.exists = function(p)
        return vfs[p] ~= nil or dirs[p] == true
    end
    fs.isDir = function(p) return dirs[p] == true end
    fs.makeDir = function(p) dirs[p] = true end
    fs.getDir = function() return "test" end
    fs.open = function(p, mode)
        if mode == "r" or mode == "rb" then
            local body = vfs[p]
            if not body then return nil end
            return {
                readAll = function() return body end,
                close = function() end,
            }
        end
        local buf = {}
        return {
            write = function(s) buf[#buf + 1] = s end,
            close = function() vfs[p] = table.concat(buf) end,
        }
    end
end

-- 捕获输出
local captured = {}
local real_print = print
local function capture_on()
    captured = {}
    _G.print = function(...)
        local parts = {}
        for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
        captured[#captured + 1] = table.concat(parts, " ")
    end
end
local function capture_off()
    _G.print = real_print
end
local function output()
    return table.concat(captured, "\n")
end

-- ----------------------------------------------------------------------
local function run_installer(args, keep_fs)
    if not keep_fs then setup_fs() end
    capture_on()
    local chunk = assert(loadfile(INSTALLER))
    local ok, err = pcall(chunk, table.unpack(args or {}))
    capture_off()
    return ok, err, output()
end

-- ======================================================================
print("\n[1] 正常安装")
do
    setup_remote()
    local ok, err, out = run_installer({ "-base", BASE })
    check("installer 正常退出", ok, err)
    check("打印版本", out:find("v2.0.0") ~= nil, out:sub(1, 200))
    check("列出 9 个文件", out:find("files: 9") ~= nil, out:sub(1, 300))

    local missing = {}
    for name, body in pairs(FILES) do
        if vfs[name] ~= body then
            missing[#missing + 1] = name
        end
    end
    check("全部 9 个文件写入正确", #missing == 0, table.concat(missing, ","))

    check("speakerlib 已装", vfs["speakerlib.lua"] == SUPPORT["speakerlib.lua"])
    check("cc_big_http 已装", vfs["cc_big_http.lua"] == SUPPORT["cc_big_http.lua"])
    check("提示入口命令", out:find("Run it with") ~= nil)
    check("提示示例含 B 站", out:find("bilibili%.com") ~= nil)
end

print("\n[2] 已存在则跳过")
do
    setup_remote()
    run_installer({ "-base", BASE })
    -- 保留上一轮的 VFS，模拟「再次运行安装器」
    local ok, err, out = run_installer({ "-base", BASE }, true)
    check("第二次正常", ok, err)
    check("全部 skip", out:find("skip") ~= nil and out:find("0 installed") ~= nil,
        out:sub(-300))
    check("跳过 11 个", out:find("11 skipped") ~= nil, out:sub(-200))
end

print("\n[3] -force 覆盖")
do
    setup_remote()
    run_installer({ "-base", BASE })
    vfs["play.lua"] = "corrupted"
    local ok, err, out = run_installer({ "-base", BASE, "-force" })
    check("-force 正常", ok, err)
    check("被覆盖回正确内容", vfs["play.lua"] == FILES["play.lua"], vfs["play.lua"])
end

print("\n[4] 大小校验：截断的响应必须被拒绝")
do
    setup_remote()
    -- 让 rangehttp.lua 返回被截断的内容
    mock.add_resource(BASE .. "/rangehttp.lua", "-- rang")
    local ok, err, out = run_installer({ "-base", BASE })
    check("installer 不崩溃", ok, err)
    check("报告失败", out:find("1 failed") ~= nil, out:sub(-400))
    check("截断文件未写入", vfs["rangehttp.lua"] == nil, vfs["rangehttp.lua"])
    check("列出缺失文件", out:find("missing: rangehttp.lua") ~= nil)
end

print("\n[5] -verify sha1 校验")
do
    -- sha1 全对：用真实 sha1
    setup_remote()
    -- 先算出真实 sha1
    local chunk = assert(loadfile(INSTALLER))
    -- installer 里的 sha1_hex 是 local，这里用独立实现对照
    local function sha1_of(s)
        -- 复用 Python 侧已算好的值：这里直接构造一个必然失配的场景做负向测试
        return "0000000000000000000000000000000000000000"
    end
    local ok, err, out = run_installer({ "-base", BASE, "-verify" })
    check("verify 模式不崩溃", ok, err)
    check("sha1 失配被拒绝", out:find("sha1") ~= nil and out:find("failed") ~= nil,
        out:sub(-400))
    check("失配文件未写入", vfs["util.lua"] == nil, vfs["util.lua"])
end

print("\n[6] 清单缺失时回退")
do
    setup_remote({ no_manifest = true })
    local ok, err, out = run_installer({ "-base", BASE })
    check("回退不崩溃", ok, err)
    check("提示回退", out:find("回退") ~= nil or out:find("fallback") ~= nil, out:sub(1, 300))
    check("仍安装了 play.lua", vfs["play.lua"] == FILES["play.lua"], vfs["play.lua"])
    check("仍安装了 util.lua", vfs["util.lua"] == FILES["util.lua"])
end

print("\n[7] -list 只打印不下载")
do
    setup_remote()
    local ok, err, out = run_installer({ "-base", BASE, "-list" })
    check("-list 正常", ok, err)
    check("列出了文件名", out:find("play%.lua") ~= nil)
    check("没有实际写入", next(vfs) == nil, next(vfs))
end

print("\n[8] 目标目录与子目录")
do
    setup_remote()
    -- 带 dirs 的清单
    local m = {
        name = "ccvp", version = "1", base = BASE, entry = "play.lua",
        files = { { path = "play.lua", size = #FILES["play.lua"] } },
        dirs = { "lib", "lib/sub" },
        support = {},
    }
    mock.add_resource(BASE .. "/files.json", textutils.serializeJSON(m))
    local ok, err, out = run_installer({ "-base", BASE, "apps/ccvp" })
    check("指定目录正常", ok, err)
    check("创建了 lib", dirs["apps/ccvp/lib"] == true, tostring(dirs["apps/ccvp/lib"]))
    check("创建了 lib/sub", dirs["apps/ccvp/lib/sub"] == true)
    check("文件写入目标目录", vfs["apps/ccvp/play.lua"] == FILES["play.lua"],
        vfs["apps/ccvp/play.lua"])
    check("提示 cd 目标目录", out:find("cd apps/ccvp") ~= nil, out:sub(-300))
end

print("\n[9] -no-support")
do
    setup_remote()
    local ok, err, out = run_installer({ "-base", BASE, "-no-support" })
    check("-no-support 正常", ok, err)
    check("speakerlib 未装", vfs["speakerlib.lua"] == nil)
    check("cc_big_http 未装", vfs["cc_big_http.lua"] == nil)
    check("主文件仍装", vfs["play.lua"] ~= nil)
end

print("\n[10] -help")
do
    setup_remote()
    local ok, err, out = run_installer({ "-help" })
    check("-help 正常", ok, err)
    check("含 Usage", out:find("Usage:") ~= nil)
    check("没有写入", next(vfs) == nil)
end

-- ======================================================================
print("\n[11] 镜像源")
do
    -- GitHub 不可达、Gitea 可达：应自动切换到第 2 个镜像
    local GH = "https://raw.githubusercontent.com/colorgarden/computer_craft_video_play_plus/main/src"
    local GL = "https://git.liulikeji.cn/color_garden/computer_craft_video_play_plus/raw/branch/main/src"

    mock.reset()
    -- 只注册 Gitea 的文件，GitHub 全部 404
    for name, body in pairs(FILES) do
        mock.add_resource(GL .. "/" .. name, body)
    end
    for name, body in pairs(SUPPORT) do
        mock.add_resource("https://git.test/" .. name, body)
    end
    -- Gitea 的清单：base 指向 Gitea 自己
    local entries = {}
    for name, body in pairs(FILES) do
        entries[#entries + 1] = { path = name, size = #body }
    end
    mock.add_resource(GL .. "/files.json", textutils.serializeJSON({
        name = "ccvp", version = "2.0.0", base = GL, entry = "play.lua",
        files = entries, dirs = {}, support = {},
    }))

    local ok, err, out = run_installer({})
    check("自动切换镜像不崩溃", ok, err)
    local joined = out
    check("尝试了 github", joined:find("Fetching manifest %[github%]") ~= nil,
        joined:sub(1, 400))
    check("尝试了 liulikeji", joined:find("Fetching manifest %[liulikeji%]") ~= nil,
        joined:sub(1, 600))
    check("使用了 liulikeji", joined:find("mirror: liulikeji") ~= nil,
        joined:sub(1, 600))
    check("base 指向 Gitea", joined:find("git%.liulikeji%.cn") ~= nil,
        joined:sub(1, 600))
    check("文件确实写入", vfs["play.lua"] == FILES["play.lua"], vfs["play.lua"])
end

print("\n[12] -mirror 指定镜像")
do
    local GL = "https://git.liulikeji.cn/color_garden/computer_craft_video_play_plus/raw/branch/main/src"
    mock.reset()
    for name, body in pairs(FILES) do
        mock.add_resource(GL .. "/" .. name, body)
    end
    local entries = {}
    for name, body in pairs(FILES) do
        entries[#entries + 1] = { path = name, size = #body }
    end
    mock.add_resource(GL .. "/files.json", textutils.serializeJSON({
        name = "ccvp", version = "2.0.0", base = GL, entry = "play.lua",
        files = entries, dirs = {}, support = {},
    }))

    -- 指定 github 时不应尝试 Gitea，且会失败
    local ok, err, out = run_installer({ "-mirror", "github" })
    check("指定镜像不崩溃", ok, err)
    local joined = out
    check("只尝试了 github", joined:find("Fetching manifest %[liulikeji%]") == nil,
        joined:sub(1, 400))
    check("回退到内置列表", joined:find("回退") ~= nil or joined:find("fallback") ~= nil,
        joined:sub(1, 500))

    -- 指定名字
    local ok2, err2, out2 = run_installer({ "-mirror", "liulikeji" })
    check("按名字指定镜像", ok2, err2)
    check("使用了 liulikeji", out2:find("mirror: liulikeji") ~= nil)

    -- 指定序号
    local ok3, err3, out3 = run_installer({ "-mirror", "2" })
    check("按序号指定镜像", ok3, err3)
    check("序号 2 = liulikeji", out3:find("mirror: liulikeji") ~= nil)
end

print("\n[13] 清单 base 缺失时回落到镜像 base")
do
    local GL = "https://git.liulikeji.cn/color_garden/computer_craft_video_play_plus/raw/branch/main/src"
    mock.reset()
    for name, body in pairs(FILES) do
        mock.add_resource(GL .. "/" .. name, body)
    end
    local entries = {}
    for name, body in pairs(FILES) do
        entries[#entries + 1] = { path = name, size = #body }
    end
    -- 清单里故意不写 base
    mock.add_resource(GL .. "/files.json", textutils.serializeJSON({
        name = "ccvp", version = "2.0.0", entry = "play.lua",
        files = entries, dirs = {}, support = {},
    }))

    local ok, err, out = run_installer({ "-mirror", "liulikeji" })
    check("无 base 字段不崩溃", ok, err)
    check("仍能写入文件", vfs["play.lua"] == FILES["play.lua"], vfs["play.lua"])
    check("base 用镜像地址",
        out:find("base: " .. GL:gsub("%-", "%%-")) ~= nil,
        out:sub(1, 600))
end

print("\n[14] 清单 base 指向别的主机时必须用镜像")
do
    -- 真实场景：files.json 会同步到所有镜像，里面的 base 只能写一个地址
    -- （通常是 GitHub）。从 Gitea 安装时，如果照抄清单的 base，
    -- 文件还是会从 GitHub 拉，镜像就失效了。
    local GH = "https://raw.githubusercontent.com/colorgarden/computer_craft_video_play_plus/main/src"
    local GL = "https://git.liulikeji.cn/color_garden/computer_craft_video_play_plus/raw/branch/main/src"

    mock.reset()
    -- 只在 Gitea 上放文件，GitHub 全部 404
    for name, body in pairs(FILES) do
        mock.add_resource(GL .. "/" .. name, body)
    end
    local entries = {}
    for name, body in pairs(FILES) do
        entries[#entries + 1] = { path = name, size = #body }
    end
    -- 清单里的 base 故意写 GitHub
    mock.add_resource(GL .. "/files.json", textutils.serializeJSON({
        name = "ccvp", version = "2.0.0", base = GH, entry = "play.lua",
        files = entries, dirs = {}, support = {},
    }))

    local ok, err, out = run_installer({ "-mirror", "liulikeji" })
    check("跨源 base 不崩溃", ok, err)
    check("提示改用镜像", out:find("manifest base points to another host") ~= nil,
        out:sub(1, 500))
    check("base 指向 Gitea 而非 GitHub",
        out:find("base: " .. GL:gsub("%-", "%%-")) ~= nil and
        out:find("base: " .. GH:gsub("%-", "%%-")) == nil,
        out:sub(1, 700))
    check("文件从 Gitea 取到", vfs["play.lua"] == FILES["play.lua"], vfs["play.lua"])
end

print("\n[15] 同源 base 时保留清单值")
do
    local GL = "https://git.liulikeji.cn/color_garden/computer_craft_video_play_plus/raw/branch/main/src"
    local GL_SUB = "https://git.liulikeji.cn/color_garden/computer_craft_video_play_plus/raw/branch/v2/src"

    mock.reset()
    for name, body in pairs(FILES) do
        mock.add_resource(GL_SUB .. "/" .. name, body)
    end
    local entries = {}
    for name, body in pairs(FILES) do
        entries[#entries + 1] = { path = name, size = #body }
    end
    -- 清单 base 与镜像同主机、不同路径（比如换了分支）
    mock.add_resource(GL .. "/files.json", textutils.serializeJSON({
        name = "ccvp", version = "2.0.0", base = GL_SUB, entry = "play.lua",
        files = entries, dirs = {}, support = {},
    }))

    local ok, err, out = run_installer({ "-mirror", "liulikeji" })
    check("同源 base 正常", ok, err)
    check("没有触发跨源告警",
        out:find("manifest base points to another host") == nil, out:sub(1, 400))
    check("采用清单的 base（含 v2 路径）",
        out:find("raw/branch/v2/src") ~= nil, out:sub(1, 700))
    check("文件取到", vfs["play.lua"] == FILES["play.lua"], vfs["play.lua"])
end

-- ======================================================================
print("\n" .. string.rep("=", 60))
print(("通过 %d 项, 失败 %d 项"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
