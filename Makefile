# sg-session -- session glue for Stained Glass OS.
#
# Targets that matter:
#   make test     lint + a real headless session gate on this machine
#   make deb      build the .deb
#   make install  install into $(DESTDIR) (used by the deb and by sg-image)

PREFIX      ?= /usr
DESTDIR     ?=
BINDIR       = $(DESTDIR)$(PREFIX)/bin
LIBDIR       = $(DESTDIR)$(PREFIX)/lib/stained-glass
SHAREDIR     = $(DESTDIR)$(PREFIX)/share/stained-glass
UNITDIR      = $(DESTDIR)$(PREFIX)/lib/systemd/system
TMPFILESDIR  = $(DESTDIR)$(PREFIX)/lib/tmpfiles.d
UDEVDIR      = $(DESTDIR)$(PREFIX)/lib/udev/rules.d

BINS         = bin/sg-install bin/sg-print-check bin/sg-drivers domain/sg-dc-provision domain/sg-domain-join domain/sg-gpupdate bin/sg-prefix-init bin/sg-session-start bin/sg-session-check \
               bin/sg-multiuser-check bin/sg-wineserver bin/sg-services-start \
               bin/sg-install-d3d bin/sg-d3d-check bin/sg-firmware-retry bin/sg-open-windows-file \
               bin/sg-install-apps bin/sg-apps-check \
               bin/sg-update-prepare bin/sg-boot-splash bin/sg-boot-health bin/sg-kernel-entries bin/sg-grub-bios bin/sg-boot-space bin/sg-boot-layout bin/sg-file-access-check \
               bin/sg-token-check bin/sg-procagent-check bin/sg-elevate-check bin/sg-policy-check bin/sg-greeter-check bin/sg-netlock-check \
               bin/sg-firewall-check
LIBS         = lib/sg-common.sh lib/sg-zram lib/sg-wine-reload lib/sg-accessx lib/sg-defender-notify lib/sg-clamd-conf lib/sg-restart-notify lib/sg-boot-space-notify lib/sg-run-explorer lib/sg-sas-action lib/sg-lock-ui lib/sg-login-ui lib/sg-consent-ui \
               lib/sg-oobe-user lib/sg-oobe-browser lib/sg-ui-scale lib/sg-display-scale lib/sg-btrfs-layout.sh

.PHONY: all install lint test test-session test-firmware-retry test-multiuser deb clean

all:
	@echo "nothing to build; this package is scripts. try 'make test' or 'make deb'."

# Depends on d3d-probe because dpkg-buildpackage runs `dh clean` first: a
# probe built by the deb target is deleted again before install runs. The
# image has no cross-compiler, so if the .deb does not carry the probe then
# nothing in the guest can create a D3D device and the gate proves much less.
install: d3d-probe greeter token-probe procagent polkitagent rdp power portal xembedtray
	install -d $(BINDIR) $(LIBDIR) $(SHAREDIR) $(UNITDIR) $(TMPFILESDIR) $(UDEVDIR)
	install -m 0755 $(BINS) $(BINDIR)
	@# Python, so not in BINS (which lint checks as sh).
	install -m 0755 bin/sg-netctl bin/sg-sysinfo bin/sg-firmware-initrd $(BINDIR)
	@# Stained Glass Firewall (Python too): the daemon, its commands, sg-admind's tool
	install -m 0755 bin/sg-firewall $(BINDIR)
	@# Office's work-account sign-in: wine-sg's Web Account Manager runs sg-wam-msal; sg-wam-redirect is the browser's handler for its final redirect
	install -m 0755 bin/sg-wam-msal bin/sg-wam-redirect $(BINDIR)
	@# Restore points and going back (btrfs), Undo the last update (ext4), and
	@# converting an ext4 system drive (sg-snapshot): the tool, the APT hook,
	@# before the offline update, the boot and undo services, the kernel-install
	@# plugin, and the conversion's own initrd (initramfs-tools -d).
	install -m 0755 bin/sg-snapshot $(BINDIR)
	install -D -m 0644 config/apt/80stained-glass-restore-points $(DESTDIR)/etc/apt/apt.conf.d/80stained-glass-restore-points
	install -D -m 0644 systemd/packagekit-offline-update.service.d/50-sg-restore-point.conf \
	    $(UNITDIR)/packagekit-offline-update.service.d/50-sg-restore-point.conf
	install -m 0644 systemd/sg-snapshot.service systemd/sg-undo-update.service $(UNITDIR)
	install -m 0644 systemd/sg-snapshot-expire.service systemd/sg-snapshot-expire.timer $(UNITDIR)
	install -m 0644 systemd/sg-snapshot-rebalance.service systemd/sg-snapshot-rebalance.timer $(UNITDIR)
	@# A start that does not finish shows the boot menu at the next one (sg-boot-health).
	install -m 0755 bin/sg-boot-health $(BINDIR)
	install -m 0644 systemd/sg-boot-health.service systemd/sg-boot-ok.service systemd/sg-grub-bless.service systemd/sg-boot-space-retry.service $(UNITDIR)
	@# The login screen cannot start: a text screen on tty1 says what failed and saves a boot report.
	install -m 0755 bin/sg-boot-report $(BINDIR)
	install -m 0644 systemd/sg-boot-report.service $(UNITDIR)
	@# nouveau is not loaded on an NVIDIA card it cannot run (missing firmware): the framebuffer stays.
	install -m 0755 lib/sg-nouveau-guard $(LIBDIR)
	@# ...in Debian's initrds too (the modprobe.d line is copied there; the script with it)
	install -D -m 0755 initramfs/hooks/sg-nouveau-guard $(DESTDIR)$(PREFIX)/share/initramfs-tools/hooks/sg-nouveau-guard
	install -D -m 0755 kernel/94-sg-restore-points.install $(DESTDIR)$(PREFIX)/lib/kernel/install.d/94-sg-restore-points.install
	install -m 0755 convert/sg-convert-root $(LIBDIR)
	install -d $(SHAREDIR)/convert-initramfs/hooks $(SHAREDIR)/convert-initramfs/scripts/local-premount
	install -m 0644 convert/initramfs.conf convert/modules $(SHAREDIR)/convert-initramfs/
	install -m 0755 convert/hooks/sg-convert $(SHAREDIR)/convert-initramfs/hooks/
	install -m 0755 convert/scripts/local-premount/sg-convert $(SHAREDIR)/convert-initramfs/scripts/local-premount/
	@# SG PDF's Linux half: MuPDF (python3-pymupdf) and its engine.
	install -m 0755 bin/sg-pdf $(BINDIR)
	install -m 0755 bin/powershell $(BINDIR)
	install -m 0755 bin/sg-defender bin/sg-defender-scan $(BINDIR)
	install -d $(LIBDIR)/pdf
	install -m 0644 pdf/sgpdf.py pdf/sgpdf_content.py pdf/sgpdf_docx.py pdf/sgpdf_forms.py pdf/sgpdf_sign.py \
	    pdf/sgpdf_create.py $(LIBDIR)/pdf/
	@# Settings' native half: sound, Bluetooth, display, night light, idle, updates.
	install -m 0755 bin/sg-settingsctl $(BINDIR)
	@# the volume chime, made here (sounds/make-chime.py: our own, no recording)
	install -d $(DESTDIR)$(PREFIX)/share/sounds/stained-glass
	python3 sounds/make-chime.py $(DESTDIR)$(PREFIX)/share/sounds/stained-glass/volume-change.wav
	@# the device sounds, made here too (sounds/make-device-sounds.py): a USB device in or out
	python3 sounds/make-device-sounds.py $(DESTDIR)$(PREFIX)/share/sounds/stained-glass
	@# the sound scheme Windows programs' system sounds play (sounds/make-scheme-sounds.py)
	python3 sounds/make-scheme-sounds.py $(DESTDIR)$(PREFIX)/share/sounds/stained-glass/scheme
	@# Voice typing: the engine (sgspeech.py) and its command. The model ships as the
	@# package sg-speech-model-parakeet (sg-image builds it into the image); a machine
	@# without it downloads the model through sg-speechd on first use.
	install -m 0755 speech/sg-dictate $(BINDIR)
	install -d $(LIBDIR)/speech
	install -m 0644 speech/sgspeech.py $(LIBDIR)/speech/
	@# what Control Panel > Speech Recognition says the download takes: from the pin itself
	python3 speech/model-info.py > $(LIBDIR)/speech/model.info && chmod 0644 $(LIBDIR)/speech/model.info
	@# The D3D probe, when a cross-compiler is available. Optional on purpose:
	@# the package must still build on a machine without mingw, and the gate
	@# reports "not built" rather than failing.
	@if [ -f build/d3d-probe64.exe ]; then \
	    install -d $(DESTDIR)$(PREFIX)/libexec/stained-glass; \
	    install -m 0755 build/d3d-probe64.exe build/d3d-probe32.exe \
	        $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	@# The greeter, its bridge, and the fixtures the gate needs in the image.
	@if [ -f build/sg-greet-bridge ]; then \
	    install -d $(DESTDIR)$(PREFIX)/libexec/stained-glass; \
	    install -m 0755 build/sg-greet-bridge build/greetd-stub \
	        greeter/test-greeter.sh $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	@# The lock service and its helpers. sg-rdp-pamcheck is the PAM check the
	@# lock service's root monitor runs; it has no setuid bit and is only of
	@# use to root. So are sg-password-change (sg-admind's: a person changes
	@# their own password, and their keyring follows) and sg-keyring-first
	@# (pam_exec's at sign-in: the keyring made at the first one). sg-keyring
	@# is the person's own, in their session: the sign-in notice's "saved
	@# passwords" (a keyring an administrator's reset left on the old password).
	@if [ -f build/sg-lockd ]; then \
	    install -m 0755 build/sg-lockd build/sg-lockctl build/sg-rdp-pamcheck build/sg-password-change build/sg-keyring-first \
	        build/sg-keyring build/sg-lock-fallback \
	        $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	@# The session's org.freedesktop.ScreenSaver service (power/): what Linux
	@# programs and Wine's power requests ask to keep the screen on through;
	@# D-Bus starts it on the first call.
	install -d $(DESTDIR)$(PREFIX)/libexec/stained-glass $(DESTDIR)$(PREFIX)/share/dbus-1/services
	install -m 0755 build/sg-screensaverd $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	install -m 0644 power/org.freedesktop.ScreenSaver.service $(DESTDIR)$(PREFIX)/share/dbus-1/services/
	@# Remote Desktop (ADR 0010): the daemon and its certificate helper. The
	@# unit is installed disabled, as Remote Desktop is on Windows.
	@if [ -f build/sg-rdp-authd ]; then \
	    install -d $(DESTDIR)$(PREFIX)/libexec/stained-glass; \
	    install -m 0755 build/sg-rdp-authd bin/sg-rdp-cert $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	@# Screen sharing and remote control for Linux programs: the portal's
	@# backend (a fork of xdg-desktop-portal-wlr), its D-Bus and user units.
	install -D -m 0755 portal/xdg-desktop-portal-sg $(DESTDIR)$(PREFIX)/libexec/xdg-desktop-portal-sg
	install -D -m 0644 portal/data/sg.portal $(DESTDIR)$(PREFIX)/share/xdg-desktop-portal/portals/sg.portal
	install -D -m 0644 portal/data/org.freedesktop.impl.portal.desktop.sg.service \
	    $(DESTDIR)$(PREFIX)/share/dbus-1/services/org.freedesktop.impl.portal.desktop.sg.service
	install -D -m 0644 portal/data/xdg-desktop-portal-sg.service $(DESTDIR)$(PREFIX)/lib/systemd/user/xdg-desktop-portal-sg.service
	@# Setup (live boots only): the wizard, its bridge, and the root service
	@# that runs sg-install, behind a socket only the login screen and the
	@# live session may use; and the live session's setup.
	@if [ -f build/sg-setup-bridge ]; then \
	    install -d $(DESTDIR)$(PREFIX)/libexec/stained-glass; \
	    install -m 0755 build/sg-setup-bridge $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	@if [ -f build/sg-setup64.exe ]; then \
	    install -m 0755 build/sg-setup64.exe $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	@# The first-run setup (OOBE): the wizard, and the root service behind the
	@# bridge's --oobe mode, which applies what it asks for.
	@if [ -f build/sg-oobe64.exe ]; then \
	    install -m 0755 build/sg-oobe64.exe $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	install -d $(DESTDIR)$(PREFIX)/libexec/stained-glass
	install -m 0755 setup/sg-oobed $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	install -d $(DESTDIR)$(PREFIX)/libexec/stained-glass
	install -m 0755 setup/sg-installd setup/sg-live-setup $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	install -m 0755 bin/sg-eject bin/sg-netbrowse bin/sg-wsd-probe bin/sg-wsd-publish $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	@if [ -f build/sg-polimport ]; then \
	    install -d $(DESTDIR)$(PREFIX)/libexec/stained-glass; \
	    install -m 0755 build/sg-polimport $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	@# The per-user process agent (ADR 0014). sg-session-start launches it.
	install -d $(DESTDIR)$(PREFIX)/libexec/stained-glass
	install -m 0755 build/sg-procagent build/sg-brokerd build/sg-elevate build/sg-elevated-run build/sg-netmountd \
	    $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	@# Raw disks and SMART for the Windows system (wine-sg's mountmgr), for
	@# SYSTEM only: its capabilities are set by the postinst.
	install -m 0755 build/sg-diskio $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	@# sg-netcap: packet capture for SYSTEM only (Npcap's administrators-only mode, i1517)
	install -m 0755 build/sg-netcap $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	@# The session's polkit agent and the broker monitor's answer to polkitd.
	install -m 0755 build/sg-polkit-agent build/sg-polkit-respond $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	@# What sg-elevate can do, for Wine's ShellExecuteEx (wine-sg 0625: --ready).
	install -d $(DESTDIR)$(PREFIX)/share/stained-glass
	install -m 0644 config/sg-elevate.features $(DESTDIR)$(PREFIX)/share/stained-glass/sg-elevate.features
	@# Our PowerShell modules (Storage: Get-Disk, Get-Partition, Get-Volume, Get-PhysicalDisk,
	@# Get-StorageReliabilityCounter); sg-prefix-init links them into the prefix.
	install -d $(SHAREDIR)/powershell/Modules/Storage
	install -m 0644 powershell/Modules/Storage/Storage.psd1 powershell/Modules/Storage/Storage.psm1 $(SHAREDIR)/powershell/Modules/Storage/
	@if [ -f build/sg-procmem-probe.exe ]; then \
	    install -m 0755 build/sg-procmem-probe.exe $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	@# The token probe, for sg-token-check (debt D17). Optional like d3d-probe.
	@if [ -f build/sg-token-probe.exe ]; then \
	    install -d $(DESTDIR)$(PREFIX)/libexec/stained-glass; \
	    install -m 0755 build/sg-token-probe.exe build/sg-token-probe-admin.exe \
	        $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	@if [ -f build/sg-policy-probe.exe ]; then \
	    install -d $(DESTDIR)$(PREFIX)/libexec/stained-glass; \
	    install -m 0755 build/sg-policy-probe.exe $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	@# The single-sign-on probe for the domain gate (sg-image make domain-test).
	@if [ -f build/sg-sspi-probe.exe ]; then \
	    install -m 0755 build/sg-sspi-probe.exe $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	@# The Windows identity probe for the domain gate (a domain account's SID).
	@if [ -f build/sg-sid-probe.exe ]; then \
	    install -m 0755 build/sg-sid-probe.exe $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	@# Machine policy drop-in directory (Group Policy). Ships the README and a
	@# disabled example; an administrator adds .reg files here.
	install -d $(DESTDIR)/etc/stained-glass/policy.d
	install -m 0644 config/policy.d/README config/policy.d/10-example.reg.example \
	    $(DESTDIR)/etc/stained-glass/policy.d/
	install -d $(DESTDIR)/etc/pam.d
	install -m 0644 config/pam/stained-glass-lock config/pam/stained-glass-remote \
	    config/pam/stained-glass-elevate config/pam/stained-glass-password config/pam/stained-glass-keyring \
	    config/pam/stained-glass-logon \
	    $(DESTDIR)/etc/pam.d/
	@# The profile service (sg-profile-create), run at login by pam_exec;
	@# the deb's postinst registers it with pam-auth-update.
	install -d $(DESTDIR)$(PREFIX)/libexec/stained-glass $(DESTDIR)$(PREFIX)/share/pam-configs
	install -m 0755 bin/sg-profile-create bin/sg-app-defaults $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	@# One home: /home/<user> is a link to the Windows profile (sg-shared-home.service, and at sign-in).
	install -m 0755 bin/sg-shared-home $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	install -m 0644 config/pam-configs/stained-glass-profile $(DESTDIR)$(PREFIX)/share/pam-configs/
	@# The Security log's sign-in/sign-out events (sg-audit, pam_exec at session open and close).
	install -m 0755 bin/sg-audit $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	@# The Print to PDF printer (sg-print-setup.service).
	install -m 0755 bin/sg-print-setup $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	@# ...whose PDFs (in the Windows profiles' Documents) AppArmor lets cups-pdf write.
	install -D -m 0644 config/apparmor/usr.lib.cups.backend.cups-pdf $(DESTDIR)/etc/apparmor.d/local/usr.lib.cups.backend.cups-pdf
	@# A DYMO LabelWriter 5xx's queue when it is plugged in (sg-dymo-queue.service, udev).
	install -m 0755 bin/sg-dymo-queue $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	@# Windows' printers follow CUPS's (sg-printers-refresh.path).
	install -m 0755 bin/sg-printers-refresh $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	@# Remote Desktop on or off as the registry says (fDenyTSConnections, sg-remote-desktop.path).
	install -m 0755 bin/sg-remote-desktop $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	@# Linux programs print through Windows printer drivers: the queues
	@# (sg-windows-printers.path) and their CUPS backend, root's alone so
	@# CUPS runs it as root (it runs the Windows side as SYSTEM).
	install -m 0755 bin/sg-windows-printers $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	install -D -m 0700 bin/sgwindrv $(DESTDIR)$(PREFIX)/lib/cups/backend/sgwindrv
	install -m 0644 config/pam-configs/stained-glass-audit $(DESTDIR)$(PREFIX)/share/pam-configs/
	@# The keyring made at a person's first sign-in (sg-keyring-first, pam_exec in auth).
	install -m 0644 config/pam-configs/stained-glass-keyring $(DESTDIR)$(PREFIX)/share/pam-configs/
	@# Off until sg-domain-join turns it on: a domain user's local groups.
	install -m 0644 config/pam-configs/stained-glass-domain-groups $(DESTDIR)$(PREFIX)/share/pam-configs/
	install -m 0755 domain/sg-domain-groups domain/sg-domain-logon domain/sg-gpo-user domain/sg-gpo-machine $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	@if [ -f build/sg-greeter64.exe ]; then \
	    install -m 0755 build/sg-greeter64.exe build/sg-greeter32.exe build/sg-consent64.exe \
	        $(DESTDIR)$(PREFIX)/libexec/stained-glass/; \
	fi
	@# the touch keyboard's keys for a Linux program's window (XTEST)
	@if [ -f build/sg-xtype ]; then install -m 0755 build/sg-xtype $(DESTDIR)$(PREFIX)/libexec/stained-glass/; fi
	install -m 0755 $(LIBS) $(LIBDIR)
	install -m 0755 lib/sg-fetch $(LIBDIR)
	install -m 0755 lib/sg-apt-sources $(LIBDIR)
	@# the kiosk app (Settings > Accounts > Kiosk): Python, so not in LIBS
	install -m 0755 lib/sg-kiosk $(LIBDIR)
	install -m 0755 lib/sg-sni-bridge $(LIBDIR)
	@# Linux programs' old X tray icons (XEmbed) as StatusNotifierItems for sg-sni-bridge
	install -m 0755 build/sg-xembed-tray $(DESTDIR)$(PREFIX)/libexec/stained-glass/
	install -m 0755 lib/sg-notify-bridge $(LIBDIR)
	install -m 0755 lib/sg-notify-files $(LIBDIR)
	install -m 0644 lib/sg-mklnk.js $(LIBDIR)
	install -m 0644 config/sg-session.env config/greetd-config.toml $(SHAREDIR)
	@# Windows programs opened from Linux programs (Firefox's downloads): sg-open-windows-file
	install -D -m 0644 config/applications/sg-windows-file.desktop $(DESTDIR)$(PREFIX)/share/applications/sg-windows-file.desktop
	@# a downloaded AppImage: the Install an AppImage window (sg-open-windows-file --appimage)
	install -D -m 0644 config/applications/sg-appimage-install.desktop $(DESTDIR)$(PREFIX)/share/applications/sg-appimage-install.desktop
	@# a .zip from a Linux program: Compressed (zipped) Folders, through the .zip association
	install -D -m 0644 config/applications/sg-zip.desktop $(DESTDIR)$(PREFIX)/share/applications/sg-zip.desktop
	install -D -m 0644 config/applications/sg-wam-redirect.desktop $(DESTDIR)$(PREFIX)/share/applications/sg-wam-redirect.desktop
	install -D -m 0644 config/applications/sg-mimeapps.list $(DESTDIR)$(PREFIX)/share/applications/mimeapps.list
	@# The registry.pol fixture for sg-policy-check's .pol clause.
	install -m 0644 test/fixtures/machine.pol $(SHAREDIR)/machine.pol
	install -m 0644 systemd/sg-shared-home.service $(DESTDIR)$(PREFIX)/lib/systemd/system/
	@# The boot splash (splash/): our Plymouth theme, its pictures drawn here;
	@# when Plymouth quits and starts at shutdown; the recovery entries of new
	@# kernels. sg-boot-splash (postinst) makes it the machine's.
	install -d $(DESTDIR)$(PREFIX)/share/plymouth/themes/stained-glass
	install -m 0644 splash/stained-glass.plymouth splash/stained-glass.script $(DESTDIR)$(PREFIX)/share/plymouth/themes/stained-glass/
	python3 splash/make-splash.py $(DESTDIR)$(PREFIX)/share/plymouth/themes/stained-glass/diamond.png 192
	@# (and for high-resolution screens, drawn smaller from it: up to 400%)
	python3 splash/make-splash.py $(DESTDIR)$(PREFIX)/share/plymouth/themes/stained-glass/diamond-hi.png 768
	python3 splash/make-splash.py --bar $(DESTDIR)$(PREFIX)/share/plymouth/themes/stained-glass/bar-fill.png 8a2be2
	python3 splash/make-splash.py --bar $(DESTDIR)$(PREFIX)/share/plymouth/themes/stained-glass/bar-track.png 3a3a44
	for d in systemd/plymouth/*.service.d; do \
	    install -d $(DESTDIR)$(PREFIX)/lib/systemd/system/$${d#systemd/plymouth/}; \
	    install -m 0644 $$d/*.conf $(DESTDIR)$(PREFIX)/lib/systemd/system/$${d#systemd/plymouth/}/; \
	done
	install -D -m 0644 systemd/system.conf.d/60-sg-quiet-reboot.conf $(DESTDIR)$(PREFIX)/lib/systemd/system.conf.d/60-sg-quiet-reboot.conf
	install -D -m 0644 config/portal/stainedglass-portals.conf $(DESTDIR)$(PREFIX)/share/xdg-desktop-portal/stainedglass-portals.conf
	install -D -m 0644 config/portal/wlr/config $(DESTDIR)/etc/xdg/xdg-desktop-portal-wlr/config
	@# A Surface kernel's boot entry counts its tries (sg-drivers --install-platform).
	install -D -m 0644 systemd/systemd-bless-boot.service.d/50-sg-recovery.conf $(UNITDIR)/systemd-bless-boot.service.d/50-sg-recovery.conf
	install -D -m 0755 kernel/90-sg-boot-tries.install $(DESTDIR)$(PREFIX)/lib/kernel/install.d/90-sg-boot-tries.install
	@# The linux-surface archive's key: used (Signed-By) on Surface PCs only.
	install -D -m 0644 config/keyrings/linux-surface.gpg $(DESTDIR)$(PREFIX)/share/stained-glass/keyrings/linux-surface.gpg
	@# NVIDIA's Debian 13 archive key (fingerprint 0218 2E60 104F CDC2 6EAE 1B85 97A5 D4CB
	@# 8793 F200, signs developer.download.nvidia.com/compute/cuda/repos/debian13):
	@# used (Signed-By) on PCs with an NVIDIA card its open driver supports.
	install -D -m 0644 config/keyrings/nvidia-debian13.gpg $(DESTDIR)$(PREFIX)/share/stained-glass/keyrings/nvidia-debian13.gpg
	install -D -m 0755 kernel/91-sg-recovery.install $(DESTDIR)$(PREFIX)/lib/kernel/install.d/91-sg-recovery.install
	install -D -m 0755 kernel/92-sg-firmware.install $(DESTDIR)$(PREFIX)/lib/kernel/install.d/92-sg-firmware.install
	install -D -m 0755 kernel/93-sg-reboot-required.install $(DESTDIR)$(PREFIX)/lib/kernel/install.d/93-sg-reboot-required.install
	install -D -m 0755 kernel/95-sg-grub-bios.install $(DESTDIR)$(PREFIX)/lib/kernel/install.d/95-sg-grub-bios.install
	install -D -m 0755 kernel/85-sg-boot-space.install $(DESTDIR)$(PREFIX)/lib/kernel/install.d/85-sg-boot-space.install
	install -m 0644 systemd/sg-brokerd.service \
	    systemd/sg-prefix-init.service systemd/sg-wineserver.service \
	    systemd/sg-lockd.service systemd/sg-update-prepare.service systemd/sg-defender.service systemd/sg-firewall.service \
	    systemd/sg-wsd-publish.service \
	    systemd/sg-update-prepare.timer systemd/sg-update-download.service systemd/sg-update-install.service systemd/sg-installd.socket \
	    systemd/sg-installd@.service systemd/sg-rdpd.service systemd/sg-remote-desktop.path systemd/sg-remote-desktop.service \
	    systemd/sg-netmountd.socket systemd/sg-netmountd@.service \
	    systemd/sg-netd.socket systemd/sg-netd@.service \
	    systemd/sg-sysinfod.socket systemd/sg-sysinfod@.service systemd/sg-devices-apply.service \
    systemd/sg-speechd.socket systemd/sg-speechd@.service \
	    systemd/sg-gpupdate.service systemd/sg-gpupdate.timer systemd/sg-live.service systemd/sg-drivers.service systemd/sg-hwsupport.service systemd/sg-boot-layout.service \
	    systemd/sg-oobed.socket systemd/sg-oobed@.service systemd/sg-oobe-browser.service \
	    systemd/sg-automount@.service \
	    systemd/sg-print-setup.service systemd/sg-dymo-queue.service systemd/sg-printers-refresh.path systemd/sg-printers-refresh.service systemd/sg-windows-printers.path systemd/sg-windows-printers.service systemd/sg-firmware-retry.service systemd/sg-firmware-initrd.service $(UNITDIR)
	install -D -m 0644 systemd/systemd-timesyncd.service.d/50-sg-initrd-network.conf \
	    $(UNITDIR)/systemd-timesyncd.service.d/50-sg-initrd-network.conf
	install -D -m 0644 systemd/clamav-daemon.service.d/50-sg-background.conf $(UNITDIR)/clamav-daemon.service.d/50-sg-background.conf
	install -D -m 0644 systemd/clamav-daemon.service.d/60-sg-memory.conf $(UNITDIR)/clamav-daemon.service.d/60-sg-memory.conf
	install -D -m 0644 systemd/clamav-freshclam.service.d/50-sg-background.conf $(UNITDIR)/clamav-freshclam.service.d/50-sg-background.conf
	install -D -m 0644 systemd/clamav-freshclam-once.service.d/50-sg-daemon.conf $(UNITDIR)/clamav-freshclam-once.service.d/50-sg-daemon.conf
	install -D -m 0644 systemd/fluidsynth.service.d/50-sg-off.conf $(DESTDIR)$(PREFIX)/lib/systemd/user/fluidsynth.service.d/50-sg-off.conf
	install -d $(DESTDIR)$(PREFIX)/lib/systemd/system-preset
	install -m 0644 config/preset/50-stained-glass.preset $(DESTDIR)$(PREFIX)/lib/systemd/system-preset/
	install -m 0644 tmpfiles/sg-session.conf tmpfiles/sg-audit.conf $(TMPFILESDIR)
	install -d $(UNITDIR)/user-runtime-dir@.service.d
	install -m 0644 systemd/user-runtime-dir@.service.d/50-stained-glass-drives.conf \
	    $(UNITDIR)/user-runtime-dir@.service.d/
	install -m 0644 udev/70-stained-glass-devices.rules $(UDEVDIR)
	install -m 0644 udev/71-stained-glass-media.rules $(UDEVDIR)
	install -m 0644 udev/72-stained-glass-usb-writes.rules $(UDEVDIR)
	install -m 0644 udev/73-stained-glass-dymo.rules $(UDEVDIR)
	install -d $(DESTDIR)$(PREFIX)/share/polkit-1/rules.d
	install -m 0644 config/polkit/49-stained-glass-admins.rules $(DESTDIR)$(PREFIX)/share/polkit-1/rules.d/
	install -m 0644 config/polkit/50-stained-glass-network.rules $(DESTDIR)$(PREFIX)/share/polkit-1/rules.d/
	install -m 0644 config/polkit/50-stained-glass-power.rules $(DESTDIR)$(PREFIX)/share/polkit-1/rules.d/
	install -m 0644 config/polkit/50-stained-glass-updates.rules $(DESTDIR)$(PREFIX)/share/polkit-1/rules.d/
	install -m 0644 config/polkit/50-stained-glass-media.rules $(DESTDIR)$(PREFIX)/share/polkit-1/rules.d/
	install -D -m 0755 systemd/sg-zram-generator $(DESTDIR)$(PREFIX)/lib/systemd/system-generators/sg-zram-generator
	install -D -m 0644 config/sysctl/60-stained-glass-ping.conf $(DESTDIR)$(PREFIX)/lib/sysctl.d/60-stained-glass-ping.conf
	install -D -m 0644 logind/60-stained-glass-vts.conf $(DESTDIR)$(PREFIX)/lib/systemd/logind.conf.d/60-stained-glass-vts.conf
	install -D -m 0644 config/ssh/05-stained-glass.conf $(DESTDIR)/etc/ssh/sshd_config.d/05-stained-glass.conf
	install -D -m 0644 config/profile.d/00-stained-glass-xdg.sh $(DESTDIR)/etc/profile.d/00-stained-glass-xdg.sh
	install -d $(DESTDIR)/etc/udisks2
	install -m 0644 config/udisks2/mount_options.conf $(DESTDIR)/etc/udisks2/mount_options.conf

# Stained Glass Firewall in a real kernel (needs sudo -n; 77 without), and its
# mutants, each of which must fail.
test-firewall:
	@sh test/firewall-netns-test.sh
	@for m in FW_ACCEPT_ALL FW_FLUSH FW_NO_LISTEN; do \
	    if sh test/firewall-netns-test.sh --mutant $$m >/dev/null 2>&1; then echo "mutant $$m survived"; exit 1; fi; \
	    echo "mutant $$m caught"; done

# Network discovery in a real kernel (needs sudo -n; 77 without): the answers to this PC's own
# discovery questions for 3 s on Private networks, its name lookups' (LLMNR, NetBIOS) on every
# network as Windows (i1429), other PCs' lookups unanswered on Public, and its WS-Discovery
# publication (i0979).
test-discovery:
	@sh test/discovery-netns-test.sh
	@for m in FW_NO_DISCOVERY_WINDOW FW_DISCOVERY_PUBLIC WSD_PUBLISH_PUBLIC FW_NO_LLMNR_WINDOW FW_NAME_NOT_PUBLIC; do \
	    if sh test/discovery-netns-test.sh --mutant $$m >/dev/null 2>&1; then echo "mutant $$m survived"; exit 1; fi; \
	    echo "mutant $$m caught"; done

# Every script is POSIX sh. shellcheck is advisory when absent so a bare
# checkout still lints as far as it can.
# Every test that runs Wine (sets WINEPREFIX, or runs wineboot) sources
# test/scratch-home.sh first (a HOME of its
# own: a prefix links its Desktop, Documents... into HOME).
lint:
	@for f in $$(grep -lE 'WINEPREFIX|wineboot' test/*.sh); do \
	    sed -n 2p "$$f" | grep -q '^\. "$$(dirname "$$0")/scratch-home.sh"$$' || \
	    { echo "$$f: line 2 must be: . \"\$$(dirname \"\$$0\")/scratch-home.sh\""; exit 1; }; done
	@for f in $(BINS) $(LIBS) bin/sg-profile-create bin/sg-app-defaults test/app-defaults-test.sh bin/sg-shared-home bin/sg-rdp-cert setup/sg-installd setup/sg-live-setup setup/sg-oobed domain/sg-domain-groups domain/sg-domain-logon \
	    convert/sg-convert-root convert/hooks/sg-convert convert/scripts/local-premount/sg-convert kernel/85-sg-boot-space.install kernel/94-sg-restore-points.install kernel/95-sg-grub-bios.install; do sh -n $$f || exit 1; done
	@echo "syntax OK"
	@sh test/smooth-glyphs-test.sh
	@sh test/xdg-profile-test.sh
	@sh test/hive-temp-test.sh
	@! SG_MUTANT_TEMP_REPAIR_OFF=1 sh test/hive-temp-test.sh >/dev/null 2>&1
	@! SG_MUTANT_SEED_NO_SYSTEMPROFILE=1 sh test/hive-temp-test.sh >/dev/null 2>&1
	@sh test/old-install-now-test.sh
	@sh test/old-install-now-test.sh mutants
	@sh test/zram-test.sh
	@sh test/zram-test.sh mutants
	@sh test/locked-out-test.sh
	@sh test/locked-out-test.sh mutants
	@sh test/hive-private-test.sh
	@! SG_MUTANT_HIVE_OPEN=1 sh test/hive-private-test.sh >/dev/null 2>&1
	@for m in SYSTEM_HIVE_OPEN SYSTEM_TEMP_OPEN SYSTEM_PROFILE_OPEN SYSTEMPROFILE_OPEN; do ! env SG_MUTANT_$$m=1 sh test/hive-private-test.sh >/dev/null 2>&1 || { echo "hive-private-test: mutant $$m passed"; exit 1; }; done
	@sh test/shell-supervisor-test.sh
	@sh test/desktop-follow-test.sh
	@sh test/update-prepare-test.sh
	@sh test/upgrade-units-test.sh
	@! sh test/upgrade-units-test.sh --mutant >/dev/null
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' lib/sg-apt-sources
	@sh test/apt-sources-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@! sh test/apt-sources-test.sh --mutant >/dev/null 2>&1
	@! sh test/apt-sources-test.sh --mutant-problems >/dev/null 2>&1
	@! sh test/apt-sources-test.sh --mutant-keyless >/dev/null 2>&1
	@sh test/prefix-current-test.sh
	@! sh test/prefix-current-test.sh --mutant >/dev/null
	@sh test/fluidsynth-off-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@! sh test/fluidsynth-off-test.sh --mutant >/dev/null 2>&1
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' bin/sg-snapshot
	@sh test/restore-points-test.sh
	@for m in NO_PIN ANY_PACKAGE UNDO_LOCKS UNDO_ONLINE PLYMOUTH_REQUIRED ONE_POOL STORE_UNDO EXPIRE_NEVER EXPIRE_EARLY; do ! sh test/restore-points-test.sh --mutant $$m >/dev/null 2>&1 || { echo "restore-points-test: mutant $$m passed"; exit 1; }; done
	@sh test/prefix-repair-test.sh
	@! sh test/prefix-repair-test.sh --mutant >/dev/null
	@# 77: skipped (it must run as an ordinary user; CI builds as root)
	@sh test/shared-home-test.sh || [ $$? -eq 77 ]
	@sh test/cursor-env-test.sh
	@sh test/basic-display-env-test.sh >/dev/null || { sh test/basic-display-env-test.sh; exit 1; }
	@! sh test/basic-display-env-test.sh --mutant >/dev/null 2>&1 || { echo "basic-display-env-test: mutant passed"; exit 1; }
	@sh test/screensaver-test.sh >/dev/null 2>&1; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ] || { sh test/screensaver-test.sh; exit 1; }
	@! sh test/screensaver-test.sh --mutant NO_HOLD >/dev/null 2>&1 || [ $$? -eq 77 ] || { echo "screensaver-test: mutant NO_HOLD passed"; exit 1; }
	@sh test/display-scale-test.sh
	@sh test/x-admit-root-test.sh >/dev/null 2>&1; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ] || { sh test/x-admit-root-test.sh; exit 1; }
	@! sh test/x-admit-root-test.sh --mutant NO_ROOT_X >/dev/null 2>&1 || { echo "x-admit-root-test: mutant NO_ROOT_X passed"; exit 1; }
	@sh test/x-authority-test.sh >/dev/null 2>&1 || { sh test/x-authority-test.sh; exit 1; }
	@! sh test/x-authority-test.sh --mutant NO_XAUTHORITY >/dev/null 2>&1 || { echo "x-authority-test: mutant NO_XAUTHORITY passed"; exit 1; }
	@sh test/lockscale-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@sh test/lockd-env-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@sh test/systemroot-temp-test.sh
	@sh test/ssh-migrate-test.sh
	@sh test/oobe-browser-linux-test.sh
	@sh test/workarea-test.sh || [ $$? -eq 77 ]
	@sh test/programdata-test.sh || [ $$? -eq 77 ]
	@sh test/windows-protected-test.sh || [ $$? -eq 77 ]
	@sh test/shared-state-test.sh || [ $$? -eq 77 ]
	@sh test/device-rules-test.sh || [ $$? -eq 77 ]
	@sh test/dotnet-support-test.sh || [ $$? -eq 77 ]
	@sh test/mono-support-refresh-test.sh
	@sh test/backdrop-first-test.sh
	@sh test/keep-running-test.sh
	@sh test/session-check-np32-test.sh >/dev/null 2>&1 || { sh test/session-check-np32-test.sh; exit 1; }
	@! sh test/session-check-np32-test.sh --mutant ANY_NOTEPAD >/dev/null 2>&1 || { echo "session-check-np32-test: mutant ANY_NOTEPAD passed"; exit 1; }
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' lib/sg-kiosk
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' lib/sg-sni-bridge
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' lib/sg-notify-bridge
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' lib/sg-notify-files
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' test/sni-item.py
	@sh test/kiosk-test.sh
	@sh test/views-server-test.sh >/dev/null; rc=$$?; [ $$rc = 0 ] || { sh test/views-server-test.sh | grep -v '^PASS'; [ $$rc = 77 ]; }
	@! SG_MUTANT_VIEWS_ALWAYS=1 sh test/views-server-test.sh >/dev/null 2>&1 || { echo "views-server mutant (switch not asked) survived"; exit 1; }
	@SG_MUTANT_VIEWS_NO_TRIAL=1 sh test/views-server-test.sh >/dev/null 2>&1; rc=$$?; [ $$rc != 0 ] && [ $$rc != 77 ] || { echo "views-server mutant (no trial start) survived"; exit 1; }
	@sh test/views-files-test.sh >/dev/null; rc=$$?; [ $$rc = 0 ] || { sh test/views-files-test.sh | grep -v '^PASS'; [ $$rc = 77 ]; }
	@sh test/wineserver-wait-test.sh
	@sh test/powershell-cmd-test.sh
	@sh test/wine-reload-test.sh
	@sh test/defender-test.sh
	@sh test/clamd-conf-test.sh
	@! sh test/clamd-conf-test.sh --mutant >/dev/null
	@sh test/clamonacc-off-test.sh
	@! sh test/clamonacc-off-test.sh --mutant >/dev/null
	@python3 test/defender-exec-test.py >/dev/null || python3 test/defender-exec-test.py
	@for m in $$(python3 test/defender-exec-test.py --list-mutants); do ! python3 test/defender-exec-test.py --mutant $$m >/dev/null 2>&1 || { echo "defender-exec mutant $$m survived"; exit 1; }; done
	@python3 test/defender-idle-test.py >/dev/null || python3 test/defender-idle-test.py
	@for m in $$(python3 test/defender-idle-test.py --list-mutants); do ! python3 test/defender-idle-test.py --mutant $$m >/dev/null 2>&1 || { echo "defender-idle mutant $$m survived"; exit 1; }; done
	@python3 test/defender-resident-test.py >/dev/null || python3 test/defender-resident-test.py
	@for m in $$(python3 test/defender-resident-test.py --list-mutants); do ! python3 test/defender-resident-test.py --mutant $$m >/dev/null 2>&1 || { echo "defender-resident mutant $$m survived"; exit 1; }; done
	@sh test/defender-root-test.sh || [ $$? -eq 77 ]
	@for m in ROOT_OPENS SCAN_AS_ROOT; do sh test/defender-root-test.sh --mutant $$m >/dev/null 2>&1; rc=$$?; [ $$rc -ne 0 ] || { echo "defender-root mutant $$m survived"; exit 1; }; done
	@sh test/clamav-dirs-test.sh
	@sh test/freshclam-once-test.sh
	@sh test/defender-notify-test.sh
	@sh test/restart-notify-test.sh
	@sh test/boot-space-notify-test.sh
	@sh test/polimport-test.sh
	@sh test/detattoo-test.sh
	@sh test/netlock-deps-test.sh
	@! sh test/netlock-deps-test.sh --mutant >/dev/null
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' bin/sg-netctl
	@python3 test/netctl-test.py
	@# (netctl-test is about ordinary accounts and skips as root -- CI's container -- so its mutant is only run as a user)
	@[ "$$(id -u)" = 0 ] || ! SG_MUTANT_NETCTL_LIVE_ANYONE=1 python3 test/netctl-test.py >/dev/null 2>&1 || { echo "netctl-test: mutant NETCTL_LIVE_ANYONE survived"; exit 1; }
	@[ "$$(id -u)" = 0 ] || ! SG_MUTANT_NETCTL_SYSCTL_NOOP=1 python3 test/netctl-test.py >/dev/null 2>&1 || { echo "netctl-test: mutant NETCTL_SYSCTL_NOOP survived"; exit 1; }
	@[ "$$(id -u)" = 0 ] || ! SG_MUTANT_NETCTL_TCP_ANY=1 python3 test/netctl-test.py >/dev/null 2>&1 || { echo "netctl-test: mutant NETCTL_TCP_ANY survived"; exit 1; }
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' bin/sg-firewall
	@python3 -c 'import ast, sys; [ast.parse(open(f).read()) for f in sys.argv[1:]]' bin/sg-wsd-probe bin/sg-wsd-publish
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' bin/sg-remote-desktop
	@sh test/remote-desktop-test.sh
	@! sh test/remote-desktop-test.sh --mutant RD_NO_POLICY >/dev/null 2>&1
	@! sh test/remote-desktop-test.sh --mutant RD_PUSH_FOREVER >/dev/null 2>&1
	@! sh test/remote-desktop-test.sh --mutant RD_NO_FIREWALL >/dev/null 2>&1
	@! sh test/remote-desktop-test.sh --mutant RD_CCS_ONLY >/dev/null 2>&1
	@! sh test/remote-desktop-test.sh --mutant RD_NO_SETTLE >/dev/null 2>&1
	@python3 test/firewall-test.py >/dev/null || python3 test/firewall-test.py
	@for m in $$(python3 test/firewall-test.py --list-mutants); do ! python3 test/firewall-test.py --mutant $$m >/dev/null 2>&1 || { echo "firewall mutant $$m survived"; exit 1; }; done
	@python3 -c 'import ast, sys; [ast.parse(open(f).read()) for f in sys.argv[1:]]' bin/sg-wam-msal bin/sg-wam-redirect
	@python3 test/wam-msal-test.py || [ $$? -eq 77 ]
	@sh test/print-setup-test.sh
	@! sh test/print-setup-test.sh --mutant >/dev/null
	@sh test/print-apparmor-test.sh || [ $$? -eq 77 ]
	@! sh test/print-apparmor-test.sh --mutant >/dev/null
	@sh test/dymo-queue-test.sh
	@! sh test/dymo-queue-test.sh --mutant >/dev/null
	@sh test/printers-refresh-test.sh
	@! sh test/printers-refresh-test.sh --mutant >/dev/null
	@! sh test/printers-refresh-test.sh --mutant-winsta >/dev/null
	@! sh test/printers-refresh-test.sh --mutant-session >/dev/null
	@! sh test/printers-refresh-test.sh --mutant-drivers >/dev/null
	@sh -n bin/sg-windows-printers && sh -n bin/sgwindrv
	@sh test/windows-printers-test.sh || [ $$? -eq 77 ]
	@! sh test/windows-printers-test.sh --mutant >/dev/null
	@! sh test/windows-printers-test.sh --mutant-decode >/dev/null
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' bin/sg-sysinfo
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' bin/sg-defender
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' bin/sg-defender-scan
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' bin/sg-firmware-initrd
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' bin/sg-boot-report
	@sh test/boot-report-medium-test.sh >/dev/null || { sh test/boot-report-medium-test.sh; exit 1; }
	@! sh test/boot-report-medium-test.sh --mutant >/dev/null 2>&1 || { echo "boot-report-medium-test: mutant passed"; exit 1; }
	@sh -n lib/sg-nouveau-guard && sh -n initramfs/hooks/sg-nouveau-guard
	@sh test/nouveau-initrd-test.sh >/dev/null || { rc=$$?; [ $$rc -eq 77 ] || { sh test/nouveau-initrd-test.sh; exit 1; }; }
	@! sh test/nouveau-initrd-test.sh --mutant >/dev/null 2>&1 || ! command -v cpio >/dev/null || { echo "nouveau-initrd-test: mutant passed"; exit 1; }
	@sh test/nouveau-guard-test.sh >/dev/null || { sh test/nouveau-guard-test.sh; exit 1; }
	@! sh test/nouveau-guard-test.sh --mutant >/dev/null 2>&1 || { echo "nouveau-guard-test: mutant passed"; exit 1; }
	@python3 test/sysinfo-test.py
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' bin/sg-audit
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' speech/sg-dictate
	@python3 test/dictate-test.py
	@python3 test/speech-model-test.py >/dev/null 2>&1 || python3 test/speech-model-test.py
	@for m in $$(python3 test/speech-model-test.py --list-mutants); do ! python3 test/speech-model-test.py --mutant $$m >/dev/null 2>&1 || { echo "speech-model mutant $$m survived"; exit 1; }; done
	@python3 test/settingsctl-test.py
	@sh test/lockctl-securerect-test.sh >/dev/null || { rc=$$?; [ $$rc -eq 77 ] || { sh test/lockctl-securerect-test.sh; exit 1; }; }
	@sh test/app-defaults-test.sh >/dev/null || sh test/app-defaults-test.sh
	@! SG_MUTANT_APPDEFAULTS_WHILE_RUNNING=1 sh test/app-defaults-test.sh >/dev/null
	@python3 test/media-keys-test.py || [ $$? -eq 77 ]   # 77: skipped (no dbus-daemon, busctl or cc)
	@! SG_MUTANT_MEDIA_FIRST=1 python3 test/media-keys-test.py >/dev/null
	@sh test/vdagent-test.sh
	@sh test/windows-file-test.sh
	@sh test/greeter-selectall-test.sh || [ $$? -eq 77 ]   # 77: skipped (no X, Wine or the PE build)
	@sh test/greeter-ease-test.sh || [ $$? -eq 77 ]   # 77: skipped (no X, Wine, the PE builds or sg-shell's)
	@mkdir -p build; [ build/sg-xtype -nt greeter/sg-xtype.c ] || $(CC) $(CFLAGS_BRIDGE) -o build/sg-xtype greeter/sg-xtype.c -lX11 -lXtst
	@sh test/xtype-test.sh || [ $$? -eq 77 ]
	@$(CC) $(CFLAGS_BRIDGE) -DSG_MUTANT_XTYPE_REVERT_AT_ONCE -o build/sg-xtype-mut greeter/sg-xtype.c -lX11 -lXtst && \
	 SG_XTYPE=build/sg-xtype-mut sh test/xtype-test.sh >/dev/null 2>&1; rc=$$?; rm -f build/sg-xtype-mut; \
	 [ $$rc -ne 0 ] || { echo "xtype-test: the mutant XTYPE_REVERT_AT_ONCE passed"; exit 1; }
	@sh test/greeter-lastuser-test.sh || [ $$? -eq 77 ]
	@sh test/greeter-remote-test.sh || [ $$? -eq 77 ]
	@$(CC) $(CFLAGS_BRIDGE) -DSG_MUTANT_CONSOLE_SECOND_SESSION -o build/sg-greet-bridge-mut greeter/sg-greet-bridge.c 2>/dev/null && \
	 SG_BRIDGE=build/sg-greet-bridge-mut sh test/greeter-remote-test.sh >/dev/null 2>&1; rc=$$?; rm -f build/sg-greet-bridge-mut; \
	 [ $$rc -ne 0 ] || { echo "greeter-remote-test: the mutant CONSOLE_SECOND_SESSION passed"; exit 1; }
	@sh test/one-session-test.sh || [ $$? -eq 77 ]
	@sh test/display-set-test.sh || [ $$? -eq 77 ]   # its three mutants run in it
	@! SG_MUTANT_TWO_SESSIONS=1 sh test/one-session-test.sh >/dev/null 2>&1 || { echo "one-session-test: the mutant TWO_SESSIONS passed"; exit 1; }
	@sh test/live-autologin-test.sh || [ $$? -eq 77 ]
	@! SG_BRIDGE_CFLAGS=-DSG_MUTANT_AUTOLOGIN_NO_ANSWER sh test/live-autologin-test.sh >/dev/null
	@sh test/greeter-lastuser-ui-test.sh || [ $$? -eq 77 ]
	@sh test/greeter-checking-test.sh || [ $$? -eq 77 ]
	@sh test/greeter-localusers-test.sh || [ $$? -eq 77 ]
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' bin/sg-pdf
	@for f in pdf/sgpdf.py pdf/sgpdf_content.py pdf/sgpdf_docx.py pdf/sgpdf_forms.py pdf/sgpdf_sign.py pdf/sgpdf_create.py; do \
	    python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' $$f || exit 1; done
	@/usr/bin/python3 test/pdf-test.py; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@/usr/bin/python3 test/pdf-edit-test.py; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@/usr/bin/python3 test/pdf-pro-test.py; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@/usr/bin/python3 test/pdf-inkcrypt-test.py; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@/usr/bin/python3 test/pdf-sigpad-test.py; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@! SG_MUTANT_SIGPAD=1 /usr/bin/python3 test/pdf-sigpad-test.py >/dev/null 2>&1
	@python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' lib/sg-fetch
	@python3 test/fetch-test.py; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@sh test/drivers-test.sh
	@! sh test/drivers-test.sh --mutant >/dev/null 2>&1
	@sh test/procagent-stop-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@! sh test/procagent-stop-test.sh --mutant >/dev/null 2>&1
	@sh test/procagent-supervise-test.sh
	@! sh test/procagent-supervise-test.sh --mutant >/dev/null 2>&1
	@# sg-diskio: SYSTEM only, read-only, a fixed list (raw disks and SMART, i1439)
	@sh test/diskio-test.sh >/dev/null || { sh test/diskio-test.sh | grep FAIL; exit 1; }
	@sh test/psmodules-test.sh >/dev/null || { sh test/psmodules-test.sh | grep FAIL; exit 1; }
	@! sh test/psmodules-test.sh --mutant >/dev/null 2>&1
	@! sh test/diskio-test.sh --mutant >/dev/null 2>&1
	@# sg-netcap: packet capture for SYSTEM only (i1517)
	@sh test/netcap-test.sh >/dev/null || { sh test/netcap-test.sh | grep FAIL; exit 1; }
	@! sh test/netcap-test.sh --mutant >/dev/null 2>&1
	@sh test/grub-bios-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@for m in NO_FALLBACK NO_COUNT; do ! sh test/grub-bios-test.sh --mutant $$m >/dev/null 2>&1 || { echo "grub-bios-test: mutant $$m passed"; exit 1; }; done
	@sh test/boot-space-test.sh
	@for m in NO_PRUNE NO_CHECK NO_BOOTED; do ! SG_BS_MUTANT=$$m sh test/boot-space-test.sh >/dev/null 2>&1 || { echo "boot-space-test: mutant $$m passed"; exit 1; }; done
	@sh test/netbrowse-test.sh
	@! sh test/netbrowse-test.sh --mutant >/dev/null 2>&1
	@! sh test/netbrowse-test.sh --mutant-refused >/dev/null 2>&1
	@sh test/boot-health-test.sh
	@for m in NO_BEGIN NO_OK UPDATE_ARMS UNIT_ORDER NO_WINDOW; do ! sh test/boot-health-test.sh --mutant $$m >/dev/null 2>&1 || { echo "boot-health-test: mutant $$m passed"; exit 1; }; done
	@sh test/kernel-entries-test.sh
	@sh test/boot-layout-test.sh
	@for m in verify live bootroot marker; do ! sh test/boot-layout-test.sh --mutant $$m >/dev/null 2>&1 || { echo "boot-layout-test: mutant $$m passed"; exit 1; }; done
	@for m in layout tries configured newer platformoff rootless; do ! sh test/kernel-entries-test.sh --mutant $$m >/dev/null 2>&1 || { echo "kernel-entries-test: mutant $$m passed"; exit 1; }; done
	@sh test/surface-test.sh
	@for m in dmi pin key tries twin; do ! sh test/surface-test.sh --mutant $$m >/dev/null 2>&1 || { echo "surface-test: mutant $$m passed"; exit 1; }; done
	@sh test/nvidia-driver-test.sh
	@for m in pin key boot; do ! sh test/nvidia-driver-test.sh --mutant $$m >/dev/null 2>&1 || { echo "nvidia-driver-test: mutant $$m passed"; exit 1; }; done
	@sh test/oobe-fallback-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@sh test/oobe-user-test.sh
	@sh test/media-test.sh
	@sh test/polkit-admins-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@! SG_MUTANT=LATE sh test/polkit-admins-test.sh >/dev/null 2>&1 || ! command -v node >/dev/null || { echo "polkit-admins-test: mutant LATE passed"; exit 1; }
	@sh test/programdata-repair-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]
	@! SG_MUTANT=NOGROUP sh test/programdata-repair-test.sh >/dev/null 2>&1 || { echo "programdata-repair-test: mutant NOGROUP passed"; exit 1; }
	@sh test/programfiles-repair-test.sh
	@! SG_MUTANT=NOX86 sh test/programfiles-repair-test.sh >/dev/null 2>&1 || { echo "programfiles-repair-test: mutant NOX86 passed"; exit 1; }
	@# no user-visible "Windows" as our name (Microsoft's trademark); tools/trademark-allow.txt for exceptions
	@python3 tools/trademark-check.py --allow tools/trademark-allow.txt greeter setup bin lib pdf speech domain rdp broker admin procagent config systemd
	@if command -v shellcheck >/dev/null 2>&1; then \
		shellcheck -s sh -e SC1091 $(BINS) $(LIBS) convert/sg-convert-root convert/hooks/sg-convert convert/scripts/local-premount/sg-convert kernel/85-sg-boot-space.install kernel/94-sg-restore-points.install kernel/95-sg-grub-bios.install test/grub-bios-test.sh test/boot-space-test.sh test/restore-points-test.sh test/boot-health-test.sh test/snapshot-test.sh bin/sg-profile-create bin/sg-app-defaults bin/sg-shared-home bin/sg-eject bin/sg-netbrowse test/netbrowse-test.sh test/discovery-netns-test.sh bin/sg-rdp-cert setup/sg-installd setup/sg-live-setup setup/sg-oobed domain/sg-domain-groups domain/sg-domain-logon test/setup-e2e.sh test/oobe-e2e.sh test/oobe-early-input-test.sh test/oobe-fallback-test.sh test/oobe-user-test.sh test/media-test.sh test/polkit-admins-test.sh test/programdata-repair-test.sh test/programfiles-repair-test.sh test/netmount-guest-test.sh test/netmount-logon-test.sh test/netmount-listing-test.sh test/netmount-signout-test.sh test/netmount-unreachable-test.sh test/netmount-noshare-test.sh test/netmount-savedcred-test.sh test/signout-procs-gate.sh \
		    test/rdp-stream-e2e.sh test/rdp-shadow-e2e.sh test/rdp-console-test.sh test/one-session-test.sh test/display-set-test.sh test/greeter-remote-test.sh test/scratch-home.sh || exit 1; \
		echo "shellcheck OK"; \
	else \
		echo "shellcheck not installed; skipping (advisory)"; \
	fi

test: lint test-linuxappenv test-deskcomp-start test-firmware-retry test-session test-notify-helper test-polkit-keeper test-codesign-roots-hook test-calendar-keeper test-helper-count test-helper-slowstart test-wineserver-start test-consent-describe test-greeter-clock test-greeter-fit test-greeter-sleep test-elevate-image test-elevate-prefix test-elevate-doc

# The session's polkit agent and the broker's polkit path, on a private bus
# with a stand-in polkitd: pkexec's request through the consent (mutants: the
# broker or the monitor checks skipped).
.PHONY: test-polkit
test-polkit: procagent polkitagent
	@sh test/polkit-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || [ $$rc -ne 0 ] && exit $$rc; \
	if SG_MUTANT=NO_EXEC_PATH sh test/polkit-test.sh >/dev/null 2>&1; then echo "polkit-test: mutant NO_EXEC_PATH survived"; exit 1; fi

# The session starts the desktop's compositor (sg_start_deskcomp), and the
# test fails without the launch (its --mutant).
# Linux programs' tray icons: sg-sni-bridge (the session's StatusNotifierWatcher and host) with
# sg-shell's sg-sni64.exe (SG_SNI_EXE; SG_SNI_MUT its SNI_NO_MENU mutant) in a scratch prefix.
test-sni:
	@sh test/sni-test.sh

# Linux programs' notifications: sg-notify-bridge (org.freedesktop.Notifications) with a stand-in
# toast host on a private bus that starts nothing by itself, in a network namespace of its own
# when SG_NETNS names a runner (/var/tmp/sgwork/netns-run.sh); its two mutants must fail it.
# Linux programs' old X tray icons (XEmbed): sg-xembed-tray owns the freedesktop system tray and
# hands each icon to sg-sni-bridge as a StatusNotifierItem, clicks back to the program's icon;
# under Xvfb on a private bus (SG_NETNS: its own network namespace). Its two mutants must fail it.
.PHONY: test-xembed-tray
test-xembed-tray: xembedtray
	@$(SG_NETNS) sh test/xembed-tray-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || [ $$rc -ne 0 ] && exit $$rc; \
	for m in NO_DOCK NO_CLICK; do \
	    $(CC) $(CFLAGS_BRIDGE) -DSG_MUTANT_XEMBED_$$m -o build/sg-xembed-tray-mut tray/sg-xembed-tray.c $(XEMBED_LIBS) || exit 1; \
	    if SG_XEMBED_EXE=build/sg-xembed-tray-mut $(SG_NETNS) sh test/xembed-tray-test.sh >/dev/null 2>&1; then \
	        echo "xembed-tray-test: mutant $$m survived"; rm -f build/sg-xembed-tray-mut; exit 1; fi; done; \
	rm -f build/sg-xembed-tray-mut

.PHONY: test-notify-bridge
test-notify-bridge:
	@$(SG_NETNS) sh test/notify-bridge-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || [ $$rc -ne 0 ] && exit $$rc; \
	for m in SG_MUTANT_NOTIFY_NO_APPID SG_MUTANT_NOTIFY_NO_ACTIONS SG_MUTANT_NOTIFY_NO_LAUNCHER; do \
	    if env $$m=1 $(SG_NETNS) sh test/notify-bridge-test.sh >/dev/null 2>&1; then echo "notify-bridge-test: mutant $$m survived"; exit 1; fi; done

test-deskcomp-start:
	@sh test/deskcomp-start-test.sh
	@! sh test/deskcomp-start-test.sh --mutant >/dev/null

# The sound firmware the initrd could not load, and the clock timesyncd could
# not set (fake sysfs; the test fails without the rebind, its --mutant).
test-firmware-retry:
	@sh test/firmware-retry-test.sh
	@! sh test/firmware-retry-test.sh --mutant >/dev/null
	@sh test/firmware-initrd-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc
	@! sh test/firmware-initrd-test.sh --mutant >/dev/null

# Linux programs go through Xwayland (sg_linux_app_env): native Wayland ones
# were shown full screen over the taskbar. Stand-in systemctl/D-Bus.
test-linuxappenv:
	@sh test/linux-app-env-test.sh

# Voice typing with the real model: espeak-ng speech through --transcribe-file
# and the microphone path. Skips (77) without the model or espeak-ng; set
# SG_SPEECH_MODEL to a downloaded model directory.
test-dictate:
	@sh test/dictate-e2e.sh

# The real gate: start a headless compositor on this machine, run the session
# inside it, and let sg-session-check decide. Exits non-zero on failure.
test-session:
	@test/run-session-test.sh

# The kiosk app in a real headless session (a stand-in Linux app started and
# restarted, the taskbar hidden); --mutant must fail.
.PHONY: test-kiosk-e2e
test-kiosk-e2e:
	@sh test/kiosk-e2e.sh
	@! sh test/kiosk-e2e.sh --mutant >/dev/null

# the notification centre's icon among the shell's helpers
test-notify-helper:
	@sh test/notify-helper-test.sh

# The session's polkit agent is kept running with the shell's helpers
# (mutant: the keeper without it).
# Boot syncs the code signing roots into the machine store (sg-roots), when installed.
.PHONY: test-codesign-roots-hook
test-codesign-roots-hook:
	@sh test/codesign-roots-hook-test.sh

# The taskbar clock's calendar is kept running, hidden (sg-calendar).
.PHONY: test-calendar-keeper
test-calendar-keeper:
	@sh test/calendar-keeper-test.sh
	@! sh test/calendar-keeper-test.sh --mutant NOKEEP >/dev/null && echo "PASS  mutant NOKEEP caught"

# The shell's helpers come back however often the desktop restarts.
.PHONY: test-helper-count
test-helper-count:
	@sh test/helper-count-test.sh
	@! SG_MUTANT_HELPER_COUNT_KEPT=1 sh test/helper-count-test.sh >/dev/null && echo "PASS  mutant SG_MUTANT_HELPER_COUNT_KEPT caught"

# Each helper starts once however slow the sign-in is.
.PHONY: test-helper-slowstart
test-helper-slowstart:
	@sh test/helper-slowstart-test.sh
	@! SG_MUTANT_HELPER_NAME_ONLY=1 sh test/helper-slowstart-test.sh >/dev/null && echo "PASS  mutant SG_MUTANT_HELPER_NAME_ONLY caught"

# The machine's wineserver starts only once a left-over server is gone.
.PHONY: test-wineserver-start
test-wineserver-start:
	@sh test/wineserver-start-test.sh
	@! sh test/wineserver-start-test.sh --mutant NOWAIT >/dev/null && echo "PASS  mutant NOWAIT caught"
	@sh test/wineserver-race-test.sh
	@! sh test/wineserver-race-test.sh --mutant NOWAIT >/dev/null && echo "PASS  mutant NOWAIT (race) caught"

.PHONY: test-polkit-keeper
test-polkit-keeper:
	@sh test/polkit-keeper-test.sh
	@! sh test/polkit-keeper-test.sh --mutant NOKEEP >/dev/null || { echo "polkit-keeper-test: mutant NOKEEP passed"; exit 1; }

# The S2 gate. Expected to fail until S2 lands -- see bin/sg-multiuser-check.
# Deliberately not part of 'make test': a known-red gate wired into CI would
# mask real regressions. Run it on purpose, as root.
test-multiuser:
	@SG_LIB=$(CURDIR)/lib sudo -E env PATH="$$PATH" $(CURDIR)/bin/sg-multiuser-check

deb:
	dpkg-buildpackage -us -uc -b

clean:
	rm -rf debian/sg-session debian/.debhelper debian/files debian/*.substvars debian/debhelper-build-stamp
	rm -rf test/tmp
	rm -f build/d3d-probe32.exe build/d3d-probe64.exe
	rm -f build/sg-greeter32.exe build/sg-greeter64.exe build/sg-consent64.exe build/sg-greet-bridge build/greetd-stub build/sg-xtype
	rm -f build/sg-setup64.exe build/sg-setup-bridge build/sg-setup.ico build/sg-setup-res.o build/sg-oobe64.exe
	$(MAKE) -C portal clean

# --- the D3D probe ---------------------------------------------------------
#
# A real device-creation test, built as a Windows PE for both architectures.
# Checking that the DXVK and VKD3D-Proton DLLs are present proves very little:
# Wine falls back to its own builtins silently, and the installation looks
# identical either way. Creating a device says which implementation answered.
MINGW64 := x86_64-w64-mingw32-gcc
MINGW32 := i686-w64-mingw32-gcc
D3D_LIBS := -ld3d11 -ld3d12 -ldxgi -luuid

.PHONY: d3d-probe
d3d-probe:
	@# One shell for the whole recipe: each recipe line runs in its own shell,
	@# so an `exit 0` on its own line would skip nothing.
	@if ! command -v $(MINGW64) >/dev/null 2>&1; then \
	    echo "SKIP: $(MINGW64) not installed"; \
	else \
	    mkdir -p build && \
	    $(MINGW64) -O2 -o build/d3d-probe64.exe test/d3d-probe.c $(D3D_LIBS) && \
	    $(MINGW32) -O2 -o build/d3d-probe32.exe test/d3d-probe.c $(D3D_LIBS) && \
	    echo "built: build/d3d-probe64.exe build/d3d-probe32.exe"; \
	fi

# The token probe (debt D17): plain, and with a requireAdministrator manifest.
.PHONY: token-probe
token-probe:
	@if ! command -v $(MINGW64) >/dev/null 2>&1; then \
	    echo "SKIP: $(MINGW64) not installed"; \
	else \
	    mkdir -p build && \
	    $(MINGW64) -O2 -o build/sg-token-probe.exe test/sg-token-probe.c -ladvapi32 && \
	    x86_64-w64-mingw32-windres test/sg-token-probe-admin.rc -O coff -o build/sg-token-probe-admin.res && \
	    $(MINGW64) -O2 -o build/sg-token-probe-admin.exe test/sg-token-probe.c \
	        build/sg-token-probe-admin.res -ladvapi32 && \
	    $(MINGW64) -O2 -o build/sg-policy-probe.exe test/sg-policy-probe.c -lshell32 && \
	    $(MINGW64) -O2 -municode -o build/sg-sspi-probe.exe test/sg-sspi-probe.c -lsecur32 && \
	    $(MINGW64) -O2 -o build/sg-sid-probe.exe test/sg-sid-probe.c -ladvapi32 -lsecur32 && \
	    echo "built: build/sg-token-probe.exe build/sg-token-probe-admin.exe build/sg-policy-probe.exe"; \
	fi

# --- the greeter -----------------------------------------------------------
#
# sg-greeter is a Windows program on purpose: remote-support tools can only see
# a Windows login screen (ADR 0008). It decides nothing -- sg-greet-bridge
# hands what it collects to greetd, and PAM remains the only authority.
#
# greetd-stub and test-greeter.sh are test fixtures. They speak the protocol so
# the gate can exercise the real wire format, and they are installed beside the
# bridge because the gate runs in the image, where there is no source tree.
CFLAGS_BRIDGE := -O2 -Wall -Wextra

.PHONY: power
power:
	@mkdir -p build
	$(CC) $(CFLAGS_BRIDGE) $$(pkg-config --cflags dbus-1) -o build/sg-screensaverd power/sg-screensaverd.c $$(pkg-config --libs dbus-1)

.PHONY: greeter
greeter:
	@command -v $(MINGW64) >/dev/null 2>&1 || { echo "SKIP: $(MINGW64) not installed"; exit 0; }
	@mkdir -p build
	$(MINGW64) -O2 -mwindows -o build/sg-greeter64.exe greeter/sg-greeter.c -lole32 -luuid -lgdi32 -luser32
	$(MINGW32) -O2 -mwindows -o build/sg-greeter32.exe greeter/sg-greeter.c -lole32 -luuid -lgdi32 -luser32
	$(MINGW64) -O2 -mwindows -Wall -o build/sg-consent64.exe greeter/sg-consent.c -lgdi32 -luser32 -lwintrust -lcrypt32 -lversion -lshlwapi -lshell32
	python3 setup/make-icon.py build/sg-setup.ico
	$(MINGW64:gcc=windres) -o build/sg-setup-res.o setup/sg-setup.rc
	$(MINGW64) -O2 -mwindows -Wall -Wextra -o build/sg-setup64.exe setup/sg-setup.c build/sg-setup-res.o -lcomctl32 -lgdi32 -luser32
	$(MINGW64) -O2 -mwindows -Wall -Wextra -o build/sg-oobe64.exe setup/sg-oobe.c -lgdi32 -luser32 -luxtheme
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-setup-bridge setup/sg-setup-bridge.c
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-greet-bridge greeter/sg-greet-bridge.c
	$(CC) $(CFLAGS_BRIDGE) -o build/greetd-stub greeter/greetd-stub.c
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-lockd greeter/sg-lockd.c
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-lock-fallback greeter/sg-lock-fallback.c -lX11
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-polimport greeter/sg-polimport.c
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-lockctl greeter/sg-lockctl.c
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-xtype greeter/sg-xtype.c -lX11 -lXtst
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-rdp-pamcheck greeter/sg-rdp-pamcheck.c -lpam
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-password-change greeter/sg-password-change.c -lpam
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-keyring-first greeter/sg-keyring-first.c
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-keyring greeter/sg-keyring.c $$(pkg-config --cflags --libs gio-2.0) -lpam
	@# The gate looks for its fixtures beside the bridge, because in the image
	@# that is the only place they exist.
	@install -m 0755 greeter/test-greeter.sh build/
	@echo "built: the greeter, its bridge and the protocol stub"

# --- the session's polkit agent: pkexec and the rest through the broker's ---
# consent (sg-polkit-agent as the user; sg-polkit-respond for the broker's
# root monitor). GIO only.
# --- Linux programs' old X tray icons (XEmbed -> StatusNotifierItem) ---------
XEMBED_LIBS = $$(pkg-config --cflags --libs gio-2.0) -lX11 -lXcomposite -lXtst
.PHONY: xembedtray
xembedtray:
	@mkdir -p build
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-xembed-tray tray/sg-xembed-tray.c $(XEMBED_LIBS)

.PHONY: polkitagent
polkitagent:
	@mkdir -p build
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-polkit-agent broker/sg-polkit-agent.c $$(pkg-config --cflags --libs gio-2.0)
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-polkit-respond broker/sg-polkit-respond.c $$(pkg-config --cflags --libs gio-2.0)

# --- the per-user process agent (ADR 0014, debt D16/D19) -------------------
# Native: it delegates ptrace/signal/affinity for the wineserver on the user's
# own processes. Always buildable (no cross-compiler needed).
.PHONY: procagent
procagent:
	@mkdir -p build
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-procagent procagent/sg-procagent.c
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-brokerd broker/sg-brokerd.c
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-elevate broker/sg-elevate.c
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-elevated-run broker/sg-elevated-run.c
	$(CC) $(CFLAGS_BRIDGE) -Wno-format-truncation -o build/sg-netmountd domain/sg-netmountd.c -lresolv
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-diskio disk/sg-diskio.c
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-netcap capture/sg-netcap.c
	@# The cross-process probe for sg-procagent-check (Windows PE, optional).
	@if command -v $(MINGW64) >/dev/null 2>&1; then \
	    $(MINGW64) -O2 -o build/sg-procmem-probe.exe test/sg-procmem-probe.c && \
	    echo "built: build/sg-procagent build/sg-procmem-probe.exe"; \
	else echo "built: build/sg-procagent (SKIP probe: no mingw)"; fi

# High-resolution screens: Setup, the first-run setup and GTK programs at
# 2736x1824 (Xvfb, a real Wine; SG_WINE_DIR for another one).
.PHONY: test-hidpi
test-hidpi: greeter
	@sh test/hidpi-ui-e2e.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

.PHONY: test-greeter
test-greeter: greeter
	@# 77 is "skipped", not "failed" -- the gate says so when a cross-compiler
	@# or a fixture is missing, and that must not fail a build on a machine
	@# that simply cannot build a PE.
	@SG_LIB=$(CURDIR)/lib SG_LIBEXEC=$(CURDIR)/build $(CURDIR)/bin/sg-greeter-check; \
	    rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

# --- credential-UI security gate (CI only, never installed) ----------------
#
# sg-keylog-adversary is a keylogger. It exists to be defeated by the isolation
# ADR 0009 requires, and it is a TEST FIXTURE: built under build/, run from
# there by the gate, and NEVER installed into the image. Shipping a keylogger
# in a product would be indefensible; `install` deliberately omits it.
.PHONY: security test-security
security:
	@command -v $(MINGW64) >/dev/null 2>&1 || { echo "SKIP: $(MINGW64) not installed"; exit 0; }
	@mkdir -p build
	$(MINGW64) -O2 -mwindows -o build/sg-keylog-adversary.exe greeter/sg-keylog-adversary.c -luser32 -lgdi32
	@echo "built the adversarial keylogger fixture (CI only)"

test-security: security
	@SG_LIB=$(CURDIR)/lib SG_LIBEXEC=$(CURDIR)/build \
	 SG_PREFIX=$(CURDIR)/test/tmp/state/prefix $(CURDIR)/bin/sg-lock-security-check; \
	    rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

# --- screen sharing and remote control (xdg-desktop-portal-sg) --------------
.PHONY: portal test-portal
portal:
	$(MAKE) -C portal

test-portal: portal procagent vkbd
	@sh test/portal-rd-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

# --- remote login over RDP (ADR 0010, pattern B) ---------------------------
#
# Built when FreeRDP's server library is present. Installed with its unit
# disabled: Remote Desktop is off until an administrator turns it on.
.PHONY: rdp test-rdp test-rdp-stream test-rdp-shadow
rdp:
	@pkg-config --exists freerdp-server3 winpr3 || { echo "SKIP: freerdp3-dev not installed"; exit 0; }
	@mkdir -p build
	@pkg-config --exists wayland-client xkbcommon || { echo "SKIP: wayland-client/xkbcommon dev files missing"; exit 0; }
	for p in wlr-screencopy-unstable-v1 wlr-virtual-pointer-unstable-v1; do \
	    wayland-scanner client-header rdp/protocol/$$p.xml build/$$p-client-protocol.h && \
	    wayland-scanner private-code rdp/protocol/$$p.xml build/$$p-protocol.c || exit 1; \
	done
	wayland-scanner client-header test/protocol/virtual-keyboard-unstable-v1.xml build/virtual-keyboard-unstable-v1-client-protocol.h
	wayland-scanner private-code test/protocol/virtual-keyboard-unstable-v1.xml build/virtual-keyboard-unstable-v1-protocol.c
	$(CC) $(CFLAGS_BRIDGE) -Ibuild -Irdp -o build/sg-rdp-authd greeter/sg-rdp-authd.c rdp/sg-rdp-stream.c rdp/sg-planar.c \
	    build/wlr-screencopy-unstable-v1-protocol.c build/wlr-virtual-pointer-unstable-v1-protocol.c \
	    build/virtual-keyboard-unstable-v1-protocol.c \
	    $$(pkg-config --cflags --libs freerdp-server3 freerdp3 winpr3 wayland-client xkbcommon)
	$(CC) $(CFLAGS_BRIDGE) -o build/sg-rdp-pamcheck greeter/sg-rdp-pamcheck.c -lpam
	$(CC) $(CFLAGS_BRIDGE) -Irdp -o build/planar-test test/planar-test.c rdp/sg-planar.c \
	    $$(pkg-config --cflags --libs freerdp3 winpr3)
	@echo "built the RDP login daemon and its PAM helper"

test-rdp: rdp
	@SG_LIBEXEC=$(CURDIR)/build $(CURDIR)/bin/sg-rdp-check; \
	    rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc
	@sh test/rdp-console-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

# Streaming: a real FreeRDP client into a headless sg-compositor session (the
# compositor checkout beside this repo), lossless, typed into and clicked.
# First the planar encoder against FreeRDP's own decoder (build/planar-test);
# the end-to-end gate then runs the codec through a real client, and once
# more with SG_RDP_CODEC=raw (mutant: SG_MUTANT_PLANAR_DELTA in sg-planar.c).
test-rdp-stream: rdp
	@[ ! -x build/planar-test ] || build/planar-test | tail -3 | grep -q 'RESULT: PASS' || { build/planar-test | grep -v '^PASS'; exit 1; }
	@sh test/rdp-stream-e2e.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

# The lock screen end to end: sg-compositor (beside this repo) + sg-lockd + the
# Wine greeter in lock mode. Needs the session prefix from `make test`.
.PHONY: test-lock
# Blank passwords: refused remotely, allowed at the lock screen (the console).
# The Ctrl+Alt+Del screen's choices run in the session (sg-sas-action).
# An elevated program looks like the user's others (sg-elevated-run).
.PHONY: test-elevate-look
test-elevate-look:
	@sh test/elevate-look-test.sh

# The sign-in and lock screens' clock in the region's own way (en-GB, en-US).
.PHONY: test-greeter-fit
test-greeter-fit:
	@sh test/greeter-fit-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]

# The login and lock screens' power button: Sleep, Shut down, Restart (GitHub #48), polkit's rule
.PHONY: test-greeter-sleep
test-greeter-sleep:
	@sh test/greeter-sleep-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]

# The lock screen over several monitors: the sign-in on the main display (GitHub #49).
.PHONY: test-greeter-monitors
test-greeter-monitors:
	@sh test/greeter-monitors-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]

# The consent prompt over several monitors: on the requesting window's display, else the main one (i1631).
.PHONY: test-consent-heads
test-consent-heads:
	@sh test/consent-heads-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]

.PHONY: test-greeter-clock
test-greeter-clock:
	@sh test/greeter-clock-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]

# What the permission prompt says about a program: a signed one's description
# and verified publisher, an unsigned one's file name (sg-consent /describe).
.PHONY: test-consent-describe
test-consent-describe:
	@sh test/consent-describe-test.sh; rc=$$?; [ $$rc = 0 ] || [ $$rc = 77 ]

# Elevated console programs (PowerShell, cmd) get a console window.
.PHONY: test-elevate-console
test-elevate-console:
	@sh test/elevate-console-test.sh

# The requester of an elevated program goes on when the program ends, not its tree.
.PHONY: test-elevate-exit
test-elevate-exit:
	@sh test/elevate-exit-test.sh

# A program the SYSTEM account cannot read runs from the person's own open file (i1099).
.PHONY: test-elevate-image
test-elevate-image:
	@sh test/elevate-image-test.sh

# An elevated program runs in the machine's prefix; the prompt shows the file that runs (i1153).
.PHONY: test-elevate-prefix
test-elevate-prefix:
	@sh test/elevate-prefix-test.sh

# A document the SYSTEM account cannot read (msiexec's package, a .reg, a script) opens from the person's file (i1099 b).
.PHONY: test-elevate-doc
test-elevate-doc:
	@sh test/elevate-doc-test.sh

# "Run with debugging" keeps logging when the program elevates.
# The quiet boot on installed machines, and its recovery-mode entries.
.PHONY: test-boot-splash
test-boot-splash:
	@sh test/boot-splash-test.sh

.PHONY: test-elevate-debug
test-elevate-debug: procagent
	@sh test/elevate-debug-test.sh

# LogonUser's password check and one-time tickets (wine-sg 1709).
.PHONY: test-logon-ticket
test-logon-ticket: procagent
	@sh test/logon-ticket-test.sh

# Running a program as another account: the broker's refusals (wine-sg 1711).
.PHONY: test-launch-ticket
test-launch-ticket: procagent
	@sh test/launch-ticket-test.sh

.PHONY: test-sas-action
test-sas-action:
	@sh test/sas-action-test.sh

# The session keyring: secret-tool in a session-like bus, the lock screen's
# PAM check opening it, sg-password-change re-encrypting it (that part as
# root: sudo -n, a temporary account). Mutants: test-keyring-mutants.
.PHONY: test-keyring test-keyring-mutants
test-keyring:
	@sh test/keyring-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc
test-keyring-mutants:
	@for m in LOCK_KEYRING PWCHANGE_RUID PWCHANGE_RUNTIME KEYRING_FIRST RDP_KEYRING; do \
	    if sh test/keyring-test.sh --mutant $$m >/dev/null 2>&1; then echo "mutant $$m survived"; exit 1; fi; \
	    echo "mutant $$m killed"; done

# sg-keyring, behind the sign-in notice for a keyring an administrator's
# reset left on the old password: recover (re-encrypt with the current
# password) and reset (a new, empty one), in a session-like bus.
.PHONY: test-keyring-recover test-keyring-recover-mutants
test-keyring-recover:
	@sh test/keyring-recover-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc
test-keyring-recover-mutants:
	@for m in KEYRING_NOCHECK; do \
	    if sh test/keyring-recover-test.sh --mutant $$m >/dev/null 2>&1; then echo "mutant $$m survived"; exit 1; fi; \
	    echo "mutant $$m killed"; done

# sg-keyring introduces itself to gnome-keyring before reading a keyring's
# property: a first-message read can abort the daemon and leave the keyring
# locked after sign-in (ledger i1646). A stand-in Secret Service on the
# gate's bus refuses reads from clients it does not know yet.
.PHONY: test-keyring-order test-keyring-order-mutants
test-keyring-order:
	@sh test/keyring-order-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc
test-keyring-order-mutants:
	@for m in FIRSTREAD; do \
	    if sh test/keyring-order-test.sh --mutant $$m >/dev/null 2>&1; then echo "mutant $$m survived"; exit 1; fi; \
	    echo "mutant $$m killed"; done

.PHONY: test-pamcheck
# Console shadow (E1 pattern A): a real FreeRDP client asks for "shadow" and
# views -- or, after the console's yes on its secure surface, controls -- a
# headless console session where it is (mutants: SG_MUTANT_SHADOW_VIEW_INPUT
# in sg-compositor, SG_MUTANT_SHADOW_NO_CONSENT in sg-rdp-authd).
# Remote support (ADR 0010 pattern A): the Windows probe the QA VM gate
# (test/remote-support-gate.sh, run inside the VM as root) uses as the
# person's program and as an elevated one. Never installed.
.PHONY: remote-support-probe
remote-support-probe: build/rsprobe.exe
build/rsprobe.exe: test/rsprobe.c
	@mkdir -p build
	x86_64-w64-mingw32-gcc -O1 -o $@ test/rsprobe.c -lgdi32 -luser32

# The session's winlogon.exe stand-in (wine-sg 9657, i0634): test/winlogon-gate.sh's
# probe; the gate itself runs in a QA VM (root, someone signed in). The sign-in
# screen's (i0644): test/winlogon-signin-gate.sh, same probe, QA VM, nobody signed in.
.PHONY: winlogon-probe
winlogon-probe: build/winlogon-probe.exe
build/winlogon-probe.exe: test/winlogon-probe.c
	@mkdir -p build
	x86_64-w64-mingw32-gcc -O1 -o $@ test/winlogon-probe.c -ladvapi32

# Signing out ends the session's processes (i1292): test/signout-procs-gate.sh runs in a
# QA VM (root, the user signed in) with this probe beside it (Start's Sign out:
# ExitWindowsEx EWX_LOGOFF). Mutant: SG_MUTANT_SIGNOUT_LEAVES_PROCESSES in the session.
.PHONY: signout-probe
signout-probe: build/signout-probe.exe
build/signout-probe.exe: test/signout-probe.c
	@mkdir -p build
	x86_64-w64-mingw32-gcc -O1 -o $@ test/signout-probe.c

# Windowed Setup fits the screen (i0555): an 800x600 shell desktop and a 1280x800 one.
# Xvfb listens: on a shared host run it inside a private network namespace.
.PHONY: setup-fit-probe test-setupfit
setup-fit-probe: build/setup-fit-probe.exe
build/setup-fit-probe.exe: test/setup-fit-probe.c
	@mkdir -p build
	x86_64-w64-mingw32-gcc -O1 -o $@ test/setup-fit-probe.c -luser32
test-setupfit: greeter setup-fit-probe
	@sh test/setup-fit-gate.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

test-rdp-shadow: rdp procagent vkbd
	@sh test/rdp-shadow-e2e.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

test-pamcheck: rdp
	@sh test/pamcheck-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

test-lock: greeter rdp vkbd
	@sh test/lock-e2e.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

# The lock screen's picture and clock: Settings' published choice, sg-lockd's
# checks, and the greeter's curtain and sign-in pane, by pixels under Xvfb.
.PHONY: test-lockpic
test-lockpic: greeter
	@sh test/lockpic-e2e.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

# The lock screen always comes back: the lock UI killed, dying at every start
# or never coming up, while locked (sg-lockd's restart, watchdog and its
# Wine-less stand-in sg-lock-fallback). Needs the compositor (SG_COMPOSITOR_BIN).
.PHONY: test-lockrevive
test-lockrevive: greeter vkbd
	@sh test/lock-revive-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

# sg-vkbd: a virtual-keyboard test fixture with a stable keymap (see its
# header for why wtype is not enough to drive a Wine prompt). Never installed.
.PHONY: vkbd
vkbd:
	@pkg-config --exists wayland-client xkbcommon || { echo "SKIP: wayland-client/xkbcommon dev files missing"; exit 0; }
	@mkdir -p build
	wayland-scanner client-header test/protocol/virtual-keyboard-unstable-v1.xml build/virtual-keyboard-unstable-v1-client-protocol.h
	wayland-scanner private-code test/protocol/virtual-keyboard-unstable-v1.xml build/virtual-keyboard-unstable-v1-protocol.c
	$(CC) $(CFLAGS_BRIDGE) -Ibuild -o build/sg-vkbd test/sg-vkbd.c build/virtual-keyboard-unstable-v1-protocol.c \
	    $$(pkg-config --cflags --libs wayland-client xkbcommon)

# Elevation consent end to end (ADR 0012): sg-compositor's SECURE mode +
# sg-brokerd + sg-consent.exe, driven over the privileged virtual keyboard.
.PHONY: test-consent
test-consent: greeter rdp procagent vkbd
	@sh test/consent-e2e.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

# Setup end to end: the real wizard, bridge and sg-installd, with a stand-in
# for sg-install (sg-image's install-test erases a real disk).
.PHONY: test-setup
test-setup: greeter
	@sh test/setup-e2e.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

# The first-run setup (OOBE) end to end: the real wizard, bridge and sg-oobed,
# with stand-ins for the network, the account tools and HKLM.
.PHONY: test-oobe
test-oobe: greeter
	@sh test/oobe-e2e.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc
	@sh test/oobe-early-input-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc
	@! sh test/oobe-early-input-test.sh --mutant >/dev/null

# The login screen end to end, with the real Wine greeter against a greetd stub.
.PHONY: test-login
test-login: greeter
	@sh test/login-e2e.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

# The profile service plants Windows' Send to items once per profile (needs root).
.PHONY: test-profile
test-profile:
	sudo sh test/profile-sendto-test.sh
	@# mutant: no entry for the person -- what SYSTEM makes in the profile is not theirs (must fail)
	@sed 's/ -m "u:\$$3:rwX" -m "d:u:\$$3:rwX"//g' bin/sg-profile-create > /var/tmp/sg-profile-create.mut
	@! sudo env SG_PROFILE_CREATE=/var/tmp/sg-profile-create.mut sh test/profile-sendto-test.sh > /var/tmp/profile-mut.log 2>&1 \
	    && echo "PASS  mutant PROFILE_NO_OWNER_ENTRY caught" || { echo "FAIL  mutant PROFILE_NO_OWNER_ENTRY passed"; exit 1; }

# A profile that is the person's home (profile-in-home, Debian machines turned
# into Stained Glass ones): linked not copied, keys and private files keep
# their rights, SYSTEM works in the Windows folders (needs root; makes and
# removes an account).
.PHONY: test-profile-home
test-profile-home:
	sudo sh test/profile-in-home-test.sh
	@# mutant: private files and .ssh not spared -- ssh then refuses the keys (must fail)
	@sed 's/-type f -perm \/077/-type f/; s/-name .ssh -o -name .gnupg/-name .none1 -o -name .none2/' bin/sg-profile-create > /var/tmp/sg-profile-create.pih-mut
	@! sudo env SG_PROFILE_CREATE_UNDER_TEST=/var/tmp/sg-profile-create.pih-mut sh test/profile-in-home-test.sh > /var/tmp/profile-pih-mut.log 2>&1 \
	    && echo "PASS  mutant PROFILE_HOME_OPENS_PRIVATE caught" || { echo "FAIL  mutant PROFILE_HOME_OPENS_PRIVATE passed"; exit 1; }

# Disk Management's partition changes for real, on a loop device only (needs sudo).
# Restore points, going back, and converting an ext4 system drive, for real on
# loop devices only (btrfs, btrfs-convert; needs sudo -n; 77 without), and the
# mutants it must catch.
.PHONY: test-snapshot
test-snapshot:
	@sh test/snapshot-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || [ $$rc -eq 0 ] || exit $$rc
	@for m in KEEP_ALL CONVERT_NO_SAVED CONVERT_KEEP_HOME ONE_POOL EXPIRE_NEVER EXPIRE_EARLY NO_MERGE; do \
	    if sh test/snapshot-test.sh --mutant $$m >/dev/null 2>&1; then echo "mutant $$m survived"; exit 1; fi; \
	    echo "mutant $$m caught"; done

.PHONY: test-diskops
test-diskops:
	@sh test/diskops-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc

# The Security log's Linux side: sg-audit, the broker's events, the log files'
# modes; SG_WINE=<a wine-sg with 0187> adds the end to end (needs sudo, sgconf).
.PHONY: test-audit
test-audit:
	@sh test/audit-test.sh; rc=$$?; [ $$rc -eq 77 ] && exit 0 || exit $$rc
