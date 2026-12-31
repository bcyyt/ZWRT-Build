include $(TOPDIR)/rules.mk

# 预编译包：VirtualHere USB Server（闭源免费，1 设备内免费使用）。
# 取自 virtualhere.com 官方 arm64 cortex-a53 构建（vhusbdarm64a53，静态链接，
# 无 musl/glibc 依赖），下载于 2026-12-31，原样编入固件，不做任何修改。
# 官网无版本化的下载文件名，故以下载日期作为版本号。
# 布局：真实二进制放 /etc/vhusbd/vhusbd（config.ini 随之生成在 /etc，
# sysupgrade 默认保留）；/usr/sbin/vhusbd 为转发壳。
PKG_NAME:=vhusbd
PKG_VERSION:=20261231
PKG_RELEASE:=1

PKG_LICENSE:=Proprietary (free for 1 device)
PKG_MAINTAINER:=VirtualHere <info@virtualhere.com>

PKG_BUILD_DIR:=$(BUILD_DIR)/$(PKG_NAME)-$(PKG_VERSION)

include $(INCLUDE_DIR)/package.mk

define Package/vhusbd
  SECTION:=net
  CATEGORY:=Network
  TITLE:=VirtualHere USB Server (prebuilt arm64/A53)
  DEPENDS:=
endef

define Package/vhusbd/description
  VirtualHere USB-over-IP server, official prebuilt vhusbdarm64a53
  (static aarch64/cortex-a53 build from virtualhere.com). Shares
  locally attached USB devices over the network. Free license shares
  one USB device; see virtualhere.com for licensing.
endef

define Package/vhusbd/conffiles
/etc/vhusbd/config.ini
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)/rootfs
	$(CP) ./files/. $(PKG_BUILD_DIR)/rootfs/
endef

define Build/Compile
endef

define Package/vhusbd/install
	$(CP) $(PKG_BUILD_DIR)/rootfs/. $(1)/
endef

define Package/vhusbd/postinst
#!/bin/sh
[ "${IPKG_NO_SCRIPT}" = "1" ] && exit 0

if [ -n "${IPKG_INSTROOT}" ]; then
	exit 0
fi

chmod 755 /etc/vhusbd/vhusbd /usr/sbin/vhusbd /etc/init.d/vhusbd 2>/dev/null
[ -x /etc/init.d/vhusbd ] && /etc/init.d/vhusbd enable 2>/dev/null
[ -x /etc/init.d/vhusbd ] && /etc/init.d/vhusbd restart 2>/dev/null
exit 0
endef

$(eval $(call BuildPackage,vhusbd))
