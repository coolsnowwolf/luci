include $(TOPDIR)/rules.mk

PKG_NAME:=luci-app-hqos
PKG_VERSION:=1
PKG_RELEASE:=16
PKG_FLAGS:=nonshared
PKG_LICENSE:=GPL-2.0-only
PKG_MAINTAINER:=lean <chenlin@fnnas.com>

LUCI_TITLE:=Per-client QoS
LUCI_DEPENDS:=+luci-base +lua +libuci-lua +liblua +luci-lib-nixio +nftables-json +kmod-nft-connlimit +tc-full +ip-full
LUCI_PKGARCH:=all

SCAN_DEPS = $(TOPDIR)/qca/feeds/nss-host/qca-nss-ppe-qdisc/Makefile $(TOPDIR)/package/lean/qca-nss-hqos/Makefile $(TOPDIR)/package/kernel/linux/modules/netdevices.mk $(TOPDIR)/package/qca $(TOPDIR)/package/qca/qca-nss-ppe-12 $(TOPDIR)/package/qca/qca-nss-ppe-12/Makefile $(TOPDIR)/package/qca/qca-nss-ecm-12 $(TOPDIR)/package/qca/qca-nss-ecm-12/Makefile

HQOS_CPU_DEPS:=kmod-ifb kmod-sched-core kmod-sched-flower kmod-sched-connmark conntrack
ifneq ($(wildcard $(TOPDIR)/package/lean/qca-nss-hqos/Makefile),)
LUCI_DEPENDS+=+TARGET_ipq60xx:qca-nss-hqos $(addprefix +!TARGET_ipq60xx:,$(HQOS_CPU_DEPS))
else
LUCI_DEPENDS+=$(addprefix +,$(HQOS_CPU_DEPS))
endif

ifneq ($(shell grep -q '^define KernelPackage/airoha-an7581-ppe$$' $(TOPDIR)/package/kernel/linux/modules/netdevices.mk && echo y),)
LUCI_DEPENDS+=+TARGET_airoha_an7581:kmod-airoha-an7581-ppe +TARGET_airoha_an7583&&LINUX_5_4:kmod-airoha-an7581-ppe
endif

ifneq ($(wildcard $(TOPDIR)/qca/feeds/nss-host/qca-nss-ppe-qdisc/Makefile),)
LUCI_DEPENDS+=+(TARGET_ipq53xx_generic||TARGET_ipq95xx):kmod-qca-nss-ppe-qdisc +(TARGET_ipq53xx_generic||TARGET_ipq95xx):kmod-qca-nss-ecm
endif

ifneq ($(wildcard $(TOPDIR)/package/qca/qca-nss-ppe-12/Makefile),)
LUCI_DEPENDS+=+TARGET_qualcommax_ipq53xx:kmod-qca-nss-ppe-qdisc-12
endif

ifneq ($(wildcard $(TOPDIR)/package/qca/qca-nss-ecm-12/Makefile),)
LUCI_DEPENDS+=+TARGET_qualcommax_ipq53xx:kmod-qca-nss-ecm-12
LUCI_DEPENDS+=+(TARGET_qualcommax_ipq50xx||TARGET_qualcommax_ipq60xx||TARGET_qualcommax_ipq807x):kmod-qca-nss-ecm-12
endif

define Package/luci-app-hqos/conffiles
/etc/config/hqos
endef

include $(TOPDIR)/feeds/luci/luci.mk

# call BuildPackage - OpenWrt buildroot signature
