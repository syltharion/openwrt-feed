include $(TOPDIR)/rules.mk

PKG_NAME:=frps
PKG_VERSION:=0.73.0
PKG_RELEASE:=10

STRIP:=:
RSTRIP:=:

include $(INCLUDE_DIR)/package.mk

define Package/frps
  SECTION:=net
  CATEGORY:=Network
  SUBMENU:=Web Servers/Proxies
  TITLE:=frps - fast reverse proxy server (with official UCI config & init)
  URL:=https://github.com/fatedier/frp
  USERID:=frps=394:frps=394
endef

define Package/frps/description
  frps is a fast reverse proxy server packed from official fatedier/frp static
  binary with OpenWrt official /etc/config/frps and /etc/init.d/frps.
endef

define Package/frps/conffiles
/etc/config/frps
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./files/frps $(PKG_BUILD_DIR)/frps
endef

define Build/Compile
endef

define Package/frps/install
	$(INSTALL_DIR) $(1)/usr/bin
	$(INSTALL_BIN) $(PKG_BUILD_DIR)/frps $(1)/usr/bin/frps
	$(INSTALL_DIR) $(1)/etc/frp/frps.d
	$(INSTALL_DIR) $(1)/etc/config
	$(INSTALL_CONF) ./files/frps.config $(1)/etc/config/frps
	$(INSTALL_DIR) $(1)/etc/init.d
	$(INSTALL_BIN) ./files/frps.init $(1)/etc/init.d/frps
endef

$(eval $(call BuildPackage,frps))
