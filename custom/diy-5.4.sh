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
# 3/4 内嵌载荷（SONiC 内核补丁的 5.4 移植 + LuCI 修好显示 + 默认开启）
#   kernel/ -> target/linux/generic/files-5.4/  (打内核补丁前覆盖源码)
#   rootfs/ -> files/                         (rootfs 最后覆盖)
#     - www/.../firewall/zones.js      : 全锥形 NAT 选项放回「网络 → 防火墙」
#     - www/.../status/nftables.js    : 修好「概况 → 防火墙」不显示内容
#                                       （JSON 失败回退纯文本规则集、null 容错、
#                                        fullcone 表达式可读展示）
#     - www/.../status/iptables.js    : 修好「防火墙状态」IPv4/IPv6 标签页
#                                       永远停在「正在收集数据...」（单条命令
#                                       失败兜底 + nft 规则集纯文本兜底显示）
#     - usr/share/rpcd/acl.d/...      : 放宽 cgi-io 的 nft 执行权限，保证回退可用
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
eCd9ExPIgmhJYfV1KuzL/1qXcb9VUdfhue8ImXEa5Vy6b2IXJMMHK+IAdP4IRMRa0I72oBOdqNls
h1lgHLNrgeQHkwJewdQjNd6HxMLcXO/hioihKBum9qFM2F2hu1Vq5nHYbke9BJiT6ZWZQH9eX+iX
TNcr9sN2b5Kaqdy7ZsJ5cZgf5ptucX7SV5SrK1qM3Ke37BHiXCKNmU5uy6fZjeU16znbMV8U7e7H
6b2Wy0y82RbdfUmuS22/9pUVnv0HhKDGg1vhXtA4otzR9k3OvcEiHkurYvLxJfyWucpZFXFudK4I
9VhclenY3SpL/ipLmSoKjrLUvtmtXRezdC2nKp96JQV/T8JuTIlAw5TbeDMcwAqGTYx211iG6VXR
nAQKZ0jW5zZX0dnXuS6aLzGzAp5HBh2RtcO6uB09RJ1NF8acRpqtSuEBDQpJIx72gz3QbrFEJzjC
A56k6pIi3GuHA7OnsEkLr8bQt7uPTP2Ltw6MSP/r3EWDyi0ddsJcEzjzqrfWxUNsX1XXzIfd9Fwg
m8Hznf/66H8ovwjsLKCVm+uvjoulN9fZyYmo9d0tKF7pXOe49O8cq1fQFZPl3Hq4pJ4u6KcDkxD9
0rZJSptGf0Q5xncjsabO00F/6vpCKCukTt2n5btOK3WblnGOjb5KS96URRdl0Y5qKpJgymKpi2Ih
JvQImmGzXrJUNR/bswfiZX92AWQlqXhBqetJ9ZDO+ObwJRJvHXBVkQYu79b8958F+Oxz9jn7nH3O
Pmefs8/Z5+xz9jn7nH3OPmefs8/Z5+xz9jn7nH3OPmefs8/Z5+xz9jn7nH3OPmefs8/Z5+xz9jn7
/Dp+/n+rAERNAFgCAA==
B64EOF
tar -xzf "$TMPD/payload.tar.gz" -C "$TMPD"
mkdir -p target/linux/generic/files-5.4 files
cp -r "$TMPD/kernel/." target/linux/generic/files-5.4/
cp -r "$TMPD/rootfs/." files/

echo "[sonic] 5.4 kernel port + LuCI firewall options + status page fix + default-on installed"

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

