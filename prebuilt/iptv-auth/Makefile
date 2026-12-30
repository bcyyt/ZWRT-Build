include $(TOPDIR)/rules.mk

# 预编译包：来自 bcyyt/my-openwrt 的 iptv-auth 2.3.81-r17（aarch64）。
# 原始 ipk 留档于 prebuilt/iptv-auth-2.3.81-r17-aarch64.ipk；
# 升级时替换该 ipk、重解包覆盖 files/，并同步 PKG_RELEASE。
# 平台说明：pylib / rtp2httpd / iptv-replayd 均取自 aarch64 变体，
# 仅适用于 ZX279133（cortex-a53）等 aarch64 机型。
PKG_NAME:=iptv-auth
PKG_VERSION:=2.3.81
PKG_RELEASE:=17

PKG_LICENSE:=GPL-2.0
PKG_MAINTAINER:=bcyyt <bcyyt@users.noreply.github.com>

PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)-$(PKG_VERSION)

include $(INCLUDE_DIR)/package.mk

define Package/iptv-auth
  SECTION:=net
  CATEGORY:=Network
  TITLE:=IPTV auth + live/replay proxy + STB sniffer (prebuilt)
  DEPENDS:=+libc +python3 +ca-bundle +luci-base +tc-full +ip-full
endef

define Package/iptv-auth/description
  IPTV authentication and M3U/EPG generation with an embedded C replay
  daemon, rtp2httpd live proxy and STB sniffer (tc mirred), plus OTA
  update detection. Repackaged from my-openwrt iptv-auth 2.3.81-r17.
endef

define Package/iptv-auth/conffiles
/etc/config/iptv-auth
/etc/config/stbsniffer
/etc/sysctl.d/15-iptv-auth.conf
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)/rootfs
	$(CP) ./files/. $(PKG_BUILD_DIR)/rootfs/
endef

define Build/Compile
endef

# 安装阶段 cwd 就是 $(PKG_BUILD_DIR)，统一从 rootfs/ 子目录安装（同 pig）
define Package/iptv-auth/install
	$(CP) $(PKG_BUILD_DIR)/rootfs/. $(1)/
endef

# 移植自原 ipk 的 control/postinst：真机 apk 安装/升级时执行；
# 固件内置安装（IPKG_INSTROOT）时跳过，首刷初始化由
# files/etc/uci-defaults/iptv-auth-setup 完成。
define Package/iptv-auth/postinst
#!/bin/sh
[ "${IPKG_NO_SCRIPT}" = "1" ] && exit 0

OTA_URL='https://gitee.com/bcyyt/my-openwrt/raw/main/packages/iptv-auth/version.json'

if [ -n "${IPKG_INSTROOT}" ]; then
	exit 0
fi

if [ -f /usr/share/iptv-auth/my-openwrt.rsa.pub ]; then
	mkdir -p /etc/apk/keys
	cp /usr/share/iptv-auth/my-openwrt.rsa.pub /etc/apk/keys/my-openwrt.rsa.pub
	chmod 644 /etc/apk/keys/my-openwrt.rsa.pub
fi

[ -f /etc/config/iptv-auth ] || {
	touch /etc/config/iptv-auth
	uci -q set iptv-auth.main=iptv-auth
}
uci -q set iptv-auth.main.ota_url="$OTA_URL"
uci -q delete iptv-auth.main.update_mirror
uci -q commit iptv-auth

if ! uci -q get iptv-auth.main.data_dir >/dev/null 2>&1; then
	_dr="$$(python3 /usr/bin/iptv-auth.py --data-root 2>/dev/null | head -n 1)"
	case "$_dr" in
		/mnt/*|/media/*) uci set iptv-auth.main.data_dir="$_dr" ;;
	esac
	uci -q commit iptv-auth
fi
[ -f /etc/config/iptv-auth ] && chmod 600 /etc/config/iptv-auth

if [ -x /etc/uci-defaults/iptv-auth-setup ]; then
	sh /etc/uci-defaults/iptv-auth-setup >/dev/null 2>&1 || true
	rm -f /etc/uci-defaults/iptv-auth-setup
fi

chmod 755 /etc/init.d/iptv-auth /usr/bin/iptv-auth.py /usr/bin/iptv-auth-deps.sh \
	/usr/bin/iptv-auth-ota.sh /usr/bin/iptv-auth-ota-check.sh \
	/usr/bin/rtp2httpd-ota-check.sh /usr/bin/rtp2httpd-update.sh 2>/dev/null || true
chmod 755 /etc/init.d/stbsniffer /usr/bin/stbsniffer \
	/usr/lib/stbsniffer/bridge.sh 2>/dev/null || true
if [ -x /etc/init.d/stbsniffer ]; then
	/etc/init.d/stbsniffer enable >/dev/null 2>&1 || true
	if [ "$$(uci -q get stbsniffer.main.enabled)" = "1" ]; then
		_sniff_pids=$$(pidof stbsniffer 2>/dev/null || true)
		if [ -n "$_sniff_pids" ]; then
			kill $_sniff_pids 2>/dev/null || true
		else
			/etc/init.d/stbsniffer start >/dev/null 2>&1 || true
		fi
	fi
fi

rm -f /usr/lib/iptv-auth/ffmpeg /usr/lib/iptv-auth/ffmpeg-x86_64 \
	/usr/lib/iptv-auth/ffmpeg-aarch64 /usr/lib/iptv-auth/ffmpeg-armv7 \
	/usr/lib/iptv-auth/ffmpeg-mipsel_24kc 2>/dev/null || true
chmod 755 /usr/bin/iptv-auth-scan.py 2>/dev/null || true

mkdir -p /etc/iptv-auth
if [ -f /www/IPTV.m3u ] && [ ! -f /etc/iptv-auth/Lan.m3u ]; then
	cp /www/IPTV.m3u /etc/iptv-auth/Lan.m3u
fi
rm -f /www/Lan.m3u /www/WanPlay.m3u

rm -f /www/PL.xml /www/PL.xml.gz /www/LanReplay.m3u /www/WanReplay.m3u 2>/dev/null
[ -L /www/logo ] && rm -f /www/logo 2>/dev/null

_need_uhttpd_restart=0
if uci -q get uhttpd.main.listen_http 2>/dev/null | grep -q ":2000"; then
	uci -q del_list uhttpd.main.listen_http='0.0.0.0:2000' 2>/dev/null
	uci -q del_list uhttpd.main.listen_http='[::]:2000' 2>/dev/null
	_need_uhttpd_restart=1
fi
if uci -q get uhttpd.luci >/dev/null 2>&1; then
	for opt in cgi_prefix lua_prefix ubus_prefix; do
		val=$$(uci -q get uhttpd.luci.$opt)
		if [ -n "$val" ] && [ -z "$$(uci -q get uhttpd.main.$opt)" ]; then
			uci -q set uhttpd.main.$opt="$val"
		fi
	done
	uci -q delete uhttpd.luci
	_need_uhttpd_restart=1
fi
if [ "$_need_uhttpd_restart" = "1" ]; then
	uci -q commit uhttpd
	/etc/init.d/uhttpd restart >/dev/null 2>&1 || true
fi

old_pool=$$(uci -q get iptv-auth.main.rtp2h_bufpool)
if [ "$old_pool" = "1048576" ]; then
	uci -q set iptv-auth.main.rtp2h_bufpool='16384'
	uci -q commit iptv-auth
fi

if ! uci -q get iptv-auth.main.extra_channels >/dev/null 2>&1; then
	uci -q set iptv-auth.main.extra_channels='凤凰卫视中文台|239.93.5.31:8012|港澳台;凤凰卫视资讯台|239.93.5.118:8708|港澳台'
	uci -q commit iptv-auth
fi
if ! uci -q get iptv-auth.main.phoenix_scan_enabled >/dev/null 2>&1; then
	uci -q set iptv-auth.main.phoenix_scan_enabled='1'
	uci -q set iptv-auth.main.phoenix_scan_interval_days='7'
	uci -q set iptv-auth.main.phoenix_scan_ranges='239.93.4.1-239.93.4.254,239.93.5.1-239.93.5.254'
	uci -q commit iptv-auth
fi
if uci -q get iptv-auth.main.catchup_days >/dev/null 2>&1; then
	uci -q delete iptv-auth.main.catchup_days
	uci -q commit iptv-auth
fi
old_r2h=$$(uci -q get iptv-auth.main.rtp2h_token)
if [ -n "$old_r2h" ]; then
	if [ -z "$$(uci -q get iptv-auth.main.r2h_token)" ]; then
		uci -q set iptv-auth.main.r2h_token="$old_r2h"
	fi
	uci -q delete iptv-auth.main.rtp2h_token
	uci -q commit iptv-auth
fi

uci -q delete iptv-auth.main.logo_url_mode
if ! uci -q get iptv-auth.main.logo_rewrite >/dev/null 2>&1; then
	uci -q set iptv-auth.main.logo_rewrite='1'
fi
uci -q commit iptv-auth
[ -f /etc/config/iptv-auth ] && chmod 600 /etc/config/iptv-auth

ensure_pkg() {
	apk info -e "$$1" >/dev/null 2>&1 && return 0
	apk add "$$1" >/dev/null 2>&1
}
ensure_pkg python3
ensure_pkg ca-bundle

if [ -x /usr/bin/rtp2httpd-update.sh ]; then
	/usr/bin/rtp2httpd-update.sh latest --no-restart >/tmp/iptv-auth-r2h-ota.log 2>&1 || true
fi

if [ -x /etc/init.d/iptv-auth ]; then
	/etc/init.d/iptv-auth enable >/dev/null 2>&1 || true
	/etc/init.d/iptv-auth restart >/dev/null 2>&1 || true
fi

(
	sleep 2
	/usr/bin/iptv-auth-deps.sh
	if command -v apk >/dev/null 2>&1 && apk info -e ip-full >/dev/null 2>&1; then
		python3 /usr/bin/iptv-auth.py --apply-route >/dev/null 2>&1 || true
	fi
) >/tmp/iptv-auth-deps.log 2>&1 &

live_port=$$(uci -q get iptv-auth.main.live_port)
live_port=$${live_port:-23234}
replay_port=$$(uci -q get iptv-auth.main.replay_port)
replay_port=$${replay_port:-554}
uci -q batch <<-EOF
	set firewall.iptv_auth_ipv6=rule
	set firewall.iptv_auth_ipv6.name='Allow-IPTV-proxy-IPv6'
	set firewall.iptv_auth_ipv6.src='wan'
	set firewall.iptv_auth_ipv6.proto='tcp'
	set firewall.iptv_auth_ipv6.dest_port='$${live_port} 2000 $${replay_port}'
	set firewall.iptv_auth_ipv6.family='ipv6'
	set firewall.iptv_auth_ipv6.target='ACCEPT'
	commit firewall
EOF
fw4 reload >/dev/null 2>&1 || /etc/init.d/firewall reload >/dev/null 2>&1 || true

rm -f /tmp/luci-indexcache.*
rm -rf /tmp/luci-modulecache/
/etc/init.d/rpcd reload >/dev/null 2>&1 || true
exit 0
endef

$(eval $(call BuildPackage,iptv-auth))
