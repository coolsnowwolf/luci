# Copyright (C) 2022 Openwrt.org
#
# This is free software, licensed under the Apache License, Version 2.0 .
#

include $(TOPDIR)/rules.mk

LUCI_TITLE:=LuCI support for MSD Lite
LUCI_DEPENDS:=+msd_lite +rtp2httpd +luci-app-xupnpd
PKG_VERSION:=1
PKG_RELEASE:=23

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
