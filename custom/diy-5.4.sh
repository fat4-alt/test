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

