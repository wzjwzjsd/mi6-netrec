#!/bin/sh
# Host test hook for R28 wifi-connect reboot (run via `sh`, no chmod needed).
RT=${RT_STATE:-${CASE:-/tmp}}
: "${FAKE_REBOOT_CALLS:=$RT/reboot-wifi.calls}"
printf 'reboot %s\n' "$*" >>"$FAKE_REBOOT_CALLS" 2>/dev/null || true
exit 0
