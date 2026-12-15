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

mkdir -p "$DHCP6C_STATE" "$DHCP6C_LOGDIR"
printf '%s\n' "$$" > "$DHCP6C_WD_PID"

# 收到 TERM 时把 pid 文件收干净，免得下次启动误判「已有实例在跑」。
trap 'rm -f "$DHCP6C_WD_PID"; exit 0' TERM INT

interval=5              # 正常巡检间隔（秒）
probe_slaac_ticks=4     # 已有外部 IPv6 时，探测 20s 无 IA_NA 则转 slaac 待命
probe_none_ticks=6      # 无任何全局 IPv6 时，探测 30s 无 IA_NA 则转 no_iana 待命
reprobe_none_ticks=60   # no_iana 模式下每 5 分钟（60 拍）复探一次
backoff_base=5          # dhcpv6 会话地址丢失后的退避基数
backoff_cap=30          # 退避上限（5, 10, 20, 30）

fail=0
probe_ticks=0
idle_ticks=0
idle_stopped=0
standby_logged=0
rotate_tick=0
last_sig=""

ifname=$(d6_resolve_ifname)
d6_log "watchdog 启动 pid=$$，目标接口 $ifname"

wd_set_mode() {
	_tmp="$DHCP6C_MODE_FILE.tmp.$$"
	printf '%s\n' "$1" >"$_tmp" 2>/dev/null && mv -f "$_tmp" "$DHCP6C_MODE_FILE" 2>/dev/null || rm -f "$_tmp"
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
	# 放在最前面，是为了「暂停 / 已停用 / 没连 Wi-Fi」这些状态也能被写出去：
	# 下面几个分支都会 continue，放到后面就漏了。
	# 状态没变时 d6_desc_update() 只读一次文件、不写，所以每拍都调无所谓。
	d6_desc_update "$(d6_status_short "$ifname")"

	# ── 模块被停用 / 待卸载：收工
	if d6_is_module_off; then
		d6_log "模块已停用或待卸载，watchdog 退出"
		# 用 hold 而不是 stop：stop 会写下「用户暂停」标志，那个标志是持久化的，
		# 以后模块被重新启用、重启开机时 watchdog 会因此永远待命 —— 明明是
		# 「模块被停用」，却留下一个「用户主动暂停」的假象，非常难查。
		"$CTL" hold >/dev/null 2>&1
		rm -f "$DHCP6C_WD_PID"
		exit 0
	fi

	# ── 用户手动暂停：待命，不反复去停 dhcp6c
	if d6_is_paused; then
		# 只在进入待命的那一刻记一行。这里是静默分支，不记的话日志上分不清
		# 「watchdog 活着但什么都不做」和「watchdog 已经死了」——
		# 排查「重启后客户端不自启」时就卡在这个区别上。
		if [ "$standby_logged" != 1 ]; then
			d6_log "处于暂停状态，watchdog 待命（点『重启客户端』可恢复）"
			standby_logged=1
		fi
		sleep "$interval"
		continue
	fi
	standby_logged=0

	# ── 接口不存在或尚未 UP（切流量 / 关 Wi-Fi / 启动早期）：停掉客户端等待
	if ! d6_iface_exists "$ifname" || ! d6_iface_up "$ifname"; then
		if [ "$idle_stopped" != 1 ]; then
			d6_log "接口 $ifname 不可用或未连接，停掉 dhcp6c 进入待命"
			# ⚠️ 这里必须用 hold，不能用 stop。
			# stop = 写下「用户暂停」标志 + 杀掉本 watchdog 自己：前者会让
			# 下一拍进入永久待命（且标志持久化，之后每次开机都不启动），
			# 后者让连待命都没有。开机时 Wi-Fi 往往还没起来，这条分支
			# 正是「有时候重启后要手动点一下」的现场。
			"$CTL" hold >/dev/null 2>&1
			rm -f "$DHCP6C_IA_FILE" "$DHCP6C_IA_PRETTY"
			wd_set_mode idle
			fail=0
			probe_ticks=0
			idle_ticks=0
			last_sig=""
			idle_stopped=1
		fi
		# 接口名有可能变（换网卡、热插拔），顺手重新解析一次
		_newif=$(d6_resolve_ifname)
		[ -n "$_newif" ] && ifname=$_newif
		sleep "$interval"
		continue
	fi
	if [ "$idle_stopped" = 1 ]; then
		d6_log "接口 $ifname 已就绪，恢复探测"
		idle_stopped=0
		wd_set_mode probing
		probe_ticks=0
		fail=0
	fi

	# ── 等待链路本地地址（fe80::）完成 DAD
	if ! d6_iface_has_linklocal "$ifname"; then
		sleep 2
		continue
	fi

	# ── 直接切 Wi-Fi / 链路变更检测
	cur_sig=$(d6_link_sig "$ifname")
	if [ -n "$last_sig" ] && [ "$cur_sig" != "$last_sig" ]; then
		d6_log "检测到链路变化（$last_sig -> $cur_sig），重新探测 DHCPv6"
		rm -f "$DHCP6C_IA_FILE" "$DHCP6C_IA_PRETTY"
		wd_set_mode probing
		fail=0
		probe_ticks=0
		idle_ticks=0
		"$CTL" restart >/dev/null 2>&1
	fi
	last_sig=$cur_sig

	rotate_tick=$((rotate_tick + 1))
	[ "$rotate_tick" -ge 720 ] && { rotate_tick=0; rotate_logs; }

	# ── 状态机
	mode=$(d6_net_mode 2>/dev/null)
	ia=$(d6_ia_addr 2>/dev/null)
	ext_v6=$(d6_count_external_v6 "$ifname" "$ia")

	if [ -n "$ia" ] && d6_iface_has_any_ia "$ifname" "$ia"; then
		# A. 本模块 IA_NA 地址仍在接口上
		[ "$mode" != "dhcpv6" ] && wd_set_mode dhcpv6
		if ! d6_is_running; then
			d6_log "IA_NA 地址仍在接口但 dhcp6c 未运行，拉起客户端"
			"$CTL" start >/dev/null 2>&1
		fi
		fail=0
		probe_ticks=0
		idle_ticks=0
		sleep "$interval"
	elif [ "$mode" = "dhcpv6" ]; then
		# B. 本会话曾拿到 IA_NA 但地址丢失
		fail=$((fail + 1))
		if [ "$fail" -ge 4 ] && [ "$ext_v6" -gt 0 ]; then
			d6_log "IA_NA 地址连续 $fail 次丢失且存在外部 IPv6（$ext_v6 个），转为 SLAAC 待命"
			"$CTL" hold >/dev/null 2>&1
			wd_set_mode slaac
			sleep "$interval"
		elif [ "$fail" -ge 6 ] && [ "$ext_v6" -eq 0 ]; then
			d6_log "IA_NA 地址连续 $fail 次丢失且无外部 IPv6，判定当前网络无 DHCPv6"
			"$CTL" hold >/dev/null 2>&1
			wd_set_mode no_iana
			sleep "$interval"
		else
			d6_log "第 $fail 次恢复：期望地址已不在 $ifname 上，重启 dhcp6c"
			"$CTL" restart >/dev/null 2>&1

			# 退避 5, 10, 20, 30（上限 30s）
			wait=$backoff_base
			_n=$fail
			while [ "$_n" -gt 1 ] && [ "$wait" -lt "$backoff_cap" ]; do
				wait=$((wait * 2))
				_n=$((_n - 1))
			done
			[ "$wait" -gt "$backoff_cap" ] && wait=$backoff_cap
			sleep "$wait"
		fi
	elif [ "$mode" = "slaac" ]; then
		# C. 已确认网络走 SLAAC：外部全局地址消失时再恢复探测
		if [ "$ext_v6" -eq 0 ]; then
			d6_log "外部 IPv6 已消失，重新探测 DHCPv6"
			wd_set_mode probing
			probe_ticks=0
		fi
		sleep "$interval"
	elif [ "$mode" = "no_iana" ]; then
		# D. 已确认当前网络无 IA_NA：安静待命，低频复探或等 SLAAC 出现
		if [ "$ext_v6" -gt 0 ]; then
			d6_log "检测到外部 IPv6（$ext_v6 个），切换为 SLAAC 待命"
			wd_set_mode slaac
			idle_ticks=0
		else
			idle_ticks=$((idle_ticks + 1))
			if [ "$idle_ticks" -ge "$reprobe_none_ticks" ]; then
				d6_log "no_iana 待命已满 $((reprobe_none_ticks * interval)) 秒，重新探测 DHCPv6"
				wd_set_mode probing
				idle_ticks=0
				probe_ticks=0
			fi
		fi
		sleep "$interval"
	else
		# E. probing 或未知初态
		if ! d6_is_running; then
			[ "$mode" != "probing" ] && wd_set_mode probing
			"$CTL" start >/dev/null 2>&1
			probe_ticks=0
		else
			probe_ticks=$((probe_ticks + 1))
			if [ "$ext_v6" -gt 0 ] && [ "$probe_ticks" -ge "$probe_slaac_ticks" ]; then
				d6_log "探测超时（${probe_ticks} 拍）且已有外部 IPv6（$ext_v6 个），转为 SLAAC 待命"
				"$CTL" hold >/dev/null 2>&1
				wd_set_mode slaac
			elif [ "$ext_v6" -eq 0 ] && [ "$probe_ticks" -ge "$probe_none_ticks" ]; then
				d6_log "探测超时（${probe_ticks} 拍）且无外部 IPv6，转为 no_iana 待命"
				"$CTL" hold >/dev/null 2>&1
				wd_set_mode no_iana
			fi
		fi
		sleep "$interval"
	fi
done
