#!/bin/sh
# Brings a display back by itself when it has gone quiet. Run once a minute by famhomebase-watchdog.timer (see host-setup.sh), as root, on the
# host, so it keeps working when the browser or the page is stuck.
#
# It looks at two things, both through the display's own web server on this machine:
#   1. Can this Pi reach the cloud? While the page's own status posts (below) are getting real answers the web server's log already says yes, so
#      nothing is asked and the cloud gets no extra traffic. Otherwise (no post lately, or a failed one) it asks once a minute
#      (GET /api/famhomebase/health, which that web server passes on). If the cloud is not reachable for long enough it climbs a ladder,
#      one rung per outage: after 5 minutes it switches the Wi-Fi radio off and on, after 10 it restarts NetworkManager, after 20 it reboots.
#   2. With the cloud reachable, is the page still sending its status (POST /api/famhomebase/device/status, about once a minute, which the
#      web server's log shows whatever the answer was)? If it has sent none for 10 minutes it restarts the kiosk (the browser); if that did
#      not help 15 minutes later it reboots. This only applies to a display that has sent a status in the last 24 hours, so one that is
#      waiting to be paired, or has been removed on the website, is left alone.
# A reboot is the last resort and is made at most once every 6 hours, so a fault that a reboot cannot fix never makes a boot loop.
#
# Every action is one JSON line in the journal. Settings (all optional, for tests and tuning; minutes unless it says otherwise):
#   FAMHOMEBASE_WD_WIFI_MIN 5 | FAMHOMEBASE_WD_NM_MIN 10 | FAMHOMEBASE_WD_REBOOT_MIN 20   the ladder when the cloud cannot be reached
#   FAMHOMEBASE_WD_QUIET_MIN 5         a status post answered within this long means the cloud is reachable, with no health check made
#   FAMHOMEBASE_WD_STALE_MIN 10        no status for this long means the page is stuck (the kiosk is restarted)
#   FAMHOMEBASE_WD_STUCK_REBOOT_MIN 15 reboot this long after that restart if it did not help
#   FAMHOMEBASE_WD_REBOOT_GAP_HOURS 6  the least time between two reboots made by this script
#   FAMHOMEBASE_WD_SEEN_HOURS 24       a display counts as running only if it sent a status within this long
set -u

ETC_DIR=${FAMHOMEBASE_ETC_DIR:-/etc/famhomebase}
ENV_FILE="$ETC_DIR/famhomebase.env"
S="${FAMHOMEBASE_STATE_DIR:-/var/lib/famhomebase}/watchdog"
CURL=${CURL:-curl}
DOCKER=${DOCKER:-docker}
NMCLI=${NMCLI:-nmcli}
SYSTEMCTL=${SYSTEMCTL:-systemctl}
UPTIME_FILE=${FAMHOMEBASE_UPTIME_FILE:-/proc/uptime}
NAME=famhomebase-display

WIFI_MIN=${FAMHOMEBASE_WD_WIFI_MIN:-5}
NM_MIN=${FAMHOMEBASE_WD_NM_MIN:-10}
REBOOT_MIN=${FAMHOMEBASE_WD_REBOOT_MIN:-20}
QUIET_MIN=${FAMHOMEBASE_WD_QUIET_MIN:-5}
STALE_MIN=${FAMHOMEBASE_WD_STALE_MIN:-10}
STUCK_REBOOT_MIN=${FAMHOMEBASE_WD_STUCK_REBOOT_MIN:-15}
REBOOT_GAP_HOURS=${FAMHOMEBASE_WD_REBOOT_GAP_HOURS:-6}
SEEN_HOURS=${FAMHOMEBASE_WD_SEEN_HOURS:-24}

jlog() { printf '{"ts":"%s","level":"%s","component":"watchdog","action":"%s","msg":"%s"}\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "$(printf '%s' "$3" | tr '"\\' "'/")"; }
getenv() { sed -n "s/^$1=\\(.*\\)\$/\\1/p" "$ENV_FILE" 2>/dev/null | tail -n 1 | tr -d '\r' | sed -e "s/^\"\\(.*\\)\"\$/\\1/" -e "s/^'\\(.*\\)'\$/\\1/"; }
# a whole number from a file, or 0
num() { v=$(cat "$S/$1" 2>/dev/null); case "$v" in ''|*[!0-9]*) echo 0 ;; *) echo "$v" ;; esac; }

now=${FAMHOMEBASE_WATCHDOG_NOW:-$(date +%s)}
mkdir -p "$S" 2>/dev/null || { jlog error state "cannot make $S"; exit 0; }

PORT=$(getenv FAMHOMEBASE_PORT)
case "$PORT" in ''|*[!0-9]*) PORT=80 ;; esac
# the address the display's web server listens on (run.sh: FAMHOMEBASE_BIND, 127.0.0.1 unless set; 0.0.0.0 means every address, so this one works)
BIND=$(getenv FAMHOMEBASE_BIND)
case "$BIND" in ''|0.0.0.0) BIND=127.0.0.1 ;; esac
BASE="http://$BIND:$PORT"

uptime_s=$(awk '{ print int($1) }' "$UPTIME_FILE" 2>/dev/null)
case "$uptime_s" in ''|*[!0-9]*) uptime_s=0 ;; esac
# the first minutes after a boot are for the boot: the display's web server and the browser are still starting
[ "$uptime_s" -ge 180 ] || exit 0

reboot_now() { # the reason; at most one reboot in REBOOT_GAP_HOURS. Returns 0 if it rebooted, 1 if the limit held it back (the rung is then tried again next minute)
  last=$(num last_reboot)
  if [ "$last" -gt 0 ] && [ $((now - last)) -lt $((REBOOT_GAP_HOURS * 3600)) ]; then
    if [ ! -e "$S/held_logged" ]; then
      touch "$S/held_logged"
      jlog warn reboot_held "$1: a reboot is due, but this script made one $(((now - last) / 60)) minutes ago, so it waits and tries again"
    fi
    return 1
  fi
  echo "$now" > "$S/last_reboot"
  # the new boot starts its own ladders: a network that is still down gets its Wi-Fi and NetworkManager rungs again before the next reboot is due
  rm -f "$S/down_since" "$S/down_step" "$S/stuck_since" "$S/stuck_step" "$S/held_logged"
  jlog warn reboot "$1: rebooting"
  "$SYSTEMCTL" reboot
}

# --- 1. the cloud ------------------------------------------------------------------------------------------------------------------------
# Not reachable = the web server could not connect to the cloud or timed out (000: no answer at all, 502, 504). Any other answer, even an error
# from the cloud, means the network works: a cloud outage is not something a Wi-Fi toggle or a reboot can fix.
# The page posts its status about once a minute and the web server logs the answer, so a recent post that got a real answer already proves the
# network works: no health check is made then (it would be one more call to the cloud, every minute, for every display). A failed post
# (502, 504), none at all, or a log that cannot be read is not proof either way, so the check is made.
last_post=$("$DOCKER" logs --since "${QUIET_MIN}m" "$NAME" 2>/dev/null | sed -n 's|.*"POST /api/famhomebase/device/status[^"]*" \([0-9][0-9]*\).*|\1|p' | tail -n 1)
case "$last_post" in
  ''|000|502|504) code=$("$CURL" -s -m 8 -o /dev/null -w '%{http_code}' "$BASE/api/famhomebase/health" 2>/dev/null) ;;
  *) code=$last_post ;;
esac
case "$code" in 000|502|504|'') reachable=0 ;; *) reachable=1 ;; esac
if [ "$reachable" -eq 0 ]; then
  if [ ! -s "$S/down_since" ]; then
    echo "$now" > "$S/down_since"; echo 0 > "$S/down_step"
    jlog warn cloud_unreachable "the cloud cannot be reached through the display's web server"
  fi
  since=$(num down_since); step=$(num down_step); mins=$(((now - since) / 60))
  if [ "$mins" -ge "$REBOOT_MIN" ] && [ "$step" -lt 3 ]; then
    reboot_now "no cloud for $mins minutes" && echo 3 > "$S/down_step"
  elif [ "$mins" -ge "$NM_MIN" ] && [ "$step" -lt 2 ]; then
    echo 2 > "$S/down_step"; jlog warn restart_network "no cloud for $mins minutes: restarting NetworkManager"
    "$SYSTEMCTL" restart NetworkManager
  elif [ "$mins" -ge "$WIFI_MIN" ] && [ "$step" -lt 1 ]; then
    echo 1 > "$S/down_step"; jlog warn wifi_toggle "no cloud for $mins minutes: switching the Wi-Fi radio off and on"
    "$NMCLI" radio wifi off; sleep "${FAMHOMEBASE_WD_SLEEP:-2}"; "$NMCLI" radio wifi on
  fi
  exit 0
fi
if [ -s "$S/down_since" ]; then
  jlog info cloud_back "the cloud is reachable again after $((($now - $(num down_since)) / 60)) minutes"
  rm -f "$S/down_since" "$S/down_step" "$S/held_logged"
  # an outage is not time the page could have been seen in: the 24-hour window for a running display starts again
  [ "$(num last_status)" -gt 0 ] && echo "$now" > "$S/last_status"
fi

# --- 2. the page ------------------------------------------------------------------------------------------------------------------------
# not for the first 15 minutes after a boot: the browser needs a while, and its first status comes after that
[ "$uptime_s" -ge 900 ] || exit 0
started=$("$DOCKER" inspect -f '{{.State.StartedAt}}' "$NAME" 2>/dev/null) || { jlog warn container "cannot read when the display container started: not checking the page"; exit 0; }
started_s=$(date -d "$started" +%s 2>/dev/null) || started_s=0
# a container that was just started has no log of the last STALE_MIN minutes to judge by
[ "$started_s" -gt 0 ] && [ $((now - started_s)) -ge $((STALE_MIN * 60)) ] || exit 0
log=$("$DOCKER" logs --since "${STALE_MIN}m" "$NAME" 2>&1) || { jlog warn container "cannot read the display container's log: not checking the page"; exit 0; }
if printf '%s\n' "$log" | grep -q 'POST /api/famhomebase/device/status'; then
  echo "$now" > "$S/last_status"
  if [ -s "$S/stuck_since" ]; then jlog info page_back "the page is sending its status again"; rm -f "$S/stuck_since" "$S/stuck_step"; fi
  exit 0
fi
# no status in the log. This script's own health check is in the log every minute once the page has been quiet for QUIET_MIN: if it is not,
# the log is not recording requests and its silence proves nothing
printf '%s\n' "$log" | grep -q 'GET /api/famhomebase/health' || { jlog warn container "the display container's log shows no requests, not even this check's: not judging the page"; exit 0; }
seen=$(num last_status)
{ [ "$seen" -gt 0 ] && [ $((now - seen)) -le $((SEEN_HOURS * 3600)) ]; } || exit 0
if [ ! -s "$S/stuck_since" ]; then echo "$now" > "$S/stuck_since"; echo 0 > "$S/stuck_step"; fi
since=$(num stuck_since); step=$(num stuck_step)
if [ "$step" -lt 1 ]; then
  echo 1 > "$S/stuck_step"
  if "$SYSTEMCTL" cat famhomebase-kiosk.service >/dev/null 2>&1; then
    jlog warn restart_kiosk "no status from the page for $STALE_MIN minutes: restarting the kiosk"
    "$SYSTEMCTL" restart famhomebase-kiosk.service
  else
    jlog warn no_kiosk "no status from the page for $STALE_MIN minutes, and this is not a kiosk install: nothing to restart"
  fi
elif [ "$step" -lt 2 ] && [ $((now - since)) -ge $((STUCK_REBOOT_MIN * 60)) ]; then
  reboot_now "no status from the page, still, $STUCK_REBOOT_MIN minutes after the kiosk was restarted" && echo 2 > "$S/stuck_step"
fi
exit 0
