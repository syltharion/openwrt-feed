#!/usr/bin/env python3
"""按缓存族保留最新 N 份 CI 缓存，清理旧版本缓存（参考 QiuSimons/OpenWrt-Add）。"""

import argparse
import json
import os
import re
import urllib.error
import urllib.parse
import urllib.request
from collections import defaultdict

# 仅清理本仓库 build-feed.yml 拥有的缓存前缀，绝不触碰其它缓存或分支；
# 按架构分组（不包含 OpenWrt 版本号），确保小版本升级（如 25.12.7 -> 25.12.8）后旧版本缓存一并清理。
KEY_PATTERNS = [
    re.compile(r"(?P<family>sdk-v1-[A-Za-z0-9._-]+-(?:x86-64|rockchip-armv8))-[0-9][0-9A-Za-z._-]*"),
    re.compile(r"(?P<family>sdk-dl-v1-(?:x86_64|aarch64_generic))-[0-9][0-9A-Za-z._-]*-[0-9a-f]{40,64}"),
    re.compile(r"(?P<family>feed-apks-v1-(?:x86_64|aarch64_generic))-[0-9][0-9A-Za-z._-]*-[0-9a-f]{40}(?:-[0-9]+)?"),
]


def cache_family(key: str) -> str | None:
    for pattern in KEY_PATTERNS:
        match = pattern.fullmatch(key)
        if match:
            return match.group("family")
    return None


def select_obsolete(caches: list[dict], ref: str, keep: int = 1) -> list[dict]:
    if keep < 1:
        raise ValueError("keep must be at least 1")
    groups: dict[str, list[dict]] = defaultdict(list)
    for entry in caches:
        family = cache_family(entry["key"])
        if entry["ref"] == ref and family:
            groups[family].append(entry)
    obsolete: list[dict] = []
    for _family, entries in sorted(groups.items()):
        entries.sort(key=lambda e: (e["created_at"], e["id"]), reverse=True)
        obsolete.extend(entries[keep:])
    return obsolete


class GitHubCacheAPI:
    def __init__(self, repository: str, token: str):
        if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repository):
            raise ValueError("repository must be owner/name")
        self.base = f"https://api.github.com/repos/{repository}/actions/caches"
        self.headers = {
            "Accept": "application/vnd.github+json",
            "Authorization": f"Bearer {token}",
            "X-GitHub-Api-Version": "2022-11-28",
            "User-Agent": "openwrt-feed-cache-cleanup",
        }

    def request(self, suffix: str, method: str = "GET"):
        req = urllib.request.Request(self.base + suffix, headers=self.headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                body = resp.read()
                return json.loads(body) if body else None
        except urllib.error.HTTPError as err:
            if method == "DELETE" and err.code == 404:
                return None
            raise

    def list_caches(self, ref: str) -> list[dict]:
        caches: dict[int, dict] = {}
        page = 1
        while True:
            query = urllib.parse.urlencode({"ref": ref, "per_page": 100, "page": page})
            entries = self.request("?" + query)["actions_caches"]
            for entry in entries:
                caches[entry["id"]] = entry
            if len(entries) < 100:
                return list(caches.values())
            page += 1

    def delete(self, cache_id: int) -> None:
        self.request(f"/{int(cache_id)}", method="DELETE")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", default=os.environ.get("GITHUB_REPOSITORY"))
    parser.add_argument("--ref", default=os.environ.get("GITHUB_REF"))
    parser.add_argument("--keep", type=int, default=1)
    parser.add_argument("--apply", action="store_true", help="执行删除（默认仅预览）")
    args = parser.parse_args()
    token = os.environ.get("GH_TOKEN")
    if not args.repo or not args.ref or not token or args.keep < 1:
        parser.error("--repo, --ref, GH_TOKEN and --keep >= 1 are required")

    api = GitHubCacheAPI(args.repo, token)
    obsolete = select_obsolete(api.list_caches(args.ref), args.ref, args.keep)
    total_mib = sum(e["size_in_bytes"] for e in obsolete) / (1024 * 1024)
    print(f"{'Deleting' if args.apply else 'Would delete'} {len(obsolete)} old caches ({total_mib:.1f} MiB); keeping {args.keep} per family on {args.ref}")
    for entry in obsolete:
        print(f"  {entry['id']} {entry['key']} ({entry['size_in_bytes'] / (1024 * 1024):.1f} MiB)", flush=True)
        if args.apply:
            api.delete(entry["id"])


if __name__ == "__main__":
    main()
