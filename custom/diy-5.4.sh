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
# 1/2/3 turboacc-mtk：删除「启用 AP 模式」「HNAT PPE 数量」「全锥形 NAT」，
#     状态区默认只显示 ppe0 已绑定连接数；AP 模式的 uci 逻辑一并移除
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
    if "ppenum" not in s and "fullcone" not in s:
        return s
    s = rep(s, '\tuci -q set "turboacc.config.fastpath_mh_eth_hnat_ppenum"="2"\n', "", "ppenum")
    s = rep(s, '\nuci -q set "turboacc.config.fullcone"="1"\n', "", "fullcone")
    assert "ppenum" not in s
    assert "fullcone" not in s
    return s

edit(ta + "/htdocs/luci-static/resources/view/turboacc.js", do_js)
edit(ta + "/root/etc/init.d/turboacc", do_init)
edit(ta + "/root/usr/libexec/rpcd/luci.turboacc", do_rpcd)
edit(ta + "/root/etc/uci-defaults/turboacc", do_ucidefaults)
PY
echo "[turboacc] AP mode / PPE number / fullcone removed, ppe0 only"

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
#                                       fw4 环境下 legacy iptables 链视图
#                                       没有真实数据，IPv4/IPv6 显示必然不正确，
#                                       故不再尝试修视图，直接移除入口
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
/Bw/x8/v8vP/AdaPYXUAuAEA
B64EOF
tar -xzf "$TMPD/payload.tar.gz" -C "$TMPD"
mkdir -p target/linux/generic/files-5.4 files
cp -r "$TMPD/kernel/." target/linux/generic/files-5.4/
cp -r "$TMPD/rootfs/." files/

echo "[sonic] 5.4 kernel port + firewall zone options + status firewall menu removed + default-on installed"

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

