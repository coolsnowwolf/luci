include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-hqos
PKG_VERSION:=1
PKG_RELEASE:=8
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=lean <chenlin@fnnas.com>

LUCI_TITLE:=Per-client QoS
LUCI_DEPENDS:=+luci-base +lua +libuci-lua +liblua +luci-lib-nixio +nftables-json +kmod-nft-connlimit +tc-full +ip-full +kmod-ifb +kmod-sched-core +kmod-sched-flower +kmod-sched-connmark +conntrack +TARGET_airoha_an7581:kmod-airoha-an7581-ppe
LUCI_PKGARCH:=all

LUCI_DEPENDS+=+TARGET_qualcommax_ipq53xx:kmod-qca-nss-ppe-qdisc-12 +TARGET_qualcommax_ipq53xx:kmod-qca-nss-ecm-12
LUCI_DEPENDS+=+(TARGET_qualcommax_ipq50xx||TARGET_qualcommax_ipq60xx||TARGET_qualcommax_ipq807x):kmod-qca-nss-ecm-12

define Package/luci-app-hqos/conffiles
/etc/config/hqos
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
