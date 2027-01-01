#!/bin/bash
set -e

SRC="$GITHUB_WORKSPACE/custom"
DTS_DIR="target/linux/mediatek/files-5.4/arch/arm64/boot/dts/mediatek"
MK="target/linux/mediatek/image/mt7981.mk"
NET="target/linux/mediatek/mt7981/base-files/etc/board.d/02_network"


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

echo "[p5] injected from $SRC : dts + mt7981.mk + 02_network"

# ---------------------------------------------------------------------
# 「状态 → 防火墙」删除显示（三层，不修视图）
#   files/ 是 OpenWrt 的 rootfs overlay，镜像打包阶段最后覆盖
#     menu.d/luci-mod-status.json  : 裁掉三个 Firewall 菜单入口
#     rpcd/acl.d/luci-mod-status.json : 删掉 luci-mod-status-firewall 组
#     98-luci-status-fix            : 首次开机把上面两份全文无条件写回并清缓存
#   fw4 环境下 legacy iptables 链视图没有真实数据，
#   IPv4/IPv6 不可能显示正确，故不再尝试修复视图
# ---------------------------------------------------------------------
mkdir -p files/usr/share/luci/menu.d \
         files/usr/share/rpcd/acl.d \
         files/etc/uci-defaults
cat > files/usr/share/luci/menu.d/luci-mod-status.json <<'___STATUS_MENU_EOF___'
{
	"admin/status/overview": {
		"title": "Overview",
		"order": 1,
		"action": {
			"type": "template",
			"path": "admin_status/index"
		},
		"depends": {
			"acl": [
				"luci-mod-status-index"
			]
		}
	},
	"admin/status/routes": {
		"title": "Routing",
		"order": 2,
		"action": {
			"type": "view",
			"path": "status/routes"
		},
		"depends": {
			"acl": [
				"luci-mod-status-routes"
			]
		}
	},
	"admin/status/logs": {
		"title": "System Log",
		"order": 4,
		"action": {
			"type": "alias",
			"path": "admin/status/logs/syslog"
		},
		"depends": {
			"acl": [
				"luci-mod-status-logs"
			]
		}
	},
	"admin/status/logs/syslog": {
		"title": "System Log",
		"order": 1,
		"action": {
			"type": "view",
			"path": "status/syslog"
		}
	},
	"admin/status/logs/dmesg": {
		"title": "Kernel Log",
		"order": 2,
		"action": {
			"type": "view",
			"path": "status/dmesg"
		}
	},
	"admin/status/processes": {
		"title": "Processes",
		"order": 6,
		"action": {
			"type": "view",
			"path": "status/processes"
		},
		"depends": {
			"acl": [
				"luci-mod-status-processes"
			]
		}
	},
	"admin/status/channel_analysis": {
		"title": "Channel Analysis",
		"order": 7,
		"action": {
			"type": "view",
			"path": "status/channel_analysis"
		},
		"depends": {
			"acl": [
				"luci-mod-status-channel_analysis"
			],
			"uci": {
				"wireless": {
					"@wifi-device": true
				}
			}
		}
	},
	"admin/status/realtime": {
		"title": "Realtime Graphs",
		"order": 7,
		"action": {
			"type": "alias",
			"path": "admin/status/realtime/load"
		},
		"depends": {
			"acl": [
				"luci-mod-status-realtime"
			]
		}
	},
	"admin/status/realtime/load": {
		"title": "Load",
		"order": 1,
		"action": {
			"type": "view",
			"path": "status/load"
		}
	},
	"admin/status/realtime/bandwidth": {
		"title": "Bandwidth",
		"order": 2,
		"action": {
			"type": "view",
			"path": "status/bandwidth"
		}
	},
	"admin/status/realtime/wireless": {
		"title": "Wireless",
		"order": 3,
		"action": {
			"type": "view",
			"path": "status/wireless"
		},
		"depends": {
			"uci": {
				"wireless": {
					"@wifi-device": true
				}
			}
		}
	},
	"admin/status/realtime/connections": {
		"title": "Connections",
		"order": 4,
		"action": {
			"type": "view",
			"path": "status/connections"
		}
	}
}
___STATUS_MENU_EOF___
cat > files/usr/share/rpcd/acl.d/luci-mod-status.json <<'___STATUS_ACL_EOF___'
{
	"luci-mod-status-realtime": {
		"description": "Grant access to realtime statistics",
		"read": {
			"ubus": {
				"luci": [
					"getConntrackList",
					"getRealtimeStats",
					"getCPUBench",
					"getCPUUsage",
					"getOnlineUsers"
				],
				"network.rrdns": [
					"lookup"
				]
			}
		}
	},
	"luci-mod-status-processes": {
		"description": "Grant access to process status",
		"read": {
			"ubus": {
				"luci": [
					"getProcessList"
				]
			}
		},
		"write": {
			"file": {
				"/bin/kill": [
					"exec"
				]
			},
			"ubus": {
				"file": [
					"exec"
				]
			}
		}
	},
	"luci-mod-status-logs": {
		"description": "Grant access to system logs",
		"read": {
			"cgi-io": [
				"exec"
			],
			"file": {
				"/bin/dmesg -r": [
					"exec"
				],
				"/usr/libexec/syslog-wrapper": [
					"exec"
				]
			},
			"ubus": {
				"file": [
					"stat"
				]
			}
		}
	},
	"luci-mod-status-routes": {
		"description": "Grant access to routing status",
		"read": {
			"file": {
				"/sbin/ip -[46] neigh show": [
					"exec"
				],
				"/sbin/ip -[46] route show table all": [
					"exec"
				],
				"/sbin/ip -[46] rule show": [
					"exec"
				]
			},
			"ubus": {
				"file": [
					"exec"
				]
			}
		}
	},
	"luci-mod-status-channel_analysis": {
		"description": "Grant access to wireless channel status",
		"read": {
			"ubus": {
				"iwinfo": [
					"info",
					"freqlist",
					"scan"
				]
			}
		}
	}
}
___STATUS_ACL_EOF___
cat > files/etc/uci-defaults/98-luci-status-fix <<'___STATUS_FIX_EOF___'
#!/bin/sh
# First-boot hardening: remove the "Status -> Firewall" menu (runs once, then
# removed by /etc/init.d/boot). Both files below are written verbatim, so
# package install order and /tmp/luci-* caches cannot restore the entries.

# 1) Status menu: omit admin/status/iptables, admin/status/nftables,
#    admin/status/nftables/iptables (the three "Firewall" entries).
mkdir -p /usr/share/luci/menu.d
cat > /usr/share/luci/menu.d/luci-mod-status.json <<'___STATUS_MENU_EOF___'
{
	"admin/status/overview": {
		"title": "Overview",
		"order": 1,
		"action": {
			"type": "template",
			"path": "admin_status/index"
		},
		"depends": {
			"acl": [
				"luci-mod-status-index"
			]
		}
	},
	"admin/status/routes": {
		"title": "Routing",
		"order": 2,
		"action": {
			"type": "view",
			"path": "status/routes"
		},
		"depends": {
			"acl": [
				"luci-mod-status-routes"
			]
		}
	},
	"admin/status/logs": {
		"title": "System Log",
		"order": 4,
		"action": {
			"type": "alias",
			"path": "admin/status/logs/syslog"
		},
		"depends": {
			"acl": [
				"luci-mod-status-logs"
			]
		}
	},
	"admin/status/logs/syslog": {
		"title": "System Log",
		"order": 1,
		"action": {
			"type": "view",
			"path": "status/syslog"
		}
	},
	"admin/status/logs/dmesg": {
		"title": "Kernel Log",
		"order": 2,
		"action": {
			"type": "view",
			"path": "status/dmesg"
		}
	},
	"admin/status/processes": {
		"title": "Processes",
		"order": 6,
		"action": {
			"type": "view",
			"path": "status/processes"
		},
		"depends": {
			"acl": [
				"luci-mod-status-processes"
			]
		}
	},
	"admin/status/channel_analysis": {
		"title": "Channel Analysis",
		"order": 7,
		"action": {
			"type": "view",
			"path": "status/channel_analysis"
		},
		"depends": {
			"acl": [
				"luci-mod-status-channel_analysis"
			],
			"uci": {
				"wireless": {
					"@wifi-device": true
				}
			}
		}
	},
	"admin/status/realtime": {
		"title": "Realtime Graphs",
		"order": 7,
		"action": {
			"type": "alias",
			"path": "admin/status/realtime/load"
		},
		"depends": {
			"acl": [
				"luci-mod-status-realtime"
			]
		}
	},
	"admin/status/realtime/load": {
		"title": "Load",
		"order": 1,
		"action": {
			"type": "view",
			"path": "status/load"
		}
	},
	"admin/status/realtime/bandwidth": {
		"title": "Bandwidth",
		"order": 2,
		"action": {
			"type": "view",
			"path": "status/bandwidth"
		}
	},
	"admin/status/realtime/wireless": {
		"title": "Wireless",
		"order": 3,
		"action": {
			"type": "view",
			"path": "status/wireless"
		},
		"depends": {
			"uci": {
				"wireless": {
					"@wifi-device": true
				}
			}
		}
	},
	"admin/status/realtime/connections": {
		"title": "Connections",
		"order": 4,
		"action": {
			"type": "view",
			"path": "status/connections"
		}
	}
}
___STATUS_MENU_EOF___

# 2) Drop the luci-mod-status-firewall ACL group. LuCI's menu "depends.acl"
#    requires the group to exist; without it every Firewall status entry is
#    hidden even if another json re-adds the keys.
mkdir -p /usr/share/rpcd/acl.d
cat > /usr/share/rpcd/acl.d/luci-mod-status.json <<'___STATUS_ACL_EOF___'
{
	"luci-mod-status-realtime": {
		"description": "Grant access to realtime statistics",
		"read": {
			"ubus": {
				"luci": [
					"getConntrackList",
					"getRealtimeStats",
					"getCPUBench",
					"getCPUUsage",
					"getOnlineUsers"
				],
				"network.rrdns": [
					"lookup"
				]
			}
		}
	},
	"luci-mod-status-processes": {
		"description": "Grant access to process status",
		"read": {
			"ubus": {
				"luci": [
					"getProcessList"
				]
			}
		},
		"write": {
			"file": {
				"/bin/kill": [
					"exec"
				]
			},
			"ubus": {
				"file": [
					"exec"
				]
			}
		}
	},
	"luci-mod-status-logs": {
		"description": "Grant access to system logs",
		"read": {
			"cgi-io": [
				"exec"
			],
			"file": {
				"/bin/dmesg -r": [
					"exec"
				],
				"/usr/libexec/syslog-wrapper": [
					"exec"
				]
			},
			"ubus": {
				"file": [
					"stat"
				]
			}
		}
	},
	"luci-mod-status-routes": {
		"description": "Grant access to routing status",
		"read": {
			"file": {
				"/sbin/ip -[46] neigh show": [
					"exec"
				],
				"/sbin/ip -[46] route show table all": [
					"exec"
				],
				"/sbin/ip -[46] rule show": [
					"exec"
				]
			},
			"ubus": {
				"file": [
					"exec"
				]
			}
		}
	},
	"luci-mod-status-channel_analysis": {
		"description": "Grant access to wireless channel status",
		"read": {
			"ubus": {
				"iwinfo": [
					"info",
					"freqlist",
					"scan"
				]
			}
		}
	}
}
___STATUS_ACL_EOF___

# 3) Drop LuCI menu/module caches so the changes are visible immediately.
rm -f /tmp/luci-indexcache.* /tmp/luci-indexcache
rm -rf /tmp/luci-modulecache/
exit 0
___STATUS_FIX_EOF___
chmod 755 files/etc/uci-defaults/98-luci-status-fix

echo "[status] 状态 -> 防火墙 菜单项已删除（menu + ACL + uci-defaults）"
