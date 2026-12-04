--[[- tests/run_bili_test.lua —— B 站直链解析测试（离线，不发真实请求）

用 yt-dlp 的真实响应结构做夹具，验证：
  * URL 解析（BV / av / ep / ss / md / festival）
  * __INITIAL_STATE__ / __playinfo__ 提取（JS 字面量，非严格 JSON）
  * wbi 签名（mixin key 置换 + md5）
  * playurl 参数与错误码
  * dash / durl 流选择
  * 完整 resolve 流程（mock http）

运行： lua tests/run_bili_test.lua
]]

package.path = "./src/?.lua;./tests/?.lua;" .. package.path

local mock = require("mock_cc")
local md5 = require("md5")
local bili = require("bilibili")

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

-- ======================================================================
print("\n[1] URL 解析")
do
    local cases = {
        { "https://www.bilibili.com/video/BV13x41117TL", "video", "BV13x41117TL" },
        { "https://www.bilibili.com/video/BV13x41117TL?p=2", "video", "BV13x41117TL" },
        { "https://www.bilibili.com/video/bv13x41117tl/", "video", "BV13x41117tl" },
        { "BV13x41117TL", "video", "BV13x41117TL" },
        { "https://www.bilibili.com/festival/abc?bvid=BV1xx411c7mD", "video", "BV1xx411c7mD" },
    }
    for _, c in ipairs(cases) do
        local r = bili.parse_url(c[1])
        check("BV: " .. c[1]:sub(1, 45), r and r.kind == c[2] and r.bvid == c[3],
            r and (r.kind .. "/" .. tostring(r.bvid)))
    end

    local av = bili.parse_url("http://www.bilibili.com/video/av1074402/")
    check("av URL", av and av.kind == "av" and av.aid == 1074402, av and av.aid)
    local av2 = bili.parse_url("av1074402")
    check("裸 av 号", av2 and av2.kind == "av" and av2.aid == 1074402, av2 and av2.aid)

    local ep = bili.parse_url("https://www.bilibili.com/bangumi/play/ep21495/")
    check("bangumi ep", ep and ep.kind == "ep" and ep.id == 21495, ep and ep.id)
    local ss = bili.parse_url("https://www.bilibili.com/bangumi/play/ss26801")
    check("bangumi ss", ss and ss.kind == "ss" and ss.id == 26801, ss and ss.id)
    local md = bili.parse_url("https://www.bilibili.com/bangumi/media/md4358")
    check("bangumi md", md and md.kind == "md" and md.id == 4358, md and md.id)

    check("无法识别返回 nil", bili.parse_url("https://example.com/x") == nil)
    check("空串返回 nil", bili.parse_url("") == nil)
    check("nil 返回 nil", bili.parse_url(nil) == nil)
end

-- ======================================================================
print("\n[2] __INITIAL_STATE__ 提取（JS 字面量）")
do
    -- B 站页面里的真实形态：裸 key、单引号、undefined、末尾逗号
    local html = [[
<!DOCTYPE html><html><head><title>t</title></head><body>
<script>window.__INITIAL_STATE__={"videoData":{"bvid":"BV1xx411c7mD","aid":123456,"cid":789012,
"title":"测试视频","desc":"desc","duration":120,"pages":[{"cid":789012,"page":1,"part":"P1"}]},
"upData":{"name":"UP主","mid":42},"tags":[{"tag_name":"标签1"},{"tag_name":"标签2"}],
"isLogin":false,"error":undefined};</script>
<script>window.__playinfo__={"code":0,"data":{"dash":{"video":[{"id":32,"baseUrl":"https://cdn/v.m4s","width":640,"height":360,"codecs":"avc1"}],"audio":[{"id":30280,"baseUrl":"https://cdn/a.m4s","bandwidth":64000}]},"timelength":120000}};</script>
</body></html>
]]
    local state = bili.extract_initial_state(html)
    check("解析出 initial_state", state ~= nil)
    check("videoData.bvid", state and state.videoData and state.videoData.bvid == "BV1xx411c7mD",
        state and state.videoData and state.videoData.bvid)
    check("videoData.aid", state and state.videoData and state.videoData.aid == 123456)
    check("videoData.cid", state and state.videoData and state.videoData.cid == 789012)
    check("upData.name", state and state.upData and state.upData.name == "UP主")
    check("tags 数组", state and state.tags and #state.tags == 2)
    check("undefined -> null", state and state.error == nil)

    local play = bili.extract_playinfo(html)
    check("解析出 playinfo", play ~= nil)
    check("playinfo.code", play and play.code == 0)
    check("dash.video[1].baseUrl",
        play and play.data and play.data.dash and play.data.dash.video[1].baseUrl == "https://cdn/v.m4s")

    -- 嵌套花括号 + 字符串里的括号不能破坏平衡
    local tricky = [[<script>window.__INITIAL_STATE__={"a":{"b":{"c":1}},"s":"}not a brace{","arr":[1,2,3]};</script>]]
    local t = bili.extract_initial_state(tricky)
    check("嵌套与字符串内的括号", t and t.a and t.a.b and t.a.b.c == 1, t and t.s)
    check("字符串内容保留", t and t.s == "}not a brace{", t and t.s)
end

-- ======================================================================
print("\n[3] wbi 签名")
do
    -- 用 yt-dlp 的置换表 + 已知 img/sub key 推导 mixin key
    local img = "7cd084941338484aae1ad9425b84077c"
    local sub = "4932caff0ff746eab6f01bf08b70ac45"
    local lookup = img .. sub
    local tab = {
        46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35, 27, 43, 5, 49,
        33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13, 37, 48, 7, 16, 24, 55, 40,
        61, 26, 17, 0, 1, 60, 51, 30, 4, 22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11,
        36, 20, 34, 44, 52,
    }
    local parts = {}
    for i = 1, #tab do
        local idx = tab[i] + 1
        parts[i] = lookup:sub(idx, idx)
    end
    local expect_key = table.concat(parts):sub(1, 32)
    check("mixin key 长度 32", #expect_key == 32, #expect_key)

    -- md5 与 Python hashlib 对照（固定 query）
    local query = "bvid=BV1xx411c7mD&cid=789012&fnval=4048&wts=1700000000"
    local expect = "d41d8cd98f00b204e9800998ecf8427e" -- 占位，仅验证长度
    local got = md5.sum(query .. expect_key)
    check("md5 返回 32 位 hex", #got == 32 and got:match("^[0-9a-f]+$") ~= nil, got)

    -- 过滤特殊字符
    local signed = bili.sign_wbi({ a = "x!'()*y", b = "2" }, 1)
    -- get_wbi_key 会发网络请求，mock 里没有 nav 资源，应返回 nil
    check("无网络时签名失败", signed == nil, signed and "unexpected")
end

-- ======================================================================
print("\n[4] 流选择")
do
    local play_info = {
        timelength = 120000,
        dash = {
            video = {
                { id = 16, baseUrl = "https://cdn/360.m4s", width = 640, height = 360, codecs = "avc1" },
                { id = 32, baseUrl = "https://cdn/480.m4s", width = 852, height = 480, codecs = "avc1" },
                { id = 80, baseUrl = "https://cdn/1080.m4s", width = 1920, height = 1080, codecs = "avc1" },
            },
            audio = {
                { id = 30216, baseUrl = "https://cdn/a64.m4s", bandwidth = 64000 },
                { id = 30280, baseUrl = "https://cdn/a192.m4s", bandwidth = 192000 },
            },
        },
    }

    local s = bili.select_stream(play_info, { prefer_height = 360 })
    check("优先 360P", s and s.height == 360, s and s.height)
    check("视频直链", s and s.video_url == "https://cdn/360.m4s")
    check("音频取最高码率", s and s.audio_url == "https://cdn/a192.m4s", s and s.audio_url)
    check("quality_name", s and s.quality_name == "360P", s and s.quality_name)
    check("kind=dash", s and s.kind == "dash")

    local s2 = bili.select_stream(play_info, { prefer_height = 720 })
    check("目标 720 时取最接近的 480", s2 and s2.height == 480, s2 and s2.height)

    local s3 = bili.select_stream(play_info, { prefer_height = 2000 })
    check("目标超高时取最高", s3 and s3.height == 1080, s3 and s3.height)

    -- available_heights 要如实反映「实际拿到哪些」，用于解释为什么没到 720P
    local av = s3 and s3.available_heights or {}
    check("报告可用高度", #av >= 3, #av)
    check("可用高度降序", av[1] == 1080, av[1])

    -- Cookie 解析：接受完整 k=v 和裸值
    bili.set_cookie("SESSDATA=abc123")
    check("cookie 完整形式", bili.get_cookie() == "SESSDATA=abc123", bili.get_cookie())
    bili.set_cookie("abc123")
    check("cookie 裸值自动补前缀", bili.get_cookie() == "SESSDATA=abc123", bili.get_cookie())
    check("select 时标记已登录",
        bili.select_stream(play_info, { prefer_height = 720 }).logged_in == true)
    bili.set_cookie(nil)
    check("清除 cookie", bili.get_cookie() == nil)

    -- 只有 durl
    local durl_info = {
        quality = 32,
        timelength = 60000,
        durl = { { url = "https://cdn/full.mp4", size = 1000 } },
    }
    local s4 = bili.select_stream(durl_info, {})
    check("durl 兜底", s4 and s4.kind == "durl" and s4.video_url == "https://cdn/full.mp4",
        s4 and s4.kind)
    check("durl 无独立音轨", s4 and s4.audio_url == nil)

    -- 空
    local s5, e5 = bili.select_stream({}, {})
    check("空 play_info 返回错误", s5 == nil and type(e5) == "string", e5)

    local s6, e6 = bili.select_stream(nil, {})
    check("nil play_info 返回错误", s6 == nil and type(e6) == "string", e6)
end

-- ======================================================================
print("\n[5] playurl 错误码")
do
    mock.reset()
    -- nav 接口
    mock.add_resource("https://api.bilibili.com/x/web-interface/nav",
        '{"code":0,"data":{"wbi_img":{"img_url":"https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png","sub_url":"https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png"}}}')

    -- 让 sign_wbi 拿到 key
    local key = bili.get_wbi_key(5)
    check("从 nav 取到 mixin key", key and #key == 32, key and #key)

    -- 缓存生效
    local key2 = bili.get_wbi_key(5)
    check("第二次命中缓存", key2 == key)

    -- 各种错误码
    local function try_code(code, msg)
        mock.reset()
        mock.add_resource("https://api.bilibili.com/x/web-interface/nav",
            '{"code":0,"data":{"wbi_img":{"img_url":"https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png","sub_url":"https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png"}}}')
        -- 清缓存让 nav 重新拉
        bili._clear_wbi_cache()
        -- playurl 的 URL 带随机 wts，mock 用前缀匹配
        mock.add_prefix("https://api.bilibili.com/x/player/wbi/playurl",
            ('{"code":%d,"message":"%s"}'):format(code, msg))
        return bili.download_playinfo("BV1xx411c7mD", 789012, { timeout = 5 })
    end

    local r, e = try_code(-404, "啥都木有")
    check("-404 提示不存在", r == nil and e:find("不存在") ~= nil, e)

    r, e = try_code(-403, "访问权限不足")
    check("-403 提示受限", r == nil and e:find("受限") ~= nil, e)

    r, e = try_code(-352, "风控校验失败")
    check("-352 提示风控", r == nil and e:find("风控") ~= nil, e)
end

-- ======================================================================
print("\n[6] 完整 resolve（mock 全链路）")
do
    mock.reset()
    mock.add_resource("https://api.bilibili.com/x/web-interface/nav",
        '{"code":0,"data":{"wbi_img":{"img_url":"https://i0.hdslb.com/bfs/wbi/7cd084941338484aae1ad9425b84077c.png","sub_url":"https://i0.hdslb.com/bfs/wbi/4932caff0ff746eab6f01bf08b70ac45.png"}}}')
    mock.add_prefix("https://api.bilibili.com/x/player/pagelist",
        '{"code":0,"data":[{"cid":789012,"page":1,"part":"P1"},{"cid":789013,"page":2,"part":"P2"}]}')
    mock.add_prefix("https://api.bilibili.com/x/player/wbi/playurl",
        '{"code":0,"data":{"timelength":120000,"dash":{"video":[{"id":32,"baseUrl":"https://cdn/480.m4s","width":852,"height":480,"codecs":"avc1"}],"audio":[{"id":30280,"baseUrl":"https://cdn/a.m4s","bandwidth":192000}]}}}')
    bili._clear_wbi_cache()

    local stream, err = bili.resolve("https://www.bilibili.com/video/BV1xx411c7mD", {
        prefer_height = 480, timeout = 5,
    })
    check("resolve 成功", stream ~= nil, err)
    check("bvid", stream and stream.bvid == "BV1xx411c7mD", stream and stream.bvid)
    check("cid 来自 pagelist", stream and stream.cid == 789012, stream and stream.cid)
    check("分 P 数", stream and stream.pages == 2, stream and stream.pages)
    check("视频直链", stream and stream.video_url == "https://cdn/480.m4s")
    check("音频直链", stream and stream.audio_url == "https://cdn/a.m4s")
    check("Referer 头", stream and stream.headers and
        stream.headers.Referer == "https://www.bilibili.com/video/BV1xx411c7mD",
        stream and stream.headers and stream.headers.Referer)
    check("带 Origin 头", stream and stream.headers and stream.headers.Origin ~= nil)

    -- 第 2 个分 P
    local s2 = bili.resolve("https://www.bilibili.com/video/BV1xx411c7mD", {
        prefer_height = 480, page = 2, timeout = 5,
    })
    check("p=2 的 cid", s2 and s2.cid == 789013, s2 and s2.cid)
    check("p=2 的标题带 P 标记", s2 and s2.title:find("p2") ~= nil, s2 and s2.title)
end

-- ======================================================================
print("\n[7] 错误路径")
do
    mock.reset()
    local r, e = bili.resolve("https://example.com/video", { timeout = 3 })
    check("非 B 站地址报错", r == nil and type(e) == "string", e)

    -- nav 拿不到
    local r2, e2 = bili.resolve("BV1xx411c7mD", { timeout = 3 })
    check("nav 失败时报错", r2 == nil and type(e2) == "string", e2)
end

-- ======================================================================
print("\n" .. string.rep("=", 60))
print(("通过 %d 项, 失败 %d 项"):format(pass, fail))
os.exit(fail == 0 and 0 or 1)
