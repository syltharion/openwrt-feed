#!/usr/bin/env python3
"""OpenWrt Feed 包清单闸门与增量产物回填（参考 QiuSimons/OpenWrt-Add）。

功能：
1. 对比预期包清单 (--expected) 与本次实际产出的 .apk 目录 (--apk-dir)；
2. 若个别包本次编译/下载失败，优先从同架构、同 OpenWrt 版本的上一版缓存 (--fallback-dir)
   中回填，防止线上 feed 掉包，同时输出 ::warning:: 提醒；
3. 将本次完整有效的 .apk 同步回写到 --fallback-dir（同包名自动替换旧版，避免缓存膨胀）；
4. 仅当「预期包一个都未产出」或开启 --strict 且仍有未覆盖包时退出非零，拒绝发布空/残缺源。
"""

import argparse
import pathlib
import re
import shutil
import sys

APK_NAME_RE = re.compile(r"^(?P<pkg>[A-Za-z0-9._+-]+)-(?P<ver>[0-9][A-Za-z0-9._~+-]*)\.apk$")


def load_list(path: str) -> list[str]:
    p = pathlib.Path(path)
    if not p.is_file():
        return []
    seen = set()
    items = []
    for raw in p.read_text(encoding="utf-8").splitlines():
        line = raw.split("#", 1)[0].strip()
        if line and line not in seen:
            seen.add(line)
            items.append(line)
    return items


def find_apks_for_pkg(directory: pathlib.Path, package: str) -> list[pathlib.Path]:
    if not directory or not directory.is_dir():
        return []
    prefix_dash = f"{package}-"
    prefix_under = f"{package}_"
    matches = []
    for f in directory.glob("*.apk"):
        if not f.is_file() or f.stat().st_size == 0:
            continue
        name = f.name
        if (name.startswith(prefix_dash) and name[len(prefix_dash):len(prefix_dash) + 1].isdigit()) or name.startswith(prefix_under):
            matches.append(f)
    return sorted(matches, key=lambda x: (x.stat().st_mtime, x.name))


def pkg_name_from_apk(filename: str) -> str | None:
    m = APK_NAME_RE.match(filename)
    if m:
        return m.group("pkg")
    if "_" in filename and filename.endswith(".apk"):
        return filename.split("_", 1)[0]
    return None


def sync_fallback_cache(apk_dir: pathlib.Path, fallback_dir: pathlib.Path) -> None:
    fallback_dir.mkdir(parents=True, exist_ok=True)
    for apk in sorted(apk_dir.glob("*.apk")):
        if not apk.is_file() or apk.stat().st_size == 0:
            continue
        pkg = pkg_name_from_apk(apk.name)
        if pkg:
            for old in find_apks_for_pkg(fallback_dir, pkg):
                if old.name != apk.name:
                    old.unlink(missing_ok=True)
        shutil.copy2(apk, fallback_dir / apk.name)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--expected", required=True, help="预期包清单文件（每行一个包名）")
    ap.add_argument("--apk-dir", required=True, help="本次产出的 .apk 目录")
    ap.add_argument("--fallback-dir", default="", help="上一版成功产物缓存目录（同架构+同 OpenWrt 版本）")
    ap.add_argument("--strict", action="store_true", help="严格模式：任意预期包缺失（且无回填）即失败")
    args = ap.parse_args()

    expected = load_list(args.expected)
    if not expected:
        print(f"::error::预期包清单为空或不存在: {args.expected}")
        return 1

    apk_dir = pathlib.Path(args.apk_dir)
    apk_dir.mkdir(parents=True, exist_ok=True)
    fallback_dir = pathlib.Path(args.fallback_dir) if args.fallback_dir else None

    fresh, carried, missing = [], [], []
    for pkg in expected:
        if find_apks_for_pkg(apk_dir, pkg):
            fresh.append(pkg)
            continue

        fb_matches = find_apks_for_pkg(fallback_dir, pkg) if fallback_dir else []
        if fb_matches:
            chosen = fb_matches[-1]
            dst = apk_dir / chosen.name
            if not dst.exists():
                shutil.copy2(chosen, dst)
            carried.append(f"{pkg} ({chosen.name})")
        else:
            missing.append(pkg)

    covered = len(fresh) + len(carried)
    print(f"预期包数: {len(expected)}  本次产出: {len(fresh)}  缓存回填: {len(carried)}  缺失: {len(missing)}")

    if carried:
        print("::warning::以下包本次构建/下载失败，已从上一版同版本缓存回填: " + ", ".join(carried))
    if missing:
        print("::warning::以下包本次未产出且无可用缓存回填: " + ", ".join(missing))

    if covered == 0:
        print("::error::预期包一个都未产出，拒绝发布空软件源")
        return 1

    if args.strict and missing:
        print("::error::严格模式下存在未产出包: " + ", ".join(missing))
        return 1

    if fallback_dir is not None:
        sync_fallback_cache(apk_dir, fallback_dir)

    print("manifest 闸门校验通过")
    return 0


if __name__ == "__main__":
    sys.exit(main())
