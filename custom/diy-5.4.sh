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


d = re.search(r"^[ \t]*\*\)[ \t]*$", body, re.M)
at = d.start() if d else len(body)
body = body[:at] + block + body[at:]

new = s[:cs] + body + s[ce:]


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
c/45/5x/zj/nn5f/+Z/2zJBXAAgCAA==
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

