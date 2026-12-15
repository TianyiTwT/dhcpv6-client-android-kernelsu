#!/system/bin/sh
# lib/common.sh —— 路径常量与探测工具
#
# 本文件被其它脚本以 `. ` 的方式加载，因此必须遵守：
#   * 不调用 exit（会把宿主脚本一起带走）
#   * 不依赖 set -e
#   * 只定义变量和函数，不产生副作用

PATH="/data/adb/ksu/bin:/data/adb/ap/bin:/data/adb/magisk:/system/bin:/vendor/bin:/sbin:$PATH"
export PATH

# ---------------------------------------------------------------- 路径
#
# 运行期文件（配置、DUID、日志、状态）统一放在 /data/adb/dhcp6c。
# 这个路径不是随便定的：它是 dhcp6c 的编译期 --prefix，决定了
# SYSCONFDIR 与 LOCALDBDIR，也就是默认配置文件位置和 DUID 的落盘位置。
# 换成别的路径会让「DUID 持久化」这条地址稳定机制失效。
DHCP6C_PREFIX=${DHCP6C_PREFIX:-/data/adb/dhcp6c}

DHCP6C_CONF=$DHCP6C_PREFIX/dhcp6c.conf
DHCP6C_PIDFILE=$DHCP6C_PREFIX/dhcp6c.pid
DHCP6C_DUID=$DHCP6C_PREFIX/dhcp6c_duid
DHCP6C_SCRIPT=$DHCP6C_PREFIX/dhcp6c-script

DHCP6C_STATE=$DHCP6C_PREFIX/state
DHCP6C_IFDIR=$DHCP6C_STATE/if
DHCP6C_LOGDIR=$DHCP6C_PREFIX/log

DHCP6C_IA_FILE=$DHCP6C_STATE/ia_na.addr   # 上一次拿到的 IA_NA 地址（32 位十六进制，空格分隔）
DHCP6C_IA_PRETTY=$DHCP6C_STATE/ia_na.text # 同一地址的冒号写法，供 WebUI 直接显示
DHCP6C_PAUSED=$DHCP6C_STATE/paused        # 存在即表示用户手动暂停
DHCP6C_DNS_FILE=$DHCP6C_STATE/dns.servers # 服务端下发的 DNS（本期只记录，不启用）
DHCP6C_WD_PID=$DHCP6C_STATE/watchdog.pid
DHCP6C_MODE_FILE=$DHCP6C_STATE/net.mode   # idle | probing | dhcpv6 | slaac | no_iana
DHCP6C_RUN_CONF=$DHCP6C_STATE/dhcp6c.run.conf

DHCP6C_LOG=$DHCP6C_LOGDIR/dhcp6c.log        # dhcp6c 自身的 stdout/stderr
DHCP6C_WD_LOG=$DHCP6C_LOGDIR/watchdog.log   # watchdog 与 ctl 的运行日志
DHCP6C_SCRIPT_LOG=$DHCP6C_LOGDIR/script.log # dhcp6c 回调每次事件记一行

# ---------------------------------------------------------------- 模块目录
#
# KernelSU 在 service.sh / post-fs-data.sh 里注入 MODDIR。
# 其它入口（手动执行、WebUI 调用 action.sh）没有这个变量，
# 就从 $0 反推：脚本要么在 lib/ 要么在 scripts/，其上一级就是模块根。
d6_moddir() {
	if [ -n "$MODDIR" ]; then
		printf '%s\n' "$MODDIR"
		return 0
	fi
	_m=$(readlink -f "$0" 2>/dev/null)
	[ -n "$_m" ] || _m=$0
	case "$_m" in
		*/lib/*|*/scripts/*) printf '%s\n' "${_m%/*/*}" ;;
		*)                   printf '%s\n' "${_m%/*}" ;;
	esac
}

DHCP6C_MODDIR=$(d6_moddir)
DHCP6C_BIN=$DHCP6C_MODDIR/bin/dhcp6c

d6_sleep_short() {
	sleep 0.1 2>/dev/null || sleep 1
}

# ---------------------------------------------------------------- 日志
d6_log() {
	printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)" "$*" >>"$DHCP6C_WD_LOG"
}

# ---------------------------------------------------------------- 接口探测

# 排除环回、虚拟占位、P2P/Wi-Fi Aware/热点、隧道、蜂窝等辅助接口
d6_is_ignored_iface() {
	case "$1" in
		''|lo|dummy*|p2p*|wifi-aware*|aware*|nan*|ap[0-9]*|softap*|swlan*|erspan*|gretap*|ifb*|veth*|docker*|virbr*|br-*|tun*|tap*|wg*|ppp*|rmnet*|r_rmnet*|ccmni*|v4-*|clat*|miw_oem*)
			return 0
			;;
	esac
	return 1
}

# 筛选可运行 DHCPv6 的以太网类型（ARPHRD_ETHER, type=1）候选接口
d6_is_candidate_iface() {
	_cif=$1
	[ -n "$_cif" ] || return 1
	d6_is_ignored_iface "$_cif" && return 1
	[ -e "/sys/class/net/$_cif" ] || return 1
	[ "$(cat "/sys/class/net/$_cif/type" 2>/dev/null)" = "1" ] || return 1
	# 优先要求存在 /device 符号链接（排除 /sys/devices/virtual/net/*），
	# 对部分未挂总线 device 的常见命名接口做兜底放行。
	if [ -e "/sys/class/net/$_cif/device" ]; then
		return 0
	fi
	case "$_cif" in
		wlan*|eth*|usb*|rndis*|ncm*|en[opsx]*) return 0 ;;
	esac
	return 1
}

# 接口类型标签：wifi / usb / eth / net
d6_iface_kind() {
	if [ -n "$1" ] && [ -e "/sys/class/net/$1/wireless" ]; then
		printf 'wifi\n'
		return 0
	fi
	case "$1" in
		usb*|rndis*|ncm*) printf 'usb\n' ;;
		eth*|en[opsx]*)   printf 'eth\n' ;;
		*)                printf 'net\n' ;;
	esac
}

# 枚举候选接口列表（空格分隔）。
#   1. 若 state/ifname 可读且非空，规范化并去重输出其中的每个接口
#   2. 否则扫描 /sys/class/net/*：wlan0 最前，其余「已 up 优先、再按字典序」
#   3. 若未找到任何候选，兜底输出 wlan0
d6_list_ifaces() {
	if [ -r "$DHCP6C_STATE/ifname" ]; then
		_li_raw=$(tr ',\r\n\t' '    ' <"$DHCP6C_STATE/ifname" 2>/dev/null)
		_li_out=
		for _li_tok in $_li_raw; do
			case " $_li_out " in
				*" $_li_tok "*) continue ;;
			esac
			_li_out="${_li_out:+$_li_out }$_li_tok"
		done
		if [ -n "$_li_out" ]; then
			printf '%s\n' "$_li_out"
			return 0
		fi
	fi

	_li_has_wlan0=0
	_li_ups=
	_li_downs=
	for _li_d in /sys/class/net/*; do
		[ -e "$_li_d" ] || continue
		_li_if=${_li_d##*/}
		d6_is_candidate_iface "$_li_if" || continue
		if [ "$_li_if" = "wlan0" ]; then
			_li_has_wlan0=1
		elif d6_iface_up "$_li_if"; then
			_li_ups="${_li_ups:+$_li_ups }$_li_if"
		else
			_li_downs="${_li_downs:+$_li_downs }$_li_if"
		fi
	done

	_li_res=
	[ "$_li_has_wlan0" = 1 ] && _li_res=wlan0
	[ -n "$_li_ups" ] && _li_res="${_li_res:+$_li_res }$_li_ups"
	[ -n "$_li_downs" ] && _li_res="${_li_res:+$_li_res }$_li_downs"
	printf '%s\n' "${_li_res:-wlan0}"
}

# 主目标接口：从 d6_list_ifaces 中选第一个已 up 的接口；都不 up 则选第一个候选。
d6_resolve_ifname() {
	_ri_list=$(d6_list_ifaces)
	_ri_first=
	for _ri_if in $_ri_list; do
		[ -n "$_ri_first" ] || _ri_first=$_ri_if
		if d6_iface_up "$_ri_if"; then
			printf '%s\n' "$_ri_if"
			return 0
		fi
	done
	printf '%s\n' "${_ri_first:-wlan0}"
}

# 剥离数字后缀前导零，避免 POSIX 算术将其当作八进制
d6__dec_suffix() {
	_sfx=$1
	case "$_sfx" in
		''|*[!0-9]*) return 1 ;;
	esac
	while :; do
		case "$_sfx" in
			0[0-9]*) _sfx=${_sfx#0} ;;
			*) break ;;
		esac
	done
	printf '%s\n' "$_sfx"
}

# 为接口名生成确定性、无冲突的 IAID（纯 POSIX shell）。
# wlan0 固定为 0，与原有 dhcp6c.conf 保持兼容；其余接口按类别分区或哈希映射。
d6_iaid_for_ifname() {
	_name=$1
	case "$_name" in
		wlan0)
			printf '0\n'
			return 0
			;;
		wlan[0-9]*)
			if _n=$(d6__dec_suffix "${_name#wlan}"); then
				printf '%s\n' "$((10 + _n))"
				return 0
			fi
			;;
		eth[0-9]*)
			if _n=$(d6__dec_suffix "${_name#eth}"); then
				printf '%s\n' "$((100 + _n))"
				return 0
			fi
			;;
		usb[0-9]*)
			if _n=$(d6__dec_suffix "${_name#usb}"); then
				printf '%s\n' "$((200 + _n))"
				return 0
			fi
			;;
		rndis[0-9]*)
			if _n=$(d6__dec_suffix "${_name#rndis}"); then
				printf '%s\n' "$((300 + _n))"
				return 0
			fi
			;;
		ncm[0-9]*)
			if _n=$(d6__dec_suffix "${_name#ncm}"); then
				printf '%s\n' "$((400 + _n))"
				return 0
			fi
			;;
	esac

	_bytes=$(printf '%s' "$_name" | od -An -tu1 2>/dev/null)
	if [ -z "$_bytes" ]; then
		printf '500\n'
		return 0
	fi
	_h=0
	for _b in $_bytes; do
		case "$_b" in
			''|*[!0-9]*) continue ;;
		esac
		_h=$(( (_h * 131 + _b) % 64000 ))
	done
	printf '%s\n' "$((500 + _h))"
}

d6_iface_exists() {
	[ -n "$1" ] && [ -e "/sys/class/net/$1" ]
}

# 部分 USB 网卡（rndis/ncm/ecm）内核驱动不上报 RFC2863 operstate，保持 unknown；
# 此时以 IFF_UP（flags 最低位为奇数）且 carrier 不为 0 判定就绪。
d6_iface_up() {
	[ -n "$1" ] || return 1
	_iu_op=$(cat "/sys/class/net/$1/operstate" 2>/dev/null)
	[ "$_iu_op" = "up" ] && return 0
	if [ "$_iu_op" = "unknown" ]; then
		_iu_flags=$(cat "/sys/class/net/$1/flags" 2>/dev/null)
		_iu_car=$(cat "/sys/class/net/$1/carrier" 2>/dev/null)
		case "$_iu_flags" in
			*[13579bdfBDF])
				[ "$_iu_car" != "0" ] && return 0
				;;
		esac
	fi
	return 1
}

# 接口上是否已经就绪链路本地地址（scope=20）。
# 刚连上 Wi-Fi 时 fe80:: 可能还在做 DAD，未就绪前 afpkt_send 会取不到源地址。
d6_iface_has_linklocal() {
	[ -r /proc/net/if_inet6 ] || return 1
	while read -r _v6a _v6idx _v6plen _v6scope _v6flags _v6dev; do
		[ "$_v6dev" = "$1" ] && [ "$_v6scope" = "20" ] && return 0
	done < /proc/net/if_inet6
	return 1
}

# d6_iface_has_addr <ifname> <32位小写十六进制>
# /proc/net/if_inet6 的每行是固定宽度字段：
#   <32位十六进制地址> <ifindex> <前缀长> <scope> <flags> <接口名>
# 接口名前有补位空格，靠 read 的默认 IFS 吃掉。
d6_iface_has_addr() {
	[ -r /proc/net/if_inet6 ] || return 1
	while read -r _v6a _v6idx _v6plen _v6scope _v6flags _v6dev; do
		[ "$_v6dev" = "$1" ] && [ "$_v6a" = "$2" ] && return 0
	done < /proc/net/if_inet6
	return 1
}

# d6_iface_has_any_ia <ifname> "<空格分隔的32位hex列表>"
d6_iface_has_any_ia() {
	_v6if=$1
	_v6list=$2
	[ -n "$_v6list" ] || return 1
	[ -r /proc/net/if_inet6 ] || return 1
	while read -r _v6a _v6idx _v6plen _v6scope _v6flags _v6dev; do
		[ "$_v6dev" = "$_v6if" ] || continue
		for _v6h in $_v6list; do
			[ "$_v6a" = "$_v6h" ] && return 0
		done
	done < /proc/net/if_inet6
	return 1
}

# 接口上全局 IPv6 地址（scope=00）的条数。仅用于诊断展示。
d6_count_global_v6() {
	_v6n=0
	[ -r /proc/net/if_inet6 ] || { printf '0\n'; return 0; }
	while read -r _v6a _v6idx _v6plen _v6scope _v6flags _v6dev; do
		[ "$_v6dev" = "$1" ] || continue
		[ "$_v6scope" = "00" ] && _v6n=$((_v6n + 1))
	done < /proc/net/if_inet6
	printf '%s\n' "$_v6n"
}

# 统计接口上「非本模块获取」的全局 IPv6 地址条数（例如 SLAAC / DHCPv6-PD / 原生地址）。
# 用法：d6_count_external_v6 <ifname> "<ia_hex_list>"
d6_count_external_v6() {
	_v6if=$1
	_v6list=$2
	_v6n=0
	[ -r /proc/net/if_inet6 ] || { printf '0\n'; return 0; }
	while read -r _v6a _v6idx _v6plen _v6scope _v6flags _v6dev; do
		[ "$_v6dev" = "$_v6if" ] && [ "$_v6scope" = "00" ] || continue
		_v6mine=0
		for _v6h in $_v6list; do
			if [ "$_v6a" = "$_v6h" ]; then
				_v6mine=1
				break
			fi
		done
		[ "$_v6mine" = 0 ] && _v6n=$((_v6n + 1))
	done < /proc/net/if_inet6
	printf '%s\n' "$_v6n"
}

# 链路指纹（零 fork）：用于识别跨 Wi-Fi 热切换或重连事件
d6_link_sig() {
	_ls_if=$1
	_ls_cc=0
	_ls_idx=0
	_ls_mac=0
	[ -r "/sys/class/net/$_ls_if/carrier_changes" ] && IFS= read -r _ls_cc < "/sys/class/net/$_ls_if/carrier_changes" 2>/dev/null
	[ -r "/sys/class/net/$_ls_if/ifindex" ] && IFS= read -r _ls_idx < "/sys/class/net/$_ls_if/ifindex" 2>/dev/null
	[ -r "/sys/class/net/$_ls_if/address" ] && IFS= read -r _ls_mac < "/sys/class/net/$_ls_if/address" 2>/dev/null
	printf '%s:%s:%s\n' "${_ls_cc:-0}" "${_ls_idx:-0}" "${_ls_mac:-0}"
}

# ---------------------------------------------------------------- 进程与接口状态

d6_if_dir() {
	printf '%s\n' "$DHCP6C_IFDIR/$1"
}

d6__conf_ifname() {
	[ -r "$DHCP6C_CONF" ] || return 1
	sed -n 's/^[[:space:]]*interface[[:space:]]\{1,\}\([^[:space:]{]*\).*/\1/p' \
		"$DHCP6C_CONF" 2>/dev/null | head -n 1
}

d6__read_if_state() {
	_rs_rel=$1
	_rs_legacy=$2
	_rs_if=$3
	if [ -n "$_rs_if" ]; then
		if [ -r "$DHCP6C_IFDIR/$_rs_if/$_rs_rel" ]; then
			_rs_v=$(cat "$DHCP6C_IFDIR/$_rs_if/$_rs_rel" 2>/dev/null)
			[ -n "$_rs_v" ] && { printf '%s\n' "$_rs_v"; return 0; }
			return 1
		fi
		if [ ! -d "$DHCP6C_IFDIR/$_rs_if" ] && [ -r "$_rs_legacy" ]; then
			if [ "$_rs_if" = "wlan0" ] || [ "$_rs_if" = "$(d6__conf_ifname)" ]; then
				_rs_v=$(cat "$_rs_legacy" 2>/dev/null)
				[ -n "$_rs_v" ] && { printf '%s\n' "$_rs_v"; return 0; }
			fi
		fi
		return 1
	fi

	_rs_rif=$(d6_resolve_ifname)
	if [ -r "$DHCP6C_IFDIR/$_rs_rif/$_rs_rel" ]; then
		_rs_v=$(cat "$DHCP6C_IFDIR/$_rs_rif/$_rs_rel" 2>/dev/null)
		[ -n "$_rs_v" ] && { printf '%s\n' "$_rs_v"; return 0; }
	fi
	if [ -r "$_rs_legacy" ]; then
		_rs_v=$(cat "$_rs_legacy" 2>/dev/null)
		[ -n "$_rs_v" ] && { printf '%s\n' "$_rs_v"; return 0; }
	fi
	return 1
}

d6_net_mode() {
	d6__read_if_state "net.mode" "$DHCP6C_MODE_FILE" "$1"
}

# 校验 pidfile 中的 dhcp6c 是否真的活着：排除僵尸态与 PID 回收后的同名错配。
d6__alive_pid_from_file() {
	[ -r "$1" ] || return 1
	_dp_ap=$(cat "$1" 2>/dev/null)
	case "$_dp_ap" in
		''|*[!0-9]*) return 1 ;;
	esac
	[ -d "/proc/$_dp_ap" ] || return 1
	grep -q '^State:[[:space:]]*Z' "/proc/$_dp_ap/status" 2>/dev/null && return 1
	[ "$(cat "/proc/$_dp_ap/comm" 2>/dev/null)" = dhcp6c ] || return 1
	printf '%s\n' "$_dp_ap"
	return 0
}

# 传参时返回指定接口正在运行的 dhcp6c PID；不传参时返回全部运行中 PID（空格分隔）。
d6_pid() {
	if [ -n "$1" ]; then
		_dp_p=$(d6__alive_pid_from_file "$DHCP6C_IFDIR/$1/dhcp6c.pid") && {
			printf '%s\n' "$_dp_p"
			return 0
		}
		if [ -r "$DHCP6C_PIDFILE" ]; then
			if [ "$1" = "wlan0" ] || [ "$1" = "$(d6_resolve_ifname)" ]; then
				_dp_p=$(d6__alive_pid_from_file "$DHCP6C_PIDFILE") && {
					printf '%s\n' "$_dp_p"
					return 0
				}
			fi
		fi
		return 1
	fi

	_dp_pids=
	for _dp_pf in "$DHCP6C_IFDIR"/*/dhcp6c.pid "$DHCP6C_PIDFILE"; do
		[ -r "$_dp_pf" ] || continue
		_dp_p=$(d6__alive_pid_from_file "$_dp_pf") || continue
		case " $_dp_pids " in
			*" $_dp_p "*) continue ;;
		esac
		_dp_pids="${_dp_pids:+$_dp_pids }$_dp_p"
	done
	[ -n "$_dp_pids" ] || return 1
	printf '%s\n' "$_dp_pids"
	return 0
}

d6_is_running() {
	if [ -n "$1" ]; then
		d6_pid "$1" >/dev/null 2>&1
	else
		d6_pid >/dev/null 2>&1
	fi
}

d6_is_paused() {
	[ -e "$DHCP6C_PAUSED" ]
}

# 模块是否已被停用/待卸载。KernelSU 就是靠这两个文件表达状态的。
d6_is_module_off() {
	[ -e "$DHCP6C_MODDIR/disable" ] || [ -e "$DHCP6C_MODDIR/remove" ]
}

# 上一次拿到的 IA_NA 地址（32 位十六进制，空格分隔）。没有则返回非零。
d6_ia_addr() {
	d6__read_if_state "ia_na.addr" "$DHCP6C_IA_FILE" "$1"
}

d6_ia_pretty() {
	d6__read_if_state "ia_na.text" "$DHCP6C_IA_PRETTY" "$1"
}

d6_dns_servers() {
	d6__read_if_state "dns.servers" "$DHCP6C_DNS_FILE" "$1"
}

# ---------------------------------------------------------------- 模块简介
#
# 管理器每打开一次模块列表都会**重新读** module.prop，所以直接改它的
# description，卡片上就能显示实时状态。这条路不需要任何管理器专有接口，
# KernelSU（含 SukiSU）与 Magisk 都适用 —— 靠的就是它们都老老实实读文件。
#
# 约定：动态状态写成
#
#     description=【<状态短语>】<静态文案>
#
# 静态文案**不另存文件**，而是每次从当前 description 里剥掉 【...】 前缀得到。
# 这么设计是为了自愈：模块更新时 handle_updated_modules() 会把 live 目录整个
# 换成新解包的副本，module.prop 回到没有前缀的静态版，下一拍就又补上了。
# 若把静态文案抄一份到 state/ 里，一旦两边不同步就会永久漂移（改了文案却
# 显示旧词），而且还得回答「以哪个为准」。
D6_DESC_PROP=$DHCP6C_MODDIR/module.prop

# 单接口一句话状态短语。参数：<接口名>；结果打到 stdout。
#
# 判断顺序刻意如此：先排除「本来就不该工作」的原因，最后才说工作结果。
# 否则未联网时会显示成「没有获取到地址」，看着像模块坏了。
d6_status_short_if() {
	_ss_sif=$1

	d6_is_module_off && { printf '已停用'; return 0; }
	d6_is_paused     && { printf '已暂停'; return 0; }

	if ! d6_iface_exists "$_ss_sif"; then
		printf '未连接网络'
		return 0
	fi
	if ! d6_iface_up "$_ss_sif"; then
		printf '接口未就绪'
		return 0
	fi

	# 本模块 IA_NA 地址仍在接口上
	_ss_e=$(d6_ia_addr "$_ss_sif" 2>/dev/null)
	if [ -n "$_ss_e" ] && d6_iface_has_any_ia "$_ss_sif" "$_ss_e"; then
		printf '已获取 IPv6 地址'
		return 0
	fi

	# 网络已有 SLAAC / 原生全局 IPv6（且非本模块正在探测或已判定为 slaac）
	_ss_ext=$(d6_count_external_v6 "$_ss_sif" "$_ss_e")
	_ss_mode=$(d6_net_mode "$_ss_sif" 2>/dev/null)
	if [ "$_ss_ext" -gt 0 ]; then
		if [ "$_ss_mode" = "slaac" ] || ! d6_is_running "$_ss_sif"; then
			printf '已获取 IPv6（SLAAC）'
			return 0
		fi
	fi

	if d6_is_running "$_ss_sif"; then
		printf '正在获取 IPv6 地址'
	elif [ "$_ss_mode" = "no_iana" ]; then
		printf '当前网络无 DHCPv6'
	else
		printf '客户端未运行'
	fi
	return 0
}

# 一句话状态汇总（传参时返回单接口短语；不传参时遍历全部候选接口汇总）。
d6_status_short() {
	if [ -n "$1" ]; then
		d6_status_short_if "$1"
		return 0
	fi

	d6_is_module_off && { printf '已停用'; return 0; }
	d6_is_paused     && { printf '已暂停'; return 0; }

	_ss_ifaces=$(d6_list_ifaces)
	_ss_any_exists=0
	_ss_up_list=
	_ss_up_cnt=0
	_ss_n_dhcp=0
	_ss_n_slaac=0
	_ss_n_run=0
	_ss_n_noiana=0

	for _ss_if in $_ss_ifaces; do
		if d6_iface_exists "$_ss_if"; then
			_ss_any_exists=1
		else
			continue
		fi
		d6_iface_up "$_ss_if" || continue
		_ss_up_list="${_ss_up_list:+$_ss_up_list }$_ss_if"
		_ss_up_cnt=$((_ss_up_cnt + 1))

		_ss_e=$(d6_ia_addr "$_ss_if" 2>/dev/null)
		if [ -n "$_ss_e" ] && d6_iface_has_any_ia "$_ss_if" "$_ss_e"; then
			_ss_n_dhcp=$((_ss_n_dhcp + 1))
			continue
		fi
		_ss_ext=$(d6_count_external_v6 "$_ss_if" "$_ss_e")
		_ss_mode=$(d6_net_mode "$_ss_if" 2>/dev/null)
		if [ "$_ss_ext" -gt 0 ] && { [ "$_ss_mode" = "slaac" ] || ! d6_is_running "$_ss_if"; }; then
			_ss_n_slaac=$((_ss_n_slaac + 1))
		elif d6_is_running "$_ss_if"; then
			_ss_n_run=$((_ss_n_run + 1))
		elif [ "$_ss_mode" = "no_iana" ]; then
			_ss_n_noiana=$((_ss_n_noiana + 1))
		fi
	done

	if [ "$_ss_up_cnt" -eq 0 ]; then
		if [ "$_ss_any_exists" -eq 1 ]; then
			printf '接口未就绪'
		else
			printf '未连接网络'
		fi
		return 0
	fi

	if [ "$_ss_up_cnt" -eq 1 ]; then
		d6_status_short_if "$_ss_up_list"
		return 0
	fi

	if [ "$_ss_n_dhcp" -gt 0 ]; then
		printf '已获取 IPv6（%s 接口）' "$_ss_n_dhcp"
	elif [ "$_ss_n_slaac" -eq "$_ss_up_cnt" ]; then
		printf '已获取 IPv6（SLAAC）'
	elif [ "$_ss_n_run" -gt 0 ]; then
		printf '正在获取 IPv6 地址'
	elif [ "$_ss_n_slaac" -gt 0 ]; then
		printf '已获取 IPv6（SLAAC）'
	elif [ "$_ss_n_noiana" -eq "$_ss_up_cnt" ]; then
		printf '当前网络无 DHCPv6'
	else
		printf '客户端未运行'
	fi
	return 0
}

# 刷新模块简介。参数：<状态短语>
#
# 只在整行内容真的变了才写文件。watchdog 每 5 秒调一次，绝大多数时候状态没变，
# 那就不该去动它 —— 除了无谓的写放大，还会让模块目录的 mtime 一直在跳。
# 状态没变时这里只做一次纯内建的读，不 fork、不产生任何写入。
d6_desc_update() {
	_prop=$D6_DESC_PROP
	[ -n "$1" ] || return 0
	[ -r "$_prop" ] && [ -w "$_prop" ] || return 0

	# 读出当前 description。`|| [ -n "$_line" ]` 是为了兜住「最后一行没有
	# 换行符」的情况：那时 read 返回非零，但变量其实已经赋好了值，
	# 只写 `while read` 会把这一行整个丢掉。
	_cur=
	while IFS= read -r _line || [ -n "$_line" ]; do
		case "$_line" in
			description=*) _cur=${_line#description=}; break ;;
		esac
	done < "$_prop"
	[ -n "$_cur" ] || return 0     # 没有 description 行就别自作主张造一个

	# 【旧状态】静态文案 -> 静态文案
	case "$_cur" in
		【*】*) _base=${_cur#*】} ;;
		*)      _base=$_cur ;;
	esac

	_new="【$1】$_base"
	[ "$_cur" = "$_new" ] && return 0

	# 其余行原样保留，description 统一挪到末尾（管理器不关心键的顺序）。
	# 先写同目录临时文件再 mv：rename 是原子的，管理器不会读到写了一半的
	# module.prop（那种情况在它眼里就是「这个模块坏了」）。
	_tmp="$_prop.tmp.$$"
	{
		while IFS= read -r _line || [ -n "$_line" ]; do
			case "$_line" in
				description=*) : ;;
				*)             printf '%s\n' "$_line" ;;
			esac
		done < "$_prop"
		printf 'description=%s\n' "$_new"
	} >"$_tmp" 2>/dev/null || { rm -f "$_tmp"; return 1; }

	mv -f "$_tmp" "$_prop" 2>/dev/null || { rm -f "$_tmp"; return 1; }
	return 0
}
