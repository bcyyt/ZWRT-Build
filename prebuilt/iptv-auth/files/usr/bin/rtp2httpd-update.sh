#!/bin/sh
# rtp2httpd-update.sh — 手动更新 rtp2httpd 二进制（由 LuCI 配置页调用）
# 用法: rtp2httpd-update.sh [版本号|latest] [--no-restart]
# 流程: 解析版本 → 下载到 /usr/bin/rtp2httpd.new（同文件系统）→ 验证可执行
#       → mv 原子替换（运行中的旧进程持有原 inode，不受影响）
#       → 默认 killall 触发 procd 拉起新版；--no-restart 只替换二进制，供 iptv-auth OTA 随后统一重启
# 状态写入 /tmp/rtp2httpd-update.json 供 LuCI 轮询
# r13：会话自愈——setsid 脱离调用方进程组，防 LuCI 会话结束连带 SIGHUP 杀死更新进程
if [ -z "$R2H_UPDATE_SETSID_DONE" ]; then
    R2H_UPDATE_SETSID_DONE=1 exec setsid "$0" "$@" </dev/null >>/tmp/rtp2httpd-update.log 2>&1
fi

. /usr/lib/iptv-auth/fetch.sh

STATUS=/tmp/rtp2httpd-update.json
MANIFEST="https://gitee.com/bcyyt/my-openwrt/raw/main/packages/rtp2httpd/version.json"
OTA_BASE="https://gitee.com/bcyyt/my-openwrt/raw/main/packages/rtp2httpd"

set_status() {
    # $1=state $2=message $3=version
    echo "{\"state\":\"$1\",\"message\":\"$2\",\"version\":\"$3\"}" > "$STATUS"
}

ARCH=$(grep DISTRIB_ARCH /etc/openwrt_release 2>/dev/null | cut -d"'" -f2)
[ -n "$ARCH" ] || ARCH=x86_64

NO_RESTART=0
VER=""
for _arg in "$@"; do
    case "$_arg" in
        --no-restart) NO_RESTART=1 ;;
        *) VER="$_arg" ;;
    esac
done
[ -n "$VER" ] || VER=latest

# 并发保护：已有任务运行时静默退出（不写状态，避免覆盖正在进行任务的进度）
if [ -f "$STATUS" ] && grep -q '"state":"running"' "$STATUS" 2>/dev/null; then
    echo "concurrent update detected, exiting" >&2
    exit 1
fi

# 立即占位，缩小并发窗口
set_status "running" "正在准备更新 (v$VER)" "$VER"

# latest → 本仓库 version.json（Gitee 网页 raw）
    if [ "$VER" = "latest" ]; then
        VER=$(iptv_fetch "$MANIFEST" - 15 | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
        if [ -z "$VER" ]; then
        set_status "failed" "无法查询本仓库 version.json（Gitee 公开仓）" ""
        exit 1
    fi
fi

CUR=""
if [ -x /usr/bin/rtp2httpd ]; then
    CUR=$(/usr/bin/rtp2httpd --help 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?' | head -1)
fi
if [ -n "$CUR" ] && ! iptv_ver_newer "$VER" "$CUR"; then
    set_status "done" "rtp2httpd 已是最新 v$CUR" "$CUR"
    exit 0
fi

case "$ARCH" in
    x86_64)   BIN="rtp2httpd-$VER-x86_64" ;;
    aarch64*) BIN="rtp2httpd-$VER-aarch64" ;;
    arm_*)    BIN="rtp2httpd-$VER-armv7" ;;
    armv7*|arm) BIN="rtp2httpd-$VER-armv7" ;;
    *)        BIN="rtp2httpd-$VER-$ARCH" ;;
esac
URL="$OTA_BASE/$BIN"

set_status "running" "正在下载 v$VER（$BIN）" "$VER"
NEW=/usr/bin/rtp2httpd.new.$$
rm -f "$NEW"
if ! iptv_fetch "$URL" "$NEW" 90; then
    set_status "failed" "下载失败: $URL" "$VER"
    rm -f "$NEW"
    exit 1
fi
if [ ! -s "$NEW" ]; then
    set_status "failed" "下载失败（文件为空）: $URL" "$VER"
    rm -f "$NEW"
    exit 1
fi
chmod 755 "$NEW"

# 验证：新文件必须能执行且输出版本号（防止架构不符/文件损坏）
NEWVER=$("$NEW" --help 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.]+)?' | head -1)
if [ -z "$NEWVER" ]; then
    set_status "failed" "下载的文件无法执行（架构不符或已损坏）" "$VER"
    rm -f "$NEW"
    exit 1
fi

# 同文件系统 mv = rename，原子替换；旧进程继续持有原 inode 正常运行
if ! mv -f "$NEW" /usr/bin/rtp2httpd; then
    set_status "failed" "替换 /usr/bin/rtp2httpd 失败" "$VER"
    rm -f "$NEW"
    exit 1
fi
chmod 755 /usr/bin/rtp2httpd

# 由 iptv-auth OTA 调用时只替换二进制，随后统一 /etc/init.d/iptv-auth restart
if [ "$NO_RESTART" = "1" ]; then
    set_status "done" "rtp2httpd 已更新到 v$NEWVER" "$NEWVER"
    exit 0
fi

# killall 全部 rtp2httpd 进程（supervisor+workers），procd 在 respawn 超时(5s)后拉起新版
set_status "running" "正在重启 rtp2httpd (v$VER)" "$VER"
killall rtp2httpd 2>/dev/null
sleep 7

if [ -n "$(pidof rtp2httpd 2>/dev/null)" ]; then
    set_status "done" "更新完成，rtp2httpd 已运行 v$NEWVER" "$NEWVER"
    exit 0
else
    set_status "failed" "rtp2httpd 未能自动拉起，请手动执行 /etc/init.d/iptv-auth restart" "$VER"
    exit 1
fi
