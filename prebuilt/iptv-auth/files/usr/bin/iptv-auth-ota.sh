#!/bin/sh
# iptv-auth-ota.sh — iptv-auth 在线热更新（由 LuCI 配置页调用）
# 用法: iptv-auth-ota.sh <APK_URL> <IPK_URL> <VERSION>
# APK_URL: noarch APK 下载地址（apk 系统用）
# IPK_URL: 含 {arch} 占位符的 IPK 下载地址（opkg 系统用，{arch} 替换为实际架构）
# 流程: 检测包管理器 → 下载对应包 → 安装 → 若 rtp2httpd 有更新则替换二进制 → 重启全部进程
# 状态写入 /tmp/iptv-auth-ota.json 供 LuCI 轮询
#
# r13：会话自愈——脚本一旦拉起，先 setsid 脱离调用方的进程组与会话，
# 免遭 LuCI 会话结束（关页面/rpcd 重启/SSH 断开）连带 SIGHUP 杀死升级进程；
# 否则 apk add 中途夭折会残留 /lib/apk/db/lock 死锁，后续任何安装被卡。
# 环境变量标记防止二次 re-exec；exec 替换进程不新增开销。
if [ -z "$IPTV_OTA_SETSID_DONE" ]; then
    IPTV_OTA_SETSID_DONE=1 exec setsid "$0" "$@" </dev/null >>/tmp/iptv-auth-ota.log 2>&1
fi

. /usr/lib/iptv-auth/fetch.sh

STATUS=/tmp/iptv-auth-ota.json

set_status() {
    printf '{"state":"%s","message":"%s","version":"%s"}\n' "$1" "$2" "$3" > "$STATUS"
}

APK_URL="$1"
IPK_URL="$2"
VER="$3"

# 检测包管理器：apk 优先（iStoreOS/OpenWrt 25.12+），其次 opkg（传统 OpenWrt）
if command -v apk >/dev/null 2>&1; then
    PKG_MGR="apk"
    DL_URL="$APK_URL"
elif command -v opkg >/dev/null 2>&1; then
    PKG_MGR="opkg"
    # 检测架构
    ARCH=$(grep DISTRIB_ARCH /etc/openwrt_release 2>/dev/null | cut -d"'" -f2)
    [ -n "$ARCH" ] || ARCH="x86_64"
    # 替换 {arch} 占位符
    DL_URL=$(echo "$IPK_URL" | sed "s/{arch}/$ARCH/g")
else
    set_status "failed" "未找到 apk 或 opkg 包管理器" ""
    exit 1
fi

[ -z "$DL_URL" ] && { set_status "failed" "缺少下载地址（$PKG_MGR 模式）" "$VER"; exit 1; }

# 只允许 http/https，拒绝 file:// 等本地协议
case "$DL_URL" in
    http://*|https://*) ;;
    *) set_status "failed" "下载地址仅支持 http/https" "$VER"; exit 1 ;;
esac

# 架构守卫：APK 文件名带架构后缀时，必须与本机 uname -m 归一化后一致。
# 注意：模式必须全部字面量书写——BusyBox ash 不会把变量展开结果里的 "|"
# 再解析为多模式分隔符，此前因此误拦所有架构（包括正确的 aarch64）。
case "$DL_URL" in
    *-aarch64.apk)  _need="aarch64" ;;
    *-x86_64.apk)   _need="x86_64" ;;
    *-armv7.apk)    _need="armv7" ;;
    *)              _need="" ;;
esac
if [ -n "$_need" ]; then
    _mach=$(uname -m 2>/dev/null | tr 'A-Z' 'a-z')
    _norm=""
    case "$_mach" in
        aarch64|arm64|armv8)   _norm="aarch64" ;;
        x86_64|amd64)          _norm="x86_64" ;;
        armv7*|arm|arm_cortex*) _norm="armv7" ;;
    esac
    if [ "$_norm" != "$_need" ]; then
        set_status "failed" "包架构与设备不符（$_mach 不能装此包），请刷新页面重试" "$VER"; exit 1
    fi
fi

# 并发保护
if [ -f "$STATUS" ] && grep -q '"state":"running"' "$STATUS" 2>/dev/null; then
    echo "concurrent update detected, exiting" >&2
    exit 1
fi

set_status "running" "正在下载 $VER（$PKG_MGR 模式）" "$VER"

# 临时包路径：opkg 要求 .ipk 后缀才识别为本地包文件（.pkg 会报 Unknown package）
TMP_BASE=$(mktemp /tmp/iptv-auth-ota.XXXXXX) || { set_status "failed" "无法创建临时文件" "$VER"; exit 1; }
if [ "$PKG_MGR" = "apk" ]; then
    TMP_PKG="${TMP_BASE}.apk"
else
    TMP_PKG="${TMP_BASE}.ipk"
fi
mv -f "$TMP_BASE" "$TMP_PKG"
if ! iptv_fetch "$DL_URL" "$TMP_PKG" 120; then
    set_status "failed" "下载失败: $DL_URL" "$VER"
    rm -f "$TMP_PKG"
    exit 1
fi

if [ ! -s "$TMP_PKG" ]; then
    set_status "failed" "下载失败（文件为空）: $DL_URL" "$VER"
    rm -f "$TMP_PKG"
    exit 1
fi

set_status "running" "正在安装 $VER（$PKG_MGR 验证 + 覆盖升级）" "$VER"

if [ "$PKG_MGR" = "apk" ]; then
    # apk add 自动验证签名（公钥已部署在 /etc/apk/keys/）
    # r13：清除历史被杀进程残留的 apk 死锁（无 apk 进程运行时 lock 才是残留，
    # 有则跳过——并发安装中不碰活锁）
    if [ -f /lib/apk/db/lock ] && ! pgrep -x apk >/dev/null 2>&1; then
        rm -f /lib/apk/db/lock
    fi
    INSTALL_OUT=$(apk add "$TMP_PKG" 2>&1)
    INSTALL_RC=$?
else
    # opkg install（IPK 无签名验证，靠文件完整性）
    INSTALL_OUT=$(opkg install "$TMP_PKG" 2>&1)
    INSTALL_RC=$?
fi
rm -f "$TMP_PKG"

if [ $INSTALL_RC -ne 0 ]; then
    # apk add 可能因非致命告警返回非零（conffile 冲突、旧包孤儿文件等），
    # 但包实际已安装成功。验证实际版本是否达标再判定成败。
    ACTUAL_VER=""
    if [ "$PKG_MGR" = "apk" ]; then
        ACTUAL_VER=$(apk list --installed 2>/dev/null | grep '^iptv-auth-' | head -1 | awk '{print $1}' | sed 's/iptv-auth-//')
    else
        ACTUAL_VER=$(opkg list-installed 2>/dev/null | grep '^iptv-auth ' | head -1 | awk '{print $3}')
    fi
    if [ "$ACTUAL_VER" != "$VER" ]; then
        set_status "failed" "安装失败: $INSTALL_OUT" "$VER"
        exit 1
    fi
    # 版本匹配，非致命告警忽略
fi

# 清理 apk conffile 冲突产生的 .apk-new 残留
rm -f /etc/config/iptv-auth.apk-new 2>/dev/null

# apk add / opkg install 会跑 post-install（升级走 post-upgrade，同一脚本）：
# 里面已经检查 rtp2httpd 并 iptv-auth restart。这里不再重复，避免连鉴权两次。
# 旧包若没拉起进程，再补一次 restart。
R2H_NOTE=""
_r2h_msg=$(sed -n 's/.*"message":"\([^"]*\)".*/\1/p' /tmp/rtp2httpd-update.json 2>/dev/null | head -1)
[ -n "$_r2h_msg" ] && R2H_NOTE="；$_r2h_msg"

_wait_procs() {
    _n=0
    while [ $_n -lt 10 ]; do
        if pidof rtp2httpd >/dev/null 2>&1 && pgrep -f iptv-auth.py >/dev/null 2>&1; then
            return 0
        fi
        sleep 3
        _n=$((_n+1))
    done
    return 1
}

if ! _wait_procs; then
    set_status "running" "正在重启全部进程..." "$VER"
    /etc/init.d/iptv-auth restart >/dev/null 2>&1
fi

if _wait_procs; then
    if [ "$PKG_MGR" = "apk" ]; then
        NEW_VER=$(apk list --installed 2>/dev/null | grep '^iptv-auth-' | head -1 | awk '{print $1}' | sed 's/iptv-auth-//')
    else
        NEW_VER=$(opkg list-installed 2>/dev/null | grep '^iptv-auth ' | head -1 | awk '{print $3}')
    fi
    set_status "done" "更新完成（$PKG_MGR），已升级到 $NEW_VER$R2H_NOTE" "$NEW_VER"
    exit 0
else
    set_status "failed" "安装成功但服务未启动，请手动执行 /etc/init.d/iptv-auth restart" "$VER"
    exit 1
fi
