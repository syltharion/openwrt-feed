# OpenWrt 25.12 Custom APK Feed

独立的 OpenWrt 25.12 APK 软件源仓库，用于统一构建、收集并签名自定义插件，通过 GitHub Pages 对外发布（参考 `QiuSimons/OpenWrt-Add` 构建与缓存机制），供 YAOF 固件构建与路由器端 `apk upgrade` 直接使用。

## 发布的软件源结构

- **公钥**：`https://syltharion.github.io/openwrt-feed/keys/openwrt-feed.pem`
- **x86_64 源**：`https://syltharion.github.io/openwrt-feed/x86_64/packages.adb`
- **aarch64_generic 源**：`https://syltharion.github.io/openwrt-feed/aarch64_generic/packages.adb`

## 包含的插件

| 类别 | 包名 | 获取方式 |
| :--- | :--- | :--- |
| 源码编译 | `kmod-oaf`, `appfilter`, `luci-app-oaf`, `luci-i18n-oaf-zh-cn` | OpenWrt SDK 编译 |
| 源码编译 | `vlmcsd`, `luci-app-vlmcsd`, `luci-i18n-vlmcsd-zh-cn` | OpenWrt SDK 编译 |
| 本地打包为 APK | `luci-i18n-mwan3-custom-zh-cn` | `packages/luci-i18n-mwan3-custom-zh-cn` 编译 `.po -> .lmo` |
| 本地打包为 APK | `luci-app-3cat`, `luci-i18n-3cat-zh-cn` | `packages/luci-app-3cat`（兼容 OpenWrt 25.12 `fwtool.transformHostHints`，高版本覆盖上游损坏包） |
| 本地打包为 APK | `adguardhome-bin` | `packages/adguardhome-bin` 打包官方预编译二进制至 `/usr/bin/AdGuardHome/AdGuardHome` |
| 本地打包为 APK | `frpc`, `frps` | `packages/frpc` & `packages/frps` 打包官方 `fatedier/frp` 静态二进制 + OpenWrt 官方配置与启动脚本 |
| 预编译 APK | `luci-app-adguardhome-tk`, `luci-i18n-adguardhome-tk-zh-cn` | GitHub Releases 预编译 APK |
| 预编译 APK | `mwan3`, `luci-app-mwan3` | GitHub Releases 预编译 APK |
| 预编译 APK | `mosdns`, `luci-app-mosdns`, `luci-i18n-mosdns-zh-cn` | GitHub Releases 预编译压缩包 |
| 预编译 APK | `ddns-go`, `luci-app-ddns-go`, `luci-i18n-ddns-go-zh-cn` | GitHub Releases 预编译压缩包 |
| 预编译 APK | `luci-app-cloudflarespeedtest`, `luci-i18n-cloudflarespeedtest-zh-cn` | GitHub Releases 预编译 APK |

## 构建与容错机制（参考 OpenWrt-Add）

- **OpenWrt SDK 缓存**（`sdk-v1-*`）：按架构与 OpenWrt 完整版本号缓存官方 SDK 压缩包，首次下载成功后立即保存，后续运行秒级复用。
- **源码下载缓存**（`sdk-dl-v1-*`）：缓存 SDK `dl/` 目录，减少重复拉取上游源码包。
- **同名包版本对齐**（`scripts/fix-colliding-release.sh`）：源码编译前自动比对 OpenWrt 官方源同名包，版本相同时将 `PKG_RELEASE` 提升到 `上游 + 1`，防止 `apk` 选错上游包；同时检测预编译 APK 版本是否落后于上游并告警。
- **清单闸门与增量回填**（`scripts/verify-manifest.py` + `feed-apks-v1-*`）：任意预期包缺失一律失败红叉并拒绝发布；`push` 与默认手动触发要求全部包本次新鲜产出，仅每周定时重编（或手动勾选 `allow_fallback`）允许单包抖动时从同架构、同 OpenWrt 版本的上一版缓存回填保活。
- **索引容错与签名校验**（`scripts/publish-index.sh`）：`apk mkndx` 遇损坏 `.apk` 自动剔除重试，并通过公钥强制验证 `packages.adb` 签名。
- **自动清理旧缓存**（`scripts/prune-actions-cache.py`）：每次运行结束后按缓存族仅保留最新 1 份，防止 Actions 缓存膨胀。

## 日常维护

- **新增预编译插件**：在 `config/feeds.conf` 添加 `apk-url` / `apk-release` / `apk-tarball` 行，并在 YAOF 的 `custom/packages.conf` 中加上对应 `!pkg` 必填包名。
- **新增源码编译插件**：在 `config/feeds.conf` 添加 `src-git` / `pkg-git` / `pkg-sparse`，在 `config/packages.conf` 添加编译目标，再在 YAOF 的 `custom/packages.conf` 中加上对应 `!pkg` 必填包名。
- **持久化签名密钥**：在仓库 Secrets 配置 `APK_SIGNING_KEY`（ECDSA 私钥 PEM），确保每次重建公钥不变，已刷机路由器可直接 `apk update && apk upgrade`。
- **维护 OAF 合并特征库（`oaf/`）**：`oaf/feature.bin` 以 `oaf/orig_26.06.10.bin` 为底座融合去重 `appdpi.rulepack` 生成，编译 `appfilter` 时由 `scripts/build-packages.sh` 自动注入至 `/etc/fwxd/feature.bin`。同步上游规则库更新只需执行：
  ```bash
  python3 oaf/build_feature_bin.py --fetch
  python3 oaf/build_feature_bin.py --verify oaf/feature.bin
  ```
