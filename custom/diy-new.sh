#!/bin/bash
# ============================================================================
# FZS 5GCPE P5 (MT7981B, 单 GMAC0 + MT7531 DSA, USB/5G 模组作 WAN)
#
# 目标：解决「单 LAN 口 + USB 5G 模组」下 HNAT 不 BIND、只能软转发被限速的问题。
#
# 方案：直接切到 tcpqueue/immortalwrt-openfi6c-25.12:25.12
#       （chasey-dev 25.12 的下游，已合入 5119 稀疏 GMAC 回送修正、USB WAN
#        自动识别、hnat-detect/rxppd 桥接，2026-09-12 实机验证 USB HNAT 可用）。
#       这样 5119 不用自己移植，extdev 自研回送层整段废弃（它是给主线 mtk_ppe
#       写的，叠到 mtk_hnat 树上会无限复位）。
#
# 为什么在 diy.sh 里切树：workflow 的 env REPO_URL 固定 chasey-dev，本轮要求
# 「只改 custom/diy.sh，其他不变」，所以由脚本在 Load custom feeds 阶段完成切换。
# 之后 workflow 照常 feeds update / mv custom/0.config -> .config / make defconfig。
#
# sonic fullcone 已放弃：本树原生 package/network/utils/fullconenat-nft 提供
# kmod-nft-fullcone，fw4 的 001-firewall4-add-support-for-fullcone-nat.patch
# 在 root/etc/config/firewall 里自带 option fullcone 1（默认开启），LuCI 防火墙
# 页面有原生总开关。因此 diy.sh 不删包、不换补丁、不叠加 sonic 任何内容。
# 注意：本补丁把 flow_offloading / flow_offloading_hw 设为 0 是刻意的——
# mt798x 的加速引擎由 luci-app-turboacc-mtk 的 fastpath=mediatek_hnat 接管
# （luci.turboacc 明确 hasFLOWOFFLOADING=false），WED/WHNAT 由 kconfig 提供。
#
# 仓库文件（custom/d.txt、f.txt、n.txt、0.config、workflow）全部不改；
# 脚本只在编译工作区里生成/改写源码树文件。
# ============================================================================
set -e

SRC="$GITHUB_WORKSPACE/custom"
DTS_DIR="target/linux/mediatek/dts"
MK="target/linux/mediatek/image/filogic.mk"
NET="target/linux/mediatek/filogic/base-files/etc/board.d/02_network"
DTS="$DTS_DIR/mt7981b-fzs-5gcpe-p5.dts"
BF="target/linux/mediatek/filogic/base-files"

# 「已经切到 OpenFi 6C 下游树」的判定标记（chasey-dev 原树没有这两个文件）
P5119="target/linux/mediatek/patches-6.12/999-zzz-5119-mtk-eth-fix-recirculation-on-sparse-gmac-boards.patch"
DOC_USB_HNAT="docs/openfi6c-usb-hnat.md"

OPENFI_URL="https://github.com/tcpqueue/immortalwrt-openfi6c-25.12.git"
OPENFI_BRANCH="25.12"
# 排障开关：设 OPENFI_SWITCH=0 可留在 workflow 克隆的原树（仅调试用）
OPENFI_SWITCH="${OPENFI_SWITCH:-1}"

# ---- 0. 切树 --------------------------------------------------------------
if [ -f "$P5119" ] && [ -f "$DOC_USB_HNAT" ]; then
    echo "[switch] already on OpenFi 6C downstream tree (5119 + usb-hnat doc present)"
else
    [ "$OPENFI_SWITCH" = "1" ] || {
        echo "[switch] FATAL: OPENFI_SWITCH=0 but 5119 / usb-hnat doc missing" >&2; exit 1; }
    echo "[switch] chasey-dev -> tcpqueue/immortalwrt-openfi6c-25.12:$OPENFI_BRANCH ..."

    TOP="$(git rev-parse --show-toplevel)" || {
        echo "[switch] FATAL: not inside a git worktree" >&2; exit 1; }
    cd "$TOP"

    # 不加 --filter：该 remote 不是 promisor，fetch 会取回该 commit 的全部 tree/blob，
    # 之后 checkout 才能在 --filter=blob:none 的部分克隆上正常工作。
    git remote remove openfi 2>/dev/null || true
    git remote add openfi "$OPENFI_URL"
    git -c remote.openfi.promisor=false \
        -c remote.openfi.partialclonefilter= \
        fetch --depth=1 --no-tags openfi "$OPENFI_BRANCH"
    git checkout -f --detach FETCH_HEAD

    [ -f "$P5119" ] && [ -f "$DOC_USB_HNAT" ] || {
        echo "[switch] FATAL: switch finished but 5119 / usb-hnat doc not found" >&2; exit 1; }
    echo "[switch] done: HEAD=$(git log -1 --format=%h) 5119=OK"
fi

# 切树后的树完整性检查（fail-fast，别带着半套源码往下编）
for f in "$MK" "$NET" \
         "$P5119" \
         "target/linux/mediatek/patches-6.12/999-zzz-5110-net-mediatek-mtk_eth_soc-support-rx-ppd-redirect.patch" \
         "target/linux/mediatek/patches-6.12/999-zzz-5116-mtk-hnat-bypass-ge-ppd-carrier.patch" \
         "target/linux/mediatek/patches-6.12/999-zzz-5003-dts-mtk-mt7981b-hnat-enable-mtkhnat.patch" \
         "target/linux/mediatek/files-6.12/drivers/net/ethernet/mediatek/mtk_hnat/hnat.c" \
         "package/mtk/applications/hnat-detect/Makefile" \
         "package/mtk/applications/luci-app-turboacc-mtk/Makefile" \
         "package/mtk/drivers/mt_wifi/Makefile" \
         "package/network/config/firewall4/patches/001-firewall4-add-support-for-fullcone-nat.patch" \
         "package/network/utils/fullconenat-nft/Makefile" \
         "package/base-files/files/bin/config_generate"; do
    [ -f "$f" ] || { echo "[switch] FATAL: missing $f" >&2; exit 1; }
done
echo "[switch] tree sanity OK (hnat / 5119 / turboacc / mt_wifi / fullcone)"

# ---- 1. 原有 P5 定制：管理 IP 与品牌名 ------------------------------------
# 用 Python 原地改写而不是 sed -i，避免 runner 上偶发的属主告警。
python3 - <<'PY'
import pathlib
p = pathlib.Path("package/base-files/files/bin/config_generate")
s = p.read_text()
s = s.replace("192.168.1.1", "192.168.6.1").replace("ImmortalWrt", "FZSWrt")
p.write_text(s)

# diy.sh 跑在 feeds update 之前，feeds/ 尚不存在时静默跳过
p = pathlib.Path("feeds/luci/collections/luci/Makefile")
if p.is_file():
    p.write_text(p.read_text().replace("luci-theme-argon", "luci-theme-bootstrap"))
PY

# ---- 2. 机型 DTS + image 定义 ---------------------------------------------
mkdir -p "$DTS_DIR"
cp "$SRC/d.txt" "$DTS"

# 单 GMAC 拓扑的 hnat 属性覆盖。
# 999-zzz-5003 给 mt7981b.dtsi 的默认是为双 GMAC 机型写的：
#   mtketh-wan="eth1"（P5 没有 eth1）/ mtketh-lan="lan" / max-gmac=<2>
# P5 是 mac@0 + MT7531 DSA：eth0 是 CPU conduit，唯一实体口 label="lan"，
# WAN 是 USB 模组（走 ext-devices-prefix）。照 OpenFi 6C 的做法把硬件
# WAN/LAN2 设成不匹配任何网卡名的 "/"，PPD 指向真实存在的 GMAC eth0。
# 5112 前缀匹配的注册路径会按 DT compatible 排除真 GMAC，"eth" 前缀安全。
cat >> "$DTS" <<'DTS_EOF'

/* FZS 5GCPE P5: single GMAC0 + MT7531 DSA, USB/5G module as WAN.
 * Override the dual-GMAC defaults from 999-zzz-5003. The 5119 patch in this
 * tree handles QDMA/WDMA recirculation on boards with sparse/absent GMAC0.
 * WAN/LAN2 are placeholders: the Linux WAN is the USB external device and is
 * handled by ext-devices-prefix + rxppd, not by a hardware WAN GMAC. */
&hnat {
	mtketh-wan = "/";
	mtketh-lan2 = "/";
	mtketh-ppd = "eth0";
	ext-devices-prefix = "wwan", "usb", "rmnet", "eth";
	status = "okay";
};
DTS_EOF

grep -q "define Device/fzs_5gcpe-p5" "$MK" || cat "$SRC/f.txt" >> "$MK"

# ---- 3. 02_network：P5 分支插在默认「*)」之前 -----------------------------
# 旧脚本用 s.index("\tesac") 插入，结果落在「*)」之后被兜底吞掉 —— 那正是
# 之前「拿不到 IP / 进不了后台」的根因。这里定位「\t*)」那一行本身。
# 同时把 n.txt 里的 DSA「wan」改成 USB ext 占位「usb0」：否则 fw4 的 NAT
# zone 里看不到外部设备，hnat-detect 不会把 rxppd 加进 br-lan，整条
# USB→PPE 学习链断掉，就只剩 CPU 软转发（限速）。
python3 - "$SRC/n.txt" "$NET" <<'PY'
import re, sys

frag, target = sys.argv[1], sys.argv[2]
raw = [l.strip() for l in open(frag).read().splitlines() if l.strip()]
if not raw or "fzs,5gcpe-p5)" not in raw[0]:
    sys.exit("[p5] unexpected n.txt fragment")

lines = []
for l in raw:
    if l.startswith("ucidef_set_interfaces_lan_wan"):
        l = 'ucidef_set_interfaces_lan_wan "lan" "usb0"'
    lines.append(l)

block = "\t" + lines[0] + "\n" + "".join("\t\t" + l + "\n" for l in lines[1:])

s = open(target).read()
if "fzs,5gcpe-p5)" not in s:
    start = s.index("mediatek_setup_interfaces()")
    end = s.index("\tesac", start)
    m = re.search(r"^[ \t]*\*\)[ \t]*$", s[start:end], re.M)
    if not m:
        sys.exit("[p5] cannot locate default '*)' branch in 02_network")
    pos = start + m.start()          # 默认分支这一行的行首
    s = s[:pos] + block + s[pos:]
open(target, "w").write(s)

# 写入后立即校验：P5 必须在默认分支之前，且默认分支仍然唯一可兜底
s = open(target).read()
p5 = s.index("fzs,5gcpe-p5)")
dflt = s.index("\t*)", p5)
if dflt <= p5:
    sys.exit("[p5] branch inserted after the default case")
if 'ucidef_set_interfaces_lan_wan "lan" "usb0"' not in s:
    sys.exit("[p5] WAN is not bound to the USB external device")
print("[p5] 02_network: branch before '*)', LAN=lan WAN=usb0(placeholder)")
PY
chmod +x "$NET"
sh -n "$NET"

# ---- 4. USB WAN 自动识别（P5 版，照搬 OpenFi 6C 的已验证机制）--------------
# 02_network 只给出 usb0 占位；模组实际可能叫 usb0 / wwan0 / eth1 / rmnet0。
# 首启 uci-defaults 打开自动识别，init.d + net hotplug 在模组出现后纠正
# network.wan.device。手动改过 WAN 设备或协议后自动让出控制权（保护 qmodem）。
mkdir -p "$BF/etc/uci-defaults" "$BF/etc/init.d" "$BF/etc/hotplug.d/net" "$BF/usr/sbin"

cat > "$BF/etc/uci-defaults/96-fzs-usb-wan" <<'UCI_EOF'
#!/bin/sh
[ "$(cat /tmp/sysinfo/board_name 2>/dev/null)" = 'fzs,5gcpe-p5' ] || exit 0
/etc/init.d/fzs-usb-wan enable

# Only initialize the new profile. Existing custom uplinks (e.g. qmodem) keep
# their settings: if the protocol is no longer DHCP we do nothing at all.
case "$(uci -q get network.wan.device)" in
    ''|usb0|wan)
        case "$(uci -q get network.wan.proto)" in ''|dhcp) ;; *) exit 0;; esac
        uci set network.wan=interface
        uci set network.wan.device='usb0'
        uci set network.wan.proto='dhcp'
        uci set network.wan.fzs_usb_auto='1'
        uci set network.wan.fzs_usb_device='usb0'
        uci set network.wan6=interface
        uci set network.wan6.device='@wan'
        uci set network.wan6.proto='dhcpv6'
        uci commit network
        ;;
esac
exit 0
UCI_EOF

cat > "$BF/etc/init.d/fzs-usb-wan" <<'INIT_EOF'
#!/bin/sh /etc/rc.common
START=19
boot() {
    /usr/sbin/fzs-usb-wan boot
}
start() {
    /usr/sbin/fzs-usb-wan
}
INIT_EOF

cat > "$BF/usr/sbin/fzs-usb-wan" <<'SBIN_EOF'
#!/bin/sh
[ "$(cat /tmp/sysinfo/board_name 2>/dev/null)" = 'fzs,5gcpe-p5' ] || exit 0
lock=/var/run/fzs-usb-wan.lock
mkdir "$lock" 2>/dev/null || exit 0
trap 'rmdir "$lock"' EXIT
[ "$(uci -q get network.wan.fzs_usb_auto)" = 1 ] || exit 0

current=$(uci -q get network.wan.device)
managed=$(uci -q get network.wan.fzs_usb_device)
# A manual device change relinquishes automatic selection (qmodem etc.).
[ "$current" = "$managed" ] || exit 0

is_usb_wan() {
    local n="$1" d
    case "$n" in
        eth0|lo|br-*|lan*|wan*|rxppd*) return 1 ;;
        usb*|wwan*|rmnet*|eth[1-9]*) ;;
        *) return 1 ;;
    esac
    d=$(readlink -f "/sys/class/net/$n/device" 2>/dev/null)
    case "$d" in */usb[0-9]*/*) ;; *) return 1 ;; esac
    # Exclude real SoC GMACs (5112 prefix match does the same in kernel).
    if grep -q "mediatek,eth-mac" "/sys/class/net/$n/of_node/compatible" 2>/dev/null; then
        return 1
    fi
    return 0
}

# Placeholder already resolved to a real USB device -> nothing to do.
is_usb_wan "$current" && exit 0

for path in /sys/class/net/*; do
    candidate=${path##*/}
    is_usb_wan "$candidate" || continue
    uci set "network.wan.device=$candidate"
    uci set "network.wan.fzs_usb_device=$candidate"
    uci commit network
    logger -t fzs-usb-wan "WAN device: $candidate"
    # During boot network has not started; later hotplug needs a reload.
    [ "$1" = boot ] || ubus call network reload >/dev/null 2>&1
    break
done
exit 0
SBIN_EOF

cat > "$BF/etc/hotplug.d/net/20-fzs-usb-wan" <<'HOT_EOF'
#!/bin/sh
[ "$ACTION" = add ] || exit 0
/usr/sbin/fzs-usb-wan
HOT_EOF

chmod +x "$BF/etc/uci-defaults/96-fzs-usb-wan" "$BF/etc/init.d/fzs-usb-wan" \
         "$BF/usr/sbin/fzs-usb-wan" "$BF/etc/hotplug.d/net/20-fzs-usb-wan"

# ---- 5. 自检 ---------------------------------------------------------------
for f in "$BF/etc/uci-defaults/96-fzs-usb-wan" "$BF/etc/init.d/fzs-usb-wan" \
         "$BF/usr/sbin/fzs-usb-wan" "$BF/etc/hotplug.d/net/20-fzs-usb-wan"; do
    [ -x "$f" ] || { echo "[p5] FATAL: $f missing or not executable" >&2; exit 1; }
    sh -n "$f" || { echo "[p5] FATAL: syntax error in $f" >&2; exit 1; }
done

grep -q 'mtketh-wan = "/"' "$DTS"   || { echo "[p5] FATAL: hnat WAN placeholder missing" >&2; exit 1; }
grep -q 'mtketh-lan2 = "/"' "$DTS"  || { echo "[p5] FATAL: hnat LAN2 placeholder missing" >&2; exit 1; }
grep -q 'mtketh-ppd = "eth0"' "$DTS" || { echo "[p5] FATAL: hnat PPD not bound to eth0" >&2; exit 1; }
grep -q 'ext-devices-prefix' "$DTS" || { echo "[p5] FATAL: ext-devices-prefix missing" >&2; exit 1; }
grep -q 'define Device/fzs_5gcpe-p5' "$MK" || { echo "[p5] FATAL: image profile missing" >&2; exit 1; }
grep -q 'fzs,5gcpe-p5)' "$NET" || { echo "[p5] FATAL: board.d branch missing" >&2; exit 1; }

# 只读确认 .config 侧的关键项（不改仓库里的 custom/0.config）
CFG="$GITHUB_WORKSPACE/custom/0.config"
if [ -f "$CFG" ]; then
    for sym in CONFIG_PACKAGE_kmod-mediatek_hnat CONFIG_PACKAGE_kmod-nft-fullcone \
               CONFIG_PACKAGE_hnat-detect CONFIG_PACKAGE_luci-app-turboacc-mtk \
               CONFIG_PACKAGE_kmod-mt_wifi CONFIG_MTK_WHNAT_SUPPORT; do
        if ! grep -q "^$sym=" "$CFG"; then
            echo "[p5] WARN: $sym not set in custom/0.config" >&2
        fi
    done
fi

echo "[p5] done: dts + filogic.mk + 02_network + usb-wan auto-detect"
echo "[p5] fullcone = tree-native kmod-nft-fullcone (fw4 001 defaults fullcone=1)"
echo "[p5] HNAT = fastpath mediatek_hnat + 5119 + rxppd (hnat-detect)"
echo "[p5] verify after flash:"
echo "  ls /sys/class/net/br-lan/brif/        # 必须含 rxppd"
echo "  cat /sys/kernel/debug/hnat/external_interface"
echo "  cat /sys/kernel/debug/hnat/hnat_entry | head   # 打流时看 BIND"
echo "  uci get firewall.@defaults[0].fullcone         # 应为 1"
