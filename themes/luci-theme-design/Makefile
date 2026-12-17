# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License
# as published by the Free Software Foundation; either version 2
# of the License, or (at your option) any later version.

include $(TOPDIR)/rules.mk

LUCI_TITLE:=Design Theme
LUCI_DEPENDS:=+luci-base
PKG_PROVIDES:=luci-app-design-config
PKG_LICENSE:=Apache-2.0
PKG_VERSION:=7.2
PKG_RELEASE:=20261217

LUCI_MINIFY_CSS:=
CONFIG_LUCI_CSSTIDY:=

define Package/luci-theme-design/conffiles
/etc/config/design
endef

# Ship the catalog with the theme instead of generating a separate package.
define Build/Prepare/luci-theme-design
	$(INSTALL_DIR) $(PKG_BUILD_DIR)/root$(LUCI_LIBRARYDIR)/i18n
	po2lmo ./i18n/zh_Hans/design-config.po $(PKG_BUILD_DIR)/root$(LUCI_LIBRARYDIR)/i18n/design-theme.zh-cn.lmo
endef

include ../../luci.mk

# call BuildPackage - OpenWrt buildroot signature
