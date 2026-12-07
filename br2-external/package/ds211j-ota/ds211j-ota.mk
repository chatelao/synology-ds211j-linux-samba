################################################################################
#
# ds211j-ota
#
################################################################################

DS211J_OTA_SITE = $(DS211J_OTA_PKGDIR)/src
DS211J_OTA_SITE_METHOD = local

define DS211J_OTA_BUILD_CMDS
	$(TARGET_CC) $(TARGET_CFLAGS) -std=c99 $(TARGET_LDFLAGS) \
		$(@D)/ota-totp.c -o $(@D)/ota-totp
endef

define DS211J_OTA_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/ota-totp $(TARGET_DIR)/usr/local/bin/ota-totp
endef

$(eval $(generic-package))
