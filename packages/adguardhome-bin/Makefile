include $(TOPDIR)/rules.mk

PKG_NAME:=adguardhome-bin
PKG_VERSION:=1.0.1
PKG_RELEASE:=1

STRIP:=:
RSTRIP:=:

include $(INCLUDE_DIR)/package.mk

define Package/adguardhome-bin
  SECTION:=net
  CATEGORY:=Network
  TITLE:=AdGuardHome prebuilt binary (for luci-app-adguardhome-tk)
  DEPENDS:=+ca-bundle
endef

define Package/adguardhome-bin/description
  Official prebuilt AdGuardHome binary installed at /usr/bin/AdGuardHome/AdGuardHome
  without conflicting OpenWrt init scripts.
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./files/AdGuardHome $(PKG_BUILD_DIR)/AdGuardHome
endef

define Build/Compile
endef

define Package/adguardhome-bin/install
	$(INSTALL_DIR) $(1)/usr/bin/AdGuardHome
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/AdGuardHome $(1)/usr/bin/AdGuardHome/AdGuardHome
endef

$(eval $(call BuildPackage,adguardhome-bin))
