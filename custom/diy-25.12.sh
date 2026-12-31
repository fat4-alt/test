#!/bin/bash
set -e

SRC="$GITHUB_WORKSPACE/custom"
DTS_DIR="target/linux/mediatek/dts"
MK="target/linux/mediatek/image/filogic.mk"
NET="target/linux/mediatek/filogic/base-files/etc/board.d/02_network"


sed -i 's/192.168.1.1/192.168.6.1/g' package/base-files/files/bin/config_generate
sed -i 's/ImmortalWrt/FZSWrt/g' package/base-files/files/bin/config_generate

if [ -f feeds/luci/collections/luci/Makefile ]; then
    sed -i 's/luci-theme-argon/luci-theme-bootstrap/g' feeds/luci/collections/luci/Makefile
fi


mkdir -p "$DTS_DIR"
cp "$SRC/d.txt" "$DTS_DIR/mt7981b-fzs-5gcpe-p5.dts"


grep -q "define Device/fzs_5gcpe-p5" "$MK" || cat "$SRC/f.txt" >> "$MK"


python3 - "$SRC/n.txt" "$NET" <<'PY'
import sys
frag, target = sys.argv[1], sys.argv[2]

lines = [l.rstrip() for l in open(frag).read().splitlines() if l.strip()]
if not lines[0].startswith("\t"):
    lines[0] = "\t" + lines[0].lstrip()
    lines[1:] = ["\t\t" + l.lstrip() for l in lines[1:]]
block = "".join(l + "\n" for l in lines)
s = open(target).read()
if "fzs,5gcpe-p5)" not in s:
    start = s.index("mediatek_setup_interfaces()")
    pos = s.index("\tesac", start)
    s = s[:pos] + block + s[pos:]
open(target, "w").write(s)
PY
chmod +x "$NET"

echo "[p5] injected from $SRC : dts + filogic.mk + 02_network"


TAG="[p5:datconf]"


if [ ! -f include/toplevel.mk ]; then
    echo "::error::${TAG} 当前目录不是 OpenWrt 源码根目录：$PWD"
    exit 1
fi

PKG="datconf-6bb733f7.tar.bz2"
PKG_SHA256="c1632b1950407e731c8a36b14d50d6e04bed7e7218938283e06e16ac9050d20b"
DL_DIR="dl"
DL_FILE="${DL_DIR}/${PKG}"


MIRRORS=(
    "https://cdn.jsdelivr.net/gh/padavanonly/immortalwrt-mt798x-6.6@mt798x-mt799x-6.6-mtwifi/dl/${PKG}"
    "https://raw.githubusercontent.com/padavanonly/immortalwrt-mt798x-6.6/mt798x-mt799x-6.6-mtwifi/dl/${PKG}"
    "https://github.com/padavanonly/immortalwrt-mt798x-6.6/raw/refs/heads/mt798x-mt799x-6.6-mtwifi/dl/${PKG}"
)

verify_pkg() {
    [ -s "${DL_FILE}" ] || return 1
    local got
    got="$(sha256sum "${DL_FILE}" | awk '{print $1}')"
    if [ "${got}" != "${PKG_SHA256}" ]; then
        echo "${TAG} sha256 不匹配：期望 ${PKG_SHA256}，实际 ${got}"
        return 1
    fi
    
    bzip2 -t "${DL_FILE}" 2>/dev/null || return 1
    return 0
}

mkdir -p "${DL_DIR}"


DATCONF_MAKEFILE="package/mtk/applications/datconf/Makefile"
if [ -f "${DATCONF_MAKEFILE}" ]; then
    REQ_REV="$(sed -n 's/^PKG_REVISION:=//p' "${DATCONF_MAKEFILE}" | head -n 1)"
    if [ -n "${REQ_REV}" ] && [ "${REQ_REV}" != "6bb733f7" ]; then
        echo "::warning::${TAG} Makefile 现要求 datconf-${REQ_REV}.tar.bz2，请同步更新 PKG / PKG_SHA256 / MIRRORS"
    fi
fi

if verify_pkg; then
    echo "${TAG} ${PKG} 已存在且完整，跳过下载"
else
    echo "${TAG} ${DL_FILE} 缺失或不完整，开始补齐…"
    ok=0
    for url in "${MIRRORS[@]}"; do
        echo "${TAG} 尝试：${url}"
        rm -f "${DL_FILE}"
        if curl -fsSL --retry 3 --retry-delay 3 --connect-timeout 20 --max-time 600 \
                -o "${DL_FILE}" "${url}" && verify_pkg; then
            ok=1
            echo "${TAG} 下载并校验成功"
            break
        fi
        echo "${TAG} 该源失败，换下一个"
    done
    if [ "${ok}" -ne 1 ]; then
        rm -f "${DL_FILE}"
        echo "::error::${TAG} 无法获取 ${PKG}，请手动放入 ${PWD}/${DL_DIR}/ 后重试"
        exit 1
    fi
fi

echo "${TAG} 文件信息：$(ls -l "${DL_FILE}")"
echo "${TAG} sha256：$(sha256sum "${DL_FILE}" | awk '{print $1}')"
echo "${TAG} 包内条目数：$(tar -tjf "${DL_FILE}" | wc -l)"
echo "${TAG} 说明：文件 12798 字节，大于 1024c，不会被 make download 后的『清理 dl 小文件』步骤误删"
echo "${TAG} ready: ${DL_FILE}"
