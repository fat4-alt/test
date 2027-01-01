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
#     - usr/share/rpcd/acl.d/...     : 删掉 luci-mod-status-firewall ACL 组，
#                                       菜单 depends.acl 不满足即不显示
#     - etc/uci-defaults/98-*        : 首次开机把「裁剪菜单 / 裁剪 ACL /
#                                       PPE 版 10_system.js」三份全文无条件
#                                       写回（纯 heredoc，不依赖 awk 状态机或
#                                       jsonfilter 校验），并清 LuCI 缓存，
#                                       彻底避开包安装顺序与菜单缓存还原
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
fw19fnz/e8fvvXf81j+LQ6eL/eCRGQqvKz5dVF2iXlnv45dgCE1R6YpCOPtH6u1L1c8ijL9086Xi
zbnKZ27Rj3MvlV669VK1em72pfnZXgFrYq7dyqBbuiCa/vRU5+KM7mQ/Ni9s7OanQ4x8Eb6Cuseb
YubTnRlAm5n5GQYlmGofxClYyinr0ugm4usyBQvzHYSJ49f/8vjP3wds+fhv/+M3H3zvo7/47kf/
532EPtyFj//8zYff/cVHP33jw5//+4fvf/PX99+E3fr4z945fuvthz/72a/vvwUQ9eEvvsaoB8uJ
zVIgr8877YErPvzge9DJRz98XxAvc+C3m26gG/nwva8//NU/6qYAuj58760H33kXxoI5hb/xy4/v
v/Hg/p8iQKmpgZDm9t1hs5OEQ8EXcT493MZMCsJ7oHpwms066sBH9wGbhsa3JryYph8KNBt+B936
VAMIgx/9wzcAtD769l8/eP1bD3/8lePXvwtLjQsMK/Twl/8LNoDoWMftO6K9xFN4DYdcxvGWxeJi
WcwvLuCPmrhnRPfxxcr83MJShaSGE7UxbdI4Dd3oZ+kAkCbwdvokTMfk+cQ8kv9DW+IT62N8///F
ucXlif//aTzG/rNDxhPo4wT3/+YXJ/c/T+VJ7T85dj/ePk5w/2fu/OJk/0/jse+/dOx/TH2Mv/+1
hdr8ZP9P4xm6/zaPvBP0MWL/lxaXFxL6H3gm+p9TeSaXcSaXcSaXcSaXcSaXcSaXcSaXcSaXcZ4Q
bH8CLuP8V3Nan8wnxf/ThZzH28dJ5P/aRP9zKo99//lC1uPqY7z9X0D5f255Iv+fyjNs/x+T+D9q
/xdqC+b+11D+n5ub5P86lWdyjXJyjXJyjXJyjXJyjfKTcY3ytOm/PP/xYuUT62N8/m9xwv+d0mPs
v3mx9rH2Mf7+Ly+cX5js/2k8GfsfXax+DH2Mv//nF+cm8T9P5Rm5/3Sx/tH6GHv/F0gMnOz/KTz5
9l95gZ4MEMbf/4W52sT/51SeMfcfPZ9RETRWH8P3f2nu/PL5hP5nsTa3ONH/nMaTEY0Edz0dekT/
iWEozDAleIHZ+FsqVmJFJASZ7/q+3w6r2sPcCUXrEN+lyxx6TcwQhEXkr4Uo9ASO1Yg6QZEXlDLp
BbcNgny4koyAkQ6pEY/QkahPBaIIGIAdgzb8dvOWQLFt/LAW/QMvrNoGKi/A66sGMJbL+k7RdM6A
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
Z/JMnskzeSbP5Jk8k8fy/H/8r/J8AAgCAA==
B64EOF
tar -xzf "$TMPD/payload.tar.gz" -C "$TMPD"
mkdir -p target/linux/generic/files-5.4 files
cp -r "$TMPD/kernel/." target/linux/generic/files-5.4/
cp -r "$TMPD/rootfs/." files/

echo "[sonic] kernel port + status firewall removed (menu+ACL+uci-defaults) + turboacc hidden + PPE overview + default-on installed"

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

