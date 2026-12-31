include $(TOPDIR)/rules.mk

# 预编译包：luci-app-virtualhere 2.0.2-20210917（dwj_packages，aarch64_cortex-a53）。
# 由用户提供的 ipk 解包重打包，内容原样编入：vhusbd 服务二进制 + act/acthelper
# 激活辅助 + LuCI vhusbd 界面 + procd init 脚本（服务自启，端口 7575）。
# 不使用 virtualhere.com 官网下载的预编译服务端。
PKG_NAME:=luci-app-virtualhere
PKG_VERSION:=2.0.2
PKG_RELEASE:=20210917

PKG_LICENSE:=Apache-2.0
PKG_MAINTAINER:=dwj_packages

PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)-$(PKG_VERSION)

include $(INCLUDE_DIR)/package.mk

define Package/luci-app-virtualhere
  SECTION:=luci
  CATEGORY:=LuCI
  TITLE:=LuCI support for VirtualHere USB Service
  DEPENDS:=+libc
endef

define Package/luci-app-virtualhere/description
  LuCI configuration pages for VirtualHere USB Service, with the
  vhusbd binary and act/acthelper helpers bundled (aarch64 build
  from the dwj_packages feed), repackaged as-is.
endef

define Package/luci-app-virtualhere/conffiles
/etc/config/vhusbd
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)/rootfs
	$(CP) ./files/. $(PKG_BUILD_DIR)/rootfs/
endef

define Build/Compile
endef

define Package/luci-app-virtualhere/install
	$(CP) $(PKG_BUILD_DIR)/rootfs/. $(1)/
endef

define Package/luci-app-virtualhere/postinst
#!/bin/sh
[ "${IPKG_NO_SCRIPT}" = "1" ] && exit 0

if [ -n "${IPKG_INSTROOT}" ]; then
	exit 0
fi

chmod 755 /usr/bin/vhusbd /usr/bin/act /usr/bin/acthelper \
	/etc/init.d/vhusbd /etc/uci-defaults/luci-vhusbd 2>/dev/null

if [ -x /etc/uci-defaults/luci-vhusbd ]; then
	sh /etc/uci-defaults/luci-vhusbd >/dev/null 2>&1 || true
	rm -f /etc/uci-defaults/luci-vhusbd
fi

[ -x /etc/init.d/vhusbd ] && /etc/init.d/vhusbd enable 2>/dev/null
[ -x /etc/init.d/vhusbd ] && /etc/init.d/vhusbd restart 2>/dev/null

rm -f /tmp/luci-indexcache.*
exit 0
endef

$(eval $(call BuildPackage,luci-app-virtualhere))
