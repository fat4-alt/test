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


rm -f target/linux/generic/pending-5.4/682-add-bcm-fullconenat-support.patch
rm -f package/network/config/firewall/patches/fullconenat.patch
rm -f package/network/config/firewall4/patches/001-firewall4-add-support-for-fullcone-nat.patch
rm -rf package/network/utils/fullconenat package/network/utils/fullconenat-nft


TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT
base64 -d > "$TMPD/payload.tar.gz" <<'B64EOF'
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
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

