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


# ==============================================================================
# 把 n.txt 注入 02_network 的 mediatek_setup_interfaces()
#
# 旧版失效原因（已用 openwrt-25.12-flowoffload-mtwifi 的真实 02_network 复现）：
#   上游 02_network 第 248 行是 "\t*)" 通配分支，第 251 行是 "\tesac"。
#   旧脚本以 s.index("\tesac", start) 为插入点，结果把 fzs,5gcpe-p5 分支
#   插到了 *) 之后。shell 的 case 按书写顺序匹配，*) 先命中任何 board，
#   后面的自定义分支成为不可达代码 —— 文件里看得到、语法也合法，但运行时永不生效。
#
# 修正：定位 mediatek_setup_interfaces() 内的 "\t*)"，把分支插到它之前；
#       找不到通配分支时才退回插到 esac 之前。
#       同时做自愈：若发现旧版误插在 *) 之后的分支，先删除再重新注入。
# ==============================================================================
python3 - "$SRC/n.txt" "$NET" <<'PY'
import sys

frag, target = sys.argv[1], sys.argv[2]
TAG = "[p5:net]"

# 1) 读入 n.txt，统一缩进：case 分支标签 1 个 tab，分支体 2 个 tab
lines = [l.rstrip() for l in open(frag).read().splitlines() if l.strip()]
if not lines:
    sys.exit(TAG + " n.txt 为空")
marker = lines[0].lstrip()
lines = ["\t" + lines[0].lstrip()] + ["\t\t" + l.lstrip() for l in lines[1:]]
block = "".join(l + "\n" for l in lines)

s = open(target).read()

# 2) 只在 mediatek_setup_interfaces() 的 case 范围内操作
try:
    start = s.index("mediatek_setup_interfaces()")
    esac = s.index("\tesac", start)
except ValueError:
    sys.exit(TAG + " 02_network 结构变化：找不到 mediatek_setup_interfaces() 或 \\tesac")

wildcard = s.find("\t*)", start, esac)
insert_at = wildcard if wildcard >= 0 else esac

# 3) 幂等 + 自愈
if marker in s:
    p = s.index(marker)
    line_start = s.rfind("\n", 0, p) + 1
    if start <= line_start < insert_at:
        print(TAG + " 分支已位于 *) 通配之前，跳过注入")
        sys.exit(0)
    # 旧版误插在 *) 之后（或其它位置）：连同分支体一并删除后重新注入
    end = s.find("\t\t;;\n", line_start)
    if end < 0:
        sys.exit(TAG + " 无法定位旧的 " + marker + " 分支结束标记")
    s = s[:line_start] + s[end + len("\t\t;;\n"):]
    print(TAG + " 已移除旧版误插在 *) 之后的分支")
    start = s.index("mediatek_setup_interfaces()")
    esac = s.index("\tesac", start)
    wildcard = s.find("\t*)", start, esac)
    insert_at = wildcard if wildcard >= 0 else esac

# 4) 注入
s = s[:insert_at] + block + s[insert_at:]
open(target, "w").write(s)

# 5) 落盘自检：新分支必须排在 *) 之前
w = s.find("\t*)", start)
if w >= 0 and not (start <= s.index(marker, start) < w):
    sys.exit(TAG + " 注入位置校验失败")
print(TAG + " 已注入到 mediatek_setup_interfaces() 的 *) 通配分支之前")
PY

# 注入后校验 shell 语法，缩进/分支写错能当场暴露，不用等到刷机后才发现
sh -n "$NET" || { echo "::error::[p5:net] 02_network 语法检查失败"; exit 1; }
chmod +x "$NET"
echo "[p5:net] 02_network 语法检查通过"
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
