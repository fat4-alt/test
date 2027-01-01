#!/bin/bash
set -e

SRC="$GITHUB_WORKSPACE/custom"
DTS_DIR="target/linux/mediatek/files-5.4/arch/arm64/boot/dts/mediatek"
MK="target/linux/mediatek/image/mt7981.mk"
NET="target/linux/mediatek/mt7981/base-files/etc/board.d/02_network"
SONIC="https://raw.githubusercontent.com/mufeng05/openwrt-sonic-fullcone/master"


sed -i 's/192.168.1.1/192.168.6.1/g' package/base-files/files/bin/config_generate
sed -i 's/ImmortalWrt/FZSWrt/g' package/base-files/files/bin/config_generate

if [ -f feeds/luci/collections/luci/Makefile ]; then
    sed -i 's/luci-theme-argon/luci-theme-bootstrap/g' feeds/luci/collections/luci/Makefile
fi


mkdir -p "$DTS_DIR"
cp "$SRC/d.txt" "$DTS_DIR/mt7981-fzs-5gcpe-p5.dts"


grep -q "define Device/fzs_5gcpe-p5" "$MK" || cat "$SRC/f.txt" >> "$MK"


python3 - "$SRC/n.txt" "$NET" <<'PY'
import sys, re

frag, target = sys.argv[1], sys.argv[2]
LABEL = "fzs,5gcpe-p5)"

# 1) 构造 case 块：只给首行补 tab，其余行保留 n.txt 的原始缩进，
#    rstrip 保证续行符 "\" 是行末最后一个字符，避免续行失效
lines = [l.rstrip() for l in open(frag).read().splitlines() if l.strip()]
if not lines:
    sys.exit("[p5] %s is empty" % frag)
if not lines[0].startswith("\t"):
    lines[0] = "\t" + lines[0].lstrip()
block = "".join(l + "\n" for l in lines)

s = open(target).read()

# 2) 定位 mediatek_setup_interfaces() 内的 case ... esac 区间
m = re.search(r"^[ \t]*mediatek_setup_interfaces\(\)[ \t]*\n", s, re.M)
if not m:
    sys.exit("[p5] mediatek_setup_interfaces() not found in %s" % target)
cs = m.end()
e = re.search(r"^[ \t]*esac[ \t]*$", s[cs:], re.M)
if not e:
    sys.exit("[p5] esac not found after mediatek_setup_interfaces() in %s" % target)
ce = cs + e.start()                      # esac 行起始
body = s[cs:ce]

# 3) 幂等：若已有同名 case，先整块删除（内容以 n.txt 为准），
#    避免"标签存在但内容不符"时静默跳过
bl = body.splitlines(keepends=True)
out, i, removed = [], 0, False
while i < len(bl):
    if re.match(r"^[ \t]*" + re.escape(LABEL) + r"[ \t]*$", bl[i]):
        j = i
        while j < len(bl) and bl[j].strip() != ";;":
            j += 1
        if j >= len(bl):
            sys.exit("[p5] malformed existing %s block (no ;;)" % LABEL)
        removed = True
        i = j + 1
        continue
    out.append(bl[i])
    i += 1
body = "".join(out)

# 4) 插入到默认分支 *) 之前；*) 之后插入的 pattern 永远不会匹配
d = re.search(r"^[ \t]*\*\)[ \t]*$", body, re.M)
at = d.start() if d else len(body)
body = body[:at] + block + body[at:]

new = s[:cs] + body + s[ce:]

# 5) 写回并读回校验，任何异常都让 set -e 显式失败，不静默"不写入"
with open(target, "w") as f:
    f.write(new)

chk = open(target).read()
if block not in chk:
    sys.exit("[p5] verify failed: injected block not found in %s" % target)
st = chk.find("mediatek_setup_interfaces()")
lpos = chk.find(block, st)
esac = re.search(r"^[ \t]*esac[ \t]*$", chk[st:], re.M)
if esac and lpos > st + esac.start():
    sys.exit("[p5] verify failed: case injected after esac")
star = re.search(r"^[ \t]*\*\)[ \t]*$", chk[st:], re.M)
if star and lpos > st + star.start():
    sys.exit("[p5] verify failed: case injected after default *) branch")

print("[p5] 02_network: %s (default branch preserved after our case)" %
      ("replaced existing case" if removed else "injected case"))
PY
chmod +x "$NET"

echo "[p5] applied from $SRC : dts + mt7981.mk + 02_network"

# ---------------------------------------------------------------------
# turboacc-mtk：删除「启用 AP 模式」「HNAT PPE 数量」「全锥形 NAT」选项；
#     移除 LuCI 菜单入口（界面默认不显示），底层 hnat 功能固定默认开启
# ---------------------------------------------------------------------
TA="package/mtk/applications/luci-app-turboacc-mtk"
python3 - "$TA" <<'PY'
import sys

ta = sys.argv[1]

def rep(s, old, new, label):
    c = s.count(old)
    assert c == 1, "%s: expected 1 occurrence, got %d" % (label, c)
    return s.replace(old, new, 1)

def edit(path, fn):
    s = open(path).read()
    open(path, "w").write(fn(s))

def do_js(s):
    if "getFullConeStat" not in s and "Enable AP Mode" not in s and \
       "fastpath_mh_eth_hnat_ppenum" not in s:
        return s
    s = rep(s, """var getFullConeStat = rpc.declare({
	object: 'luci.turboacc',
	method: 'getFullConeStat',
	expect: { '': {} }
});

""", "", "rpc decl")
    s = rep(s, """	return Promise.all([
		L.resolveDefault(getFastPathStat(), {}),
		L.resolveDefault(getFullConeStat(), {}),
		L.resolveDefault(getTCPCCAStat(), {})
	]);""", """	return Promise.all([
		L.resolveDefault(getFastPathStat(), {}),
		L.resolveDefault(getTCPCCAStat(), {})
	]);""", "getServiceStatus")
    s = rep(s, "					var tds = [ 'fastpath_state', 'fullcone_state', 'tcpcca_state' ];",
               "					var tds = [ 'fastpath_state', 'tcpcca_state' ];", "tds")
    s = rep(s, """				E('tr', {}, [
					E('td', { 'width': '33%' }, _('Full Cone NAT')),
					E('td', { 'id': 'fullcone_state' }, E('em', {}, _('Collecting data...')))
				]),
""", "", "status row")
    s = rep(s, "						var ppe_num = parseInt(res[0].PPE_NUM);",
               "						var ppe_num = 1; /* ppe0 only */", "poll ppe_num")
    s = rep(s, "				var ppe_num = parseInt(ppe_stats.PPE_NUM);",
               "				var ppe_num = 1; /* ppe0 only */", "render ppe_num")
    s = rep(s, """		o = s.option(form.Value, 'fastpath_mh_eth_hnat_ap', _('Enable AP Mode'),
			_('Fill in ip to enable AP Mode(reboot needed)'));
		o.optional = true;
		o.depends('fastpath_mh_eth_hnat', '1');
		
""", "", "AP mode option")
    s = rep(s, """		o = s.option(form.ListValue, 'fastpath_mh_eth_hnat_ppenum', _('Number of HNAT PPE'),
			_('Apply this setting after reboot.'));
		o.rmempty = false;
		o.value(1);
		o.value(2);
		o.default = 2;
		o.depends('fastpath_mh_eth_hnat', '1');

""", "", "PPE num option")
    s = rep(s, """		o = s.option(form.ListValue, 'fullcone', _('Full cone NAT'),
			_('Full cone NAT (NAT1) can improve gaming performance effectively.'));
		o.value('0', _('Disable'))
		o.value('2', _('Boardcom_FULLCONE_NAT'));
		o.default = '0';
		o.rmempty = false;

""", "", "fullcone option")
    assert "fullcone" not in s.lower()
    assert "Enable AP Mode" not in s
    assert "Number of HNAT PPE" not in s
    assert "fastpath_mh_eth_hnat_ap" not in s
    assert "fastpath_mh_eth_hnat_ppenum" not in s
    return s

def do_init(s):
    if "available_interfaces" not in s and "nf_conntrack_nat_mode" not in s:
        return s
    s = rep(s, """	local fullcone
	config_get "fullcone" "config" "fullcone" "2"
	echo "$fullcone" > /proc/sys/net/netfilter/nf_conntrack_nat_mode

""", "", "bcm fullcone sysctl")
    s = rep(s, """			config_get "fastpath_mh_eth_hnat_ap" "config" "fastpath_mh_eth_hnat_ap" ""
""", "", "AP config_get")
    s = rep(s, "\t\t\tlocal fastpath_mh_eth_hnat_v6 fastpath_mh_eth_hnat_ap fastpath_mh_eth_hnat_bind_rate",
               "\t\t\tlocal fastpath_mh_eth_hnat_v6 fastpath_mh_eth_hnat_bind_rate", "AP local decl")
    a = s.index('\tavailable_interfaces=""')
    b = s.index('\n}\n\nreload_service()', a)
    s = s[:a] + s[b:]
    assert "available_interfaces" not in s
    assert "nf_conntrack_nat_mode" not in s
    assert "fastpath_mh_eth_hnat_ap" not in s
    return s

def do_rpcd(s):
    if "getFullConeStat" not in s:
        return s
    a = s.index("\tgetFullConeStat = {")
    b = s.index("\tgetTCPCCAStat = {", a)
    s = s[:a] + s[b:]
    assert "getFullConeStat" not in s
    assert "Boardcom" not in s
    return s

def do_ucidefaults(s):
    # 把「探测模块再决定 fastpath」的 if/elif 链换成固定启用 MediaTek HNAT，
    # 避免 mtkhnat.ko 探测失败时 fastpath 被写成 none / fast_classifier。
    if 'elif [ -e "/lib/modules/$kernel_ver/fast-classifier.ko" ]' not in s:
        return s
    a = s.index('kernel_ver="$(uname -r)"')
    b = s.index('uci -q commit "turboacc"', a)
    fixed = """kernel_ver="$(uname -r)"

# Fixed defaults: MediaTek HNAT + ethernet/IPv6 HNAT + 30pps bind threshold.
uci -q set "turboacc.config.fastpath"="mediatek_hnat"
uci -q set "turboacc.config.fastpath_mh_eth_hnat"="1"
uci -q set "turboacc.config.fastpath_mh_eth_hnat_v6"="1"
uci -q set "turboacc.config.fastpath_mh_eth_hnat_macvlan"="0"
uci -q set "turboacc.config.fastpath_mh_eth_hnat_bind_rate"="30"
"""
    s = s[:a] + fixed + s[b:]
    assert "fullcone" not in s
    assert "elif" not in s
    assert 'fastpath"="mediatek_hnat"' in s
    assert 'fastpath_mh_eth_hnat_bind_rate"="30"' in s
    return s

edit(ta + "/htdocs/luci-static/resources/view/turboacc.js", do_js)
edit(ta + "/root/etc/init.d/turboacc", do_init)
edit(ta + "/root/usr/libexec/rpcd/luci.turboacc", do_rpcd)
edit(ta + "/root/etc/uci-defaults/turboacc", do_ucidefaults)
PY
# TurboACC 界面默认不显示：移除 LuCI 菜单入口。
# 包内 root/etc/init.d/turboacc、root/etc/uci-defaults/turboacc、
# root/usr/libexec/rpcd/luci.turboacc 三个底层文件全部保留，
# 它们是 hnat 默认开启与 PPE 统计读取所必需的。
rm -f "$TA/root/usr/share/luci/menu.d/luci-app-turboacc.json"

echo "[turboacc] menu hidden; hnat defaults forced (mediatek_hnat, eth/ipv6, 30pps, cubic)"

# ---------------------------------------------------------------------
# 3 删除 Broadcom(682) 与 turboacc 自带的 fullcone 实现；
#   保留 libnftnl 001 / nftables 002 的 fullcone 表达式补丁
#   （sonic 同样依赖，且它们本就是为分支的 1.2.8 / 1.1.1 版本写的）
# ---------------------------------------------------------------------
rm -f target/linux/generic/pending-5.4/682-add-bcm-fullconenat-support.patch
rm -f package/network/config/firewall/patches/fullconenat.patch
rm -f package/network/config/firewall4/patches/001-firewall4-add-support-for-fullcone-nat.patch
rm -rf package/network/utils/fullconenat package/network/utils/fullconenat-nft

# ---------------------------------------------------------------------
# 3/4 内嵌载荷（SONiC 内核补丁的 5.4 移植 + 菜单裁剪 + 默认开启）
#   kernel/ -> target/linux/generic/files-5.4/  (打内核补丁前覆盖源码)
#   rootfs/ -> files/                         (rootfs 最后覆盖)
#     - www/.../firewall/zones.js      : 全锥形 NAT 选项放回「网络 → 防火墙」
#     - usr/share/luci/menu.d/...     : 删除「状态 → 防火墙」菜单项
#                                       （admin/status/iptables、nftables、
#                                        nftables/iptables 三项）
#     - etc/uci-defaults/98-*        : 首次开机兜底——扫描所有 menu.d json
#                                       再删一次三个防火墙入口、必要时写回
#                                       PPE 版 10_system.js、清 LuCI 缓存
#     - www/.../status/include/10_system.js : 「状态 → 概览」温度行后追加
#                                       PPE0/PPE1 已绑定连接数（BIND/ALL）
#     - etc/config/turboacc          : TurboACC 界面隐藏后的默认开启配置
#                                       （mediatek_hnat、eth/ipv6 hnat、
#                                        30pps 绑定阈值、cubic、ppenum=2）
#     - etc/uci-defaults/99-*        : 首次开机默认开启 sonic fullcone：
#                                       全局 gate + masq zone 的 fullcone +
#                                       显式列出 5 个 fullcone_proto 协议
#                                       （LuCI 防火墙 zone 高级设置里 5 项全选），
#                                       并预加载 nft_masq 保证 fw4 探测通过
# ---------------------------------------------------------------------
TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
base64 -d > "$TMPD/payload.tar.gz" <<'B64EOF'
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
B64EOF
tar -xzf "$TMPD/payload.tar.gz" -C "$TMPD"
mkdir -p target/linux/generic/files-5.4 files
cp -r "$TMPD/kernel/." target/linux/generic/files-5.4/
cp -r "$TMPD/rootfs/." files/

echo "[sonic] kernel port + status firewall removed + turboacc hidden + PPE overview + default-on installed"

# ---------------------------------------------------------------------
# 3 sonic-fullcone：fw4 / fw3 / iptables / nftables 用户态补丁
# ---------------------------------------------------------------------
mkdir -p package/network/config/firewall4/patches \
         package/network/config/firewall/patches \
         package/network/utils/iptables/patches \
         package/network/utils/nftables/patches
curl -fsSL --retry-all-errors --retry 5 --retry-delay 3 --connect-timeout 20 --max-time 120 "$SONIC/firewall/firewall4/001-sonic-fullcone.patch" \
    -o package/network/config/firewall4/patches/001-sonic-fullcone.patch
curl -fsSL --retry-all-errors --retry 5 --retry-delay 3 --connect-timeout 20 --max-time 120 "$SONIC/firewall/firewall3/001-sonic-fullcone.patch" \
    -o package/network/config/firewall/patches/001-sonic-fullcone.patch
curl -fsSL --retry-all-errors --retry 5 --retry-delay 3 --connect-timeout 20 --max-time 120 "$SONIC/patches/iptables/901-sonic-fullcone.patch" \
    -o package/network/utils/iptables/patches/901-sonic-fullcone.patch
curl -fsSL --retry-all-errors --retry 5 --retry-delay 3 --connect-timeout 20 --max-time 120 "$SONIC/patches/nftables/003-nftables-handle-fullcone-in-json-parser-and-optimizer.patch" \
    -o package/network/utils/nftables/patches/003-nftables-handle-fullcone-in-json-parser-and-optimizer.patch

