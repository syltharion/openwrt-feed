#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

TARGET="${1:-}"
SUBTARGET="${2:-}"
VERSION="${3:-}"
OUT_DIR="${4:-}"

if [ -z "$TARGET" ] || [ -z "$SUBTARGET" ] || [ -z "$VERSION" ]; then
    echo "Usage: $0 <TARGET> <SUBTARGET> <VERSION> [OUT_DIR]" >&2
    exit 1
fi

ALLOW_PARTIAL_BUILD="${ALLOW_PARTIAL_BUILD:-0}"
SKIP_FINAL_VERIFY="${SKIP_FINAL_VERIFY:-0}"
SDK_CACHE_DIR="${SDK_CACHE_DIR:-${ROOT_DIR}/.cache/sdk}"
SDK_DL_DIR="${SDK_DL_DIR:-}"

log() {
    printf '[%s] %s\n' "$(date +'%T')" "$*"
}

warn() {
    printf '::warning::[%s] %s\n' "$(date +'%T')" "$*" >&2
}

die() {
    printf '[%s] ERROR: %s\n' "$(date +'%T')" "$*" >&2
    exit 1
}

warn_or_die() {
    if [ "$ALLOW_PARTIAL_BUILD" = "1" ]; then
        warn "$*"
        return 1
    else
        die "$*"
    fi
}

case "$TARGET" in
    x86)
        ARCH="x86_64"
        GOARCH="amd64"
        ;;
    rockchip)
        ARCH="aarch64_generic"
        GOARCH="arm64"
        ;;
    *)
        die "Unsupported target: ${TARGET}"
        ;;
esac

OUT_DIR="${OUT_DIR:-${ROOT_DIR}/dist/${ARCH}}"

normalize_apk_file() {
    local apk_bin="$1"
    local apk_file="$2"
    local dir base meta tmp_adb
    [ -x "$apk_bin" ] && [ -f "$apk_file" ] || return 0
    dir="$(dirname "$apk_file")"
    base="$(basename "$apk_file")"

    meta="$("$apk_bin" adbdump --format json "$apk_file" 2>/dev/null \
        | jq -r '(.info // .packages[0] // empty) | select(.name and .version) | "\(.name)-\(.version).apk"' 2>/dev/null | head -n 1 || true)"

    if [ -z "$meta" ]; then
        tmp_adb="$(mktemp)"
        if "$apk_bin" mkndx --allow-untrusted --output "$tmp_adb" "$apk_file" >/dev/null 2>&1; then
            meta="$("$apk_bin" adbdump --format json "$tmp_adb" 2>/dev/null \
                | jq -r '(.packages[0] // empty) | select(.name and .version) | "\(.name)-\(.version).apk"' 2>/dev/null | head -n 1 || true)"
        fi
        rm -f "$tmp_adb"
    fi

    if [ -n "$meta" ] && [ "$meta" != "$base" ]; then
        log "Renaming APK to canonical name: ${base} -> ${meta}"
        mv -f "$apk_file" "${dir}/${meta}"
    fi
}

resolve_github_tag() {
    local repo="$1"
    local tag="$2"
    if [ "$tag" = "latest" ]; then
        tag="$(curl -fsSI --retry 3 --retry-delay 2 "https://github.com/${repo}/releases/latest" \
            | grep -i '^location:' | head -n 1 | tr -d '\r' | sed -E 's|.*/tag/([^[:space:]]+).*|\1|' || true)"
        [ -n "$tag" ] || return 1
    fi
    printf '%s\n' "$tag"
}

FEEDS_CONF="${ROOT_DIR}/config/feeds.conf"
PKGS_CONF="${ROOT_DIR}/config/packages.conf"

mkdir -p "$OUT_DIR" "$SDK_CACHE_DIR"
OUT_DIR="$(cd "$OUT_DIR" && pwd)"
SDK_CACHE_DIR="$(cd "$SDK_CACHE_DIR" && pwd)"
rm -rf "${OUT_DIR:?}"/*

read_active_lines() {
    local file="$1"
    [ -f "$file" ] || return 0
    grep -vE '^[[:space:]]*(#|$)' "$file" || true
}

FEED_LINES="$(read_active_lines "$FEEDS_CONF")"
PKG_LINES="$(read_active_lines "$PKGS_CONF")"

if [ -z "$FEED_LINES" ]; then
    die "No active entries configured in ${FEEDS_CONF}"
fi

WORK_DIR="${ROOT_DIR}/build_sdk_${TARGET}_${SUBTARGET}"
mkdir -p "$WORK_DIR"
MANIFEST_OUT="${MANIFEST_OUT:-${WORK_DIR}/expected-${ARCH}.txt}"

SDK_ARCHIVE="$(find "$SDK_CACHE_DIR" -maxdepth 1 -type f -name "openwrt-sdk-${VERSION}-${TARGET}-${SUBTARGET}_*.tar.zst" | head -n 1 || true)"
if [ -z "$SDK_ARCHIVE" ] || [ ! -s "$SDK_ARCHIVE" ]; then
    SDK_CACHE_DIR="$SDK_CACHE_DIR" bash "${SCRIPT_DIR}/download-sdk.sh" "$TARGET" "$SUBTARGET" "$VERSION"
    SDK_ARCHIVE="$(find "$SDK_CACHE_DIR" -maxdepth 1 -type f -name "openwrt-sdk-${VERSION}-${TARGET}-${SUBTARGET}_*.tar.zst" | head -n 1 || true)"
fi
[ -n "$SDK_ARCHIVE" ] && [ -s "$SDK_ARCHIVE" ] || die "SDK archive not found in ${SDK_CACHE_DIR}"

SDK_FILE="$(basename "$SDK_ARCHIVE")"
SDK_DIR="${WORK_DIR}/${SDK_FILE%.tar.zst}"

if [ ! -d "$SDK_DIR" ]; then
    log "Extracting SDK: ${SDK_ARCHIVE}"
    tar --zstd -xf "$SDK_ARCHIVE" -C "$WORK_DIR"
fi

[ -d "$SDK_DIR" ] || die "Extracted SDK directory not found: ${SDK_DIR}"

if [ -n "$SDK_DL_DIR" ]; then
    mkdir -p "$SDK_DL_DIR"
    SDK_DL_DIR="$(cd "$SDK_DL_DIR" && pwd)"
    rm -rf "${SDK_DIR}/dl"
    ln -sfn "$SDK_DL_DIR" "${SDK_DIR}/dl"
    log "Linked SDK dl cache: ${SDK_DIR}/dl -> ${SDK_DL_DIR}"
fi

cd "$SDK_DIR"

HOST_APK="${SDK_DIR}/staging_dir/host/bin/apk"
[ -x "$HOST_APK" ] || die "Host apk binary not found in SDK: ${HOST_APK}"

if [ -n "${EXPORT_APK_TOOL_DIR:-}" ]; then
    mkdir -p "$EXPORT_APK_TOOL_DIR"
    tmp_apk_stage="$(mktemp -d)"
    mkdir -p "${tmp_apk_stage}/bin" "${tmp_apk_stage}/lib"
    cp -af "$HOST_APK" "${tmp_apk_stage}/bin/apk"
    if [ -f "${SDK_DIR}/staging_dir/host/bin/.apk.bin" ]; then
        cp -af "${SDK_DIR}/staging_dir/host/bin/.apk.bin" "${tmp_apk_stage}/bin/.apk.bin"
    fi
    if [ -d "${SDK_DIR}/staging_dir/host/lib" ]; then
        find "${SDK_DIR}/staging_dir/host/lib" -maxdepth 1 \( -type f -o -type l \) -name '*.so*' \
            -exec cp -af {} "${tmp_apk_stage}/lib/" \;
    fi
    "${tmp_apk_stage}/bin/apk" --version || die "Staged apk tool failed self-test"
    tar -czf "${EXPORT_APK_TOOL_DIR}/apk-tool.tar.gz" -C "$tmp_apk_stage" .
    rm -rf "$tmp_apk_stage"
    log "Exported self-tested host apk tarball to ${EXPORT_APK_TOOL_DIR}/apk-tool.tar.gz"
fi

cp -f feeds.conf.default feeds.conf
CUSTOM_FEEDS=()
RELEASE_PKGS=()
CUSTOM_SRC_DIR="${SDK_DIR}/custom-src"
HAS_LOCAL_CUSTOM_FEED=0
rm -rf "$CUSTOM_SRC_DIR"

while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    read -r -a ftokens <<< "$line"
    feed_type="${ftokens[0]}"

    case "$feed_type" in
        src-git|src-git-full|src-link)
            feed_name="${ftokens[1]:-}"
            [ -n "$feed_name" ] || die "Invalid feed line in ${FEEDS_CONF}: ${line}"
            printf '%s\n' "$line" >> feeds.conf
            CUSTOM_FEEDS+=("$feed_name")
            ;;
        pkg-git)
            [ "${#ftokens[@]}" -ge 3 ] || die "Invalid pkg-git line in ${FEEDS_CONF}: ${line}"
            pkg_dir="${ftokens[1]}"
            url="${ftokens[2]}"
            ref="${ftokens[3]:-}"
            dest="${CUSTOM_SRC_DIR}/${pkg_dir}"
            mkdir -p "$CUSTOM_SRC_DIR"
            rm -rf "$dest"

            log "Fetching pkg-git '${pkg_dir}' from ${url}${ref:+ (${ref})}..."
            if [ -z "$ref" ]; then
                git clone --depth=1 "$url" "$dest" || { warn_or_die "Failed to clone ${url}"; continue; }
            elif [[ "$ref" =~ ^[0-9a-fA-F]{40}$ ]]; then
                git clone "$url" "$dest" && git -C "$dest" checkout "$ref" || { warn_or_die "Failed to checkout ${url}@${ref}"; continue; }
            else
                git clone --depth=1 --branch "$ref" "$url" "$dest" || { warn_or_die "Failed to clone ${url} (${ref})"; continue; }
            fi
            HAS_LOCAL_CUSTOM_FEED=1
            ;;
        pkg-sparse)
            [ "${#ftokens[@]}" -ge 5 ] || die "Invalid pkg-sparse line in ${FEEDS_CONF}: ${line}"
            pkg_dir="${ftokens[1]}"
            url="${ftokens[2]}"
            branch="${ftokens[3]}"
            subdir="${ftokens[4]}"
            commit="${ftokens[5]:-}"
            dest="${CUSTOM_SRC_DIR}/${pkg_dir}"
            mkdir -p "$CUSTOM_SRC_DIR"

            tmp_sparse="$(mktemp -d)"
            sparse_ok=1
            if [ -n "$commit" ]; then
                log "Sparse-cloning '${subdir}' as '${pkg_dir}' from ${url} (${branch}@${commit})..."
                git init -q "$tmp_sparse" \
                    && git -C "$tmp_sparse" remote add origin "$url" \
                    && git -C "$tmp_sparse" sparse-checkout set "$subdir" \
                    && git -C "$tmp_sparse" fetch --depth=1 --filter=blob:none origin "$commit" \
                    && git -C "$tmp_sparse" checkout --detach FETCH_HEAD || sparse_ok=0
            else
                log "Sparse-cloning '${subdir}' as '${pkg_dir}' from ${url} (${branch})..."
                git clone --depth=1 --filter=blob:none --sparse --branch "$branch" "$url" "$tmp_sparse" \
                    && git -C "$tmp_sparse" sparse-checkout set "$subdir" || sparse_ok=0
            fi
            if [ "$sparse_ok" -ne 1 ] || [ ! -d "${tmp_sparse}/${subdir}" ]; then
                rm -rf "$tmp_sparse"
                warn_or_die "Sparse subdir fetch failed: ${subdir} in ${url} (${branch}${commit:+@${commit}})" || continue
            fi
            rm -rf "$dest"
            mv "${tmp_sparse}/${subdir}" "$dest"
            rm -rf "$tmp_sparse"
            HAS_LOCAL_CUSTOM_FEED=1
            ;;
        pkg-local)
            [ "${#ftokens[@]}" -ge 2 ] || die "Invalid pkg-local line in ${FEEDS_CONF}: ${line}"
            pkg_dir="${ftokens[1]}"
            src_pkg="${ROOT_DIR}/packages/${pkg_dir}"
            [ -d "$src_pkg" ] || die "Local package directory not found: ${src_pkg}"
            dest="${CUSTOM_SRC_DIR}/${pkg_dir}"
            mkdir -p "$CUSTOM_SRC_DIR"
            rm -rf "$dest"
            cp -af "$src_pkg" "$dest"
            log "Staged local package '${pkg_dir}'"
            HAS_LOCAL_CUSTOM_FEED=1
            ;;
        bin-pkg)
            [ "${#ftokens[@]}" -ge 7 ] || die "Invalid bin-pkg line in ${FEEDS_CONF}: ${line}"
            pkg_dir="${ftokens[1]}"
            repo="${ftokens[2]}"
            tag="$(resolve_github_tag "$repo" "${ftokens[3]}" || true)"
            [ -n "$tag" ] || { warn_or_die "Failed to resolve tag for ${repo}"; continue; }
            asset_regex="${ftokens[4]//\{ARCH\}/${ARCH}}"
            asset_regex="${asset_regex//\{GOARCH\}/${GOARCH}}"
            tar_member="${ftokens[5]}"
            dest_file_name="${ftokens[6]}"

            src_pkg="${ROOT_DIR}/packages/${pkg_dir}"
            [ -d "$src_pkg" ] || die "Local package template directory not found: ${src_pkg}"

            assets="$(curl -fsSL --retry 3 --retry-delay 2 "https://github.com/${repo}/releases/expanded_assets/${tag}" \
                | grep -oE "href=\"/${repo}/releases/download/[^\"]+\"" \
                | sed -E 's|.*/([^/]+)"$|\1|' | sort -u || true)"
            [ -n "$assets" ] || { warn_or_die "No release assets found in ${repo} release ${tag}"; continue; }

            matched_asset="$(printf '%s\n' "$assets" | grep -E "$asset_regex" | head -n 1 || true)"
            if [ -z "$matched_asset" ]; then
                warn_or_die "No asset matching '${asset_regex}' in ${repo} (${tag})" || continue
            fi

            tar_url="https://github.com/${repo}/releases/download/${tag}/${matched_asset}"
            log "Downloading binary tarball for local package '${pkg_dir}': ${tar_url}"
            tmp_tar_dir="$(mktemp -d)"
            if ! curl -fsSL --retry 3 --retry-delay 2 "$tar_url" -o "${tmp_tar_dir}/${matched_asset}"; then
                rm -rf "$tmp_tar_dir"
                warn_or_die "Failed to download ${tar_url}" || continue
            fi
            tar -xf "${tmp_tar_dir}/${matched_asset}" -C "$tmp_tar_dir"

            if [ ! -f "${tmp_tar_dir}/${tar_member}" ]; then
                rm -rf "$tmp_tar_dir"
                warn_or_die "Expected archive member not found: ${tar_member} in ${tar_url}" || continue
            fi

            dest="${CUSTOM_SRC_DIR}/${pkg_dir}"
            mkdir -p "$CUSTOM_SRC_DIR"
            rm -rf "$dest"
            cp -af "$src_pkg" "$dest"
            mkdir -p "${dest}/files"
            cp -vf "${tmp_tar_dir}/${tar_member}" "${dest}/files/${dest_file_name}"
            chmod 0755 "${dest}/files/${dest_file_name}"
            rm -rf "$tmp_tar_dir"
            [ -s "${dest}/files/${dest_file_name}" ] || { warn_or_die "Extracted binary is empty: ${dest}/files/${dest_file_name}"; continue; }

            clean_ver="${tag#v}"
            if [ -f "${dest}/Makefile" ] && [[ "$clean_ver" =~ ^[0-9] ]]; then
                sed -i -E "s|^PKG_VERSION:=.*|PKG_VERSION:=${clean_ver}|" "${dest}/Makefile"
            fi
            HAS_LOCAL_CUSTOM_FEED=1
            ;;
        apk-release)
            [ "${#ftokens[@]}" -ge 5 ] || die "Invalid apk-release line in ${FEEDS_CONF}: ${line}"
            repo="${ftokens[1]}"
            rpkg="${ftokens[3]}"
            RELEASE_PKGS+=("$rpkg")
            tag="$(resolve_github_tag "$repo" "${ftokens[2]}" || true)"
            [ -n "$tag" ] || { warn_or_die "Failed to resolve tag for ${repo} (${rpkg})"; continue; }
            asset_regex="${ftokens[4]//\{ARCH\}/${ARCH}}"

            assets="$(curl -fsSL --retry 3 --retry-delay 2 "https://github.com/${repo}/releases/expanded_assets/${tag}" \
                | grep -oE "href=\"/${repo}/releases/download/[^\"]+\.apk\"" \
                | sed -E 's|.*/([^/]+)"$|\1|' | sort -u || true)"
            [ -n "$assets" ] || { warn_or_die "No .apk assets found in ${repo} release ${tag} (${rpkg})"; continue; }

            matched_asset="$(printf '%s\n' "$assets" | grep -E "$asset_regex" | head -n 1 || true)"
            if [ -z "$matched_asset" ]; then
                warn_or_die "No .apk asset matching '${asset_regex}' in ${repo} (${tag}) for ${rpkg}" || continue
            fi

            apk_url="https://github.com/${repo}/releases/download/${tag}/${matched_asset}"
            log "Downloading prebuilt release APK (${rpkg}): ${apk_url}"
            if curl -fsSL --retry 3 --retry-delay 2 "$apk_url" -o "${OUT_DIR}/${matched_asset}"; then
                normalize_apk_file "$HOST_APK" "${OUT_DIR}/${matched_asset}"
            else
                rm -f "${OUT_DIR}/${matched_asset}"
                warn_or_die "Failed to download ${apk_url}" || continue
            fi
            ;;
        apk-url)
            [ "${#ftokens[@]}" -ge 3 ] || die "Invalid apk-url line in ${FEEDS_CONF}: ${line}"
            rpkg="${ftokens[1]}"
            RELEASE_PKGS+=("$rpkg")
            apk_url="${ftokens[2]//\{ARCH\}/${ARCH}}"
            apk_base="$(basename "${apk_url%%\?*}")"
            [ -n "$apk_base" ] || die "Invalid apk-url filename in ${FEEDS_CONF}: ${line}"

            log "Downloading direct prebuilt APK (${rpkg}): ${apk_url}"
            if curl -fsSL --retry 3 --retry-delay 2 "$apk_url" -o "${OUT_DIR}/${apk_base}"; then
                normalize_apk_file "$HOST_APK" "${OUT_DIR}/${apk_base}"
            else
                rm -f "${OUT_DIR}/${apk_base}"
                warn_or_die "Failed to download ${apk_url}" || continue
            fi
            ;;
        apk-tarball)
            [ "${#ftokens[@]}" -ge 5 ] || die "Invalid apk-tarball line in ${FEEDS_CONF}: ${line}"
            repo="${ftokens[1]}"
            for rpkg in "${ftokens[@]:4}"; do
                RELEASE_PKGS+=("$rpkg")
            done
            tag="$(resolve_github_tag "$repo" "${ftokens[2]}" || true)"
            [ -n "$tag" ] || { warn_or_die "Failed to resolve tag for ${repo}"; continue; }
            asset_regex="${ftokens[3]//\{ARCH\}/${ARCH}}"

            assets="$(curl -fsSL --retry 3 --retry-delay 2 "https://github.com/${repo}/releases/expanded_assets/${tag}" \
                | grep -oE "href=\"/${repo}/releases/download/[^\"]+\"" \
                | sed -E 's|.*/([^/]+)"$|\1|' | sort -u || true)"
            [ -n "$assets" ] || { warn_or_die "No release assets found in ${repo} release ${tag}"; continue; }

            matched_asset="$(printf '%s\n' "$assets" | grep -E "$asset_regex" | head -n 1 || true)"
            if [ -z "$matched_asset" ]; then
                warn_or_die "No asset matching '${asset_regex}' in ${repo} (${tag})" || continue
            fi

            tar_url="https://github.com/${repo}/releases/download/${tag}/${matched_asset}"
            log "Downloading prebuilt APK tarball: ${tar_url}"
            tmp_tar_dir="$(mktemp -d)"
            if ! curl -fsSL --retry 3 --retry-delay 2 "$tar_url" -o "${tmp_tar_dir}/${matched_asset}"; then
                rm -rf "$tmp_tar_dir"
                warn_or_die "Failed to download ${tar_url}" || continue
            fi
            tar -xf "${tmp_tar_dir}/${matched_asset}" -C "$tmp_tar_dir"

            extracted_count=0
            while IFS= read -r extracted_apk; do
                dest_apk="${OUT_DIR}/$(basename "$extracted_apk")"
                cp -vf "$extracted_apk" "$dest_apk"
                normalize_apk_file "$HOST_APK" "$dest_apk"
                extracted_count=$((extracted_count + 1))
            done < <(find "$tmp_tar_dir" -type f -name '*.apk')
            rm -rf "$tmp_tar_dir"

            [ "$extracted_count" -gt 0 ] || { warn_or_die "No .apk files found inside ${tar_url}"; continue; }
            ;;
        *)
            die "Unsupported feed type in ${FEEDS_CONF}: ${line}"
            ;;
    esac
done <<< "$FEED_LINES"

ALL_PKGS=()

if [ -n "$PKG_LINES" ]; then
    if [ "$HAS_LOCAL_CUSTOM_FEED" -eq 1 ]; then
        for mk in "${CUSTOM_SRC_DIR}"/*/Makefile; do
            [ -f "$mk" ] || continue
            sed -i -E 's|^include[[:space:]]+\.\./\.\./luci\.mk|include $(TOPDIR)/feeds/luci/luci.mk|' "$mk"
        done
        if [ -x "${SCRIPT_DIR}/fix-colliding-release.sh" ]; then
            bash "${SCRIPT_DIR}/fix-colliding-release.sh" \
                --source-dir "$CUSTOM_SRC_DIR" \
                --arch "$ARCH" \
                --version "$VERSION" || true
        fi
        printf 'src-link custom %s\n' "$CUSTOM_SRC_DIR" >> feeds.conf
        CUSTOM_FEEDS+=("custom")
    fi

    log "Updating feeds..."
    ./scripts/feeds update -a

    NORMALIZED_PO=0
    for feed in "${CUSTOM_FEEDS[@]}"; do
        [ -e "feeds/${feed}" ] || continue
        while IFS= read -r po_dir; do
            parent_dir="$(dirname "$po_dir")"
            if [ ! -e "${parent_dir}/zh_Hans" ]; then
                log "Normalizing legacy translation dir: ${po_dir} -> ${parent_dir}/zh_Hans"
                ln -s zh-cn "${parent_dir}/zh_Hans"
                NORMALIZED_PO=1
            fi
        done < <(find -L "feeds/${feed}" -type d -path '*/po/zh-cn')
    done
    if [ "$NORMALIZED_PO" -eq 1 ]; then
        log "Refreshing feed index after normalizing legacy po/zh-cn directories..."
        ./scripts/feeds update -i
    fi

    log "Installing luci-base (for LuCI i18n Kconfig symbols & po2lmo host tool)..."
    ./scripts/feeds install luci-base

    for feed in "${CUSTOM_FEEDS[@]}"; do
        log "Installing feed packages from '${feed}'..."
        ./scripts/feeds install -p "$feed" -a -f
    done

    cat > .config <<'EOF'
CONFIG_USE_APK=y
# CONFIG_ALL_KMODS is not set
# CONFIG_ALL_NONSHARED is not set
# CONFIG_ALL is not set
CONFIG_PACKAGE_luci-base=y
CONFIG_LUCI_LANG_zh_Hans=y
CONFIG_LUCI_LANG_zh-cn=y
EOF

    SPECS=()
    while IFS= read -r line || [ -n "$line" ]; do
        [ -n "$line" ] || continue
        read -r -a tokens <<< "$line"
        [ "${#tokens[@]}" -ge 2 ] || die "Invalid package line in ${PKGS_CONF}: ${line}"

        spec="${tokens[0]}"
        SPECS+=("$spec")

        for pkg in "${tokens[@]:1}"; do
            ALL_PKGS+=("$pkg")
            printf 'CONFIG_PACKAGE_%s=m\n' "$pkg" >> .config
        done
    done <<< "$PKG_LINES"

    log "Running make defconfig..."
    make defconfig

    JOBS="$(nproc 2>/dev/null || echo 4)"
    for spec in "${SPECS[@]}"; do
        feed="${spec%%:*}"
        subdir="${spec#*:}"
        pkg_path="package/feeds/${feed}/${subdir}"
        if [ ! -d "$pkg_path" ]; then
            warn_or_die "Package directory not found: ${pkg_path}" || continue
        fi

        if grep -q 'po2lmo' "${pkg_path}/Makefile" 2>/dev/null && [ ! -x "${SDK_DIR}/staging_dir/hostpkg/bin/po2lmo" ] && [ ! -x "${SDK_DIR}/staging_dir/host/bin/po2lmo" ]; then
            log "Building luci-base host tool (po2lmo)..."
            make package/feeds/luci/luci-base/host/compile -j"$JOBS"
        fi

        log "Compiling ${pkg_path}..."
        if ! make "${pkg_path}/compile" -j"$JOBS"; then
            log "Parallel build failed for ${feed}/${subdir}, retrying with -j1 V=s for diagnostics..."
            if ! make "${pkg_path}/compile" -j1 V=s; then
                warn_or_die "Compilation failed for ${pkg_path}" || continue
            fi
        fi
    done

    log "Collecting compiled .apk packages into ${OUT_DIR}..."
    for feed in "${CUSTOM_FEEDS[@]}"; do
        if [ -d "bin/packages" ]; then
            find "bin/packages" -path "*/${feed}/*.apk" -type f -exec cp -vf {} "$OUT_DIR/" \;
        fi
    done

    SEARCH_DIRS=()
    [ -d "bin/targets/${TARGET}/${SUBTARGET}/packages" ] && SEARCH_DIRS+=("bin/targets/${TARGET}/${SUBTARGET}/packages")
    [ -d "bin/packages" ] && SEARCH_DIRS+=("bin/packages")

    if [ "${#SEARCH_DIRS[@]}" -gt 0 ]; then
        for pkg in "${ALL_PKGS[@]}"; do
            find "${SEARCH_DIRS[@]}" -type f \( -name "${pkg}-[0-9]*.apk" -o -name "${pkg}_*.apk" \) -exec cp -vf {} "$OUT_DIR/" \;
        done
    fi
else
    log "No source-compiled packages configured in ${PKGS_CONF}; using prebuilt APKs only."
fi

for apk_file in "${OUT_DIR}"/*.apk; do
    [ -f "$apk_file" ] && normalize_apk_file "$HOST_APK" "$apk_file"
done

if [ -x "${SCRIPT_DIR}/fix-colliding-release.sh" ]; then
    bash "${SCRIPT_DIR}/fix-colliding-release.sh" \
        --apk-dir "$OUT_DIR" \
        --arch "$ARCH" \
        --version "$VERSION" || true
fi

REQUIRED_PKGS=()
[ "${#ALL_PKGS[@]}" -gt 0 ] && REQUIRED_PKGS+=("${ALL_PKGS[@]}")
[ "${#RELEASE_PKGS[@]}" -gt 0 ] && REQUIRED_PKGS+=("${RELEASE_PKGS[@]}")

mkdir -p "$(dirname "$MANIFEST_OUT")"
printf '%s\n' "${REQUIRED_PKGS[@]}" | awk '!seen[$0]++' > "$MANIFEST_OUT"
log "Wrote expected package manifest (${#REQUIRED_PKGS[@]} entries): ${MANIFEST_OUT}"

if [ "$SKIP_FINAL_VERIFY" != "1" ]; then
    for pkg in "${REQUIRED_PKGS[@]}"; do
        if ! compgen -G "${OUT_DIR}/${pkg}-[0-9]*.apk" >/dev/null && ! compgen -G "${OUT_DIR}/${pkg}_*.apk" >/dev/null; then
            log "Available .apk files in ${OUT_DIR}:"
            ls -la "$OUT_DIR" || true
            die "Missing expected APK for configured package: ${pkg}"
        fi
    done
fi

log "Collected APKs for ${ARCH} (${VERSION}):"
ls -la "$OUT_DIR" || true
