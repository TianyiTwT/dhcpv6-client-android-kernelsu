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

# 排除辅助/虚拟无线接口（P2P、Wi-Fi Aware、热点 AP、虚拟占位接口）
d6_is_ignored_wifi() {
	case "$1" in
		p2p*|wifi-aware*|aware*|nan*|ap[0-9]*|softap*|swlan*|dummy*) return 0 ;;
	esac
	return 1
}

# 目标接口名。优先级：
#   1. state/ifname（由 WebUI 或用户显式指定）
#   2. 扫描当前实际 operstate=up 的主站无线接口（wlan0 优先）
#   3. dhcp6c.conf 里配置的 interface（若在当前设备上存在）
#   4. 扫描到的第一个主站无线接口
#   5. 兜底 wlan0
d6_resolve_ifname() {
	if [ -r "$DHCP6C_STATE/ifname" ]; then
		_n=$(cat "$DHCP6C_STATE/ifname" 2>/dev/null)
		[ -n "$_n" ] && { printf '%s\n' "$_n"; return 0; }
	fi

	_any=
	_up=
	for _d in /sys/class/net/*/wireless; do
		[ -e "$_d" ] || continue
		_i=${_d%/wireless}
		_i=${_i##*/}
		d6_is_ignored_wifi "$_i" && continue
		[ -n "$_any" ] || _any=$_i
		if [ "$(cat "/sys/class/net/$_i/operstate" 2>/dev/null)" = up ]; then
			if [ "$_i" = "wlan0" ]; then
				printf '%s\n' "$_i"
				return 0
			fi
			[ -n "$_up" ] || _up=$_i
		fi
	done
	[ -n "$_up" ] && { printf '%s\n' "$_up"; return 0; }

	if [ -r "$DHCP6C_CONF" ]; then
		_n=$(sed -n 's/^[[:space:]]*interface[[:space:]]\{1,\}\([^[:space:]{]*\).*/\1/p' \
			"$DHCP6C_CONF" 2>/dev/null | head -n 1)
		if [ -n "$_n" ] && [ -e "/sys/class/net/$_n" ]; then
			printf '%s\n' "$_n"
			return 0
		fi
	fi

	[ -n "$_any" ] && { printf '%s\n' "$_any"; return 0; }

	printf '%s\n' wlan0
}

d6_iface_exists() {
	[ -n "$1" ] && [ -e "/sys/class/net/$1" ]
}

d6_iface_up() {
	[ -n "$1" ] && [ "$(cat "/sys/class/net/$1/operstate" 2>/dev/null)" = up ]
}

# 接口上是否已经就绪链路本地地址（scope=20）。
# 刚连上 Wi-Fi 时 fe80:: 可能还在做 DAD，未就绪前 afpkt_send 会取不到源地址。
d6_iface_has_linklocal() {
	[ -r /proc/net/if_inet6 ] || return 1
	while read -r _a _i _p _s _f _dev; do
		[ "$_dev" = "$1" ] && [ "$_s" = "20" ] && return 0
	done < /proc/net/if_inet6
	return 1
}

# d6_iface_has_addr <ifname> <32位小写十六进制>
# /proc/net/if_inet6 的每行是固定宽度字段：
#   <32位十六进制地址> <ifindex> <前缀长> <scope> <flags> <接口名>
# 接口名前有补位空格，靠 read 的默认 IFS 吃掉。
d6_iface_has_addr() {
	[ -r /proc/net/if_inet6 ] || return 1
	while read -r _a _i _p _s _f _dev; do
		[ "$_dev" = "$1" ] && [ "$_a" = "$2" ] && return 0
	done < /proc/net/if_inet6
	return 1
}

# d6_iface_has_any_ia <ifname> "<空格分隔的32位hex列表>"
d6_iface_has_any_ia() {
	_if=$1
	_list=$2
	[ -n "$_list" ] || return 1
	[ -r /proc/net/if_inet6 ] || return 1
	while read -r _a _i _p _s _f _dev; do
		[ "$_dev" = "$_if" ] || continue
		for _h in $_list; do
			[ "$_a" = "$_h" ] && return 0
		done
	done < /proc/net/if_inet6
	return 1
}

# 接口上全局 IPv6 地址（scope=00）的条数。仅用于诊断展示。
d6_count_global_v6() {
	_n=0
	[ -r /proc/net/if_inet6 ] || { printf '0\n'; return 0; }
	while read -r _a _i _p _s _f _dev; do
		[ "$_dev" = "$1" ] || continue
		[ "$_s" = "00" ] && _n=$((_n + 1))
	done < /proc/net/if_inet6
	printf '%s\n' "$_n"
}

# 统计接口上「非本模块获取」的全局 IPv6 地址条数（例如 SLAAC / DHCPv6-PD / 原生地址）。
# 用法：d6_count_external_v6 <ifname> "<ia_hex_list>"
d6_count_external_v6() {
	_if=$1
	_list=$2
	_n=0
	[ -r /proc/net/if_inet6 ] || { printf '0\n'; return 0; }
	while read -r _a _i _p _s _f _dev; do
		[ "$_dev" = "$_if" ] && [ "$_s" = "00" ] || continue
		_mine=0
		for _h in $_list; do
			if [ "$_a" = "$_h" ]; then
				_mine=1
				break
			fi
		done
		[ "$_mine" = 0 ] && _n=$((_n + 1))
	done < /proc/net/if_inet6
	printf '%s\n' "$_n"
}

# 链路指纹（零 fork）：用于识别跨 Wi-Fi 热切换或重连事件
d6_link_sig() {
	_if=$1
	_cc=0
	_idx=0
	_mac=0
	[ -r "/sys/class/net/$_if/carrier_changes" ] && IFS= read -r _cc < "/sys/class/net/$_if/carrier_changes" 2>/dev/null
	[ -r "/sys/class/net/$_if/ifindex" ] && IFS= read -r _idx < "/sys/class/net/$_if/ifindex" 2>/dev/null
	[ -r "/sys/class/net/$_if/address" ] && IFS= read -r _mac < "/sys/class/net/$_if/address" 2>/dev/null
	printf '%s:%s:%s\n' "${_cc:-0}" "${_idx:-0}" "${_mac:-0}"
}

d6_net_mode() {
	[ -r "$DHCP6C_MODE_FILE" ] || return 1
	IFS= read -r _m < "$DHCP6C_MODE_FILE" 2>/dev/null
	[ -n "$_m" ] || return 1
	printf '%s\n' "$_m"
}

# ---------------------------------------------------------------- 进程状态

d6_pid() {
	[ -r "$DHCP6C_PIDFILE" ] || return 1
	_p=$(cat "$DHCP6C_PIDFILE" 2>/dev/null)
	case "$_p" in
		''|*[!0-9]*) return 1 ;;
	esac
	printf '%s\n' "$_p"
}

# 判断 dhcp6c 是否真的活着。
#
# 不能只信 pidfile：dhcp6c 退出后不会清理它，而 PID 会被系统回收。
# 万一回收给了别的进程，只看「/proc/<pid> 存在」会得到假阳性，
# 于是 watchdog 永远不去拉新的客户端。所以再核对一次进程名，
# 并排除僵尸态。
d6_is_running() {
	_p=$(d6_pid) || return 1
	[ -d "/proc/$_p" ] || return 1
	grep -q '^State:[[:space:]]*Z' "/proc/$_p/status" 2>/dev/null && return 1
	[ "$(cat "/proc/$_p/comm" 2>/dev/null)" = dhcp6c ] || return 1
	return 0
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
	[ -r "$DHCP6C_IA_FILE" ] || return 1
	_a=$(cat "$DHCP6C_IA_FILE" 2>/dev/null)
	[ -n "$_a" ] || return 1
	printf '%s\n' "$_a"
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

# 一句话状态，给模块简介用。参数：<接口名>；结果打到 stdout，用 $(...) 取。
#
# 判断顺序刻意如此：先排除「本来就不该工作」的原因，最后才说工作结果。
# 否则没连 Wi-Fi 时会显示成「没有获取到地址」，看着像模块坏了。
d6_status_short() {
	_sif=$1

	d6_is_module_off && { printf '已停用'; return 0; }
	d6_is_paused     && { printf '已暂停'; return 0; }

	if ! d6_iface_exists "$_sif"; then
		printf '未连接 Wi-Fi'
		return 0
	fi
	if ! d6_iface_up "$_sif"; then
		printf 'Wi-Fi 未就绪'
		return 0
	fi

	# 本模块 IA_NA 地址仍在接口上
	_e=$(d6_ia_addr 2>/dev/null)
	if [ -n "$_e" ] && d6_iface_has_any_ia "$_sif" "$_e"; then
		printf '已获取 IPv6 地址'
		return 0
	fi

	# 网络已有 SLAAC / 原生全局 IPv6（且非本模块正在探测或已判定为 slaac）
	_ext=$(d6_count_external_v6 "$_sif" "$_e")
	_mode=$(d6_net_mode 2>/dev/null)
	if [ "$_ext" -gt 0 ]; then
		if [ "$_mode" = "slaac" ] || ! d6_is_running; then
			printf '已获取 IPv6（SLAAC）'
			return 0
		fi
	fi

	if d6_is_running; then
		printf '正在获取 IPv6 地址'
	elif [ "$_mode" = "no_iana" ]; then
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
