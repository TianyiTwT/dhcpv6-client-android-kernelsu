#!/system/bin/sh
#
# dhcp6c-watchdog.sh —— dhcp6c 的监督进程（常驻）
#
# ── 为什么必须有它 ───────────────────────────────────────────────
#
# Android 自己的 DHCP（v4、以及 11+ 的 DHCPv6-PD）不需要看门狗，因为
# IpClient / ConnectivityService 就是它的监督者和生命周期所有者：
#   * 网络需要地址时启动它，网络消失时停掉它；
#   * 重连、漫游时由框架重建它；
#   * 它拿到的租约被写进 LinkProperties，由框架负责保管，
#     别的组件不会把这份地址当成「未知来源」清掉。
#
# 而 dhcp6c 是模块从外面拉起来的、Android 网络栈完全不知道的进程，
# 上面四件事一件都没有。更麻烦的是 wide-dhcpv6 本身也不监听链路事件 ——
# 源码里没有任何 PF_ROUTE / RTM_ 处理，只在启动时 ifinit() 一次，
# 主循环仅 select() 在 DHCPv6 socket 上。于是：
#   * Wi-Fi 重连、地址被系统清掉，它都不知道；
#   * 只能等自己 75 分钟一次的 T1 续租，可那时旧地址早已不在、续租必然失败；
#   * 进程若被 lmkd 之类干掉，没有任何东西会把它拉起来。
#
# 这个脚本补的就是「谁、在什么时候、因为什么，去启动或重启它」这一层。
# 在 BSD 上这个角色是 rc 脚本，Android 上没有对应的钩子。
#
# 顺带它还负责一件事：每拍把当前状态写进 module.prop 的 description，
# 于是管理器卡片上能看到「已获取 IPv6 地址 / 未连接 Wi-Fi」这类实时状态
# （管理器每次打开都会重读 module.prop）。实现见 common.sh 的 d6_desc_update()。
#
# ── 两个设计取舍 ─────────────────────────────────────────────────
#
# 1) 轮询，而不是监听事件。
#    设备上没有可用的 netlink 事件工具：toybox 的 ip 不支持 monitor，
#    busybox 的 ip 只认 address|route|link|neigh|rule。所以只能轮询。
#    读 /proc/net/if_inet6 用的是 shell 内建 read，不 fork 任何进程，
#    每 5 秒一次的代价可以忽略（对比：dhcp6c 若用全放行的 BPF，
#    空载就有 20 次/秒唤醒）。
#
# 2) 判据是「上一次拿到的地址还在不在」，而不是「地址集合变没变」。
#    后者看着更通用，其实会自我激发：dhcp6c 自己把地址加上去这个动作
#    本身就让集合变了，于是看门狗重启 dhcp6c，dhcp6c 重新加地址，
#    集合又变 —— 无限重启。盯着「某个具体地址消失了」才没有这个问题，
#    因为地址出现不会触发重启，只有消失会。

_self=$(readlink -f "$0" 2>/dev/null)
[ -n "$_self" ] || _self=$0
MODDIR=${MODDIR:-${_self%/*/*}}
. "$MODDIR/lib/common.sh"

CTL="$DHCP6C_MODDIR/lib/dhcp6c-ctl.sh"

mkdir -p "$DHCP6C_STATE" "$DHCP6C_IFDIR" "$DHCP6C_LOGDIR"
printf '%s\n' "$$" > "$DHCP6C_WD_PID"

# 收到 TERM 时把 pid 文件收干净，免得下次启动误判「已有实例在跑」。
trap 'rm -f "$DHCP6C_WD_PID"; exit 0' TERM INT

interval=5              # 正常巡检间隔（秒）
probe_slaac_ticks=4     # 已有外部 IPv6 时，探测 20s 无 IA_NA 则转 slaac 待命
probe_none_ticks=6      # 无任何全局 IPv6 时，探测 30s 无 IA_NA 则转 no_iana 待命
reprobe_none_ticks=60   # no_iana 模式下每 5 分钟（60 拍）复探一次

standby_logged=0
rotate_tick=0

d6_log "watchdog 启动 pid=$$，当前候选接口：$(d6_list_ifaces)"

wd_write_atomic() {
	_w_target=$1
	_w_val=$2
	_w_tmp="$_w_target.tmp.$$"
	printf '%s\n' "$_w_val" >"$_w_tmp" 2>/dev/null && mv -f "$_w_tmp" "$_w_target" 2>/dev/null || rm -f "$_w_tmp"
}

wd_set_mode() {
	_w_if=$1
	_w_m=$2
	mkdir -p "$DHCP6C_IFDIR/$_w_if"
	wd_write_atomic "$DHCP6C_IFDIR/$_w_if/net.mode" "$_w_m"
	if [ "$_w_if" = "wlan0" ]; then
		wd_write_atomic "$DHCP6C_MODE_FILE" "$_w_m"
	fi
}

wd_clear_ia() {
	_w_cif=$1
	rm -f "$DHCP6C_IFDIR/$_w_cif/ia_na.addr" "$DHCP6C_IFDIR/$_w_cif/ia_na.text"
	if [ "$_w_cif" = "wlan0" ]; then
		rm -f "$DHCP6C_IA_FILE" "$DHCP6C_IA_PRETTY"
	fi
}

wd_read_state() {
	_w_sf="$DHCP6C_IFDIR/$1/wd.state"
	fail=0
	probe_ticks=0
	idle_ticks=0
	cooldown=0
	idle_stopped=0
	[ -r "$_w_sf" ] || return 0
	read -r _w_f _w_p _w_i _w_c _w_s <"$_w_sf" 2>/dev/null || return 0
	case "$_w_f" in ''|*[!0-9]*) _w_f=0 ;; esac
	case "$_w_p" in ''|*[!0-9]*) _w_p=0 ;; esac
	case "$_w_i" in ''|*[!0-9]*) _w_i=0 ;; esac
	case "$_w_c" in ''|*[!0-9]*) _w_c=0 ;; esac
	case "$_w_s" in ''|*[!0-9]*) _w_s=0 ;; esac
	fail=$_w_f
	probe_ticks=$_w_p
	idle_ticks=$_w_i
	cooldown=$_w_c
	idle_stopped=$_w_s
}

wd_save_state() {
	mkdir -p "$DHCP6C_IFDIR/$1"
	wd_write_atomic "$DHCP6C_IFDIR/$1/wd.state" "$2 $3 $4 $5 $6"
}

wd_mark_idle() {
	_w_mif=$1
	d6_log "接口 $_w_mif 不可用或未连接，停掉 dhcp6c 进入待命"
	# ⚠️ 这里必须用 hold，不能用 stop（详见顶部注释与 docs/design.md）。
	"$CTL" hold "$_w_mif" >/dev/null 2>&1
	wd_clear_ia "$_w_mif"
	wd_set_mode "$_w_mif" idle
	wd_save_state "$_w_mif" 0 0 0 0 1
	rm -f "$DHCP6C_IFDIR/$_w_mif/link.sig"
}

# 日志轮转：只在超过阈值时动手，避免长跑之后文件无限膨胀。
rotate_logs() {
	for _lf in "$DHCP6C_WD_LOG" "$DHCP6C_LOG" "$DHCP6C_SCRIPT_LOG"; do
		[ -r "$_lf" ] || continue
		_sz=$(wc -c < "$_lf" 2>/dev/null)
		case "$_sz" in ''|*[!0-9]*) continue ;; esac
		if [ "$_sz" -gt 131072 ]; then
			tail -n 400 "$_lf" > "$_lf.tmp" 2>/dev/null && mv "$_lf.tmp" "$_lf"
		fi
	done
}

# 先睡一个巡检周期再进入正式循环。
#
# 原因：刚被 ctl 拉起来时，ctl 紧接着就会自己启动 dhcp6c（快路径）。
# 如果不延迟，watchdog 第一轮立刻看到「进程还没起来」，
# 于是又走一遍 stop+start，白白多一次重启、日志里也会多出重复条目。
# 延迟一拍能避开这个窗口；窗口万一没避开也无所谓 —— 所有启停都由
# ctl 的互斥锁串行化，最坏只是多重启一次，不会出现两个实例。
sleep "$interval"

while :; do
	# ── 刷新模块卡片上的简介（module.prop 的 description）
	#
	# 放在最前面，是为了「暂停 / 已停用 / 未连接」这些状态也能被写出去：
	# 下面几个分支都会 continue，放到后面就漏了。
	# 状态没变时 d6_desc_update() 只读一次文件、不写，所以每拍都调无所谓。
	d6_desc_update "$(d6_status_short)"

	# ── 模块被停用 / 待卸载：收工
	if d6_is_module_off; then
		d6_log "模块已停用或待卸载，watchdog 退出"
		# 用 hold 而不是 stop：stop 会写下「用户暂停」标志，那个标志是持久化的，
		# 以后模块被重新启用、重启开机时 watchdog 会因此永远待命。
		"$CTL" hold >/dev/null 2>&1
		rm -f "$DHCP6C_WD_PID"
		exit 0
	fi

	# ── 用户手动暂停：待命，不反复去停 dhcp6c
	if d6_is_paused; then
		if [ "$standby_logged" != 1 ]; then
			d6_log "处于暂停状态，watchdog 待命（点『重启客户端』可恢复）"
			standby_logged=1
		fi
		sleep "$interval"
		continue
	fi
	standby_logged=0

	ifaces=$(d6_list_ifaces)

	# ── 清理已拔出或已 down 的已有接口目录
	for _wd_d in "$DHCP6C_IFDIR"/*; do
		[ -d "$_wd_d" ] || continue
		_wd_if=${_wd_d##*/}
		_wd_in_list=0
		case " $ifaces " in
			*" $_wd_if "*) _wd_in_list=1 ;;
		esac
		if [ ! -e "/sys/class/net/$_wd_if" ] && [ "$_wd_in_list" = 0 ] && ! d6_is_running "$_wd_if"; then
			"$CTL" hold "$_wd_if" >/dev/null 2>&1
			rm -rf "$_wd_d"
			continue
		fi
		if ! d6_iface_exists "$_wd_if" || ! d6_iface_up "$_wd_if"; then
			wd_read_state "$_wd_if"
			[ "$idle_stopped" != 1 ] && wd_mark_idle "$_wd_if"
		fi
	done

	# ── 逐接口并发执行独立状态机（不阻塞主循环）
	for _wd_if in $ifaces; do
		if ! d6_iface_exists "$_wd_if" || ! d6_iface_up "$_wd_if"; then
			mkdir -p "$DHCP6C_IFDIR/$_wd_if"
			wd_read_state "$_wd_if"
			[ "$idle_stopped" != 1 ] && wd_mark_idle "$_wd_if"
			continue
		fi

		mkdir -p "$DHCP6C_IFDIR/$_wd_if"
		wd_read_state "$_wd_if"
		last_sig=$(cat "$DHCP6C_IFDIR/$_wd_if/link.sig" 2>/dev/null)

		if [ "$idle_stopped" = 1 ]; then
			d6_log "接口 $_wd_if 已就绪，恢复探测"
			wd_set_mode "$_wd_if" probing
			fail=0
			probe_ticks=0
			idle_ticks=0
			cooldown=0
			idle_stopped=0
		fi

		# 等待链路本地地址（fe80::）完成 DAD
		if ! d6_iface_has_linklocal "$_wd_if"; then
			wd_save_state "$_wd_if" "$fail" "$probe_ticks" "$idle_ticks" "$cooldown" "$idle_stopped"
			continue
		fi

		# 链路变更检测（热切换 / 重连）
		cur_sig=$(d6_link_sig "$_wd_if")
		if [ -n "$last_sig" ] && [ "$cur_sig" != "$last_sig" ]; then
			d6_log "接口 $_wd_if 检测到链路变化（$last_sig -> $cur_sig），重新探测 DHCPv6"
			wd_clear_ia "$_wd_if"
			wd_set_mode "$_wd_if" probing
			fail=0
			probe_ticks=0
			idle_ticks=0
			cooldown=0
			"$CTL" restart "$_wd_if" >/dev/null 2>&1
		fi
		last_sig=$cur_sig

		# ── 接口独立状态机
		mode=$(d6_net_mode "$_wd_if" 2>/dev/null)
		ia=$(d6_ia_addr "$_wd_if" 2>/dev/null)
		ext_v6=$(d6_count_external_v6 "$_wd_if" "$ia")

		if [ -n "$ia" ] && d6_iface_has_any_ia "$_wd_if" "$ia"; then
			# A. 本模块 IA_NA 地址仍在接口上
			[ "$mode" != "dhcpv6" ] && wd_set_mode "$_wd_if" dhcpv6
			if ! d6_is_running "$_wd_if"; then
				d6_log "接口 $_wd_if IA_NA 地址仍在但 dhcp6c 未运行，拉起客户端"
				"$CTL" start "$_wd_if" >/dev/null 2>&1
			fi
			fail=0
			probe_ticks=0
			idle_ticks=0
			cooldown=0
		elif [ "$mode" = "dhcpv6" ]; then
			# B. 本会话曾拿到 IA_NA 但地址丢失：按该接口自身 cooldown 退避，绝不阻塞其它接口
			if [ "$cooldown" -gt 0 ]; then
				cooldown=$((cooldown - 1))
			fi
			if [ "$cooldown" -gt 0 ]; then
				:
			else
				fail=$((fail + 1))
				if [ "$fail" -ge 4 ] && [ "$ext_v6" -gt 0 ]; then
					d6_log "接口 $_wd_if IA_NA 地址连续 $fail 次丢失且存在外部 IPv6（$ext_v6 个），转为 SLAAC 待命"
					"$CTL" hold "$_wd_if" >/dev/null 2>&1
					wd_set_mode "$_wd_if" slaac
					cooldown=0
				elif [ "$fail" -ge 6 ] && [ "$ext_v6" -eq 0 ]; then
					d6_log "接口 $_wd_if IA_NA 地址连续 $fail 次丢失且无外部 IPv6，判定当前网络无 DHCPv6"
					"$CTL" hold "$_wd_if" >/dev/null 2>&1
					wd_set_mode "$_wd_if" no_iana
					cooldown=0
				else
					d6_log "接口 $_wd_if 第 $fail 次恢复：期望地址已不在接口上，重启 dhcp6c"
					"$CTL" restart "$_wd_if" >/dev/null 2>&1
					# 保持 dhcpv6 会话态以便下一拍继续按 fail 计数退避重试
					wd_set_mode "$_wd_if" dhcpv6
					# 退避 1, 2, 4, 6 拍（5s, 10s, 20s, 30s）
					case "$fail" in
						1) cooldown=1 ;;
						2) cooldown=2 ;;
						3) cooldown=4 ;;
						*) cooldown=6 ;;
					esac
				fi
			fi
		elif [ "$mode" = "slaac" ]; then
			# C. 已确认网络走 SLAAC：外部全局地址消失时再恢复探测
			if [ "$ext_v6" -eq 0 ]; then
				d6_log "接口 $_wd_if 外部 IPv6 已消失，重新探测 DHCPv6"
				wd_set_mode "$_wd_if" probing
				probe_ticks=0
			fi
		elif [ "$mode" = "no_iana" ]; then
			# D. 已确认当前网络无 IA_NA：安静待命，低频复探或等 SLAAC 出现
			if [ "$ext_v6" -gt 0 ]; then
				d6_log "接口 $_wd_if 检测到外部 IPv6（$ext_v6 个），切换为 SLAAC 待命"
				wd_set_mode "$_wd_if" slaac
				idle_ticks=0
			else
				idle_ticks=$((idle_ticks + 1))
				if [ "$idle_ticks" -ge "$reprobe_none_ticks" ]; then
					d6_log "接口 $_wd_if no_iana 待命已满 $((reprobe_none_ticks * interval)) 秒，重新探测 DHCPv6"
					wd_set_mode "$_wd_if" probing
					idle_ticks=0
					probe_ticks=0
				fi
			fi
		else
			# E. probing 或未知初态
			if ! d6_is_running "$_wd_if"; then
				[ "$mode" != "probing" ] && wd_set_mode "$_wd_if" probing
				"$CTL" start "$_wd_if" >/dev/null 2>&1
				probe_ticks=0
			else
				probe_ticks=$((probe_ticks + 1))
				if [ "$ext_v6" -gt 0 ] && [ "$probe_ticks" -ge "$probe_slaac_ticks" ]; then
					d6_log "接口 $_wd_if 探测超时（${probe_ticks} 拍）且已有外部 IPv6（$ext_v6 个），转为 SLAAC 待命"
					"$CTL" hold "$_wd_if" >/dev/null 2>&1
					wd_set_mode "$_wd_if" slaac
				elif [ "$ext_v6" -eq 0 ] && [ "$probe_ticks" -ge "$probe_none_ticks" ]; then
					d6_log "接口 $_wd_if 探测超时（${probe_ticks} 拍）且无外部 IPv6，转为 no_iana 待命"
					"$CTL" hold "$_wd_if" >/dev/null 2>&1
					wd_set_mode "$_wd_if" no_iana
				fi
			fi
		fi

		wd_save_state "$_wd_if" "$fail" "$probe_ticks" "$idle_ticks" "$cooldown" "$idle_stopped"
		wd_write_atomic "$DHCP6C_IFDIR/$_wd_if/link.sig" "$last_sig"
	done

	rotate_tick=$((rotate_tick + 1))
	[ "$rotate_tick" -ge 720 ] && { rotate_tick=0; rotate_logs; }

	sleep "$interval"
done
