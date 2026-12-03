#!/usr/bin/env python3
"""bilibili.py —— 解析 B 站视频直链（移植自 yt-dlp）

对应 yt-dlp 的 `yt_dlp/extractor/bilibili.py`：

  * BiliBiliIE._real_extract      -> resolve()
  * BilibiliBaseIE._get_wbi_key   -> _get_wbi_key()
  * BilibiliBaseIE._sign_wbi      -> _sign_wbi()
  * BilibiliBaseIE._dm_params     -> _dm_params()
  * BilibiliBaseIE._download_playinfo -> _download_playinfo()
  * BilibiliBaseIE.extract_formats    -> select_stream()
  * BiliBiliBangumiIE._real_extract   -> _resolve_bangumi()

与 yt-dlp 的差别
----------------
* 只保留「拿到直链」所需的最小路径，不解析标题/封面/弹幕/字幕。
* 不读网页 HTML（省一次请求），直接走 wbi 签名接口。
* 不做登录：没有 SESSDATA 时清晰度上限通常是 480P，够 CC 用。

产物是 dash 的 video/audio 直链 + 必须携带的 Referer。
"""

from __future__ import annotations

import base64
import hashlib
import json
import math
import random
import re
import string
import time
import urllib.parse
import urllib.request

API = "https://api.bilibili.com"
REFERER = "https://www.bilibili.com/"
UA = (
    "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
    "(KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36"
)

# yt-dlp: from getMixinKey() in the vendor js
MIXIN_KEY_ENC_TAB = [
    46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35, 27, 43, 5, 49,
    33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13, 37, 48, 7, 16, 24, 55, 40,
    61, 26, 17, 0, 1, 60, 51, 30, 4, 22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11,
    36, 20, 34, 44, 52,
]

QUALITY_NAMES = {
    127: "8K", 126: "Dolby", 125: "HDR", 120: "4K",
    116: "1080P60", 112: "1080P+", 80: "1080P",
    74: "720P60", 64: "720P", 32: "480P", 16: "360P",
}

_VALID_VIDEO = re.compile(
    r"https?://(?:www\.)?bilibili\.com/(?:video/|festival/[^/?#]+\?(?:[^#]*&)?bvid=)"
    r"(?P<prefix>[aAbB][vV])(?P<id>[^/?#&]+)"
)
_VALID_AV = re.compile(r"https?://(?:www\.)?bilibili\.com/video/[aA][vV](?P<id>\d+)")
_VALID_EP = re.compile(r"https?://(?:www\.)?bilibili\.com/bangumi/play/ep(?P<id>\d+)")
_VALID_SS = re.compile(r"https?://(?:www\.)?bilibili\.com/bangumi/play/ss(?P<id>\d+)")
_VALID_MD = re.compile(r"https?://(?:www\.)?bilibili\.com/bangumi/media/md(?P<id>\d+)")

_wbi_cache: dict = {"key": None, "ts": 0.0}
_WBI_TTL = 30.0


class BilibiliError(RuntimeError):
    pass


# ----------------------------------------------------------------------
def parse_url(url: str):
    """返回 dict(kind=..., bvid=.../aid=.../id=...) 或 None。"""
    if not isinstance(url, str):
        return None
    url = url.strip()

    m = re.fullmatch(r"(BV[0-9A-Za-z]+)", url)
    if m:
        return {"kind": "video", "bvid": m.group(1)}
    m = re.fullmatch(r"av(\d+)", url, re.I)
    if m:
        return {"kind": "av", "aid": int(m.group(1))}

    m = _VALID_VIDEO.search(url)
    if m:
        return {"kind": "video", "bvid": (m.group("prefix") + m.group("id"))}
    m = _VALID_AV.search(url)
    if m:
        return {"kind": "av", "aid": int(m.group("id"))}
    m = _VALID_EP.search(url)
    if m:
        return {"kind": "ep", "id": int(m.group("id"))}
    m = _VALID_SS.search(url)
    if m:
        return {"kind": "ss", "id": int(m.group("id"))}
    m = _VALID_MD.search(url)
    if m:
        return {"kind": "md", "id": int(m.group("id"))}
    return None


# ----------------------------------------------------------------------
def _request(url: str, headers: dict | None = None, timeout: float = 20.0) -> bytes:
    h = {
        "User-Agent": UA,
        "Referer": REFERER,
        "Origin": "https://www.bilibili.com",
        "Accept": "application/json, text/plain, */*",
        "Accept-Encoding": "identity",
    }
    if headers:
        h.update(headers)
    req = urllib.request.Request(url, headers=h)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.read()
    except Exception as exc:  # noqa: BLE001
        raise BilibiliError(f"请求失败 {url}: {exc}") from exc


def _api_json(url: str, timeout: float = 20.0) -> dict:
    raw = _request(url, timeout=timeout)
    try:
        return json.loads(raw.decode("utf-8", "replace"))
    except ValueError as exc:
        raise BilibiliError("响应不是合法 JSON") from exc


def _q(params: dict) -> str:
    return urllib.parse.urlencode(params)


# ----------------------------------------------------------------------
def _get_wbi_key(timeout: float = 20.0) -> str:
    now = time.time()
    if _wbi_cache["key"] and now < _wbi_cache["ts"] + _WBI_TTL:
        return _wbi_cache["key"]

    nav = _api_json(f"{API}/x/web-interface/nav", timeout)
    wbi = (nav.get("data") or {}).get("wbi_img") or {}
    img = wbi.get("img_url", "").rpartition("/")[2].partition(".")[0]
    sub = wbi.get("sub_url", "").rpartition("/")[2].partition(".")[0]
    if not img or not sub:
        raise BilibiliError("nav 响应缺少 wbi_img")

    lookup = img + sub
    key = "".join(lookup[i] for i in MIXIN_KEY_ENC_TAB)[:32]
    _wbi_cache.update({"key": key, "ts": now})
    return key


def _sign_wbi(params: dict, timeout: float = 20.0) -> dict:
    """yt-dlp: 过滤 !'()*，按 key 排序，追加 wts，md5(query + mixin_key)。"""
    key = _get_wbi_key(timeout)
    cleaned = {
        k: "".join(c for c in str(v) if c not in "!'()*")
        for k, v in sorted(params.items())
    }
    cleaned["wts"] = str(round(time.time()))
    query = urllib.parse.urlencode(cleaned)
    cleaned["w_rid"] = hashlib.md5(f"{query}{key}".encode()).hexdigest()
    return cleaned


def _dm_params() -> dict:
    """yt-dlp 的 _dm_params：伪造设备指纹，缺了会被风控。"""
    def get_wh(width=1920, height=1080):
        rnd = math.floor(114 * random.random())
        return [2 * width + 2 * height + 3 * rnd, 4 * width - height + rnd, rnd]

    def get_of(scroll_top=10, scroll_left=10):
        rnd = math.floor(514 * random.random())
        return [3 * scroll_top + 2 * scroll_left + rnd,
                4 * scroll_top - 4 * scroll_left + 2 * rnd, rnd]

    return {
        "dm_img_list": "[]",
        "dm_img_str": base64.b64encode(
            "".join(random.choices(string.printable, k=random.randint(16, 64))).encode()
        )[:-2].decode(),
        "dm_cover_img_str": base64.b64encode(
            "".join(random.choices(string.printable, k=random.randint(32, 128))).encode()
        )[:-2].decode(),
        "dm_img_inter": json.dumps(
            {"ds": [], "wh": get_wh(), "of": get_of(random.randint(0, 100), 0)},
            separators=(",", ":"),
        ),
    }


# ----------------------------------------------------------------------
def _download_playinfo(bvid: str, cid: int, qn: int | None = None,
                       timeout: float = 20.0) -> dict:
    params = {
        "bvid": bvid,
        "cid": cid,
        "fnval": 4048,
        "try_look": 1,
        **_dm_params(),
    }
    if qn:
        params["qn"] = qn

    signed = _sign_wbi(params, timeout)
    data = _api_json(f"{API}/x/player/wbi/playurl?{_q(signed)}", timeout)

    code = data.get("code", 0)
    if code != 0:
        msg = data.get("message", "unknown")
        if code == -404:
            raise BilibiliError(f"视频不存在或已删除: {msg}")
        if code in (-403, -401):
            raise BilibiliError(f"访问受限（可能需要登录/大会员）: {msg}")
        if code == -352:
            raise BilibiliError(f"风控拦截，请降低请求频率: {msg}")
        raise BilibiliError(f"playurl 失败 code={code} {msg}")
    return data.get("data") or {}


def pagelist(bvid: str, timeout: float = 20.0) -> list:
    data = _api_json(f"{API}/x/player/pagelist?{_q({'bvid': bvid, 'jsonp': 'jsonp'})}", timeout)
    if data.get("code") != 0:
        return []
    return data.get("data") or []


# ----------------------------------------------------------------------
def select_stream(play_info: dict, prefer_height: int = 360,
                  allow_dash: bool = True) -> dict:
    """从 play_info 里挑出视频/音频直链（对应 yt-dlp 的 extract_formats）。"""
    dash = play_info.get("dash")
    if allow_dash and isinstance(dash, dict):
        videos = dash.get("video") or []
        if not videos:
            raise BilibiliError("dash 里没有视频流")

        best, best_score = None, None
        for v in videos:
            url = v.get("baseUrl") or v.get("base_url") or v.get("url")
            if not url:
                continue
            h = int(v.get("height") or 0)
            score = (prefer_height - h) * 2 if h <= prefer_height else 1000 + (h - prefer_height)
            if best_score is None or score < best_score:
                best, best_score = v, score
        if best is None:
            raise BilibiliError("dash 视频流都没有 baseUrl")

        audio_url = None
        audios = dash.get("audio") or []
        best_bw = -1
        for a in audios:
            url = a.get("baseUrl") or a.get("base_url") or a.get("url")
            bw = int(a.get("bandwidth") or 0)
            if url and bw > best_bw:
                audio_url, best_bw = url, bw
        if not audio_url:
            dolby = (dash.get("dolby") or {}).get("audio") or []
            for a in dolby:
                url = a.get("baseUrl") or a.get("base_url") or a.get("url")
                if url:
                    audio_url = url
                    break

        vid = int(best.get("id") or 0)
        return {
            "kind": "dash",
            "video_url": best.get("baseUrl") or best.get("base_url") or best.get("url"),
            "audio_url": audio_url,
            "width": int(best.get("width") or 0),
            "height": int(best.get("height") or 0),
            "quality": vid,
            "quality_name": QUALITY_NAMES.get(vid),
            "codec": best.get("codecs"),
            "duration": (play_info.get("timelength") or 0) / 1000 or None,
        }

    durl = play_info.get("durl") or []
    if durl:
        first = durl[0]
        url = first.get("baseUrl") or first.get("base_url") or first.get("url")
        if not url:
            raise BilibiliError("durl 缺少 url")
        q = int(play_info.get("quality") or 0)
        return {
            "kind": "durl",
            "video_url": url,
            "audio_url": None,
            "quality": q,
            "quality_name": QUALITY_NAMES.get(q),
            "duration": (play_info.get("timelength") or 0) / 1000 or None,
            "segments": len(durl),
        }

    raise BilibiliError("play_info 里既没有 dash 也没有 durl")


# ----------------------------------------------------------------------
def resolve(url: str, page: int = 1, prefer_height: int = 360,
            timeout: float = 20.0, qn: int | None = None) -> dict:
    """解析 B 站地址，返回直链与必要的请求头。"""
    parsed = parse_url(url)
    if not parsed:
        raise BilibiliError(f"无法识别的 B 站地址: {url}")

    if parsed["kind"] in ("ep", "ss", "md"):
        return _resolve_bangumi(parsed, page, prefer_height, timeout)

    bvid = parsed.get("bvid")
    aid = parsed.get("aid")

    if parsed["kind"] == "av":
        view = _api_json(f"{API}/x/web-interface/view?{_q({'aid': aid})}", timeout)
        if view.get("code") != 0:
            raise BilibiliError("无法通过 av 号获取视频信息")
        data = view["data"]
        bvid = data["bvid"]
        aid = data.get("aid")

    pages = pagelist(bvid, timeout)
    cid = None
    title = bvid
    if pages:
        if page < 1 or page > len(pages):
            page = 1
        cid = pages[page - 1].get("cid")
        title = pages[page - 1].get("part") or bvid
        if len(pages) > 1:
            title = f"{bvid} p{page} {title}"

    if not cid:
        view = _api_json(f"{API}/x/web-interface/view?{_q({'bvid': bvid})}", timeout)
        if view.get("code") == 0:
            cid = view["data"].get("cid")
            aid = aid or view["data"].get("aid")
            title = view["data"].get("title") or title

    if not cid:
        raise BilibiliError("无法获取 cid")

    play_info = _download_playinfo(bvid, cid, qn, timeout)
    stream = select_stream(play_info, prefer_height)
    stream.update({
        "bvid": bvid,
        "aid": aid,
        "cid": cid,
        "title": title,
        "page": page,
        "pages": len(pages),
        "headers": {
            "Referer": f"https://www.bilibili.com/video/{bvid}",
            "User-Agent": UA,
            "Origin": "https://www.bilibili.com",
        },
    })
    return stream


def _resolve_bangumi(parsed: dict, page: int, prefer_height: int,
                     timeout: float) -> dict:
    ep_id = parsed.get("id")

    if parsed["kind"] in ("ss", "md"):
        key = "season_id" if parsed["kind"] == "ss" else "media_id"
        season = _api_json(f"{API}/pgc/view/web/season?{_q({key: parsed['id']})}", timeout)
        if season.get("code") != 0:
            raise BilibiliError("无法获取番剧信息")
        episodes = (season.get("result") or {}).get("episodes") or []
        if not episodes:
            raise BilibiliError("番剧没有剧集")
        if page < 1 or page > len(episodes):
            page = 1
        ep_id = episodes[page - 1]["id"]

    data = _api_json(
        f"{API}/pgc/player/web/v2/playurl?{_q({'fnval': 12240, 'ep_id': ep_id})}",
        timeout,
    )

    info = None
    for path in (
        ("result", "video_info"), ("raw", "data", "video_info"),
        ("data", "result", "video_info"), ("data", "video_info"),
    ):
        node = data
        ok = True
        for key in path:
            if not isinstance(node, dict) or key not in node:
                ok = False
                break
            node = node[key]
        if ok and isinstance(node, dict):
            info = data
            for key in path[:-1]:
                info = info[key]
            break
    if info is None:
        raise BilibiliError("pgc playurl 响应结构无法识别")

    play_info = {
        "dash": info.get("dash"),
        "durl": info.get("durl"),
        "quality": info.get("quality"),
        "timelength": info.get("timelength"),
    }
    stream = select_stream(play_info, prefer_height)
    stream.update({
        "kind": "bangumi",
        "ep_id": ep_id,
        "title": f"bangumi ep{ep_id}",
        "page": page,
        "headers": {
            "Referer": f"https://www.bilibili.com/bangumi/play/ep{ep_id}",
            "User-Agent": UA,
            "Origin": "https://www.bilibili.com",
        },
    })
    return stream


if __name__ == "__main__":
    import sys

    if len(sys.argv) < 2:
        print("usage: bilibili.py <url> [--page N] [--height N]")
        raise SystemExit(1)
    page = 1
    height = 360
    args = sys.argv[1:]
    for i, a in enumerate(args):
        if a == "--page" and i + 1 < len(args):
            page = int(args[i + 1])
        if a == "--height" and i + 1 < len(args):
            height = int(args[i + 1])
    try:
        s = resolve(args[0], page=page, prefer_height=height)
    except BilibiliError as exc:
        print(f"error: {exc}")
        raise SystemExit(2)
    print(json.dumps(s, ensure_ascii=False, indent=2))
