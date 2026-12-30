#!/bin/sh
# iptv-auth-deps.sh — 抓号依赖自动补装（tc-full / ip-full）
#
# 背景：精简 ROM 常只带 tc-tiny/ip-tiny（或两者都无），而 r13+ 的机顶盒抓号
# 依赖 tc mirred 端口镜像：MT7530 等 DSA 交换芯片把单播在硬件内部直转，
# 桥/tcpdump 都看不到，必须 tc-full 的 mirred 镜像（in_hw 硬件卸载）+
# ip-full 的 veth 创建才能抓到单播鉴权帧。缺依赖时抓号自动回退直抓桥，
# 表现为"抓号抓不到包"。
#
# 触发点（三处，任一命中即可）：
#   1. postinst：apk/opkg 实时安装/升级后，等事务结束再补装（嵌套 apk 会锁库）
#   2. uci-defaults：ROM 全新安装首次启动
#   3. init.d/stbsniffer start：用户启用抓号时
#
# 幂等：依赖齐全直接退出；失败不保留标记，下次触发重试。补装成功后若抓号
# 服务已启用则自动重启，从回退直抓切换到硬件镜像。

TAG=iptv-auth-deps
LOCK=/var/run/iptv-auth-deps.lock

log() { logger -t "$TAG" "$*"; }

have_pkg() {
	if command -v apk >/dev/null 2>&1; then
		apk info -e "$1" >/dev/null 2>&1
	else
		opkg status "$1" 2>/dev/null | grep -q '^Status: install'
	fi
}

pkg_available() {
	if command -v apk >/dev/null 2>&1; then
		apk search -e "$1" 2>/dev/null | grep -q "^$1-"
	else
		opkg list 2>/dev/null | awk '{print $1}' | grep -qx "$1"
	fi
}

# 并发与每轮一次：postinst/uci-defaults/stbsniffer 三处触发只跑一份
[ -f "$LOCK" ] && exit 0
touch "$LOCK"

NEED=""
for p in tc-full ip-full; do
	have_pkg "$p" || NEED="$NEED $p"
done

if [ -z "$NEED" ]; then
	exit 0
fi

log "缺少抓号依赖:$NEED，开始自动安装"

# 等包源可用（等网络/等 apk 数据库锁释放），最长 6 分钟
n=0
while [ "$n" -lt 12 ]; do
	if command -v apk >/dev/null 2>&1; then
		apk update >/dev/null 2>&1 && break
	else
		opkg update >/dev/null 2>&1 && break
	fi
	sleep 30
	n=$((n + 1))
done
if [ "$n" -ge 12 ]; then
	rm -f "$LOCK"
	log "包源暂不可用，放弃本次补装（下次启动或启用抓号时重试）"
	exit 1
fi

# 只装缺失且源里存在的项
INSTALL_LIST=""
for p in $NEED; do
	if pkg_available "$p"; then
		INSTALL_LIST="$INSTALL_LIST $p"
	else
		log "源中没有 $p，跳过（抓号将保持回退直抓）"
	fi
done

if [ -n "$INSTALL_LIST" ]; then
	if command -v apk >/dev/null 2>&1; then
		apk add $INSTALL_LIST >/dev/null 2>&1 || {
			rm -f "$LOCK"
			log "补装失败:$INSTALL_LIST（可手动 apk add tc-full ip-full）"
			exit 1
		}
	else
		opkg install $INSTALL_LIST >/dev/null 2>&1 || {
			rm -f "$LOCK"
			log "补装失败:$INSTALL_LIST（可手动 opkg install tc-full ip-full）"
			exit 1
		}
	fi
	log "抓号依赖已补装:$INSTALL_LIST"

	# ip-full 就位后应用 oif 策略路由（沿用 postinst 原行为）
	if have_pkg ip-full && [ -x /usr/bin/iptv-auth.py ]; then
		python3 /usr/bin/iptv-auth.py --apply-route >/dev/null 2>&1 || true
	fi

	# 抓号在跑的话重启一次，从回退直抓切到硬件镜像
	if [ -x /etc/init.d/stbsniffer ] && /etc/init.d/stbsniffer enabled >/dev/null 2>&1; then
		log "重启 stbsniffer 以启用端口镜像"
		/etc/init.d/stbsniffer restart >/dev/null 2>&1 || true
	fi
fi
exit 0
