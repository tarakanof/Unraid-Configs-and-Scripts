#!/bin/bash
#=======================================================================================
# fan-watchdog.sh — verify that autofan is actually cooling, not merely running.
#=======================================================================================
# The failure this exists for (2026-08-20): all three autofan daemons were alive and
# looked perfect in `ps`, but their PATH lacked /usr/local/sbin, so every `sdspin` call
# exited 127. Autofan read that as "drive is in standby", computed a highest temp of 0C
# and parked the fans at their OFF value for an hour while a parity check pushed the
# array to 57C. Process liveness proves nothing here — only the relationship between
# disk temperature and PWM output does.
#
# Checks, per enabled autofan slot:
#   1. daemon running for that PWM channel
#   2. daemon's PATH contains /usr/local/sbin (the exact 2026-08-20 regression)
#   3. drives hot but PWM still at its OFF value  -> autofan is not responding
#   4. PWM driven above OFF but fan reports 0 RPM -> stalled or unplugged fan
# Plus the HBA fan (pwm1), which is pinned by /boot/config/go rather than by autofan.
#
# Every alert carries the exact commands that fix it — the notification arrives on a
# phone, where nobody wants to reconstruct a repair recipe from memory.
#
# Never wakes a sleeping drive: standby disks are skipped via sdspin, and smartctl is
# always called with -n standby.
#
# Usage: fan-watchdog.sh [-v]    (-v prints a report; cron runs it silently)
#=======================================================================================
export PATH=/usr/local/sbin:/usr/local/bin:/sbin:/usr/sbin:/bin:/usr/bin

VERBOSE=0
[[ $1 == -v || $1 == --verbose ]] && VERBOSE=1

PLUGIN=dynamix.system.autofan
CFG_PATH=/boot/config/plugins/$PLUGIN
SCRIPTS=/usr/local/emhttp/plugins/$PLUGIN/scripts
AUTOFAN=$SCRIPTS/autofan
RC_AUTOFAN=$SCRIPTS/rc.autofan
SELF=/boot/config/scripts/fan-watchdog.sh
NOTIFY=/usr/local/emhttp/webGui/scripts/notify
STATE_DIR=/tmp/fan-watchdog
COOLDOWN=$((60*60))          # re-alert on an unresolved fault at most hourly
PWM_OFF_OFFSET=30            # autofan's own constant: PWM_OFF = PWM_LOW - 30
HBA_PWM_EXPECT=120           # what /boot/config/go pins pwm1 to
FAN=$'\xf0\x9f\x8c\x80'      # cyclone — the fan glyph in notification titles
OK=$'\xe2\x9c\x85'           # check mark — recovery notices
WRENCH=$'\xf0\x9f\x94\xa7'   # wrench — precedes the fix commands

mkdir -p "$STATE_DIR"

say()  { [[ $VERBOSE == 1 ]] && echo "$*"; }
log()  { logger -t fan-watchdog "$*"; }

# Alert once per fault, then at most once per COOLDOWN while it persists.
#   $1 key   $2 subject   $3 what happened and why   $4 commands that fix it
# The ntfy agent forwards only SUBJECT and DESCRIPTION (notify's -m is dropped), and
# runs the description through `echo -e`, so the fix goes in the description and \n
# escapes there become real line breaks on the phone.
alert() {
  local key=$1 subject=$2 detail=$3 fix=$4 stamp now body
  stamp="$STATE_DIR/$key"
  now=$(date +%s)
  say "FAULT: $subject — $detail"
  say "       fix: ${fix//\\n/ ; }"
  if [[ -f $stamp ]] && (( now - $(cat "$stamp") < COOLDOWN )); then
    say "       (alert suppressed, still within cooldown)"
    return
  fi
  echo "$now" > "$stamp"
  log "$subject: $detail"
  body="$detail\n\n$WRENCH Fix:\n$fix"
  # notify names its file after event+timestamp, so two faults raised in the same
  # second under one event name overwrite each other. Key the event per fault.
  [[ -x $NOTIFY ]] && $NOTIFY -e "Fan watchdog $key" -s "$FAN Warning [TOSAKA] - $subject" \
      -d "$body" -i warning -l "/Settings/autofan" >/dev/null 2>&1
}

# Clear a fault and say so, but only if it was actually raised before.
clear_fault() {
  local key=$1 subject=$2
  local stamp="$STATE_DIR/$key"
  [[ -f $stamp ]] || return
  rm -f "$stamp"
  log "$subject: recovered"
  [[ -x $NOTIFY ]] && $NOTIFY -e "Fan watchdog $key" -s "$OK Notice [TOSAKA] - $subject resolved" \
      -d "Fan control is responding normally again." -i normal -l "/Settings/autofan" >/dev/null 2>&1
}

# The standard repair for one PWM channel: kill that daemon and let rc.autofan bring
# it back with a working PATH. Never `rc.autofan stop` or `restart` — their stop loop
# walks every cfg slot and writes 255 to each controller, including the pinned pwm1
# HBA fan, and nothing puts it back.
restart_cmd() {
  printf 'export PATH=/usr/local/sbin:$PATH\\n%s -q -c %s -f %s\\n%s start\\nbash %s -v' \
         "$AUTOFAN" "$1" "$2" "$RC_AUTOFAN" "$SELF"
}

# Current nct6779 hwmon dir. Globbed, not hardcoded: hwmon indices are not stable
# across reboots on this box (the i915 GPU has taken hwmon2 before).
NCT=""
for d in /sys/devices/platform/nct6775.656/hwmon/hwmon*; do
  [[ -d $d ]] && NCT=$d && break
done
if [[ -z $NCT ]]; then
  alert "nct6779-missing" "Fan controller not found" \
        "No nct6775.656 hwmon directory — the sensor driver is not loaded, so nothing is controlling the case fans." \
        'modprobe nct6775\nsensors | head\n# then re-check Settings -> System Temperature that the driver is selected'
  exit 1
fi
clear_fault "nct6779-missing" "Fan controller not found"
say "nct6779 hwmon: $NCT"

# Highest temperature among spinning, non-excluded drives — mirrors autofan's own
# selection logic so the two agree on what "hot" means.
highest_temp() {
  local exclude=$1 flash hottest=0 dev base t
  flash=$(basename "$(readlink -f /dev/disk/by-label/UNRAID 2>/dev/null)" 2>/dev/null)
  flash=${flash%%[0-9]*}
  for dev in /dev/sd[a-z] /dev/nvme[0-9]; do
    [[ -b $dev ]] || continue
    base=${dev#/dev/}
    [[ -n $flash && $base == "$flash" ]] && continue
    # exclude list uses names like sda,sdb,nvme0n1
    if [[ ,$exclude, == *,"$base",* || ,$exclude, == *,"${base}n1",* ]]; then continue; fi
    sdspin "$dev" >/dev/null 2>&1 || continue       # standby (or sdspin broken) -> skip
    if [[ $dev == /dev/nvme[0-9] ]]; then
      t=$(smartctl -n standby -A "$dev" 2>/dev/null | awk '$1=="Temperature:" {print $2;exit}')
    else
      t=$(smartctl -n standby -A "$dev" 2>/dev/null | awk '$1==190||$1==194 {print $10;exit} $1=="Current"&&$3=="Temperature:" {print $4;exit}')
    fi
    [[ $t =~ ^[0-9]+$ ]] || continue
    (( t > hottest )) && hottest=$t
  done
  echo "$hottest"
}

for cfg in "$CFG_PATH"/$PLUGIN*.cfg; do
  [[ -f $cfg ]] || continue
  service="" controller="" fan="" pwm="" low="" high="" exclude=""
  # shellcheck disable=SC1090
  source "$cfg"
  [[ $service == 1 ]] || continue

  # Re-anchor the configured paths onto the *current* hwmon dir, so a renumber
  # doesn't make the watchdog itself read the wrong chip.
  ch=$NCT/$(basename "$controller")          # e.g. pwm3
  fn=$NCT/$(basename "$fan")                 # e.g. fan3_input
  name=$(basename "$controller")
  if [[ ! -e $ch || ! -e $fn ]]; then
    alert "path-$name" "Fan sysfs path missing" \
          "$ch or $fn does not exist. The hwmon index most likely changed across a reboot, and $cfg still points at the old one." \
          "$(printf 'ls -d /sys/devices/platform/nct6775.656/hwmon/hwmon*\\nsed -i "s|hwmon[0-9]\\\\+|%s|g" %s/*.cfg\\n%s start' "$(basename "$NCT")" "$CFG_PATH" "$RC_AUTOFAN")"
    continue
  fi
  clear_fault "path-$name" "Fan sysfs path missing"

  pwm_off=$(( pwm - PWM_OFF_OFFSET )); (( pwm_off < 0 )) && pwm_off=0
  cur=$(cat "$ch"); rpm=$(cat "$fn")
  say "--- $name: pwm=$cur (off=$pwm_off) rpm=$rpm temp_low=$low temp_high=$high"

  # 1. is a daemon actually driving this channel?
  pid=$(pgrep -f "autofan -c $controller" | head -1)
  if [[ -z $pid ]]; then
    alert "dead-$name" "Fan control daemon not running" \
          "No autofan process is driving $name, so nothing is reacting to disk temperature on that channel." \
          "$(printf 'export PATH=/usr/local/sbin:$PATH\\n%s start\\nbash %s -v' "$RC_AUTOFAN" "$SELF")"
    continue
  fi
  clear_fault "dead-$name" "Fan control daemon not running"
  say "    daemon pid $pid"

  # 2. the 2026-08-20 regression, checked directly at the source
  dpath=$(tr '\0' '\n' < "/proc/$pid/environ" 2>/dev/null | sed -n 's/^PATH=//p')
  if [[ -n $dpath && $dpath != *"/usr/local/sbin"* ]]; then
    alert "path-env-$name" "Fan daemon has a broken PATH" \
          "autofan pid $pid runs with PATH=$dpath — no /usr/local/sbin, so sdspin exits 127, every drive reads as spun-down and $name stays at OFF no matter how hot the array gets." \
          "$(restart_cmd "$controller" "$fan")"
  else
    clear_fault "path-env-$name" "Fan daemon has a broken PATH"
  fi

  # 3. the symptom that matters: hot drives, fan still idling
  hot=$(highest_temp "$exclude")
  say "    hottest monitored drive: ${hot}C"
  # Drives idling around TEMP_LOW flip autofan OFF<->ON every few minutes. Two cron
  # samples 15 min apart can both land in an OFF phase while autofan switched the fan
  # on and off several times in between (false alarms 2026-11-24/25), so sampling
  # across cron runs proves nothing. Instead, watch the PWM live for one full autofan
  # cycle: any rise above OFF means autofan is responding. Alert at once only if the
  # drives are already at the full-speed threshold.
  if (( hot > low && cur <= pwm_off )); then
    stuck=1
    if (( hot < high )); then
      window=$(( interval*60 + 60 )); waited=0
      say "    hot but OFF — watching $name for up to ${window}s (one autofan cycle)"
      while (( waited < window )); do
        sleep 10; waited=$(( waited + 10 ))
        if (( $(cat "$ch") > pwm_off )); then stuck=0; break; fi
      done
      if (( stuck )); then
        hot=$(highest_temp "$exclude")      # temps may have dropped back to TEMP_LOW
        (( hot > low )) || stuck=0
      fi
      (( stuck )) || say "    autofan responded (pwm=$(cat "$ch"), ${hot}C after ${waited}s)"
    fi
    if (( stuck )); then
      cur=$(cat "$ch")
      alert "idle-$name" "Fans not responding to disk temperature" \
            "Hottest monitored drive is ${hot}C (threshold ${low}C) but $name stayed at its OFF value ($cur) for a full autofan cycle (${interval}min + 60s). Fan control is running but not cooling." \
            "$(restart_cmd "$controller" "$fan")"
    else
      clear_fault "idle-$name" "Fans not responding to disk temperature"
    fi
  else
    clear_fault "idle-$name" "Fans not responding to disk temperature"
  fi

  # 4. commanded to spin, but no tach signal
  if (( cur > pwm_off && rpm == 0 )); then
    alert "stall-$name" "Fan not spinning" \
          "$name is driven at PWM $cur but reports 0 RPM — the fan is stalled, unplugged or dead. This is hardware; no restart will fix it." \
          "$(printf 'sensors | grep -i fan\\ncat %s\\n# 0 RPM under load = check the fan header and cable, then replace the fan' "$fn")"
  else
    clear_fault "stall-$name" "Fan not spinning"
  fi
done

# The HBA fan is pinned by /boot/config/go, not by autofan, and has no temp sensor
# behind it — if that pin is lost the card silently loses its airflow.
hba=$NCT/pwm1; hba_rpm=$NCT/fan1_input
if [[ -e $hba && -e $hba_rpm ]]; then
  v=$(cat "$hba"); r=$(cat "$hba_rpm")
  say "--- pwm1 (HBA): pwm=$v rpm=$r (expected ~$HBA_PWM_EXPECT)"
  if (( v < HBA_PWM_EXPECT - 20 || r == 0 )); then
    alert "hba-pin" "HBA fan pin lost" \
          "pwm1 is at $v / $r RPM, expected ~$HBA_PWM_EXPECT. The LSI HBA has no temperature sensor and depends on this fixed pin from /boot/config/go for airflow." \
          "$(printf 'echo 1 > %s_enable\\necho %s > %s\\ncat %s' "$hba" "$HBA_PWM_EXPECT" "$hba" "$hba_rpm")"
  else
    clear_fault "hba-pin" "HBA fan pin lost"
  fi
fi

say "done"
exit 0