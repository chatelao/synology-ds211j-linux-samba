################################################################################
#
# p910nd
#
################################################################################

P910ND_VERSION = 0.97
P910ND_SITE = https://downloads.sourceforge.net/project/p910nd/p910nd/$(P910ND_VERSION)
P910ND_SOURCE = p910nd-$(P910ND_VERSION).tar.bz2
P910ND_LICENSE = GPL-2.0+

define P910ND_BUILD_CMDS
	$(TARGET_CC) $(TARGET_CFLAGS) $(TARGET_LDFLAGS) -DLOCKFILE_DIR=\"/var/lock\" \
		-o $(@D)/p910nd $(@D)/p910nd.c
endef

define P910ND_INSTALL_TARGET_CMDS
	$(INSTALL) -D -m 0755 $(@D)/p910nd $(TARGET_DIR)/usr/sbin/p910nd
endef

$(eval $(generic-package))
