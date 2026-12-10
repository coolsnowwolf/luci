#
# Copyright (C) 2026
#
# This is free software, licensed under the Apache License, Version 2.0.
#

include $(TOPDIR)/rules.mk

LUCI_TITLE:=Support for OpenVPN Client
LUCI_DESCRIPTION:=This package provides support for OpenVPN client configuration in LuCI.
LUCI_DEPENDS:=+openvpn +kmod-tun +PACKAGE_firewall4:firewall4 +!PACKAGE_firewall4:firewall
LUCI_PKGARCH:=all
PKG_VERSION:=1
PKG_RELEASE:=5

include ../../luci.mk

define Package/$(PKG_NAME)/postinst
#!/bin/sh
mkdir -p -m 0700 "$${IPKG_INSTROOT}/etc/openvpnc"
exit 0
endef

# call BuildPackage - OpenWrt buildroot signature
