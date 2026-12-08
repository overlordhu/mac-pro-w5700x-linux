#!/bin/bash
# install.sh - install / uninstall the Mac Pro 7,1 W5700X overdrive setup.
# Copyright (c) 2026 OneWeb Kft. - MIT License
#
#   sudo ./install.sh install     install vfct_patch (DKMS), boot hooks, script, udev rule
#   sudo ./install.sh uninstall   remove everything this script installed
#   sudo ./install.sh check       pre-flight checks only, changes nothing
#
# The kernel parameter is NOT edited automatically; install prints what to add.
set -euo pipefail
cd "$(dirname "$0")"
VER=1.0
MASK=0xfff5fffd

need_root() { [ "$(id -u)" = 0 ] || { echo "run as root (sudo)"; exit 1; }; }

check() {
    local ok=1 found=""
    for d in /sys/bus/pci/devices/*; do
        [ "$(cat "$d/vendor")" = 0x1002 ] && [ "$(cat "$d/device")" = 0x7310 ] &&
            [ "$(cat "$d/subsystem_vendor")" = 0x106b ] && [ "$(cat "$d/subsystem_device")" = 0x0212 ] && found=$d
    done
    if [ -n "$found" ]; then echo "[ok]   Apple W5700X MPX module at ${found##*/}"; else echo "[FAIL] no 1002:7310 / 106b:0212 device - this is for the Apple W5700X MPX module only"; ok=0; fi
    if [ -r /sys/firmware/acpi/tables/VFCT ]; then echo "[ok]   ACPI VFCT table present"; else echo "[warn] /sys/firmware/acpi/tables/VFCT not readable"; fi
    if command -v dkms >/dev/null; then echo "[ok]   dkms installed"; else echo "[FAIL] dkms missing (apt install dkms)"; ok=0; fi
    if [ -d "/lib/modules/$(uname -r)/build" ]; then echo "[ok]   kernel headers for $(uname -r)"; else echo "[FAIL] headers for $(uname -r) missing"; ok=0; fi
    if command -v update-initramfs >/dev/null; then echo "[ok]   initramfs-tools"; else echo "[FAIL] initramfs-tools required (Debian/Ubuntu)"; ok=0; fi
    if grep -qE "amdgpu.ppfeaturemask=$MASK" /proc/cmdline; then echo "[ok]   amdgpu.ppfeaturemask=$MASK active"
    else echo "[todo] amdgpu.ppfeaturemask=$MASK not on the running kernel command line (see README step 1)"; fi
    [ $ok = 1 ]
}

install_all() {
    need_root
    check || { echo "pre-flight failed"; exit 1; }
    rm -rf "/usr/src/vfct_patch-$VER"
    install -d "/usr/src/vfct_patch-$VER"
    install -m 644 vfct_patch/vfct_patch.c vfct_patch/Makefile vfct_patch/dkms.conf "/usr/src/vfct_patch-$VER/"
    dkms status "vfct_patch/$VER" | grep -q . || dkms add "vfct_patch/$VER"
    # Build for every installed kernel that has headers; DKMS AUTOINSTALL covers future kernels.
    for kdir in /lib/modules/*; do
        k=${kdir##*/}
        [ -d "$kdir/build" ] || { echo "skip $k (no headers)"; continue; }
        dkms install "vfct_patch/$VER" -k "$k" 2>/dev/null || dkms install --force "vfct_patch/$VER" -k "$k"
    done
    install -m 755 boot/initramfs-tools/hooks/vfct-patch /etc/initramfs-tools/hooks/vfct-patch
    install -m 755 boot/initramfs-tools/scripts/init-top/vfct-patch /etc/initramfs-tools/scripts/init-top/vfct-patch
    install -m 755 boot/w5700x-od /usr/local/sbin/w5700x-od
    [ -e /etc/default/w5700x-od ] || install -m 644 boot/w5700x-od.default /etc/default/w5700x-od
    install -m 644 boot/99-w5700x-od.rules /etc/udev/rules.d/99-w5700x-od.rules
    for t in tools/*; do install -m 755 "$t" "/usr/local/sbin/$(basename "$t")"; done
    udevadm control --reload
    update-initramfs -u -k all
    echo
    echo "Installed. Remaining step - kernel parameter (README step 1):"
    echo "  add  amdgpu.ppfeaturemask=$MASK  to GRUB_CMDLINE_LINUX_DEFAULT in /etc/default/grub,"
    echo "  run  sudo update-grub  and reboot. Then check with:  sudo w5700x-status"
}

uninstall_all() {
    need_root
    dkms remove "vfct_patch/$VER" --all 2>/dev/null || true
    rm -rf "/usr/src/vfct_patch-$VER"
    rm -f /etc/initramfs-tools/hooks/vfct-patch /etc/initramfs-tools/scripts/init-top/vfct-patch
    rm -f /usr/local/sbin/w5700x-od /etc/udev/rules.d/99-w5700x-od.rules
    rm -f /usr/local/sbin/smu-probe /usr/local/sbin/smu-trace /usr/local/sbin/w5700x-status
    udevadm control --reload
    update-initramfs -u -k all
    echo "Removed. /etc/default/w5700x-od and /var/log/w5700x-od.log were kept."
    echo "Remove amdgpu.ppfeaturemask from /etc/default/grub yourself if you no longer want it, then update-grub."
}

case "${1:-}" in
    install) install_all ;;
    uninstall) uninstall_all ;;
    check) check ;;
    *) sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 1 ;;
esac
