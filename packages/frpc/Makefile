include $(TOPDIR)/rules.mk

PKG_NAME:=frpc
PKG_VERSION:=0.73.0
PKG_RELEASE:=10

STRIP:=:
RSTRIP:=:

include $(INCLUDE_DIR)/package.mk

define Package/frpc
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=Web Servers/Proxies
  TITLE:=frpc - fast reverse proxy client (with official UCI config & init)
  URL:=https://github.com/fatedier/frp
  USERID:=frpc=393:frpc=393
endef

define Package/frpc/description
  frpc is a fast reverse proxy client packed from official fatedier/frp static
  binary with OpenWrt official /etc/config/frpc and /etc/init.d/frpc.
endef

define Package/frpc/conffiles
/etc/config/frpc
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./files/frpc $(PKG_BUILD_DIR)/frpc
endef

define Build/Compile
endef

define Package/frpc/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/frpc $(1)/usr/bin/frpc
	$(INSTALL_DIR) $(1)/etc/frp/frpc.d
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/frpc.config $(1)/etc/config/frpc
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/frpc.init $(1)/etc/init.d/frpc
	$(INSTALL_DIR) $(1)/etc/uci-defaults
	$(INSTALL_DATA) ./files/frpc.uci-defaults $(1)/etc/uci-defaults/frpc
endef

$(eval $(call BuildPackage,frpc))
