#!/usr/bin/env python3
"""以 OAF 官方特征库（orig_26.06.10.bin）为底座，融合去重 appdpi.rulepack 并构建 OAF feature.bin。

设计原则：
  1. 完整保留底座 orig_26.06.10.bin 中的全部官方分类与唯一应用（保留原 appid 与图标映射，
     仅清理原文件内重复出现的相同 appid 行），不改动原版精调的二进制/端口/正则规则。
  2. 在原版 12 个分类之外新增 3 个分类（12=AI应用、13=办公协作、15=代理VPN），合计 15 个分类
     （严格 <= OAF MAX_APP_TYPE=16）。
  3. 三层自动去重：
     - 应用名与常见别名去重（避免微信/微信聊天、哔哩哔哩/Bilibili 等重复项）
     - 域名重合判定（若 appdpi 应用的核心域名已被底座覆盖，视为已收录应用，不再新建重复项）
     - 全局域名去重（同一域名或子串覆盖项在整份 feature.bin 中只归属一个应用）
  4. 严格满足 oaf.ko 内核栈安全限制（防止内核栈溢出死机）：
     - host_url <= 31 字节（匹配 oaf/src/fwx_main.c:937 `char host_url[32]`）
     - dict <= 63 字节（匹配 __add_app_feature `char pos[64]`）
     - 单条特征 <= 120 字节、整行 <= 790 字节、总应用 <= 960（预留 64 个自定义槽位）

常用命令：
  # 从 GitHub 拉取最新 appdpi.rulepack，基于 orig_26.06.10.bin 重新生成 feature.bin
  python3 oaf/build_feature_bin.py --fetch

  # 使用本地 rulepack 重新生成
  python3 oaf/build_feature_bin.py --rulepack /path/to/appdpi.rulepack

  # 校验 feature.bin（解密 + CRC32 + 内核栈安全约束全检）
  python3 oaf/build_feature_bin.py --verify oaf/feature.bin

  # 解密导出明文审查
  python3 oaf/build_feature_bin.py --dump oaf/feature.bin | less
"""

from __future__ import annotations

import argparse
import datetime as dt
import os
import re
import struct
import sys
import urllib.request
import zlib
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
DEFAULT_BASE_BIN = SCRIPT_DIR / "orig_26.06.10.bin"
DEFAULT_OUT_BIN = SCRIPT_DIR / "feature.bin"
DEFAULT_RULEPACK_URL = (
    "https://raw.githubusercontent.com/QiuSimons/OpenWrt-Add/master/"
    "apps/appdpi/rules/appdpi.rulepack"
)

# OAF fwx_feature.c 公开的 FWXB 封装参数与 XTEA 密钥
FEATURE_MAGIC = b"FWXB"
FEATURE_FORMAT_VERSION = 1
FEATURE_ALGO_XTEA_CTR = 1
FEATURE_HEADER_SIZE = 24
FEATURE_DATA_FORMAT = "v4.0"
FEATURE_XTEA_KEY = (0x8F4C29A1, 0x73B6D502, 0xC14E87F3, 0x2AD95B60)

# OAF 内核与用户态硬约束（oaf/src/fwx_main.c & fwx.h & open-app-filter/src/fwx_config.h）
MAX_SUPPORT_APP_NUM = 1024
RESERVED_CUSTOM_SLOTS = 64
MAX_BASE_APPS = MAX_SUPPORT_APP_NUM - RESERVED_CUSTOM_SLOTS  # 960
MAX_APP_TYPE = 16
MAX_FEATURE_LINE_LEN = 790
MAX_FEATURE_STR_LEN = 120   # af_init_feature 栈缓冲 feature[128]
MAX_HOST_MATCH_LEN = 31     # 必须 <= 31！匹配 oaf/src/fwx_main.c:937 `char host_url[32]`
MAX_URI_MATCH_LEN = 63
MAX_DICT_LEN = 63           # 匹配 __add_app_feature `char pos[64]`
MAX_POS_INFO_PER_FEATURE = 15
MAX_APP_NAME_BYTES = 63

TOP_LEVEL_SECTIONS = (
    "meta", "apps", "categories", "rules", "detectors", "matchers",
    "segments", "subkeys", "modules", "hookers", "hookers_medium",
    "magic", "identity", "rfcports", "exts", "protocols", "port_watchers",
)

# 新增扩展分类（避开底座 orig_26.06.10.bin 已占用的 1..11 与 14，合计 15 <= MAX_APP_TYPE=16）
EXTRA_CLASSES: list[tuple[int, str, str]] = [
    (12, "ai", "AI应用"),
    (13, "work", "办公协作"),
    (15, "proxy", "代理VPN"),
]

VALID_TLDS: set[str] = {
    "com", "cn", "net", "org", "io", "ai", "gg", "me", "tv", "cc", "co",
    "us", "uk", "jp", "kr", "de", "fr", "ru", "hk", "tw", "sg", "nz",
    "au", "ca", "eu", "ch", "nl", "se", "no", "fi", "dk", "be", "at",
    "es", "it", "pt", "pl", "cz", "tr", "ua", "by", "kz", "in", "id",
    "my", "ph", "vn", "th", "br", "mx", "ar", "cl", "za", "il", "ae",
    "sa", "ir", "is", "ie", "gr", "hu", "ro", "sk", "bg", "hr", "rs",
    "la", "sh", "so", "ac", "cx", "ly", "ms", "fm", "im", "to", "ws",
    "pw", "bz", "gs", "tc", "vg", "nu", "tk", "ml", "ga", "cf", "gq",
    "app", "dev", "cloud", "live", "video", "music", "site", "top",
    "xyz", "info", "biz", "pro", "edu", "gov", "vip", "icu", "online",
    "store", "tech", "media", "game", "games", "fun", "run", "link",
    "mobi", "name", "asia", "work", "ltd", "pub", "chat", "world",
    "art", "rocks", "network", "win", "blog", "space", "click", "lol",
    "shop", "club", "one", "moe", "plus", "zone", "life", "best",
    "cool", "team", "wiki", "help", "news", "ink", "fit", "today",
    "digital", "systems", "services", "solutions", "agency", "studio",
    "design", "press", "social", "group", "center", "email", "guide",
    "direct", "exchange", "finance", "market", "trade", "money", "bank",
    "host", "page", "show", "stream", "download", "watch", "tube",
    "fans", "red", "blue", "pink", "gold", "city", "cam", "ooo", "kim",
    "ren", "xin", "wang", "cyou", "cfd", "sbs", "quest", "bio", "bot",
    "day", "foo", "zip", "mov", "box", "web",
}

NOISY_DOMAIN_BLACKLIST: set[str] = {
    "stream", "t.me", "z.ai",
    "aliyuncs.com", "myqcloud.com", "cdn.myqcloud.com", "myalicdn.com",
    "qcloudcdn.com", "cloudflare.net", "cloudflare.com", "cloudfront.net",
    "amazonaws.com", "akamaized.net", "akamaihd.net", "fastly.net",
    "googleapis.com", "gstatic.com", "googleusercontent.com",
    "newrelic.com", "sentry.io", "statsigapi.net", "snssdk.com",
    "bytedance.com", "images.ctfassets.net", "c2c.cdn", "ogads-pa.clients6",
    "gamesafe.qq.com", "pay.qq.com", "pay.qq.com.cn", "tc.qq.com",
    "l.qq.com", "lm.qq.com", "tv.qq.co", "a.bdydns.com", "rn.jomodns.com",
    "v.kcdnvip.com", "node.ppio.cloud", "bytefcdnrd.com",
    "qrstuvwxyzab.com", "stream.edgesrv.com", "repo.df", "report.url.cn",
    "idqqimg.com", "store.qq.com", "api.duapp.com", "antpcdn.com",
    "baijincdn.com", "fp.qq.com", "gtimg.cn", "gtimg.com", "ugdtimg.com",
    "gdtimg.com", "qlogo.cn", "cdn.openaimerge.com", "oaiatsig.com",
    "anthropic-com.ghost.io", "anthropic.auth0.com", "ah.gxycwy.cn",
    "download-cdn.cjjd19.com", "pd1.cjjd19.com", "api.epicgames.dev",
    "cdn.bcebos.com", "bdimg.com", "bdstatic.com", "baidustatic.com",
    "video.tencent-cloud.com", "qq.com", "163.com", "baidu.com",
    "sina.com.cn", "sohu.com", "aliyun.com", "tencent.com",
    "huawei.com", "xiaomi.com", "apple.com", "google.com",
    "microsoft.com", "github.com",
}

# 应用名称规范化同义词表（把 appdpi 名称映射到统一的规范键，与底座去重）
ALIAS_TO_CANONICAL: dict[str, str] = {
    "微信聊天": "微信",
    "微信系应用": "微信",
    "微信小程序": "微信",
    "微信支付": "微信",
    "微信直播": "微信",
    "微信视频号": "微信",
    "微信文件其它": "微信",
    "wechat": "微信",
    "新浪微博": "微博",
    "weibo": "微博",
    "bilibili": "哔哩哔哩",
    "b站": "哔哩哔哩",
    "斗鱼tv": "斗鱼",
    "douyu": "斗鱼",
    "虎牙": "虎牙直播",
    "huya": "虎牙直播",
    "芒果tv": "芒果tv",
    "hunantv": "芒果tv",
    "qiyi": "爱奇艺",
    "iqiyi": "爱奇艺",
    "优酷视频": "优酷",
    "youku": "优酷",
    "cctv点播": "央视频",
    "cctv": "央视频",
    "淘宝天猫": "淘宝",
    "taobao": "淘宝",
    "jingdong": "京东",
    "jd": "京东",
    "pinduoduo": "拼多多",
    "meituan": "美团",
    "大众点评": "美团",
    "酷狗": "酷狗音乐",
    "kugoo": "酷狗音乐",
    "酷我音乐盒": "酷我音乐",
    "koowomusic": "酷我音乐",
    "千千静听": "千千音乐",
    "qqmusic": "qq音乐",
    "wangyiyunmusic": "网易云音乐",
    "ximalaya": "喜马拉雅",
    "百度云盘": "百度网盘",
    "baiduyun": "百度网盘",
    "阿里云盘": "阿里云盘",
    "aliyunpan": "阿里云盘",
    "华为应用商店": "华为应用市场",
    "oppo应用商店": "oppo商店",
    "vivo应用商店": "vivo商店",
    "苹果app下载": "appstore",
    "google搜索/服务": "谷歌",
    "google": "谷歌",
    "baidu": "百度",
    "zhihu": "知乎",
    "知乎视频": "知乎",
    "douban": "豆瓣",
    "xiaohongshu": "小红书",
    "小红书上传": "小红书",
    "alipay": "支付宝",
    "dingtalk": "钉钉",
    "钉钉语音视频": "钉钉",
    "feishu": "飞书",
    "飞书语音视频": "飞书",
    "goofish": "闲鱼",
    "vipcom": "唯品会",
    "dewu": "得物",
    "eliaome": "饿了么",
    "王者荣耀/全民超神": "王者荣耀",
    "王者营地": "王者荣耀",
    "穿越火线/火线英雄": "三角洲&穿越火线",
    "三角洲行动/和平精英": "三角洲&穿越火线",
    "英雄联盟其它": "英雄联盟",
    "英雄联盟登录": "英雄联盟",
    "英雄联盟游戏": "英雄联盟",
    "米哈游游戏": "原神",
    "风行": "风行视频",
    "funshion": "风行视频",
    "今日头条": "今日头条",
    "其它头条内容": "今日头条",
    "163": "网易",
    "netease": "网易",
    "搜狐视频": "搜狐视频",
    "qq聊天": "qq",
    "qq视频聊天": "qq",
    "qq文件传输其它": "qq",
    "qq图片": "qq",
    "qq空间": "qq",
    "qq闪传": "qq",
    "webqq": "qq",
}

# 名称规范化时剥离的尾部修饰词（仅用于去重比较，不修改展示名）
NAME_SUFFIX_STRIP_RE = re.compile(
    r"(客户端|网页版|网页|手机版|手机|电脑版|官方版|官方|登录|下载|上传|语音视频|语音|视频|直播|其它|其他|通用|平台|盒子|app|tv|hd)$",
    re.IGNORECASE,
)


# ---------------------------------------------------------------------------
# XTEA-CTR 加解密（与 open-app-filter/src/fwx_feature.c 完全一致）
# ---------------------------------------------------------------------------

def _xtea_encrypt_block(v0: int, v1: int) -> tuple[int, int]:
    s = 0
    delta = 0x9E3779B9
    k = FEATURE_XTEA_KEY
    for _ in range(32):
        v0 = (v0 + ((((v1 << 4) ^ (v1 >> 5)) + v1) ^ (s + k[s & 3]))) & 0xFFFFFFFF
        s = (s + delta) & 0xFFFFFFFF
        v1 = (v1 + ((((v0 << 4) ^ (v0 >> 5)) + v0) ^ (s + k[(s >> 11) & 3]))) & 0xFFFFFFFF
    return v0, v1


def xtea_ctr_crypt(data: bytes, nonce: int) -> bytes:
    buf = bytearray(data)
    counter = nonce & 0xFFFFFFFFFFFFFFFF
    off = 0
    n = len(buf)
    while off < n:
        b0, b1 = _xtea_encrypt_block(counter & 0xFFFFFFFF, (counter >> 32) & 0xFFFFFFFF)
        stream = struct.pack("<II", b0, b1)
        end = min(off + 8, n)
        for i in range(end - off):
            buf[off + i] ^= stream[i]
        off = end
        counter = (counter + 1) & 0xFFFFFFFFFFFFFFFF
    return bytes(buf)


def encrypt_feature_bin(plaintext: str, nonce: int | None = None) -> bytes:
    plain_bytes = plaintext.encode("utf-8")
    crc = zlib.crc32(plain_bytes) & 0xFFFFFFFF
    if nonce is None:
        nonce = int.from_bytes(os.urandom(8), "little")
    header = struct.pack(
        "<4sBBHIIQ",
        FEATURE_MAGIC,
        FEATURE_FORMAT_VERSION,
        FEATURE_ALGO_XTEA_CTR,
        FEATURE_HEADER_SIZE,
        len(plain_bytes),
        crc,
        nonce,
    )
    return header + xtea_ctr_crypt(plain_bytes, nonce)


def decrypt_feature_bin(blob: bytes) -> str:
    if len(blob) < FEATURE_HEADER_SIZE:
        raise ValueError("feature.bin 文件长度小于 24 字节头")
    magic, ver, algo, hdr_sz, plain_len, expected_crc, nonce = struct.unpack(
        "<4sBBHIIQ", blob[:FEATURE_HEADER_SIZE]
    )
    if magic != FEATURE_MAGIC or ver != FEATURE_FORMAT_VERSION or algo != FEATURE_ALGO_XTEA_CTR or hdr_sz != FEATURE_HEADER_SIZE:
        raise ValueError(f"feature.bin 头校验失败: magic={magic!r} ver={ver} algo={algo} hdr={hdr_sz}")
    if plain_len == 0 or len(blob) != FEATURE_HEADER_SIZE + plain_len:
        raise ValueError(f"feature.bin 长度不匹配: header={plain_len}, actual={len(blob) - FEATURE_HEADER_SIZE}")
    plain = xtea_ctr_crypt(blob[FEATURE_HEADER_SIZE:], nonce)
    actual_crc = zlib.crc32(plain) & 0xFFFFFFFF
    if actual_crc != expected_crc:
        raise ValueError(f"feature.bin CRC32 校验失败: expected={expected_crc:#x}, actual={actual_crc:#x}")
    return plain.decode("utf-8")


# ---------------------------------------------------------------------------
# 数据结构与底座解析
# ---------------------------------------------------------------------------

@dataclass
class FeatureItem:
    protocol: str = "tcp"
    dest_port: str = ""
    domain: str = ""
    uri: str = ""
    payload: list[tuple[int, int]] = field(default_factory=list)

    def to_text(self) -> str:
        payload_str = "|".join(f"{pos}:{val:02x}" for pos, val in self.payload)
        return f"{self.protocol};;{self.dest_port};{self.domain};{self.uri};{payload_str}"


@dataclass
class AppEntry:
    appid: int
    class_id: int
    name: str
    raw_line: str
    is_base: bool = False


def canonical_name_keys(name: str, name_en: str = "") -> set[str]:
    """生成用于去重比对的规范化名称键集合。"""
    keys: set[str] = set()
    for raw in (name, name_en):
        s = re.sub(r"[\s_\-]+", "", raw.strip().lower())
        if not s:
            continue
        keys.add(s)
        if s in ALIAS_TO_CANONICAL:
            keys.add(ALIAS_TO_CANONICAL[s].lower())
        stripped = NAME_SUFFIX_STRIP_RE.sub("", s)
        if len(stripped) >= 2:
            keys.add(stripped)
            if stripped in ALIAS_TO_CANONICAL:
                keys.add(ALIAS_TO_CANONICAL[stripped].lower())
    return keys


def parse_base_bin(blob: bytes) -> tuple[list[tuple[int, str, str]], list[AppEntry], set[str]]:
    """解析底座 feature.bin（如 orig_26.06.10.bin），保留全部分类与去重后的唯一应用。"""
    text = decrypt_feature_bin(blob)
    classes: list[tuple[int, str, str]] = []
    seen_cids: set[int] = set()
    entries: list[AppEntry] = []
    seen_appids: set[int] = set()
    base_domains: set[str] = set()
    current_cid = 0

    for raw_ln in text.splitlines():
        ln = raw_ln.strip()
        if not ln:
            continue
        if ln.startswith("#class "):
            parts = ln.split()
            if len(parts) == 4 and parts[2].isdigit():
                cid = int(parts[2])
                current_cid = cid
                if cid not in seen_cids and 1 <= cid <= MAX_APP_TYPE:
                    classes.append((cid, parts[1], parts[3]))
                    seen_cids.add(cid)
            continue
        if ln.startswith("#") or ":[" not in ln:
            continue
        hdr, body = ln.split(":[", 1)
        if "~" not in hdr or not body.endswith("]"):
            continue
        id_s, name = hdr.split("~", 1)
        id_s, name = id_s.strip(), name.strip()
        if not id_s.isdigit():
            continue
        appid = int(id_s)
        cid = appid // 1000
        if cid not in seen_cids:
            continue
        # 清理官方原文件中完全重复的 appid 行（如 3017~西瓜视频 出现 2 次）
        if appid in seen_appids:
            continue
        seen_appids.add(appid)
        entries.append(AppEntry(appid=appid, class_id=cid, name=name, raw_line=ln, is_base=True))

        # 收集底座已占用的非正则域名模式，供后续全局去重
        for ft in body[:-1].split(","):
            cols = ft.split(";")
            if len(cols) >= 4 and cols[3]:
                dom = cols[3].strip().lower()
                if dom and not (dom.startswith("^") and "*" in dom and "$" in dom):
                    dom_clean = dom.lstrip(".")
                    if len(dom_clean) >= 4:
                        base_domains.add(dom_clean)

    return classes, entries, base_domains


# ---------------------------------------------------------------------------
# appdpi.rulepack 解析
# ---------------------------------------------------------------------------

def extract_top_section(text: str, name: str) -> str:
    pat = "|".join(TOP_LEVEL_SECTIONS)
    m = re.search(rf"^\[{name}\]\n(.*?)(?=^\[(?:{pat})\]$|\Z)", text, re.M | re.S)
    return m.group(1) if m else ""


def parse_hook_blocks(sec_text: str) -> dict[int, list[tuple[str, list[tuple[int, int]]]]]:
    out: dict[int, list[tuple[str, list[tuple[int, int]]]]] = defaultdict(list)
    for b in re.split(r"(?=^\[rule )", sec_text, flags=re.M):
        b = b.strip()
        if not b.startswith("[rule "):
            continue
        lines = b.splitlines()
        app_id: int | None = None
        proto: str | None = None
        first_bytes: list[int] = []
        conds: list[tuple[int, int, int]] = []
        unsupported = False
        for ln in lines[1:]:
            if ln.startswith("app "):
                toks = ln.split()
                if len(toks) >= 2 and toks[1].isdigit():
                    app_id = int(toks[1])
            elif ln.startswith("trigger proto "):
                toks = ln.split()
                if len(toks) >= 3:
                    proto = toks[2].lower()
            elif ln.startswith("trigger first_byte "):
                toks = ln.split()
                if len(toks) >= 3:
                    try:
                        first_bytes = [int(x, 0) for x in toks[2].split(",")]
                    except ValueError:
                        unsupported = True
            elif ln.startswith("cond "):
                kv = dict(tok.split("=", 1) for tok in ln.split()[1:] if "=" in tok)
                if "mask" in kv or ("op" in kv and kv["op"] != "eq") or "anchor" in kv:
                    unsupported = True
                elif "offset" in kv and "width" in kv and "value" in kv:
                    try:
                        conds.append((int(kv["offset"], 0), int(kv["width"], 0), int(kv["value"], 0)))
                    except ValueError:
                        unsupported = True
                else:
                    unsupported = True
            elif ln.startswith(("scan ", "len ", "branch", "trigger pkt")):
                unsupported = True

        if not app_id or unsupported or proto not in ("tcp", "udp"):
            continue
        bmap: dict[int, int] = {}
        valid = True
        for off, width, val in conds:
            if width not in (1, 2, 4) or off < 0:
                valid = False
                break
            for i in range(width):
                pos = off + i
                bv = (val >> (8 * i)) & 0xFF
                if pos in bmap and bmap[pos] != bv:
                    valid = False
                    break
                bmap[pos] = bv
        if not valid:
            continue
        if len(first_bytes) == 1:
            fb = first_bytes[0]
            if not (0 <= fb <= 0xFF) or (0 in bmap and bmap[0] != fb):
                continue
            bmap[0] = fb
        elif len(first_bytes) > 1:
            continue

        if 4 <= len(bmap) <= MAX_POS_INFO_PER_FEATURE and sum(1 for v in bmap.values() if v != 0) >= 2:
            out[app_id].append((proto, sorted(bmap.items())))
    return out


def parse_rulepack(
    text: str,
) -> tuple[
    dict[int, dict],
    dict[int, list[str]],
    dict[int, list[str]],
    dict[int, list[tuple[str, list[tuple[int, int]]]]],
]:
    apps_meta: dict[int, dict] = {}
    for ln in extract_top_section(text, "apps").strip().splitlines()[1:]:
        row = ln.split("\t")
        if len(row) < 9 or not row[0].isdigit():
            continue
        aid = int(row[0])
        apps_meta[aid] = {
            "app_id": aid,
            "name_en": row[2].strip(),
            "name_zh": row[3].strip() or row[2].strip(),
            "group_id": int(row[4]) if row[4].isdigit() else 1034,
            "group_zh": row[6].strip(),
        }

    domains_by_app: dict[int, list[str]] = defaultdict(list)
    uris_by_app: dict[int, list[str]] = defaultdict(list)
    payloads_by_app: dict[int, list[tuple[str, list[tuple[int, int]]]]] = defaultdict(list)

    for ln in extract_top_section(text, "rules").strip().splitlines()[1:]:
        row = ln.split("\t")
        if len(row) <= 10 or row[10] != "active" or not row[4].isdigit():
            continue
        rtype, match_kind, pattern, aid = row[1], row[2], row[3].strip(), int(row[4])
        if rtype in ("domain", "host", "cn"):
            domains_by_app[aid].append(pattern)
        elif rtype == "url":
            uris_by_app[aid].append(pattern)
        elif rtype == "payload":
            hex_str = row[12].strip() if len(row) > 12 and row[12].strip() else pattern
            if re.fullmatch(r"[0-9a-fA-F]+", hex_str) and len(hex_str) % 2 == 0:
                raw_bytes = [int(hex_str[i : i + 2], 16) for i in range(0, len(hex_str), 2)]
                if match_kind == "prefix":
                    base_off = 0
                else:
                    m_off = re.search(r"@(\d+)$", match_kind)
                    if not m_off:
                        continue
                    base_off = int(m_off.group(1))
                if 4 <= len(raw_bytes) <= MAX_POS_INFO_PER_FEATURE and sum(1 for b in raw_bytes if b != 0) >= 2:
                    payloads_by_app[aid].append(("tcp", [(base_off + i, b) for i, b in enumerate(raw_bytes)]))

    for ln in extract_top_section(text, "subkeys").strip().splitlines()[1:]:
        row = ln.split("\t")
        if len(row) < 6 or not row[4].isdigit():
            continue
        main_dom = row[1].strip().lstrip(".")
        pat = row[3].strip().strip(".")
        aid = int(row[4])
        match_kind = row[5].strip()
        if not main_dom or not pat or pat.endswith("-") or pat.startswith("-"):
            continue
        if match_kind in ("suffix", "dot-suffix", "prefix", "exact"):
            domains_by_app[aid].append(f"{pat}.{main_dom}")

    for sec_name in ("hookers", "magic"):
        for aid, items in parse_hook_blocks(extract_top_section(text, sec_name)).items():
            payloads_by_app[aid].extend(items)

    return apps_meta, domains_by_app, uris_by_app, payloads_by_app


def classify_for_base(meta: dict) -> int:
    """将 appdpi 新增应用归入底座分类（1..11, 14）与扩展分类（12=AI应用, 13=办公协作, 15=代理VPN）。"""
    gid = meta["group_id"]
    s = f"{meta['name_zh']} {meta['name_en']}".lower()

    # 12 = AI应用
    if any(
        k in s
        for k in (
            "chatgpt", "claude", "deepseek", "kimi", "gemini", "openai", "anthropic",
            "智谱", "通义", "豆包", "文心", "纳米ai", "ai中转", "大模型", "元宝",
            "星流", "vidu", "midjourney", "perplexity", "copilot", "cursor", "trae",
            "qoder", "灵犀", "longcat", "grok", "mistral", "poe", "civitai",
            "huggingface", "ollama", "manus", "coze", "扣子", "讯飞星火", "商汤",
            "百川", "minimax", "海螺ai", "可灵", "即梦", "suno",
        )
    ):
        return 12

    # 15 = 代理VPN
    if any(
        k in s
        for k in (
            "vpn", "机场", "v2ray", "trojan", "shadowsocks", "clash", "wireguard",
            "openvpn", "ss节点", "代理", "梯子", "翻墙", "加速", "doh", "socks",
            "psiphon", "tor", "ultrasurf", "freegate", "lantern", "快连", "老王",
            "ikuuu", "sakuracat", "okztwo", "狗急", "赔钱", "金坷垃", "影猫",
            "三毛", "蓝灯", "赛风", "无界", "自由门",
        )
    ):
        return 15

    # 14 = 金融（与底座 #class finance 14 金融 对齐）
    if gid == 1032 or any(
        k in s
        for k in (
            "银行", "证券", "股票", "基金", "期货", "理财", "保险", "财经", "金融",
            "支付", "货币", "钱包", "交易", "虚拟币", "比特币", "以太坊", "数字货币",
            "bank", "wallet", "coin", "btc", "crypto", "metamask", "binance",
            "okx", "coinbase", "stock", "trade", "雪球", "同花顺", "东方财富",
            "大智慧", "万得", "微牛",
        )
    ):
        return 14

    # 13 = 办公协作
    if gid == 1033 or any(
        k in s
        for k in (
            "办公", "文档", "会议", "企业微信", "钉钉", "飞书", "邮箱", "邮件",
            "wps", "office", "teams", "zoom", "webex", "slack", "lark", "notion",
            "salesforce", "jira", "confluence", "gitlab", "bitbucket", "trello",
            "石墨", "腾讯文档", "亿联", "全时", "云视讯", "mail", "exmail",
            "imap", "smtp", "pop3", "erp", "oa", "crm",
        )
    ):
        return 13

    # 9 = 教育
    if any(k in s for k in ("学堂", "学信网", "作业帮", "优学院", "慕课", "教育", "学习", "考试", "题库", "网课", "词典", "翻译")):
        return 9

    # 6 = 招聘
    if any(k in s for k in ("招聘", "求职", "猎聘", "boss直聘", "智联", "拉勾", "前程无忧", "脉脉")):
        return 6

    # 3 = 视频
    if gid == 1027 or any(
        k in s
        for k in (
            "视频", "直播", "影视", "电视", "电影", "动漫", "短剧", "点播", "放映",
            "video", "live", "vod", "movie", "tiktok", "kuaishou", "快手", "皮皮虾",
            "微视", "人人影视", "咪咕视频", "tv", "youtube", "netflix", "twitch", "hulu",
        )
    ):
        return 3

    # 5 = 音乐
    if gid == 1029 or any(
        k in s
        for k in (
            "音乐", "听书", "电台", "音频", "唱吧", "唱鸭", "k歌", "fm", "广播",
            "music", "audio", "radio", "podcast", "荔枝", "蜻蜓", "猫耳", "云听",
            "汽水", "咪咕音乐", "快音", "播客", "spotify", "soundcloud",
        )
    ):
        return 5

    # 2 = 游戏
    if gid == 1031 or any(
        k in s
        for k in (
            "游戏", "手游", "网游", "对战", "电竞", "steam", "wegame", "riot",
            "epic", "暴雪", "战网", "守望先锋", "英雄联盟", "game", "lol", "dnf",
            "pubg", "minecraft", "网吧", "补丁", "roblox",
        )
    ):
        return 2

    # 4 = 购物
    if any(k in s for k in ("购物", "商城", "电商", "超市", "买菜", "团购", "得物", "amazon", "ebay", "etsy", "shop", "mall")):
        return 4

    # 10 = 生活（出行、地图、外卖、旅游、房产、汽车）
    if any(k in s for k in ("外卖", "点评", "打车", "出行", "地图", "旅游", "酒店", "机票", "铁路", "汽车", "房产", "携程", "去哪儿", "飞猪", "高德", "滴滴", "12306", "amap")):
        return 10

    # 7 = 下载
    if gid == 1026 or any(
        k in s
        for k in (
            "下载", "网盘", "云盘", "云存储", "应用商店", "应用市场", "软件商店",
            "系统更新", "固件更新", "更新", "同步", "备份", "传输", "闪传", "文件",
            "pcdn", "p2p", "bt", "torrent", "迅雷", "夸克", "115", "123pan",
            "pikpak", "mega", "drive", "disk", "store", "update", "download", "upload", "上传",
        )
    ):
        return 7

    # 11 = 工具（远程控制、常用系统协议、开发工具）
    if gid == 1025 or any(
        k in s
        for k in (
            "远程", "向日葵", "todesk", "teamviewer", "anydesk", "rustdesk",
            "ultraviewer", "github", "docker", "npm", "pypi", "speedtest", "测速", "dns", "ntp", "snmp", "rdp", "vnc",
        )
    ):
        return 11

    # 1 = 聊天
    if gid in (1028, 1030) or any(
        k in s
        for k in (
            "聊天", "社交", "交友", "婚恋", "论坛", "贴吧", "电话", "语音", "短信",
            "telegram", "discord", "whatsapp", "facebook", "line", "snapchat",
            "zalo", "viber", "kik", "signal", "skype", "chat", "talk", "social",
        )
    ):
        return 1

    # 8 = 常用网站
    return 8


def sanitize_app_name(name: str) -> str:
    cleaned = re.sub(r"[:~\[\];,#]+", " ", name).strip()
    cleaned = re.sub(r"\s+", " ", cleaned)
    if len(cleaned.encode("utf-8")) <= MAX_APP_NAME_BYTES:
        return cleaned
    while len(cleaned.encode("utf-8")) > MAX_APP_NAME_BYTES:
        cleaned = cleaned[:-1]
    return cleaned.strip()


def normalize_domain_pattern(raw: str) -> str | None:
    d = raw.strip().lower()
    if not d:
        return None
    if d.startswith("-"):
        if "." not in d:
            return None
        d = d.split(".", 1)[1]
    d = d.lstrip(".")
    if d.endswith(".") or not d:
        return None
    if any(c.isspace() or c in ";,[]~:#/" for c in d):
        return None
    if "." not in d:
        return None
    if not re.fullmatch(r"[a-z0-9.-]+", d) or re.fullmatch(r"[0-9.]+", d):
        return None

    labels = d.split(".")
    while len(".".join(labels).encode("utf-8")) > MAX_HOST_MATCH_LEN and len(labels) > 2:
        labels.pop(0)
    d = ".".join(labels)

    if len(d) < 5 or len(d.encode("utf-8")) > MAX_HOST_MATCH_LEN:
        return None
    if labels[-1] not in VALID_TLDS:
        return None
    if any(not lb or lb.startswith("-") or lb.endswith("-") for lb in labels):
        return None
    if d in NOISY_DOMAIN_BLACKLIST:
        return None
    return d


def normalize_uri_pattern(raw: str) -> str | None:
    u = raw.strip()
    if not u or len(u) < 4 or len(u.encode("utf-8")) > MAX_URI_MATCH_LEN:
        return None
    if any(c.isspace() or c in ";,[]#" for c in u):
        return None
    if "/" not in u and "?" not in u and "." in u:
        return None
    return u


def deduplicate_and_prune_domains(raw_domains: list[str], max_count: int = 8) -> list[str]:
    normalized: set[str] = set()
    for raw in raw_domains:
        d = normalize_domain_pattern(raw)
        if d:
            normalized.add(d)
    ordered = sorted(normalized, key=lambda x: (x.count("."), len(x), x))
    kept: list[str] = []
    for d in ordered:
        if any(parent in d for parent in kept):
            continue
        kept.append(d)
    return kept[:max_count]


def domain_covered_by_set(domain: str, claimed: set[str]) -> bool:
    """检查域名是否已被已有域名集子串覆盖，或与已有域名存在包含冲突。"""
    if domain in claimed:
        return True
    for existing in claimed:
        if existing in domain or domain in existing:
            return True
    return False


def build_app_line(
    appid: int,
    name: str,
    domains: list[str],
    raw_uris: list[str],
    raw_payloads: list[tuple[str, list[tuple[int, int]]]],
) -> tuple[str | None, list[str]]:
    candidates: list[FeatureItem] = []
    for d in domains:
        candidates.append(FeatureItem(protocol="tcp", domain=d))

    if not candidates:
        seen_u: set[str] = set()
        for ru in raw_uris:
            u = normalize_uri_pattern(ru)
            if u and u not in seen_u:
                seen_u.add(u)
                candidates.append(FeatureItem(protocol="tcp", uri=u))
                if len(seen_u) >= 6:
                    break
        seen_p: set[tuple[str, tuple[tuple[int, int], ...]]] = set()
        for proto, pairs in raw_payloads:
            key = (proto, tuple(pairs))
            if key in seen_p:
                continue
            seen_p.add(key)
            candidates.append(FeatureItem(protocol=proto, payload=pairs))
            if len(seen_p) >= 4:
                break

    kept: list[FeatureItem] = []
    used_domains: list[str] = []
    used = len(f"{appid}~{name}:[]".encode("utf-8"))
    for feat in candidates[:16]:
        ft = feat.to_text()
        flen = len(ft.encode("utf-8"))
        if flen > MAX_FEATURE_STR_LEN or "#" in ft:
            continue
        if len(feat.domain.encode("utf-8")) > MAX_HOST_MATCH_LEN:
            continue
        if len(feat.uri.encode("utf-8")) > MAX_URI_MATCH_LEN:
            continue
        payload_str = "|".join(f"{pos}:{val:02x}" for pos, val in feat.payload)
        if len(payload_str.encode("utf-8")) > MAX_DICT_LEN:
            continue
        extra = flen + (1 if kept else 0)
        if used + extra > MAX_FEATURE_LINE_LEN:
            break
        kept.append(feat)
        if feat.domain:
            used_domains.append(feat.domain)
        used += extra

    if not kept:
        return None, []
    return f"{appid}~{name}:[{','.join(f.to_text() for f in kept)}]", used_domains


def validate_feature_plaintext(text: str) -> tuple[bool, list[str], dict]:
    errors: list[str] = []
    version = ""
    fmt = ""
    classes_seen: dict[int, str] = {}
    seen_ids: set[int] = set()
    current_class = 0
    by_class: dict[int, int] = defaultdict(int)
    dom_cnt = uri_cnt = pay_cnt = 0
    max_dom_len = 0

    for lineno, line in enumerate(text.splitlines(), 1):
        if not line:
            continue
        if line.startswith("#version "):
            version = line.split(None, 1)[1].strip()
            continue
        if line.startswith("#format "):
            fmt = line.split(None, 1)[1].strip()
            continue
        if line.startswith("#class "):
            parts = line.split()
            if len(parts) != 4 or not parts[2].isdigit():
                errors.append(f"L{lineno}: #class 格式非法: {line}")
                continue
            cid = int(parts[2])
            if not (1 <= cid <= MAX_APP_TYPE):
                errors.append(f"L{lineno}: class_id 超出 1..{MAX_APP_TYPE}: {cid}")
            if len(parts[3].encode("utf-8")) > 31:
                errors.append(f"L{lineno}: 分类名超 31 字节: {parts[3]}")
            classes_seen[cid] = parts[3]
            current_class = cid
            continue
        if line.startswith("#"):
            continue
        if "#" in line:
            errors.append(f"L{lineno}: 应用行含 '#'，会被 OAF 跳过")
            continue
        if len(line.encode("utf-8")) >= 799:
            errors.append(f"L{lineno}: 行长超过 798 字节")
            continue
        if ":[" not in line or not line.endswith("]"):
            errors.append(f"L{lineno}: 缺少 ':[...]' 结构")
            continue
        hdr, body = line.split(":[", 1)
        body = body[:-1]
        if "~" not in hdr:
            errors.append(f"L{lineno}: 缺少 '~'")
            continue
        id_s, _name = hdr.split("~", 1)
        if not id_s.strip().isdigit():
            errors.append(f"L{lineno}: 非法 appid: {id_s}")
            continue
        appid = int(id_s.strip())
        cid = appid // 1000
        suffix = appid % 1000
        if cid != current_class:
            errors.append(f"L{lineno}: appid={appid} 所属分类 {cid} 与当前 #class {current_class} 不一致")
        if not (1 <= suffix <= 899):
            errors.append(f"L{lineno}: 内置 appid={appid} 后缀应落在 1..899")
        if appid in seen_ids:
            errors.append(f"L{lineno}: 重复 appid({appid})")
        seen_ids.add(appid)
        by_class[cid] += 1

        feats = body.split(",")
        if not feats or not body:
            errors.append(f"L{lineno}: 空特征")
            continue
        for ft in feats:
            if len(ft.encode("utf-8")) > MAX_FEATURE_STR_LEN:
                errors.append(f"L{lineno}: 单条特征超 {MAX_FEATURE_STR_LEN} 字节: {ft}")
            cols = ft.split(";")
            if len(cols) >= 6:
                if len(cols[0].encode("utf-8")) > 15:
                    errors.append(f"L{lineno}: proto 超 15 字节: {cols[0]}")
                if len(cols[1].encode("utf-8")) > 15 or len(cols[2].encode("utf-8")) > 15:
                    errors.append(f"L{lineno}: 端口段超 15 字节: {ft}")
                dlen = len(cols[3].encode("utf-8"))
                if dlen > MAX_HOST_MATCH_LEN:
                    errors.append(f"L{lineno}: host_url 超 {MAX_HOST_MATCH_LEN} 字节(触发 oaf.ko 栈溢出!): {cols[3]}")
                max_dom_len = max(max_dom_len, dlen)
                if len(cols[4].encode("utf-8")) > 127:
                    errors.append(f"L{lineno}: request_url 超 127 字节: {cols[4]}")
                if len(cols[5].encode("utf-8")) > MAX_DICT_LEN:
                    errors.append(f"L{lineno}: dict 超 {MAX_DICT_LEN} 字节: {cols[5]}")
                if cols[3]:
                    dom_cnt += 1
                elif cols[4]:
                    uri_cnt += 1
                elif cols[5]:
                    pay_cnt += 1

    if not version:
        errors.append("缺少 #version 头")
    if fmt != FEATURE_DATA_FORMAT:
        errors.append(f"#format 必须为 {FEATURE_DATA_FORMAT}，当前为 {fmt!r}")
    if len(seen_ids) > MAX_SUPPORT_APP_NUM:
        errors.append(f"总应用数 {len(seen_ids)} 超出 MAX_SUPPORT_APP_NUM={MAX_SUPPORT_APP_NUM}")

    stats = {
        "version": version,
        "format": fmt,
        "apps": len(seen_ids),
        "classes": len(classes_seen),
        "class_names": classes_seen,
        "by_class": dict(by_class),
        "domains": dom_cnt,
        "uris": uri_cnt,
        "payloads": pay_cnt,
        "max_dom_len": max_dom_len,
    }
    return len(errors) == 0, errors, stats


def load_text(path: str | None, fetch: bool, url: str) -> str:
    if fetch:
        print(f"正在下载规则库: {url}", file=sys.stderr)
        with urllib.request.urlopen(url, timeout=30) as resp:
            return resp.read().decode("utf-8")
    if not path:
        raise SystemExit("请指定 --rulepack <本地路径> 或 --fetch。")
    return Path(path).read_text(encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description="以 orig_26.06.10.bin 为底座融合 appdpi.rulepack 生成 OAF feature.bin")
    ap.add_argument("--base-bin", default=str(DEFAULT_BASE_BIN), help=f"底座特征库路径（默认 {DEFAULT_BASE_BIN}）")
    ap.add_argument("--rulepack", help="本地 appdpi.rulepack 文件路径")
    ap.add_argument("--fetch", action="store_true", help="从 GitHub 拉取最新 appdpi.rulepack")
    ap.add_argument("--url", default=DEFAULT_RULEPACK_URL, help="自定义 rulepack 下载地址")
    ap.add_argument("--version", default="", help="写入 #version 的版本号（默认按当天日期生成）")
    ap.add_argument("--max-apps", type=int, default=MAX_BASE_APPS, help=f"最大内置应用数（默认 {MAX_BASE_APPS}，预留 {RESERVED_CUSTOM_SLOTS} 自定义槽位）")
    ap.add_argument("-o", "--output", default=str(DEFAULT_OUT_BIN), help=f"输出 feature.bin 路径（默认 {DEFAULT_OUT_BIN}）")
    ap.add_argument("--plain-out", help="可选：同时导出明文配置文件")
    ap.add_argument("--verify", help="校验指定的 feature.bin")
    ap.add_argument("--dump", help="解密并打印指定的 feature.bin 明文")
    args = ap.parse_args()

    if args.dump:
        print(decrypt_feature_bin(Path(args.dump).read_bytes()))
        return 0

    if args.verify:
        plain = decrypt_feature_bin(Path(args.verify).read_bytes())
        ok, errs, st = validate_feature_plaintext(plain)
        if ok:
            print(
                f"校验通过：{args.verify} | version={st['version']} format={st['format']} | "
                f"分类={st['classes']} 应用={st['apps']}/{MAX_SUPPORT_APP_NUM} "
                f"最大域名={st['max_dom_len']}B (预留自定义槽位 {MAX_SUPPORT_APP_NUM - st['apps']})"
            )
            return 0
        print(f"校验失败（{len(errs)} 处错误）：", file=sys.stderr)
        for e in errs[:30]:
            print(f"  - {e}", file=sys.stderr)
        return 1

    max_apps = min(max(1, args.max_apps), MAX_SUPPORT_APP_NUM)
    base_path = Path(args.base_bin)
    if not base_path.is_file():
        raise SystemExit(f"找不到底座特征库: {base_path}")

    # 1. 加载底座 orig_26.06.10.bin
    base_classes, base_entries, global_claimed_domains = parse_base_bin(base_path.read_bytes())
    all_classes = list(base_classes)
    existing_cids = {c[0] for c in all_classes}
    for ec in EXTRA_CLASSES:
        if ec[0] not in existing_cids:
            all_classes.append(ec)
            existing_cids.add(ec[0])
    all_classes.sort(key=lambda x: x[0])

    entries_by_class: dict[int, list[AppEntry]] = defaultdict(list)
    used_ids: set[int] = set()
    claimed_name_keys: set[str] = set()
    next_suffix: dict[int, int] = {cid: 1 for cid, _, _ in all_classes}

    for e in base_entries:
        entries_by_class[e.class_id].append(e)
        used_ids.add(e.appid)
        claimed_name_keys.update(canonical_name_keys(e.name))
        next_suffix[e.class_id] = max(next_suffix[e.class_id], (e.appid % 1000) + 1)

    base_count = len(base_entries)
    total_count = base_count

    # 2. 解析 appdpi.rulepack 并执行三层去重
    rp_text = load_text(args.rulepack, args.fetch, args.url)
    apps_meta, domains_by_app, uris_by_app, payloads_by_app = parse_rulepack(rp_text)

    dedup_by_name = 0
    dedup_by_domain = 0
    candidates = []

    for aid, meta in apps_meta.items():
        name = sanitize_app_name(meta["name_zh"])
        if not name:
            continue
        nkeys = canonical_name_keys(name, meta["name_en"])
        # 第 1 层去重：应用名 / 别名与底座重合
        if nkeys & claimed_name_keys:
            dedup_by_name += 1
            continue

        raw_d = domains_by_app.get(aid, [])
        raw_u = uris_by_app.get(aid, [])
        raw_p = payloads_by_app.get(aid, [])
        clean_d = deduplicate_and_prune_domains(raw_d, max_count=6)
        clean_u = [u for u in raw_u if normalize_uri_pattern(u)]

        if clean_d:
            # 第 2 层去重：若该应用的域名有任一核心域名已落在底座中，视为底座已收录的同产品
            overlap = [d for d in clean_d if domain_covered_by_set(d, global_claimed_domains)]
            if overlap and len(overlap) * 2 >= len(clean_d):
                dedup_by_domain += 1
                continue
            tier, score = 3, len(clean_d)
        elif clean_u:
            tier, score = 2, len(clean_u)
        elif raw_p:
            tier, score = 1, len(raw_p)
        else:
            continue

        cid = classify_for_base(meta)
        candidates.append((tier, score, cid, aid, name, nkeys, clean_d, raw_u, raw_p))

    # 优先收录特征更丰富、更有价值的域名应用
    candidates.sort(key=lambda x: (-x[0], -x[1], x[2], x[3]))

    def alloc_id(cid: int) -> int | None:
        s = next_suffix[cid]
        while cid * 1000 + s in used_ids and s <= 899:
            s += 1
        if s > 899:
            return None
        next_suffix[cid] = s + 1
        return cid * 1000 + s

    added_count = 0
    skipped_by_cap = 0

    for _tier, _score, cid, _aid, name, nkeys, clean_d, raw_u, raw_p in candidates:
        if nkeys & claimed_name_keys:
            dedup_by_name += 1
            continue

        # 第 3 层去重：全局域名去重（剔除已被底座或前序高优新增应用占用的域名）
        unique_d = [d for d in clean_d if not domain_covered_by_set(d, global_claimed_domains)]
        if clean_d and not unique_d:
            dedup_by_domain += 1
            continue

        if total_count >= max_apps:
            skipped_by_cap += 1
            continue

        appid = alloc_id(cid)
        if appid is None:
            skipped_by_cap += 1
            continue

        line, used_doms = build_app_line(appid, name, unique_d, raw_u, raw_p)
        if not line:
            continue

        entries_by_class[cid].append(AppEntry(appid=appid, class_id=cid, name=name, raw_line=line, is_base=False))
        used_ids.add(appid)
        claimed_name_keys.update(nkeys)
        global_claimed_domains.update(used_doms)
        total_count += 1
        added_count += 1

    # 3. 组装标准 OAF v4.0 明文
    ver_str = args.version.strip() or f"{dt.date.today().strftime('%y.%m.%d')}-merged"
    out_lines = [
        f"#version {ver_str}",
        f"#format {FEATURE_DATA_FORMAT}",
        "#type 0",
        "#free 1",
        "#id name:[proto;sport;dport;host url;request;dict;search str;ignore]",
    ]
    for cid, key, cname in all_classes:
        items = entries_by_class.get(cid, [])
        if not items:
            continue
        out_lines.append(f"#class {key} {cid} {cname}")
        # 底座应用保持原有顺序，新增应用按 appid 排在后面
        base_part = [it for it in items if it.is_base]
        new_part = sorted((it for it in items if not it.is_base), key=lambda x: x.appid)
        for it in base_part + new_part:
            out_lines.append(it.raw_line)

    plaintext = "\n".join(out_lines) + "\n"
    ok, errs, st = validate_feature_plaintext(plaintext)
    if not ok:
        print(f"内部明文校验失败（{len(errs)} 处）：", file=sys.stderr)
        for e in errs[:25]:
            print(f"  - {e}", file=sys.stderr)
        return 1

    blob = encrypt_feature_bin(plaintext)
    out_path = Path(args.output)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(blob)

    if args.plain_out:
        Path(args.plain_out).write_text(plaintext, encoding="utf-8")

    if decrypt_feature_bin(out_path.read_bytes()) != plaintext:
        raise RuntimeError("回环解密内容不一致！")

    cname_map = {c[0]: c[2] for c in all_classes}
    dist = ", ".join(f"{cname_map[cid]}:{st['by_class'].get(cid, 0)}" for cid, _, _ in all_classes if st["by_class"].get(cid, 0))
    print(
        f"已生成 {out_path} ({len(blob) / 1024:.1f} KB) | version={ver_str} format={FEATURE_DATA_FORMAT}\n"
        f"构成：底座去重保留 {base_count} 个 + appdpi 补缺新增 {added_count} 个 = 共 {st['apps']} 个应用（预留自定义 {MAX_SUPPORT_APP_NUM - st['apps']} 个）\n"
        f"去重统计：按应用名/别名跳过 {dedup_by_name} 个，按域名重合跳过 {dedup_by_domain} 个，因容量上限跳过 {skipped_by_cap} 个\n"
        f"特征总计：{st['domains'] + st['uris'] + st['payloads']} 条（域名:{st['domains']}, URI:{st['uris']}, 载荷:{st['payloads']}；最大域名长度 {st['max_dom_len']}B）\n"
        f"分类分布：{dist}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
