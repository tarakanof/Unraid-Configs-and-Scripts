# Unraid Configs and Scripts

Boot-time configuration and helper scripts from my Unraid server. They are written
for one specific box (nct6779 fan controller, LSI HBA, Intel Arc A310), so read
each file and adapt paths, PCI addresses and PWM values before using it on yours.

## Hardware

| File | Installs to | What it does |
|---|---|---|
| `go` | `/boot/config/go` | Unraid boot script: fixes the minimal boot `PATH`, installs music cron jobs, persists Claude Code config from appdata, loads fan labels, pins the HBA fan, starts autofan, keeps `sar` history on the SSD pool, and runs the Arc power script. |
| `fan-watchdog.sh` | `/boot/config/scripts/` | Cron check that the Dynamix autofan daemons are actually cooling: daemon alive, sane `PATH`, PWM rising with drive temperature, fans spinning, HBA pin intact. Sends an Unraid notification with the fix commands. Run with `-v` for a report. |
| `sensors-fan-labels.conf` | `/boot/config/` | Custom fan names for the nct6779 chip, copied into `/etc/sensors.d/` by `go` so the System Temp plugin never overwrites them. |
| `arc-runtime-pm.sh` | `/boot/config/` | Lets an idle Intel Arc A310 drop to D3 runtime power saving. |
| `arc-runtime-pm.conf` | `/boot/config/` | libsensors config that hides the Arc's hwmon readings, so the dashboard doesn't keep waking the card. |

`/boot` is FAT-formatted without exec bits, so run scripts from it with `bash <script>`.
