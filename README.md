# OpenWrt 25.12 Custom APK Feed

独立的 OpenWrt 25.12 APK 软件源仓库，用于统一构建、收集并签名自定义插件，通过 GitHub Pages 对外发布（与 `QiuSimons/OpenWrt-Add` 模式一致），供 YAOF 固件构建与路由器端 `apk upgrade` 直接使用。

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
| 本地打包为 APK | `adguardhome-bin` | `packages/adguardhome-bin` 打包官方预编译二进制至 `/usr/bin/AdGuardHome/AdGuardHome` |
| 预编译 APK | `lucky`, `luci-app-lucky`, `luci-i18n-lucky-zh-cn` | 本仓库 GitHub Release `prebuilt-lucky-v3.8.1`（镜像官方 v3.8.1 APK，避免国内 CDN 拦截） |
| 预编译 APK | `luci-app-adguardhome-tk`, `luci-i18n-adguardhome-tk-zh-cn` | GitHub Releases 预编译 APK |
| 预编译 APK | `mwan3`, `luci-app-mwan3` | GitHub Releases 预编译 APK |
| 预编译 APK | `mosdns`, `luci-app-mosdns`, `luci-i18n-mosdns-zh-cn` | GitHub Releases 预编译压缩包 |

## 首次初始化步骤

### 1. 创建 GitHub 仓库并推送代码

在 GitHub 创建仓库 `syltharion/openwrt-feed`（Public，以便 GitHub Pages 免费访问），然后在本目录执行：

```bash
git init -b main
git add .
git commit -m "feat: initial OpenWrt 25.12 custom APK feed"
git remote add origin git@github.com:syltharion/openwrt-feed.git
git push -u origin main
```

### 2. 开启 GitHub Pages

进入仓库 **Settings → Pages → Build and deployment**：
- **Source** 选择 **GitHub Actions**。

### 3. 配置持久化签名密钥（强烈推荐）

在本地生成一把 ECDSA 签名私钥：

```bash
openssl ecparam -name prime256v1 -genkey -noout -out openwrt-feed-private.pem
```

将 `openwrt-feed-private.pem` 的完整内容（包含 `-----BEGIN EC PRIVATE KEY-----` 到 `-----END EC PRIVATE KEY-----`）添加到 GitHub 仓库的：
**Settings → Secrets and variables → Actions → New repository secret**，名称填 `APK_SIGNING_KEY`。

> 配置持久化密钥后，每次重建 Feed 公钥保持不变，已刷机路由器可直接 `apk update && apk upgrade` 升级插件；未配置时工作流也会临时生成密钥确保首次构建成功。

### 4. 触发构建

在 **Actions → Build and Publish APK Feed** 手动点击 **Run workflow**（或推送至 `main` 自动触发）。完成后访问 `https://syltharion.github.io/openwrt-feed/` 确认索引页生效，即可触发 YAOF 构建固件。

## 日常维护

- **新增预编译插件**（如 `lucky`）：只需在 `config/feeds.conf` 添加 `apk-url` / `apk-release` / `apk-tarball` 行，并在 YAOF 的 `custom/packages.feed` 中加上对应包名。
- **新增源码编译插件**：在 `config/feeds.conf` 添加 `src-git` / `pkg-git` / `pkg-sparse`，在 `config/packages.conf` 添加编译目标，再在 YAOF 的 `custom/packages.feed` 中加上对应包名。
