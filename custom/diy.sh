#!/bin/bash
# ============================================================================
# FZS 5GCPE P5 (MT7981B, 单 GMAC0 + MT7531 DSA, USB/5G 模组作 WAN)
#
# 本版决策（相对上一版「切到 OpenFi 6C 下游树」）：
#   * 留在 workflow 克隆的 chasey-dev/immortalwrt-mt798x-rebase:25.12 原树，
#     不做 git 切树、不改 REPO_URL / feeds / 其它仓库文件。
#   * 由 diy.sh 内嵌生成「重写版 5119」补丁：把 OpenFi 6C 的稀疏 GMAC
#     回送修正移植到 chasey 5110 应用后的上下文。
#   * 放弃 sonic fullcone，改用本树原生 hnat/turboacc 体系的全锥
#     （kmod-nft-fullcone + fw4 001 补丁，root/etc/config/firewall 里
#      option fullcone 1 编译期默认开启，LuCI 防火墙有原生总开关）。
#
# 为什么必须重写 5119（实测，不是推测）：
#   chasey 的 5110 比 OpenFi 版多了 u16 cdrt = 0;（chasey 保留 999-eth-58
#   xfrm cdrt，OpenFi 删了它）、行号 +21/+35，且 WDMA to_ppd 段的缩进是
#   tab+空格而非纯 tab。OpenFi 原版 5119 打到 chasey 源码上：
#     Hunk #2 succeeded with fuzz 2, Hunk #5 FAILED  -> 1 out of 5 FAILED
#   本版把 5 个 hunk 的上下文/删除行全部按 chasey 5110 重写，dry-run 5/5 通过。
#
# 5119 修的是什么（P5 为什么需要）：
#   NETSYS V2 的 HNAT 用 4 位 sport，RX_DMA_GET_SPORT() 只解 3 位，
#   WDMA 端口 8/9 与 PPE force-to-CPU 的回送包会被误判；同时把回送 skb
#   从硬编码 MAC0 改成「选第一个真实存在的 GMAC」。缺了它，单 LAN 口 +
#   USB WAN 的学习回送包回不到内核，FOE 永远不 BIND，只剩 CPU 软转发（限速）。
#
# 仓库文件（custom/d.txt、f.txt、n.txt、0.config、workflow）全部不改。
# ============================================================================
set -e

# ---- 0. 路径 / 仓库布局兼容 ----------------------------------------------
ROOT="${GITHUB_WORKSPACE:-$(pwd)}"
if [ -d "$ROOT/custom" ] && [ -f "$ROOT/custom/d.txt" ]; then
    SRC="$ROOT/custom"
else
    SRC="$ROOT"
fi
echo "[p5] custom source dir: $SRC"

DTS_DIR="target/linux/mediatek/dts"
MK="target/linux/mediatek/image/filogic.mk"
NET="target/linux/mediatek/filogic/base-files/etc/board.d/02_network"
DTS="$DTS_DIR/mt7981b-fzs-5gcpe-p5.dts"
BF="target/linux/mediatek/filogic/base-files"
PDIR="target/linux/mediatek/patches-6.12"
P5119="$PDIR/999-zzz-5119-mtk-eth-fix-recirculation-on-sparse-gmac-boards.patch"

# 三件套：优先读仓库现有文件；页面快照若是旧的根目录布局（只有 diy.sh /
# .config）则使用与仓库文件逐字一致的内嵌副本。只写临时目录，不改仓库。
CUSTOM_TMP="$(mktemp -d)"
trap 'rm -rf "$CUSTOM_TMP"' EXIT
for f in d.txt f.txt n.txt; do
    [ -f "$SRC/$f" ] && cp "$SRC/$f" "$CUSTOM_TMP/$f"
done

if [ ! -f "$CUSTOM_TMP/d.txt" ]; then
    echo "[p5] WARN: d.txt not in repo layout, using embedded P5 DTS copy" >&2
    cat > "$CUSTOM_TMP/d.txt" <<'DTS_TXT_EOF'
// SPDX-License-Identifier: GPL-2.0-or-later OR MIT
/dts-v1/;

#include <dt-bindings/gpio/gpio.h>
#include <dt-bindings/input/input.h>
#include "mt7981b.dtsi"

/ {
	model = "FZS 5GCPE P5";
	compatible = "fzs,5gcpe-p5", "mediatek,mt7981";

	aliases {
		serial0 = &uart0;
		led-boot = &led_wifi;
		led-failsafe = &led_wifi;
		led-running = &led_wifi;
		led-upgrade = &led_wifi;
	};

	chosen {
		stdout-path = "serial0:115200n8";
	};

	memory@40000000 {
		reg = <0 0x40000000 0 0x10000000>;
		device_type = "memory";
	};

	gpio-keys {
		compatible = "gpio-keys";

		reset {
			label = "reset";
			linux,code = <KEY_RESTART>;
			gpios = <&pio 1 GPIO_ACTIVE_LOW>;
		};

		wps {
			label = "wps";
			linux,code = <KEY_WPS_BUTTON>;
			gpios = <&pio 0 GPIO_ACTIVE_LOW>;
		};
	};

	leds {
		compatible = "gpio-leds";

		led_wifi: wifi {
			label = "green:wifi";
			gpios = <&pio 15 GPIO_ACTIVE_LOW>;
			linux,default-trigger = "phy1tpt";
		};

		4g {
			label = "green:4g";
			gpios = <&pio 34 GPIO_ACTIVE_LOW>;
		};

		5g {
			label = "green:5g";
			gpios = <&pio 35 GPIO_ACTIVE_LOW>;
		};
	};
};

&eth {
	status = "okay";

	gmac0: mac@0 {
		compatible = "mediatek,eth-mac";
		reg = <0>;
		phy-mode = "2500base-x";

		nvmem-cells = <&macaddr_factory_2a>;
		nvmem-cell-names = "mac-address";

		fixed-link {
			speed = <2500>;
			full-duplex;
			pause;
		};
	};
};

&mdio_bus {
	switch: switch@1f {
		compatible = "mediatek,mt7531";
		reg = <31>;
		reset-gpios = <&pio 39 GPIO_ACTIVE_HIGH>;
		interrupt-controller;
		#interrupt-cells = <1>;
		interrupt-parent = <&pio>;
		interrupts = <38 IRQ_TYPE_LEVEL_HIGH>;
	};
};

&spi0 {
	pinctrl-names = "default";
	pinctrl-0 = <&spi0_flash_pins>;
	status = "okay";

	spi_nand: flash@0 {
		compatible = "spi-nand";
		#address-cells = <1>;
		#size-cells = <1>;
		reg = <0>;

		spi-max-frequency = <52000000>;
		spi-tx-bus-width = <4>;
		spi-rx-bus-width = <4>;

		mediatek,nmbm;
		mediatek,bmt-max-ratio = <1>;
		mediatek,bmt-max-reserved-blocks = <64>;

		partitions {
			compatible = "fixed-partitions";
			#address-cells = <1>;
			#size-cells = <1>;

			partition@0 {
				label = "BL2";
				reg = <0x000000 0x0100000>;
				read-only;
			};

			partition@100000 {
				label = "u-boot-env";
				reg = <0x100000 0x0080000>;
			};

			factory: partition@180000 {
				label = "Factory";
				reg = <0x180000 0x0200000>;
				read-only;
				
				compatible = "nvmem-cells";
				nvmem-layout {
					compatible = "fixed-layout";
					#address-cells = <1>;
					#size-cells = <1>;

					macaddr_factory_2a: macaddr@2a {
						compatible = "mac-base";
						reg = <0x2a 0x6>;
						#nvmem-cell-cells = <1>;
					};

					macaddr_factory_24: macaddr@24 {
						compatible = "mac-base";
						reg = <0x24 0x6>;
						#nvmem-cell-cells = <1>;
					};
				};
			};

			partition@380000 {
				label = "fip";
				reg = <0x380000 0x0200000>;
				read-only;
			};

			partition@580000 {
				label = "ubi";
				reg = <0x580000 0x7000000>;
			};
		};
	};
};

&switch {
	ports {
		#address-cells = <1>;
		#size-cells = <0>;

		port@2 {
			reg = <2>;
			label = "lan";
		};

		port@3 {
			reg = <3>;
			label = "wan";
			nvmem-cells = <&macaddr_factory_24 0>;
			nvmem-cell-names = "mac-address";
		};

		port@6 {
			reg = <6>;
			ethernet = <&gmac0>;
			phy-mode = "2500base-x";

			fixed-link {
				speed = <2500>;
				full-duplex;
				pause;
			};
		};
	};
};

&pio {
	spi0_flash_pins: spi0-pins {
		mux {
			function = "spi";
			groups = "spi0", "spi0_wp_hold";
		};

		conf-pu {
			pins = "SPI0_CS", "SPI0_HOLD", "SPI0_WP";
			drive-strength = <8>;
			mediatek,pull-up-adv = <0>; /* bias-disable */
		};

		conf-pd {
			pins = "SPI0_CLK", "SPI0_MOSI", "SPI0_MISO";
			drive-strength = <8>;
			mediatek,pull-up-adv = <0>; /* bias-disable */
		};
	};

	uart1_pins: uart1-pins {
		mux {
			function = "uart";
			groups = "uart1_1";
		};
	};

	uart2_pins: uart2-pins {
		mux {
			function = "uart";
			groups = "uart2_1";
		};
	};
};

&uart0 {
	status = "okay";
};

&uart1 {
	pinctrl-names = "default";
	pinctrl-0 = <&uart1_pins>;
	status = "okay";
};

&uart2 {
	pinctrl-names = "default";
	pinctrl-0 = <&uart2_pins>;
	status = "okay";
};

&usb_phy {
	status = "okay";
};

&xhci {
	status = "okay";
};

&watchdog {
	status = "okay";
};

&wifi {
	status = "okay";
	mediatek,mtd-eeprom = <&factory 0x0>;
};
DTS_TXT_EOF
fi
if [ ! -f "$CUSTOM_TMP/f.txt" ]; then
    echo "[p5] WARN: f.txt not in repo layout, using embedded filogic.mk copy" >&2
    cat > "$CUSTOM_TMP/f.txt" <<'MK_TXT_EOF'
define Device/fzs_5gcpe-p5
  DEVICE_VENDOR := FZS
  DEVICE_MODEL := 5GCPE P5
  DEVICE_DTS := mt7981b-fzs-5gcpe-p5
  DEVICE_DTS_DIR := ../dts
  UBINIZE_OPTS := -E 5
  BLOCKSIZE := 128k
  PAGESIZE := 2048
  KERNEL_IN_UBI := 1
  DEVICE_PACKAGES := kmod-usb3
  IMAGE/sysupgrade.bin := sysupgrade-tar | append-metadata
endef
TARGET_DEVICES += fzs_5gcpe-p5
MK_TXT_EOF
fi
if [ ! -f "$CUSTOM_TMP/n.txt" ]; then
    echo "[p5] WARN: n.txt not in repo layout, using embedded 02_network fragment" >&2
    cat > "$CUSTOM_TMP/n.txt" <<'NET_TXT_EOF'
fzs,5gcpe-p5)
		ucidef_set_interfaces_lan_wan lan wan
		;;
NET_TXT_EOF
fi

# ---- 1. 留在 chasey-dev 原树，生成重写版 5119 -----------------------------
# 前置校验：确认当前就是 chasey 25.12（补丁序列到 5118、没有 5119）。
for f in "$PDIR/999-zzz-5003-dts-mtk-mt7981b-hnat-enable-mtkhnat.patch" \
         "$PDIR/999-zzz-5109-mtk-hnat-add-rx-ppd.patch" \
         "$PDIR/999-zzz-5110-net-mediatek-mtk_eth_soc-support-rx-ppd-redirect.patch" \
         "$PDIR/999-zzz-5112-mtk-hnat-add-ext-devices-prefix-match-support.patch" \
         "$PDIR/999-zzz-5113-net-ethernet-mtk_eth_soc-change-qdma-txq-num-to-64.patch" \
         "$PDIR/999-zzz-5116-mtk-hnat-bypass-ge-ppd-carrier.patch" \
         "$PDIR/999-zzz-5118-mtk-hnat-enable-wifi-hook-tx-hqos-on-NETSYS_V2.patch" \
         "package/mtk/applications/hnat-detect/Makefile" \
         "package/mtk/applications/luci-app-turboacc-mtk/Makefile" \
         "package/mtk/drivers/mt_wifi/Makefile" \
         "package/network/config/firewall4/patches/001-firewall4-add-support-for-fullcone-nat.patch" \
         "package/network/utils/fullconenat-nft/Makefile" \
         "package/base-files/files/bin/config_generate"; do
    [ -f "$f" ] || { echo "[p5] FATAL: missing $f (not chasey 25.12?)" >&2; exit 1; }
done
if [ -f "$P5119" ]; then
    echo "[5119] already present in tree, skipping injection"
else
    cat > "$P5119" <<'PATCH5119_EOF'
From: FZS 5GCPE P5 single-GMAC port <local>
Subject: [PATCH] net: ethernet: mtk_eth_soc: fix recirculation on sparse GMAC boards

Rewrite of the OpenFi 6C 5119 patch for the chasey-dev 25.12 tree.
Differences vs upstream OpenFi 5119:
  * hunk offsets follow chasey 5110 (extra u16 cdrt = 0; line, +21/+35).
  * the WDMA to_ppd block uses chasey 5110 whitespace (tab+spaces).
  * MTK_PPE_CPU_REASON_HIT_BIND_FORCE_CPU falls back to the hnat
    HIT_BIND_FORCE_TO_CPU code already visible via nf_hnat_mtk.h.

Fixes: NETSYS V2 uses four source-port bits; RX_DMA_GET_SPORT() only
decodes three, so WDMA ports 8/9 (and QDMA recirculation with a PPE
force-to-CPU reason) are misparsed. Also stop hard-coding MAC0 for the
recirculated skb and select the first GMAC that actually exists.

--- a/drivers/net/ethernet/mediatek/mtk_eth_soc.c
+++ b/drivers/net/ethernet/mediatek/mtk_eth_soc.c
@@ -2843,6 +2843,31 @@ static u32 mtk_xdp_run(struct mtk_eth *eth, struct mtk_rx_ring *ring,
 	return act;
 }
 
+#ifndef MTK_PPE_CPU_REASON_HIT_BIND_FORCE_CPU
+#define MTK_PPE_CPU_REASON_HIT_BIND_FORCE_CPU	HIT_BIND_FORCE_TO_CPU
+#endif
+
+/* Recirculated packets have no physical ingress GMAC. */
+static bool mtk_is_rx_ppd(u32 sport, u32 reason)
+{
+	return sport == PSE_QDMA_TX_PORT ||
+	       (reason == MTK_PPE_CPU_REASON_HIT_BIND_FORCE_CPU &&
+		(sport == PSE_WDMA0_PORT || sport == PSE_WDMA1_PORT ||
+		 sport == PSE_WDMA2_PORT));
+}
+
+static int mtk_rx_ppd_mac(struct mtk_eth *eth)
+{
+	int mac;
+
+	/* Preserve MAC0 when present; boards may expose only MAC1 or MAC2. */
+	for (mac = 0; mac < MTK_MAX_DEVS; mac++)
+		if (eth->netdev[mac])
+			break;
+
+	return mac;
+}
+
 static int mtk_poll_rx(struct napi_struct *napi, int budget,
 		       struct mtk_eth *eth)
 {
@@ -2869,8 +2896,8 @@ static int mtk_poll_rx(struct napi_struct *napi, int budget,
 	while (done < budget) {
 		unsigned int pktlen, *rxdcsum;
 		struct net_device *netdev = NULL;
-		u32 hash, reason;
+		u32 hash, reason = 0;
 		u32 sport = 0;
 		u16 cdrt = 0;
 		int mac = 0;
 		bool to_ppd = false;
@@ -2881,9 +2909,10 @@ static int mtk_poll_rx(struct napi_struct *napi, int budget,
 		if (!mtk_rx_get_desc(eth, &trxd, rxd))
 			break;
 
-		/* find out which mac the packet come from. values start at 1 */
+		/* Decode the source port before selecting a physical RX device. */
 		if (mtk_is_netsys_v3_or_greater(eth)) {
 			sport = RX_DMA_GET_SPORT_V2(trxd.rxd5);
+			reason = FIELD_GET(MTK_RXD5_PPE_CPU_REASON, trxd.rxd5);
 
 			switch (sport) {
 			case PSE_GDM1_PORT:
@@ -2896,18 +2925,25 @@ static int mtk_poll_rx(struct napi_struct *napi, int budget,
 			default:
 				break;
 			}
+		} else if (mtk_is_netsys_v2_or_greater(eth)) {
+			/* HNAT uses four source-port bits, including the WDMA ports. */
+			sport = FIELD_GET(GENMASK(22, 19), trxd.rxd4);
+			reason = FIELD_GET(MTK_RXD4_PPE_CPU_REASON, trxd.rxd4);
+			/* Preserve the existing special-tag path for physical RX. */
+			if (!(trxd.rxd4 & RX_DMA_SPECIAL_TAG))
+				mac = RX_DMA_GET_SPORT(trxd.rxd4) - 1;
 		} else if (!MTK_HAS_CAPS(eth->soc->caps, MTK_SOC_MT7628) &&
 			   !(trxd.rxd4 & RX_DMA_SPECIAL_TAG)) {
 			sport = RX_DMA_GET_SPORT(trxd.rxd4);
+			reason = FIELD_GET(MTK_RXD4_PPE_CPU_REASON, trxd.rxd4);
 			mac = sport - 1;
 		}
 
-		if (unlikely(sport == PSE_QDMA_TX_PORT)) {
-			/* sanity check */
+		if (unlikely(mtk_is_rx_ppd(sport, reason))) {
 			if (unlikely(!rx_ppdev))
 				goto release_desc;
 
-			mac = PSE_GDM1_PORT - 1;
+			mac = mtk_rx_ppd_mac(eth);
 			to_ppd = true;
 		}
 
@@ -3038,12 +3074,6 @@ static int mtk_poll_rx(struct napi_struct *napi, int budget,
 				trace_printk("[%s] reason=0x%x(force to CPU) from WAN to Ext\n",
 					     __func__, skb_hnat_reason(skb));
 				skb->pkt_type = PACKET_HOST;
-				/* sanity check, just handle WDMA ports */
-				if (likely(rx_ppdev) &&
-				    (skb_hnat_sport(skb) == PSE_WDMA0_PORT ||
-				     skb_hnat_sport(skb) == PSE_WDMA1_PORT ||
-				     skb_hnat_sport(skb) == PSE_WDMA2_PORT))
-					to_ppd = true;
 			}
 
 			/* With slow path rate limit enabled, packets take
PATCH5119_EOF
    echo "[5119] written: rewritten for chasey 5110 context"
fi

# 补丁自检：5 个 hunk、chasey 特有上下文、常量回退、无 OpenFi 原版遗留
python3 - "$P5119" <<'PYCHK'
import re, sys
t = open(sys.argv[1]).read()
heads = re.findall(r'^@@ -\d+,\d+ \+\d+,\d+ @@', t, re.M)
if len(heads) != 5:
    sys.exit('[5119] expected 5 hunks, got %d' % len(heads))
must = [
    'MTK_PPE_CPU_REASON_HIT_BIND_FORCE_CPU',
    'HIT_BIND_FORCE_TO_CPU',
    'mtk_is_rx_ppd', 'mtk_rx_ppd_mac',
    'mtk_is_netsys_v2_or_greater(eth)',
    'GENMASK(22, 19)',
    'MTK_RXD4_PPE_CPU_REASON', 'MTK_RXD5_PPE_CPU_REASON',
    'u16 cdrt = 0;',
    'mac = mtk_rx_ppd_mac(eth);',
]
for k in must:
    if k not in t: sys.exit('[5119] missing: ' + k)
if '\t\t\t\t    (skb_hnat_sport(skb) == PSE_WDMA0_PORT ||' not in t:
    sys.exit('[5119] chasey WDMA whitespace mismatch')
if '\t\t\t\t\t(skb_hnat_sport(skb) == PSE_WDMA0_PORT ||' in t:
    sys.exit('[5119] OpenFi WDMA whitespace leaked in')
print('[5119] patch integrity OK (5 hunks, chasey context, constant fallback)')
PYCHK

# ---- 2. 原有 P5 定制：管理 IP 与品牌名 ------------------------------------
python3 - <<'PYCFG'
import pathlib
p = pathlib.Path("package/base-files/files/bin/config_generate")
s = p.read_text()
s = s.replace("192.168.1.1", "192.168.6.1").replace("ImmortalWrt", "FZSWrt")
p.write_text(s)
p = pathlib.Path("feeds/luci/collections/luci/Makefile")
if p.is_file():
    p.write_text(p.read_text().replace("luci-theme-argon", "luci-theme-bootstrap"))
PYCFG

# ---- 3. 机型 DTS + image 定义 + hnat 单 GMAC 覆盖 -------------------------
mkdir -p "$DTS_DIR"
cp "$CUSTOM_TMP/d.txt" "$DTS"

# 999-zzz-5003 给 mt7981b.dtsi 的默认是双 GMAC 机型：mtketh-wan="eth1"
# / mtketh-lan="lan" / max-gmac=<2>。P5 只有 mac@0 + MT7531 DSA：eth0 是
# CPU conduit，唯一实体口 label="lan"，WAN 是 USB 模组。照 OpenFi 6C 的
# 做法把硬件 WAN/LAN2 设成不匹配任何网卡的 "/"，PPD 指向真实存在的 eth0，
# ext 设备由 5112 的 ext-devices-prefix 按名字识别（真 GMAC 按 DT
# compatible 排除，所以 "eth" 前缀安全）。
cat >> "$DTS" <<'DTS_EOF'

/* FZS 5GCPE P5: single GMAC0 + MT7531 DSA, USB/5G module as WAN.
 * Override the dual-GMAC defaults from 999-zzz-5003. The rewritten 5119
 * patch in this tree handles QDMA/WDMA recirculation on sparse-GMAC boards.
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

grep -q "define Device/fzs_5gcpe-p5" "$MK" || cat "$CUSTOM_TMP/f.txt" >> "$MK"

# ---- 4. 02_network：P5 分支插在默认「*)」之前 -----------------------------
# 老脚本用 s.index("\tesac") 插入，结果落在「*)」之后被兜底吞掉 —— 那正是
# 之前「拿不到 IP / 进不了后台」的根因。这里定位「\t*)」那一行本身。
# 同时把 n.txt 里的 DSA「wan」改成 USB ext 占位「usb0」：否则 fw4 的 NAT
# zone 里看不到外部设备，hnat-detect 的 resolve_ext_devices() 找不到 ext，
# 不会把 rxppd 加进 br-lan，USB→PPE 学习链断掉，只剩 CPU 软转发（限速）。
python3 - "$CUSTOM_TMP/n.txt" "$NET" <<'PYNET'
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
    pos = start + m.start()
    s = s[:pos] + block + s[pos:]
open(target, "w").write(s)
s = open(target).read()
p5 = s.index("fzs,5gcpe-p5)")
if s.index("\t*)", p5) <= p5:
    sys.exit("[p5] branch inserted after the default case")
if 'ucidef_set_interfaces_lan_wan "lan" "usb0"' not in s:
    sys.exit("[p5] WAN is not bound to the USB external device")
print("[p5] 02_network: branch before '*)', LAN=lan WAN=usb0(placeholder)")
PYNET
chmod +x "$NET"
sh -n "$NET"

# ---- 5. USB WAN 自动识别 ---------------------------------------------------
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

# ---- 6. 自检 ---------------------------------------------------------------
for f in "$BF/etc/uci-defaults/96-fzs-usb-wan" "$BF/etc/init.d/fzs-usb-wan" \
         "$BF/usr/sbin/fzs-usb-wan" "$BF/etc/hotplug.d/net/20-fzs-usb-wan"; do
    [ -x "$f" ] || { echo "[p5] FATAL: $f missing or not executable" >&2; exit 1; }
    sh -n "$f" || { echo "[p5] FATAL: syntax error in $f" >&2; exit 1; }
done
grep -q 'mtketh-wan = "/"' "$DTS"    || { echo "[p5] FATAL: hnat WAN placeholder missing" >&2; exit 1; }
grep -q 'mtketh-lan2 = "/"' "$DTS"   || { echo "[p5] FATAL: hnat LAN2 placeholder missing" >&2; exit 1; }
grep -q 'mtketh-ppd = "eth0"' "$DTS" || { echo "[p5] FATAL: hnat PPD not bound to eth0" >&2; exit 1; }
grep -q 'ext-devices-prefix' "$DTS"  || { echo "[p5] FATAL: ext-devices-prefix missing" >&2; exit 1; }
grep -q 'define Device/fzs_5gcpe-p5' "$MK" || { echo "[p5] FATAL: image profile missing" >&2; exit 1; }
grep -q 'fzs,5gcpe-p5)' "$NET" || { echo "[p5] FATAL: board.d branch missing" >&2; exit 1; }
[ -f "$P5119" ] || { echo "[p5] FATAL: rewritten 5119 missing" >&2; exit 1; }
grep -q '^From: FZS 5GCPE P5 single-GMAC port' "$P5119" || {
    echo "[p5] FATAL: 5119 is not the rewritten patch" >&2; exit 1; }
# 确认源码树里没有 sonic / extdev 残留产物（本版不切树、不替换 fullcone）
[ ! -e "$PDIR/1001-mtk-ppe-extdev.patch" ] || {
    echo "[p5] FATAL: extdev patch residue" >&2; exit 1; }
[ ! -e "target/linux/generic/hack-6.12/984-add-sonic-fullcone-support.patch" ] || {
    echo "[p5] FATAL: sonic kernel patch residue" >&2; exit 1; }

CFG=""
for c in "$ROOT/custom/0.config" "$ROOT/.config"; do
    [ -f "$c" ] && { CFG="$c"; break; }
done
if [ -n "$CFG" ]; then
    for sym in CONFIG_PACKAGE_kmod-mediatek_hnat CONFIG_PACKAGE_kmod-nft-fullcone \
               CONFIG_PACKAGE_hnat-detect CONFIG_PACKAGE_luci-app-turboacc-mtk \
               CONFIG_PACKAGE_kmod-mt_wifi CONFIG_MTK_WHNAT_SUPPORT; do
        grep -q "^$sym=" "$CFG" || echo "[p5] WARN: $sym not set in $CFG" >&2
    done
fi

echo "[p5] done: chasey 25.12 kept, rewritten 5119 + dts + mk + 02_network + usb-wan"
echo "[p5] fullcone = tree-native kmod-nft-fullcone (fw4 001 defaults fullcone=1)"
echo "[p5] HNAT = fastpath mediatek_hnat + 5119 + rxppd (hnat-detect)"
echo "[p5] verify after flash:"
echo "  ls /sys/class/net/br-lan/brif/        # 必须含 rxppd"
echo "  cat /sys/kernel/debug/hnat/external_interface"
echo "  cat /sys/kernel/debug/hnat/hnat_entry | head   # 打流时看 BIND"
echo "  uci get firewall.@defaults[0].fullcone         # 应为 1"
