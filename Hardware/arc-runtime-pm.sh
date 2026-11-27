# arc-runtime-pm.sh: let an idle Intel Arc A310 drop to D3 (runtime PM) on Unraid.
#
# What it does (once i915 is bound to 0000:09:00.0, waiting up to 60s):
#   - copies arc-runtime-pm.conf to /etc/sensors.d/, which hides the card's hwmon
#     readings from libsensors (reading them wakes the GPU)
#   - sets drm_kms_helper poll=N (monitor hotplug polling wakes the GPU about
#     every 10s; fine on a headless box)
#   - sets the card's power/control=auto
# It checks vendor/device IDs (8086:56a6) first and does nothing if they don't match.
#
# Trade-offs: Dynamix no longer shows Arc temp/power/fan. gpustat/intel_gpu_top
#   wake the card while open. Plex/Immich wake it on demand. Not ASPM: never set a
#   global pcie_aspm policy on this board, it knocks the Arc off the bus.
#
# Install:
#   cp arc-runtime-pm.sh arc-runtime-pm.conf /boot/config/
#   add to /boot/config/go:  bash /boot/config/arc-runtime-pm.sh &
#   (/boot is vfat with fmask=0177, so run it with bash; it won't execute directly)
#
# Verify: grep arc-runtime-pm /var/log/syslog
#   cat /sys/bus/pci/devices/0000:09:00.0/power/runtime_status   # suspended when idle
# Revert (live): echo on > .../power/control; echo Y > /sys/module/drm_kms_helper/parameters/poll;
#   rm /etc/sensors.d/zz-arc-runtime-pm.conf

#!/bin/bash
p=/sys/bus/pci/devices/0000:09:00.0
poll=/sys/module/drm_kms_helper/parameters/poll
for ((i=0; i<60; i++)); do
  if [[ $(readlink "$p/driver") == */i915 &&
        $(cat "$p/vendor" 2>/dev/null) == 0x8086 &&
        $(cat "$p/device" 2>/dev/null) == 0x56a6 &&
        -w $poll && -w $p/power/control ]]; then
    cp /boot/config/arc-runtime-pm.conf /etc/sensors.d/zz-arc-runtime-pm.conf || exit 1
    old=$(cat "$poll") || exit 1
    echo N > "$poll" || exit 1
    if ! echo auto > "$p/power/control"; then
      echo "$old" > "$poll"
      exit 1
    fi
    logger -t arc-runtime-pm 'Applied: poll=N, Arc power/control=auto'
    exit 0
  fi
  sleep 1
done
logger -t arc-runtime-pm 'Skipped: expected Arc/i915 or sysfs controls not found'
exit 1