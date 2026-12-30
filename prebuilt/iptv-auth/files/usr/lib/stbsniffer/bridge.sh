#!/bin/sh
# 启用嗅探时创建 br-stbsniff；关闭时删除并还原网口原归属。
# busybox ash

BR_NAME="br-stbsniff"
IF_NAME="stbsniff"
DEV_SEC="stbsniff_dev"
ZONE_SEC="stbsniff"
STATE="/etc/stbsniffer-bridge.state"
# 端口镜像：MT7530 等 DSA 交换芯片的已知单播在硬件内部直转，桥成员口/tcpdump
# 都看不到。用 tc mirred 把每个嗅探口 ingress 镜像到 veth（tc 会 offload 成
# in_hw，硬件层复制），再从 veth 对端抓包即可看到全部单播（DNS/HTTP 鉴权）。
MIRROR_DEV="stbsniff-mir"
MIRROR_CAP="stbsniff-cap"
MIRROR_PREF=10
MIRROR_STATE="/var/run/stbsniffer-mirror.state"
CAP_FILE="/var/run/stbsniffer-capture-iface"
# 抓号策略链（r6）：无论开源 PPE 还是闭源 HNAT，目标都是打断交换芯片
# 在桥成员口之间的硬件直转，让单播也经过 CPU 供嗅探。自上而下探测：
#   learning=关闭成员口 MAC 学习，未知单播只能泛洪上 CPU（最简，依赖 bridge 命令）
#   vlan=每口独立 VLAN 子接口入软件桥，芯片无法跨 VLAN 直转（最通用）
#   mirror=tc mirred 硬件镜像（r3 以来的实证方案，兜底）
#   plain=直抓网桥（仅广播/组播可见，最终兜底）
# 每层启用后用「伪造 ARP 诱发网关单播应答」实测可见性，失败自动降级；
# uci stbsniffer.main.strategy=auto|learning|vlan|mirror|plain 可强制指定。
STRATEGY_FILE="/var/run/stbsniffer-strategy"
VLAN_SUBIFS="/var/run/stbsniffer-vlan-subifs"
VLAN_BASE=40
# 镜像延迟挂载后台循环 pid（线路未恢复时 mirred 无法 in_hw，等流量出现自动挂）
MIRROR_ATTACH_PID="/var/run/stbsniffer-mirror-attach.pid"
# 后台等上游地址再重启鉴权，避免 LuCI 关闭抓号时卡 30 秒
AUTH_WAIT_PID="/tmp/stbsniffer-auth-wait.pid"
# apply/teardown 串行锁：uci commit 触发的 procd reload 与页面/CLI 的显式
# stop 可能并发执行，两个 teardown 同时通过 had 守卫会排队两次鉴权重启。
LOCK="/var/lock/stbsniffer-bridge.lock"
# 快照行: LIST|path|port  OPT|path|old  DEL|path  LIVE|ifname|mac  NEW|ifname|mac

log() {
        logger -t stbsniffer "$*"
        echo "stbsniffer: $*" >&2
}

section_id() {
        local line
        line="$(uci -q show "$1" 2>/dev/null | head -n 1)"
        [ -n "$line" ] || return 1
        echo "${line%%=*}"
}

reload_net_fw() {
        ubus call network reload >/dev/null 2>&1 || /etc/init.d/network reload >/dev/null 2>&1 || true
        /etc/init.d/firewall reload >/dev/null 2>&1 || true
}

delete_managed() {
        local i sid name
        uci -q delete "network.${DEV_SEC}"
        uci -q delete "network.${IF_NAME}"
        uci -q delete "firewall.${ZONE_SEC}"
        i=0
        while uci -q get "network.@device[$i]" >/dev/null 2>&1; do
                sid="$(section_id "network.@device[$i]")" || { i=$((i + 1)); continue; }
                name="$(uci -q get "${sid}.name")"
                if [ "$name" = "$BR_NAME" ]; then
                        uci -q delete "$sid"
                        continue
                fi
                i=$((i + 1))
        done
        i=0
        while uci -q get "firewall.@zone[$i]" >/dev/null 2>&1; do
                sid="$(section_id "firewall.@zone[$i]")" || { i=$((i + 1)); continue; }
                name="$(uci -q get "${sid}.name")"
                if [ "$name" = "$ZONE_SEC" ]; then
                        uci -q delete "$sid"
                        continue
                fi
                i=$((i + 1))
        done
}

restore_snapshot() {
        local kind path val
        [ -f "$STATE" ] || return 0
        while IFS='|' read -r kind path val || [ -n "$kind" ]; do
                case "$kind" in
                ''|'#'*) continue ;;
                LIVE|NEW) ;;
                LIST)
                        [ -n "$path" ] && [ -n "$val" ] && uci -q add_list "${path}=${val}"
                        ;;
                OPT)
                        [ -n "$path" ] && uci -q set "${path}=${val}"
                        ;;
                DEL)
                        [ -n "$path" ] && uci -q delete "$path"
                        ;;
                esac
        done < "$STATE"
}

teardown() {
        local soft="$1"
        local had=0
        local n=0
        [ -f "$STATE" ] && had=1
        if [ "$had" = 0 ]; then
                if uci -q get "network.${DEV_SEC}" >/dev/null 2>&1 \
                        || uci -q get "network.${IF_NAME}" >/dev/null 2>&1 \
                        || uci -q get "firewall.${ZONE_SEC}" >/dev/null 2>&1; then
                        had=1
                fi
        fi
        [ "$had" = 1 ] || return 0
        mirror_teardown
        stop_mirror_attach
        vlan_teardown
        rm -f "$STRATEGY_FILE"
        delete_managed
        restore_snapshot
        uci -q commit network
        uci -q commit firewall
        reload_net_fw
        restore_live_macs
        if [ "$soft" != "soft" ] && [ -x /etc/init.d/iptv-auth ]; then
                n=0
                while [ "$n" -lt 15 ]; do
                        [ -d "/sys/class/net/${BR_NAME}" ] || break
                        sleep 1
                        n=$((n + 1))
                done
                wait_live_macs
                bounce_upstream
                schedule_auth_restart
        fi
        rm -f "$STATE"
        log "已拆除 ${BR_NAME} 并还原网络/防火墙"
}

collect_ports() {
        uci -q get stbsniffer.main.ports
}

port_exists() {
        [ -d "/sys/class/net/$1" ]
}

rand_mac() {
        local h a b c d e
        h="$(od -An -N5 -tx1 /dev/urandom 2>/dev/null | tr -dc '0-9a-fA-F')"
        if [ "${#h}" -lt 10 ]; then
                h="$(printf '%010x' "$$")"
        fi
        a="$(echo "$h" | cut -c1-2)"
        b="$(echo "$h" | cut -c3-4)"
        c="$(echo "$h" | cut -c5-6)"
        d="$(echo "$h" | cut -c7-8)"
        e="$(echo "$h" | cut -c9-10)"
        echo "02:${a}:${b}:${c}:${d}:${e}" | tr 'A-F' 'a-f'
}

snapshot_macaddr() {
        local sid="$1" old
        old="$(uci -q get "${sid}.macaddr")"
        if [ -n "$old" ]; then
                echo "OPT|${sid}.macaddr|${old}" >> "$STATE"
        else
                echo "DEL|${sid}.macaddr" >> "$STATE"
        fi
}

randomize_port_mac() {
        local port="$1" new live i sid name dev
        new="$(rand_mac)"
        live="$(cat "/sys/class/net/${port}/address" 2>/dev/null | tr 'A-F' 'a-f')"
        [ -n "$live" ] && echo "LIVE|${port}|${live}" >> "$STATE"
        echo "NEW|${port}|${new}" >> "$STATE"

        i=0
        while uci -q get "network.@device[$i]" >/dev/null 2>&1; do
                sid="$(section_id "network.@device[$i]")" || { i=$((i + 1)); continue; }
                name="$(uci -q get "${sid}.name")"
                if [ "$name" = "$port" ]; then
                        snapshot_macaddr "$sid"
                        uci set "${sid}.macaddr=${new}"
                fi
                i=$((i + 1))
        done

        i=0
        while uci -q get "network.@interface[$i]" >/dev/null 2>&1; do
                sid="$(section_id "network.@interface[$i]")" || { i=$((i + 1)); continue; }
                [ "$sid" = "network.${IF_NAME}" ] && { i=$((i + 1)); continue; }
                dev="$(uci -q get "${sid}.device")"
                [ -z "$dev" ] && dev="$(uci -q get "${sid}.ifname")"
                if [ "$dev" = "$port" ]; then
                        snapshot_macaddr "$sid"
                        uci set "${sid}.macaddr=${new}"
                fi
                i=$((i + 1))
        done

        log "网口 ${port} MAC 临时改为 ${new}（原 ${live:-unknown}）"
}

uci_has_macaddr() {
        local port="$1" i sid name dev
        i=0
        while uci -q get "network.@device[$i]" >/dev/null 2>&1; do
                sid="$(section_id "network.@device[$i]")" || { i=$((i + 1)); continue; }
                name="$(uci -q get "${sid}.name")"
                if [ "$name" = "$port" ] && uci -q get "${sid}.macaddr" >/dev/null 2>&1; then
                        return 0
                fi
                i=$((i + 1))
        done
        i=0
        while uci -q get "network.@interface[$i]" >/dev/null 2>&1; do
                sid="$(section_id "network.@interface[$i]")" || { i=$((i + 1)); continue; }
                dev="$(uci -q get "${sid}.device")"
                [ -z "$dev" ] && dev="$(uci -q get "${sid}.ifname")"
                if [ "$dev" = "$port" ] && uci -q get "${sid}.macaddr" >/dev/null 2>&1; then
                        return 0
                fi
                i=$((i + 1))
        done
        return 1
}

live_matches_stbmac() {
        local port="$1" stb live
        stb="$(uci -q get iptv-auth.main.stbmac | tr -d ':-' | tr 'A-F' 'a-f')"
        live="$(cat "/sys/class/net/${port}/address" 2>/dev/null | tr -d ':' | tr 'A-F' 'a-f')"
        [ -n "$stb" ] && [ -n "$live" ] && [ "$stb" = "$live" ]
}

roll_macs() {
        local ports="$1" up p need rolled=""
        up="$(upstream_dev)"
        for p in $ports $up; do
                [ -n "$p" ] || continue
                case " $rolled " in
                *" $p "*) continue ;;
                esac
                port_exists "$p" || continue
                need=0
                [ "$p" = "$up" ] && need=1
                uci_has_macaddr "$p" && need=1
                live_matches_stbmac "$p" && need=1
                if [ "$need" = 1 ]; then
                        randomize_port_mac "$p"
                        rolled="$rolled $p"
                fi
        done
}

apply_new_macs() {
        local kind path val
        [ -f "$STATE" ] || return 0
        while IFS='|' read -r kind path val || [ -n "$kind" ]; do
                [ "$kind" = NEW ] || continue
                [ -n "$path" ] && [ -n "$val" ] || continue
                [ -d "/sys/class/net/${path}" ] || continue
                ip link set dev "$path" address "$val" >/dev/null 2>&1 || true
        done < "$STATE"
}

restore_live_macs() {
        local kind path val
        [ -f "$STATE" ] || return 0
        while IFS='|' read -r kind path val || [ -n "$kind" ]; do
                [ "$kind" = LIVE ] || continue
                [ -n "$path" ] && [ -n "$val" ] || continue
                [ -d "/sys/class/net/${path}" ] || continue
                ip link set dev "$path" address "$val" >/dev/null 2>&1 || true
        done < "$STATE"
}

iface_has_ipv4() {
        local out
        [ -n "$1" ] || return 1
        out="$(ip -4 addr show dev "$1" 2>/dev/null)" || return 1
        echo "$out" | grep -q 'inet '
}

upstream_dev() {
        local raw dev l3
        raw="$(uci -q get iptv-auth.main.upstream_interface)"
        if [ -z "$raw" ]; then
                raw="$(detect_upstream_dev)"
                [ -n "$raw" ] && { echo "$raw"; return; }
        fi
        case "$raw" in
        *.*) echo "$raw"; return ;;
        esac
        # 已经是本机 netdev 就直接用（ARM DSA 上常直接配 lan3/wan/eth1）
        [ -d "/sys/class/net/$raw" ] && { echo "$raw"; return; }
        # 逻辑名 → netifd 实际 l3_device/device
        l3="$(ifstatus "$raw" 2>/dev/null | jsonfilter -e '@.l3_device' 2>/dev/null)"
        [ -n "$l3" ] && [ -d "/sys/class/net/$l3" ] && { echo "$l3"; return; }
        if uci -q get "network.${raw}" >/dev/null 2>&1; then
                dev="$(uci -q get "network.${raw}.device")"
                [ -z "$dev" ] && dev="$(uci -q get "network.${raw}.ifname")"
                if [ -n "$dev" ]; then
                        echo "$dev"
                        return
                fi
        fi
        echo "$raw"
}

# 配置为空时自动探测：带 IPv4、非虚拟、不承载默认路由的物理口。
# x86 有 eth2 专线；ARM（MT7986 等）常见是 lan3/wan/eth1，没有 eth2。
detect_upstream_dev() {
        local dev main_devs
        # BusyBox 的 ip route show default 过滤不生效（default 被当 0.0.0.0/0
        # 仍返回全部路由），必须用显式前缀再按行首匹配。
        main_devs="$(ip -4 route show 0.0.0.0/0 2>/dev/null | sed -n '/^default/s/.*dev \([^ ]*\).*/\1/p' | sort -u)"
        for dev in /sys/class/net/*; do
                [ -d "$dev" ] || continue
                dev="${dev##*/}"
                case "$dev" in
                lo|br-*|docker*|veth*|dummy*|tun*|tap*|wg*|sit*|gre*|erspan*|\
                ip6tnl*|ip6gre*|siit*|teql*|ifb*|imq*|bond*|pppoe-*) continue ;;
                esac
                case " $(echo $main_devs) " in
                *" $dev "*) continue ;;
                esac
                if iface_has_ipv4 "$dev"; then
                        echo "$dev"
                        return
                fi
        done
}


wait_live_macs() {
        local kind path val now want n=0 all
        [ -f "$STATE" ] || return 0
        while [ "$n" -lt 15 ]; do
                all=1
                while IFS='|' read -r kind path val || [ -n "$kind" ]; do
                        [ "$kind" = LIVE ] || continue
                        [ -n "$path" ] && [ -n "$val" ] || continue
                        [ -d "/sys/class/net/${path}" ] || continue
                        now="$(cat "/sys/class/net/${path}/address" 2>/dev/null | tr 'A-F' 'a-f')"
                        want="$(echo "$val" | tr 'A-F' 'a-f')"
                        if [ "$now" != "$want" ]; then
                                all=0
                                break
                        fi
                done < "$STATE"
                [ "$all" = 1 ] && return 0
                sleep 1
                n=$((n + 1))
        done
        log "等待网口 MAC 还原超时，仍启动鉴权"
        return 1
}

wait_upstream_ready() {
        local raw dev n=0
        raw="$(uci -q get iptv-auth.main.upstream_interface)"
        dev="$(upstream_dev)"
        [ -n "$dev" ] || dev="$raw"
        while [ "$n" -lt 30 ]; do
                if iface_has_ipv4 "$dev"; then
                        return 0
                fi
                if [ -n "$raw" ] && [ "$raw" != "$dev" ] && iface_has_ipv4 "$raw"; then
                        return 0
                fi
                sleep 1
                n=$((n + 1))
        done
        log "等待上游口 ${raw}/${dev} 地址超时，仍启动鉴权"
        return 1
}

wait_carrier() {          # 等网口载波恢复
        local dev="$1" n=0
        while [ "$n" -lt 15 ]; do
                [ "$(cat "/sys/class/net/$dev/carrier" 2>/dev/null)" = "1" ] && return 0
                sleep 1
                n=$((n + 1))
        done
        return 1
}

bounce_upstream() {
        local dev="${1:-}"
        [ -n "$dev" ] || dev="$(upstream_dev)"
        [ -n "$dev" ] || dev="$(uci -q get iptv-auth.main.upstream_interface)"
        [ -n "$dev" ] || return 0
        [ -d "/sys/class/net/$dev" ] || return 0
        # 桥建拆的端口翻转会让运营商侧 IPTV 端口进入保持态：DHCP 分钟级不
        # 应答、网关 ARP 不回（UDHCPC 要 4 分钟+ 才拿到地址，ARP 可能一直
        # FAILED）。弹跳链路可立即重置运营商侧端口会话——等效整机重启，
        # 实测 3 秒内重新拿到地址且网关 ARP 立即 REACHABLE。
        log "弹跳上游口 ${dev} 重置运营商侧端口会话"
        ip link set dev "$dev" down >/dev/null 2>&1 || true
        sleep 3
        ip link set dev "$dev" up >/dev/null 2>&1 || true
}

stop_auth_wait() {
        local pid
        [ -f "$AUTH_WAIT_PID" ] || return 0
        pid="$(cat "$AUTH_WAIT_PID" 2>/dev/null)"
        rm -f "$AUTH_WAIT_PID"
        [ -n "$pid" ] || return 0
        kill "$pid" 2>/dev/null || true
}

schedule_auth_restart() {
        stop_auth_wait
        # 后台子壳会随 init.d stop 的进程组清理被连带杀掉（实测等上游超时的
        # 日志都来不及打、鉴权重启从未发生）。改为以 setsid 脱离进程组自守护
        # 地调用本脚本私有子命令；无 setsid 的环境退化为 nohup。
        if command -v setsid >/dev/null 2>&1; then
                setsid "$0" __auth_restart >/dev/null 2>&1 &
        else
                nohup "$0" __auth_restart >/dev/null 2>&1 &
        fi
        echo $! > "$AUTH_WAIT_PID"
}

auth_restart_bg() {
        wait_upstream_ready
        # 拆桥的 network reload 会让上游口 ifup → hotplug(99-iptv-auth) touch
        # 手动执行标志；重启后的 iptv-auth 启动即跑一轮，主循环再消费该标志
        # 又叠一轮（关闭抓号后任务双跑的根因）。重启已含一轮，这里吞掉标志。
        rm -f /tmp/iptv-auth-runnow
        if [ -x /etc/init.d/iptv-auth ]; then
                /etc/init.d/iptv-auth enabled >/dev/null 2>&1 && \
                        /etc/init.d/iptv-auth restart >/dev/null 2>&1 || true
        fi
        rm -f "$AUTH_WAIT_PID"
}

detach_port() {
        local port="$1" i sid name plist p dev old
        i=0
        while uci -q get "network.@device[$i]" >/dev/null 2>&1; do
                sid="$(section_id "network.@device[$i]")" || { i=$((i + 1)); continue; }
                name="$(uci -q get "${sid}.name")"
                if [ "$name" = "$BR_NAME" ]; then
                        i=$((i + 1))
                        continue
                fi
                plist="$(uci -q get "${sid}.ports")"
                for p in $plist; do
                        if [ "$p" = "$port" ]; then
                                echo "LIST|${sid}.ports|${port}" >> "$STATE"
                                uci -q del_list "${sid}.ports=${port}"
                        fi
                done
                i=$((i + 1))
        done
        i=0
        while uci -q get "network.@interface[$i]" >/dev/null 2>&1; do
                sid="$(section_id "network.@interface[$i]")" || { i=$((i + 1)); continue; }
                [ "$sid" = "network.${IF_NAME}" ] && { i=$((i + 1)); continue; }
                dev="$(uci -q get "${sid}.device")"
                [ -z "$dev" ] && dev="$(uci -q get "${sid}.ifname")"
                if [ "$dev" = "$port" ]; then
                        old="$(uci -q get "${sid}.disabled")"
                        if [ -n "$old" ]; then
                                echo "OPT|${sid}.disabled|${old}" >> "$STATE"
                        else
                                echo "DEL|${sid}.disabled" >> "$STATE"
                        fi
                        uci -q set "${sid}.disabled=1"
                fi
                i=$((i + 1))
        done
}

wait_bridge() {
        local n=0
        while [ "$n" -lt 20 ]; do
                [ -d "/sys/class/net/${BR_NAME}" ] && return 0
                sleep 1
                n=$((n + 1))
        done
        return 1
}

# ---------- 端口镜像（DSA 硬件转发旁路） ----------
# MT7530 等交换芯片对已知单播做硬件二层直转，帧不进 CPU：桥成员口、br-stbsniff、
# tcpdump 都抓不到，只有广播/组播泛洪到 CPU 才可见。tc mirred 会被 offload 到
# 交换芯片（in_hw），在硬件层把每个嗅探口 ingress 的帧复制到 veth 对端，从而使
# 全部单播（DNS/HTTP 鉴权）重新可见。x86（无交换芯片）走软件桥，tc 软件镜像同样
# 有效。mirror 不可用时回退到直接抓 br-stbsniff。

mirror_supported() {
        command -v tc >/dev/null 2>&1 || return 1
        command -v ip >/dev/null 2>&1 || return 1
        return 0
}

mirror_cleanup() {
        local p
        if [ -f "$MIRROR_STATE" ]; then
                while IFS= read -r p || [ -n "$p" ]; do
                        [ -n "$p" ] || continue
                        tc filter del dev "$p" ingress pref "$MIRROR_PREF" >/dev/null 2>&1 || true
                        tc qdisc del dev "$p" clsact >/dev/null 2>&1 || true
                done < "$MIRROR_STATE"
        fi
        ip link del "$MIRROR_DEV" >/dev/null 2>&1 || true
        rm -f "$MIRROR_STATE" "$CAP_FILE"
}

mirror_poke() {      # 广播几帧激活交换芯片 offload 通路（mt7530 实测：
        local p      # 无流量时 mirred 无法 in_hw，几帧广播即可激活）
        for p in "$@"; do
                [ -d "/sys/class/net/$p" ] || continue
                python3 -s - "$p" 2>/dev/null <<'PYEOF' || true
import socket, sys
try:
    s = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
    s.bind((sys.argv[1], 0))
    # 无害广播帧（以太类型 0x88B5 本地实验，全网静默丢弃）
    f = b'\xff' * 6 + b'\x02\x00\x00\x00\x00\x99' + b'\x88\xb5' + b'\x00' * 8
    for _ in range(3):
        s.send(f)
except OSError:
    pass
PYEOF
        done
}

mirror_filters_add() {   # 给各口挂 mirred 过滤器（qdisc→poke→filter 顺序关键）
        local ports="$1" p ok=0 hw=0
        for p in $ports; do
                [ -d "/sys/class/net/$p" ] || continue
                # 已挂过且 in_hw 的口跳过
                if [ -f "$MIRROR_STATE" ] && grep -qx "$p" "$MIRROR_STATE" \
                        && tc filter show dev "$p" ingress 2>/dev/null | grep -qw in_hw; then
                        ok=1; hw=1; continue
                fi
                tc filter del dev "$p" ingress pref "$MIRROR_PREF" >/dev/null 2>&1 || true
                tc qdisc add dev "$p" clsact >/dev/null 2>&1 || true
                # 激活顺序（实测关键）：clsact qdisc 必须先存在，广播帧穿过
                # 带 tc qdisc 的端口后 mirred 才能被 in_hw 卸载；且线路需有
                # 流量（运营商保护期/线路未恢复时无法卸载）
                mirror_poke "$p"
                if tc filter add dev "$p" ingress pref "$MIRROR_PREF" matchall \
                        action mirred egress mirror dev "$MIRROR_DEV" >/dev/null 2>&1; then
                        echo "$p" >> "$MIRROR_STATE"
                        ok=1
                        if tc filter show dev "$p" ingress 2>/dev/null | grep -qw in_hw; then
                                hw=1
                        fi
                fi
        done
        [ "$ok" = 1 ] || return 1
        [ "$hw" = 1 ] || return 2
        return 0
}

mirror_setup() {
        local ports="$1"
        mirror_cleanup
        if ! mirror_supported; then
                log "缺少 tc/ip，端口镜像不可用，回退直抓 ${BR_NAME}"
                return 1
        fi
        ip link add "$MIRROR_DEV" type veth peer name "$MIRROR_CAP" >/dev/null 2>&1 || {
                log "创建镜像 veth 失败，回退直抓 ${BR_NAME}"
                return 1
        }
        ip link set "$MIRROR_DEV" up >/dev/null 2>&1 || true
        ip link set "$MIRROR_CAP" up >/dev/null 2>&1 || true
        : > "$MIRROR_STATE"
        mirror_filters_add "$ports"
        local rc=$?
        if [ "$rc" = 1 ]; then
                log "端口镜像规则全部添加失败，回退直抓 ${BR_NAME}"
                mirror_cleanup
                return 1
        fi
        if [ "$rc" = 2 ]; then
                # 软件桥（x86 等无交换芯片）：单播本就走 CPU，直抓 br-stbsniff
                # 即可，无需镜像，保持与改动前完全一致的行为，避免额外开销。
                log "端口镜像未硬件卸载（软件桥），回退直抓 ${BR_NAME}"
                mirror_cleanup
                return 1
        fi
        echo "$MIRROR_CAP" > "$CAP_FILE"
        log "端口镜像已启用（硬件卸载 in_hw）：抓包口 ${MIRROR_CAP}（源 ${ports}）"
        return 0
}

mirror_teardown() {
        mirror_cleanup
}

# ---------- 策略链（r6）----------

# r8 策略记忆：把本次成功策略持久化到 /etc（重启不丢），下次开抓直接
# 复用，免去逐层探测的试错时间。仅记忆 learning/vlan/mirror；直抓（plain）
# 是盲兜底，永不记忆。记忆失效（本次不成立）由 run_strategy_chain 作废。
# 注意：绝不能写 uci——init.d 注册了 procd_add_reload_trigger 'stbsniffer'，
# 会话内 uci commit 会触发 stop+start（stop 即拆桥），打断刚建好的抓号链。
STRATEGY_MEM="/etc/stbsniffer-strategy.mem"

last_strategy_get() {
        cat "$STRATEGY_MEM" 2>/dev/null
}

remember_strategy() {
        printf '%s\n' "$1" > "$STRATEGY_MEM" 2>/dev/null || true
}

forget_strategy() {
        rm -f "$STRATEGY_MEM" 2>/dev/null || true
}

stb_port_of() {            # 抓号口列表+上游口 → 第一个非上游口（盒子口）
        local p
        for p in $1; do
                [ "$p" != "$2" ] && { echo "$p"; return; }
        done
        echo "$2"
}

chain_upstream() {          # 抓号口列表 → 上游口（不在列表则取最后一个）
        local ports="$1" p up pick=""
        up="$(upstream_dev)"
        [ -n "$up" ] || up="$(uci -q get iptv-auth.main.upstream_interface)"
        for p in $ports; do
                [ "$p" = "$up" ] && pick="$p"
        done
        if [ -z "$pick" ]; then
                for p in $ports; do :; done
                pick="$p"
                log "上游口 ${up:-?} 不在抓号口列表，捕获口退化为 ${pick}"
        fi
        echo "$pick"
}

# 自证：以盒子 MAC 为源向线路发 ARP 询问网关，网关的单播应答正是
# 「被硬件直转会消失、只有上 CPU 才可见」的试金石。
# 返回 0=捕获口看到应答；1=明确没看到（该层失效）；2=无法自证
# （缺盒子 MAC/网关信息或线路无响应），此时信任驱动声明。
verify_unicast_cpu_path() {
        local cap="$1" txif="$2" stbmac gw
        stbmac="$(uci -q get iptv-auth.main.stbmac)"
        # r8：uci 尚未回填时（首次/盲抓会话），从嗅探状态文件兜底——DHCP
        # 等广播帧即使被硬件直转也照样到达 CPU，盒子 MAC 通常已被记录。
        [ -n "$stbmac" ] || stbmac="$(grep -m1 -oE '"mac": *"[0-9a-fA-F:]{17}"' /tmp/stbsniffer-state.json 2>/dev/null | grep -oE '[0-9a-fA-F:]{17}')"
        gw="$(ip route show table 100 2>/dev/null | awk '/^default/{print $3; exit}')"
        echo "$stbmac" | grep -qiE '^([0-9a-f]{2}:){5}[0-9a-f]{2}$' || return 2
        [ -n "$gw" ] || return 2
        [ -d "/sys/class/net/$cap" ] && [ -d "/sys/class/net/$txif" ] || return 2
        python3 -s - "$cap" "$txif" "$stbmac" "$gw" 2>/dev/null <<'PYEOF'
import socket, sys, time
cap, txif, stb, gw = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
sm = bytes.fromhex(stb.replace(':', ''))
gw4 = socket.inet_aton(gw)
octs = gw.split('.')
octs[3] = '101'                     # 源 IP 仅作发起方，网关应答 who-has 自己
sp = socket.inet_aton('.'.join(octs))
req = (b'\xff' * 6 + sm + b'\x08\x06' +
       b'\x00\x01\x08\x00\x06\x04\x00\x01' + sm + sp + b'\x00' * 6 + gw4)
try:
    rx = socket.socket(socket.AF_PACKET, socket.SOCK_RAW, socket.ntohs(0x0806))
    rx.bind((cap, 0))
    rx.settimeout(0.25)
    tx = socket.socket(socket.AF_PACKET, socket.SOCK_RAW)
    tx.bind((txif, 0))
except OSError:
    sys.exit(2)
tx.send(req)
end = time.time() + 3.0
while time.time() < end:
    try:
        f = rx.recv(2048)
    except socket.timeout:
        tx.send(req)
        continue
    if f[0:6] == sm and f[6:12] != sm:
        sys.exit(0)                 # 发往盒子 MAC 的单播帧到达 CPU
sys.exit(1)
PYEOF
        case $? in
                0) return 0 ;;
                1) return 1 ;;
                *) return 2 ;;
        esac
}

try_learning() {     # T1：关学习强制泛洪上 CPU + 镜像聚合双向到单口
        local ports="$1" up="$2" p sp
        command -v bridge >/dev/null 2>&1 || {
                log "T1 关学习：缺少 bridge 命令（ip-bridge），降级"
                return 1
        }
        for p in $ports; do
                bridge link set dev "$p" learning off >/dev/null 2>&1 || {
                        log "T1 关学习：$p 不支持 learning 标志，降级"
                        return 1
                }
        done
        echo "learning" > "$STRATEGY_FILE"
        # 关键实证（mt7530/DSA）：泛洪让全部单播到达 CPU，但软件桥不转发
        # （ASIC 直接洪泛到对端），单口只见单向——镜像聚合两口入向到
        # stbsniff-cap 才能双向完整可见。泛洪下软件 mirred 同样有效，
        # in_hw 与否不影响完整性，仅影响性能。
        if command -v tc >/dev/null 2>&1; then
                ip link add "$MIRROR_DEV" type veth peer name "$MIRROR_CAP" >/dev/null 2>&1 || true
                ip link set "$MIRROR_DEV" up >/dev/null 2>&1 || true
                ip link set "$MIRROR_CAP" up >/dev/null 2>&1 || true
                : > "$MIRROR_STATE"
                mirror_filters_add "$ports"
                if [ $? != 1 ]; then
                        echo "$MIRROR_CAP" > "$CAP_FILE"
                        log "T1 关学习+镜像聚合生效：单播双向完整可见，捕获口 ${MIRROR_CAP}"
                        # r8 自证：「驱动接受 learning off」≠「硬件真的泛洪」。
                        # 以盒子 MAC 为源的 ARP 应答单播是试金石——明确失效
                        # （rc=1）则降级经典镜像；无法自证（rc=2，无 MAC/网关）
                        # 则信任驱动声明（r6/r7 双平台实证路径）。
                        verify_unicast_cpu_path "$MIRROR_CAP" "$up"
                        case $? in
                        1)      log "T1 自证失败：单播应答未达 CPU（learning 未生效），降级经典镜像"
                                mirror_cleanup
                                return 1 ;;
                        0)      log "T1 自证通过：网关单播应答已到达捕获口" ;;
                        *)      log "T1 自证不可用（无盒子 MAC/网关），信任驱动声明" ;;
                        esac
                        remember_strategy learning
                        return 0
                fi
                # 聚合失败：不再退化为单向捕获（PPE 等平台泛洪无效、单向抓
                # 不全），交由链降级到经典镜像层
                log "T1 镜像聚合失败，降级到经典镜像"
                return 1
        fi
        log "T1 无 tc 可用，降级到经典镜像"
        return 1
}

bridge_ports_set() {          # 把 UCI 桥成员改为给定列表并生效
        local p
        uci -q delete "network.${DEV_SEC}.ports"
        for p in $1; do
                uci add_list "network.${DEV_SEC}.ports=${p}"
        done
        uci commit network
        reload_net_fw
        wait_bridge
}

vlan_teardown() {
        local p
        if [ -f "$VLAN_SUBIFS" ]; then
                while IFS= read -r p || [ -n "$p" ]; do
                        [ -n "$p" ] || continue
                        ip link del "$p" >/dev/null 2>&1 || true
                done < "$VLAN_SUBIFS"
        fi
        rm -f "$VLAN_SUBIFS"
}

try_vlan_split() {   # T2：物理口各划独立 VLAN 子接口入软件桥，芯片无法跨 VLAN 直转
        local ports="$1" up="$2" p vid upsub="" subifs=""
        vlan_teardown
        vid=$VLAN_BASE
        for p in $ports; do
                if ! ip link add "${p}.${vid}" link "$p" type vlan id "$vid" >/dev/null 2>&1; then
                        log "T2 VLAN 分裂：${p} 无法创建 VLAN 子接口，降级"
                        vlan_teardown
                        return 1
                fi
                ip link set "${p}.${vid}" up >/dev/null 2>&1 || true
                echo "${p}.${vid}" >> "$VLAN_SUBIFS"
                subifs="${subifs:+$subifs }${p}.${vid}"
                [ "$p" = "$up" ] && upsub="${p}.${vid}"
                vid=$((vid + 1))
        done
        [ -n "$upsub" ] || upsub="$(echo "$subifs" | awk '{print $NF}')"
        if ! bridge_ports_set "$subifs"; then
                log "T2 VLAN 分裂：子接口入桥失败，降级"
                bridge_ports_set "$ports" || true
                apply_new_macs
                vlan_teardown
                return 1
        fi
        apply_new_macs
        echo "vlan" > "$STRATEGY_FILE"
        verify_unicast_cpu_path "$upsub" "$up"
        case $? in
        0)
                echo "$upsub" > "$CAP_FILE"
                log "T2 VLAN 分裂生效（自证通过）：VLAN 隔离强制过 CPU，捕获口 $upsub"
                remember_strategy vlan
                return 0 ;;
        1)
                log "T2 自证失败：应答单播未达 CPU（疑似 VLAN 未生效），降级"
                bridge_ports_set "$ports" || true
                apply_new_macs
                vlan_teardown
                return 1 ;;
        *)
                echo "$upsub" > "$CAP_FILE"
                log "T2 VLAN 分裂已启用（无法自证），捕获口 $upsub"
                remember_strategy vlan
                return 0 ;;
        esac
}

try_mirror() {       # T3：tc mirred 硬件镜像（实证主策略，支持延迟挂载）
        local ports="$1" up="$2"
        command -v tc >/dev/null 2>&1 || { log "T3 缺少 tc，降级"; return 1; }
        # veth 先行：守护进程直接绑定镜像口，线路恢复后挂上过滤器即捕获，
        # 无需重启守护进程
        ip link add "$MIRROR_DEV" type veth peer name "$MIRROR_CAP" >/dev/null 2>&1 || true
        ip link set "$MIRROR_DEV" up >/dev/null 2>&1 || true
        ip link set "$MIRROR_CAP" up >/dev/null 2>&1 || true
        : > "$MIRROR_STATE"
        echo "$MIRROR_CAP" > "$CAP_FILE"
        echo "mirror" > "$STRATEGY_FILE"
        mirror_filters_add "$ports"
        case $? in
        0) log "T3 镜像立即生效（in_hw）：抓包口 ${MIRROR_CAP}"
           remember_strategy mirror
           return 0 ;;
        1) log "T3 镜像过滤器添加失败（tc 异常），降级"
           mirror_cleanup; return 1 ;;
        2) # r10：软件镜像（PPE/无卸载平台）——过滤器已生效，仅缺 in_hw 性能项。
           # 试金石实测单播可见即立即成功，不再空等一个不会到来的 in_hw。
           verify_unicast_cpu_path "$MIRROR_CAP" "$up"
           if [ $? = 0 ]; then
                log "T3 镜像立即生效（软件镜像已验证）：抓包口 ${MIRROR_CAP}"
                remember_strategy mirror
                return 0
           fi ;;
        esac
        # in_hw 未就绪（运营商保护期/线路未恢复）：后台循环自动挂载。
        # 守护进程已绑定 veth，挂载成功即开始捕获。
        stop_mirror_attach
        setsid "$0" __mirror_attach "$ports" >/dev/null 2>&1 &
        echo $! > "$MIRROR_ATTACH_PID"
        log "T3 镜像待线路恢复自动挂载（守护进程已绑定 ${MIRROR_CAP}，每 20 秒重试）"
        remember_strategy mirror
        return 0
}

stop_mirror_attach() {
        local pid
        [ -f "$MIRROR_ATTACH_PID" ] || return 0
        pid="$(cat "$MIRROR_ATTACH_PID" 2>/dev/null)"
        [ -n "$pid" ] && kill "$pid" 2>/dev/null || true
        rm -f "$MIRROR_ATTACH_PID"
}

mirror_attach_bg() {   # __mirror_attach <ports...>：等线路恢复后挂 in_hw
        local ports="$*" n=0
        while [ "$n" -lt 30 ]; do      # 最多 10 分钟
                sleep 20
                [ -d "/sys/class/net/$MIRROR_CAP" ] || return 1   # veth 已拆（服务停止）
                mirror_filters_add "$ports"
                case $? in
                0) log "T3 镜像已自动挂载（in_hw）"; return 0 ;;
                1) log "T3 镜像自动挂载失败（tc 异常），停止重试"; return 1 ;;
                2) # r10：软件镜像已生效时立即收兵，不再续跑满 10 分钟
                   verify_unicast_cpu_path "$MIRROR_CAP" "$(chain_upstream "$ports")"
                   if [ $? = 0 ]; then
                        log "T3 镜像已自动挂载（软件镜像验证通过）"
                        return 0
                   fi ;;
                esac
                n=$((n + 1))
        done
        log "T3 镜像 10 分钟未成（线路持续未恢复），继续等待下一轮任务"
        return 1
}

try_plain() {        # T4：兜底直抓（广播/组播可见）
        rm -f "$CAP_FILE"
        echo "plain" > "$STRATEGY_FILE"
        log "T4 直抓 ${BR_NAME}：仅广播/组播可见，单播可能被交换芯片直转"
        return 0
}

run_strategy_chain() {
        local ports="$1" up mem
        up="$(chain_upstream "$ports")"
        rm -f "$CAP_FILE"
        # auto 主链 = 关学习+镜像聚合 → 经典镜像 → 直抓（逐层兜底）。
        # mt7530/DSA：镜像只见到达 CPU 的帧（老化桥单播被硬件直转），
        # 关学习强制泛洪+镜像聚合＝双向完整可见（r6 实证）。
        # PPE/其它平台：若 learning 标志不被支持或聚合失败，回退到
        # r5 经典镜像路径（PPE 平台长期实证可用）——r6 曾因丢掉此兜底
        # 造成 PPE 回归，r7 恢复。
        case "$(uci -q get stbsniffer.main.strategy)" in
                mirror)
                        try_mirror "$ports" "$up" && return 0 ;;
                vlan)
                        try_vlan_split "$ports" "$up" && return 0
                        try_mirror "$ports" "$up" && return 0 ;;
                learning)
                        try_learning "$ports" "$up" && return 0
                        try_mirror "$ports" "$up" && return 0 ;;
                *)
                        # r8 策略记忆：上次成功策略直接复用（跳过逐层探测与
                        # 无效层的反复试错），失败则作废记忆并重走完整链。
                        mem="$(last_strategy_get)"
                        case "$mem" in
                        learning)       try_learning "$ports" "$up" && return 0 ;;
                        vlan)           try_vlan_split "$ports" "$up" && return 0 ;;
                        mirror)         try_mirror "$ports" "$up" && return 0 ;;
                        esac
                        [ -n "$mem" ] && {
                                log "记忆策略 ${mem} 本次未生效，作废并重走完整策略链"
                                forget_strategy
                        }
                        try_learning "$ports" "$up" && return 0
                        try_mirror "$ports" "$up" && return 0 ;;
        esac
        try_plain
        return 0
}

capture_iface() {
        if [ -f "$CAP_FILE" ]; then
                cat "$CAP_FILE"
        else
                echo "$BR_NAME"
        fi
}

apply() {
        local raw p ports="" n=0 brmac

        raw="$(collect_ports)"
        for p in $raw; do
                case "$p" in
                ''|lo|"$BR_NAME") continue ;;
                esac
                if ! port_exists "$p"; then
                        log "网口 $p 不存在，跳过"
                        continue
                fi
                ports="${ports:+$ports }$p"
                n=$((n + 1))
        done
        if [ "$n" -lt 1 ]; then
                log "未选择有效网口，不创建网桥"
                return 1
        fi

        stop_auth_wait
        if [ -x /etc/init.d/iptv-auth ]; then
                log "停止 IPTV 鉴权与代理"
                /etc/init.d/iptv-auth stop >/dev/null 2>&1 || true
        fi

        if [ -f "$STATE" ]; then
                teardown soft
        fi

        : > "$STATE"
        for p in $ports; do
                detach_port "$p"
        done
        roll_macs "$ports"

        uci -q delete "network.${DEV_SEC}"
        uci set "network.${DEV_SEC}=device"
        uci set "network.${DEV_SEC}.name=${BR_NAME}"
        uci set "network.${DEV_SEC}.type=bridge"
        brmac="$(rand_mac)"
        uci set "network.${DEV_SEC}.macaddr=${brmac}"
        uci set "network.${DEV_SEC}.bridge_empty=1"
        uci set "network.${DEV_SEC}.stp=0"
        uci set "network.${DEV_SEC}.igmp_snooping=0"
        for p in $ports; do
                uci add_list "network.${DEV_SEC}.ports=${p}"
        done

        uci -q delete "network.${IF_NAME}"
        uci set "network.${IF_NAME}=interface"
        uci set "network.${IF_NAME}.proto=none"
        uci set "network.${IF_NAME}.device=${BR_NAME}"
        uci set "network.${IF_NAME}.defaultroute=0"
        uci set "network.${IF_NAME}.delegate=0"
        uci set "network.${IF_NAME}.force_link=1"

        uci -q delete "firewall.${ZONE_SEC}"
        uci set "firewall.${ZONE_SEC}=zone"
        uci set "firewall.${ZONE_SEC}.name=${ZONE_SEC}"
        uci set "firewall.${ZONE_SEC}.network=${IF_NAME}"
        uci set "firewall.${ZONE_SEC}.input=ACCEPT"
        uci set "firewall.${ZONE_SEC}.output=ACCEPT"
        uci set "firewall.${ZONE_SEC}.forward=ACCEPT"
        uci set "firewall.${ZONE_SEC}.masq=0"
        uci set "firewall.${ZONE_SEC}.mtu_fix=0"

        uci commit network
        uci commit firewall
        reload_net_fw
        if ! wait_bridge; then
                log "等待 ${BR_NAME} 出现超时"
                teardown soft
                return 1
        fi
        apply_new_macs
        ip link set "${BR_NAME}" address "${brmac}" >/dev/null 2>&1 || true
        ip link set "${BR_NAME}" promisc on >/dev/null 2>&1 || true
        log "已创建 ${BR_NAME} ports=${ports}"
        # 顺序（关键实证结论）：先跑策略链再加镜像——建桥后未弹跳时
        # mirred 可立即 in_hw 卸载（r3~r5 长期实证）；弹跳后交换芯片端口
        # 状态需要时间稳定，先弹跳会令镜像 offload 失败。弹跳放在最后，
        # 用于重置运营商侧端口会话（消除保持态），盒子随开随抓。
        run_strategy_chain "$ports"
        bounce_upstream "$(chain_upstream "$ports")"
        return 0
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
# 子 shell 持锁执行：fd 随子 shell 退出释放；apply 内部直调 teardown soft
# 不再抢锁（同进程同 fd 重入无害），避免自死锁。
with_lock() (
        exec 9>"$LOCK"
        flock -x 9
        "$@"
)

case "$cmd" in
apply) with_lock apply ;;
teardown) with_lock teardown ;;
capture-iface) capture_iface ;;
__auth_restart) auth_restart_bg ;;
__mirror_attach) mirror_attach_bg "$@" ;;
*)
        echo "usage: $0 apply|teardown|capture-iface" >&2
        exit 1
        ;;
esac
