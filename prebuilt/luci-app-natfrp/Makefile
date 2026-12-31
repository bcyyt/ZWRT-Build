include $(TOPDIR)/rules.mk

# 预编译包：SakuraFrp 启动器（luci-app-natfrp），官方 Nyatwork CDN 分发的
# OpenWrt ipk 重打包，内容原样编入：natfrp-service 服务端 + natfrp-frpc 核心
# + LuCI natfrp 界面 + procd init 脚本（/etc/init.d/natfrp，START=90）。
# 完整版本串：3.1.9-0.51.0-sakura-15.1（service 3.1.9 / frpc 0.51.0-sakura-15.1）。
# 仅适用于 arm64/aarch64 机型（本仓库 ZX279133 为 cortex-a53）。
PKG_NAME:=luci-app-natfrp
PKG_VERSION:=3.1.9
PKG_RELEASE:=1

PKG_LICENSE:=AGPL-3.0-only
PKG_MAINTAINER:=iDea Leaper <iDea Leaper@natfrp.com>

PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)-$(PKG_VERSION)

include $(INCLUDE_DIR)/package.mk

define Package/luci-app-natfrp
  SECTION:=luci
  CATEGORY:=LuCI
  TITLE:=SakuraFrp Launcher (natfrp-service prebuilt)
  DEPENDS:=+luci-compat
endef

define Package/luci-app-natfrp/description
  SakuraFrp launcher for OpenWrt, official prebuilt ipk repackaged
  as-is: natfrp-service daemon, natfrp-frpc core, LuCI page and
  procd init script. Configure from LuCI Services > SakuraFrp.
endef

define Package/luci-app-natfrp/conffiles
/etc/config/natfrp
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)/rootfs
	$(CP) ./files/. $(PKG_BUILD_DIR)/rootfs/
endef

define Build/Compile
endef

define Package/luci-app-natfrp/install
	$(CP) $(PKG_BUILD_DIR)/rootfs/. $(1)/
endef

define Package/luci-app-natfrp/postinst
#!/bin/sh
[ "${IPKG_NO_SCRIPT}" = "1" ] && exit 0

if [ -n "${IPKG_INSTROOT}" ]; then
	exit 0
fi

chmod 755 /usr/bin/natfrp-service /usr/bin/natfrp-frpc \
	/etc/init.d/natfrp 2>/dev/null

[ -x /etc/init.d/natfrp ] && /etc/init.d/natfrp enable 2>/dev/null

rm -f /tmp/luci-indexcache.*
exit 0
endef

$(eval $(call BuildPackage,luci-app-natfrp))
