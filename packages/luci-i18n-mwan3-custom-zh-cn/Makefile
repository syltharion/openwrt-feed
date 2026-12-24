include $(TOPDIR)/rules.mk

PKG_NAME:=luci-i18n-mwan3-custom-zh-cn
PKG_VERSION:=3.6.12
PKG_RELEASE:=1
PKG_BUILD_DEPENDS:=luci-base/host

include $(INCLUDE_DIR)/package.mk

define Package/luci-i18n-mwan3-custom-zh-cn
  SECTION:=luci
  CATEGORY:=LuCI
  SUBMENU:=3. Applications
  TITLE:=Translation for dl12345/luci-app-mwan3 - zh_Hans
  PKGARCH:=all
endef

define Package/luci-i18n-mwan3-custom-zh-cn/description
  Complete Simplified Chinese translation (mwan3.zh-cn.lmo) for dl12345/luci-app-mwan3 on OpenWrt 25.12.
endef

define Build/Prepare
	mkdir -p $(PKG_BUILD_DIR)
	$(CP) ./files/mwan3.zh-cn.po $(PKG_BUILD_DIR)/mwan3.zh-cn.po
endef

define Build/Compile
	PO2LMO="$$(command -v $(STAGING_DIR_HOSTPKG)/bin/po2lmo || command -v $(STAGING_DIR_HOST)/bin/po2lmo)"; \
	[ -x "$$PO2LMO" ] || { echo "ERROR: po2lmo not found in staging_dir" >&2; exit 1; }; \
	"$$PO2LMO" $(PKG_BUILD_DIR)/mwan3.zh-cn.po $(PKG_BUILD_DIR)/mwan3.zh-cn.lmo
endef

define Package/luci-i18n-mwan3-custom-zh-cn/install
	$(INSTALL_DIR) $(1)/usr/lib/lua/luci/i18n
	$(INSTALL_DATA) $(PKG_BUILD_DIR)/mwan3.zh-cn.lmo $(1)/usr/lib/lua/luci/i18n/mwan3.zh-cn.lmo
endef

$(eval $(call BuildPackage,luci-i18n-mwan3-custom-zh-cn))
