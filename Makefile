PREFIX ?= /usr
DESTDIR ?=

install:
	install -d $(DESTDIR)/etc/tsm
	install -d $(DESTDIR)$(PREFIX)/bin

	install -m 755 tsm/tsmd.lua $(DESTDIR)/etc/tsm/tsmd.lua
	install -m 755 tsm/tsm $(DESTDIR)$(PREFIX)/bin/tsm

	if [ ! -f $(DESTDIR)/etc/sm.conf ]; then \
		printf "# /etc/sm.conf - theservicemanager service table\n# Format: <name>       <binary> [args...]       <exec|daemon>       <enabled|disabled>\n" > $(DESTDIR)/etc/sm.conf; \
		chmod 644 $(DESTDIR)/etc/sm.conf; \
	fi

install-inittab:
	@if [ -f $(DESTDIR)/etc/inittab ]; then \
		cp $(DESTDIR)/etc/inittab $(DESTDIR)/etc/inittab.bak; \
	fi
	printf "id:2:initdefault:\n\nsi::sysinit:/usr/bin/tsm sysinit\n\nsu:1S:wait:/sbin/sulogin\n\nl0:0:wait:/usr/bin/tsm stop-all\nl0s:0:wait:/sbin/poweroff -f\n\nl6:6:wait:/usr/bin/tsm stop-all\nl6s:6:wait:/sbin/reboot -f\n\nc1:2345:respawn:/sbin/agetty --noclear 38400 tty1 linux\nc2:2345:respawn:/sbin/agetty 38400 tty2 linux\n" > /etc/inittab
	chmod 644 $(DESTDIR)/etc/inittab
