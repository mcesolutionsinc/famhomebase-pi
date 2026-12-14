#!/bin/sh
# Tests for scripts/watchdog.sh on scratch folders, with fake curl, docker, nmcli and systemctl. Run: sh tests/test-watchdog.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
SCRIPT="$HERE/../scripts/watchdog.sh"
fail=0; n=0
ok()   { n=$((n+1)); echo "ok $n - $1"; }
bad()  { n=$((n+1)); fail=$((fail+1)); echo "NOT OK $n - $1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1  [$2]"; fi; }

WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/bin" "$WORK/etc"
CALLS="$WORK/calls"
# fakes: each records what it was asked; the files in $WORK say how they answer
cat > "$WORK/bin/curl" <<F
#!/bin/sh
echo "curl \$*" >> "$CALLS"
[ -e "$WORK/cloud_ok" ]
F
cat > "$WORK/bin/nmcli" <<F
#!/bin/sh
echo "nmcli \$*" >> "$CALLS"
F
cat > "$WORK/bin/systemctl" <<F
#!/bin/sh
echo "systemctl \$*" >> "$CALLS"
[ "\$1" = cat ] && [ -e "$WORK/nokiosk" ] && exit 1
exit 0
F
cat > "$WORK/bin/docker" <<F
#!/bin/sh
echo "docker \$*" >> "$CALLS"
case "\$1" in
  inspect) [ -e "$WORK/docker_fail" ] && exit 1; cat "$WORK/started" ;;
  logs) [ -e "$WORK/docker_fail" ] && exit 1; cat "$WORK/dockerlog" 2>/dev/null ;;
esac
F
chmod +x "$WORK/bin/"*

NOW=1800000000
printf '5000.00 4000.00\n' > "$WORK/uptime.long"
printf '100.00 90.00\n' > "$WORK/uptime.short"
printf '500.00 400.00\n' > "$WORK/uptime.mid"
# the container started two hours before NOW
date -u -d "@$((NOW - 7200))" +%Y-%m-%dT%H:%M:%S.000000000Z > "$WORK/started"
STATUS_LINE='127.0.0.1 - - [x] "POST /api/famhomebase/device/status HTTP/1.1" 200 5 "-" "x"'

reset() { rm -rf "$WORK/state" "$WORK/cloud_ok" "$WORK/nokiosk" "$WORK/docker_fail" "$WORK/dockerlog"; : > "$CALLS"; }
# run AT (seconds after NOW) with an uptime file
run() { # offset uptime-file
  CURL="$WORK/bin/curl" NMCLI="$WORK/bin/nmcli" SYSTEMCTL="$WORK/bin/systemctl" DOCKER="$WORK/bin/docker" \
  FAMHOMEBASE_ETC_DIR="$WORK/etc" FAMHOMEBASE_STATE_DIR="$WORK/state" FAMHOMEBASE_UPTIME_FILE="${2:-$WORK/uptime.long}" \
  FAMHOMEBASE_WATCHDOG_NOW=$((NOW + $1)) FAMHOMEBASE_WD_SLEEP=0 sh "$SCRIPT" >> "$WORK/out" 2>&1
}
calls() { grep -c "$1" "$CALLS"; }

# --- the cloud ladder ---
reset; : > "$WORK/out"
run 0; run 240
check "no cloud for under 5 minutes: only notes it, touches nothing" "[ \$(calls nmcli) = 0 ] && [ \$(calls 'systemctl restart') = 0 ] && grep -q '\"action\":\"cloud_unreachable\"' $WORK/out"
run 300; run 330
check "after 5 minutes: the Wi-Fi radio goes off and on, once" "[ \$(calls 'nmcli radio wifi off') = 1 ] && [ \$(calls 'nmcli radio wifi on') = 1 ]"
run 600; run 660
check "after 10 minutes: NetworkManager is restarted, once" "[ \$(calls 'systemctl restart NetworkManager') = 1 ] && [ \$(calls 'nmcli radio wifi off') = 1 ]"
run 1200; run 1260
check "after 20 minutes: reboots, once" "[ \$(calls 'systemctl reboot') = 1 ]"
check "every line it logged is JSON from the watchdog" "! grep -v '^{\"ts\":\".*\",\"level\":\".*\",\"component\":\"watchdog\",\"action\":' $WORK/out"
: > "$CALLS"; touch "$WORK/cloud_ok"; run 1320
check "the cloud coming back clears the outage, and says so" "grep -q '\"action\":\"cloud_back\"' $WORK/out && [ ! -e $WORK/state/watchdog/down_since ]"
rm "$WORK/cloud_ok"; : > "$CALLS"; run 1400; run 1700
check "a new outage starts the ladder again from the first rung" "[ \$(calls 'nmcli radio wifi off') = 1 ]"

# --- the reboot limit ---
reset; : > "$WORK/out"; mkdir -p "$WORK/state/watchdog"; echo $((NOW - 3600)) > "$WORK/state/watchdog/last_reboot"
run 0; run 1260
check "a reboot an hour ago: it does not reboot again, and says why" "[ \$(calls 'systemctl reboot') = 0 ] && grep -q '\"action\":\"reboot_held\"' $WORK/out"
reset; mkdir -p "$WORK/state/watchdog"; echo $((NOW - 7 * 3600)) > "$WORK/state/watchdog/last_reboot"
run 0; run 1260
check "the last reboot seven hours ago: it reboots" "[ \$(calls 'systemctl reboot') = 1 ]"
check "it notes the time of the reboot it makes" "[ \$(cat $WORK/state/watchdog/last_reboot) = $((NOW + 1260)) ]"

# --- the boot ---
reset; run 0 "$WORK/uptime.short"; run 1300 "$WORK/uptime.short"
check "in the first 3 minutes after a boot it does nothing at all" "[ ! -s $CALLS ] && [ ! -e $WORK/state/watchdog/down_since ]"
reset; touch "$WORK/cloud_ok"; mkdir -p "$WORK/state/watchdog"; echo $((NOW - 3600)) > "$WORK/state/watchdog/last_status"
run 0 "$WORK/uptime.mid"
check "cloud fine, up 8 minutes: the page is not judged yet" "[ \$(calls docker) = 0 ]"

# --- the page ---
reset; touch "$WORK/cloud_ok"; : > "$WORK/out"; echo "$STATUS_LINE" > "$WORK/dockerlog"
run 0
check "the page is sending its status: nothing is done, and it is noted" "[ \$(calls 'systemctl restart') = 0 ] && [ \$(cat $WORK/state/watchdog/last_status) = $NOW ]"
: > "$WORK/dockerlog"; : > "$CALLS"
run 60
check "no status in the log: the kiosk is restarted, once" "[ \$(calls 'systemctl restart famhomebase-kiosk.service') = 1 ] && grep -q '\"action\":\"restart_kiosk\"' $WORK/out"
run 300; run 600
check "still nothing 10 minutes on: no second restart, no reboot yet" "[ \$(calls 'systemctl restart famhomebase-kiosk.service') = 1 ] && [ \$(calls 'systemctl reboot') = 0 ]"
run 1000
check "15 minutes after the restart: reboots" "[ \$(calls 'systemctl reboot') = 1 ]"
reset; touch "$WORK/cloud_ok"; : > "$WORK/out"; echo "$STATUS_LINE" > "$WORK/dockerlog"; run 0; : > "$WORK/dockerlog"; run 60
echo "$STATUS_LINE" > "$WORK/dockerlog"; run 120
check "the status coming back clears it" "grep -q '\"action\":\"page_back\"' $WORK/out && [ ! -e $WORK/state/watchdog/stuck_since ]"
reset; touch "$WORK/cloud_ok"; mkdir -p "$WORK/state/watchdog"; echo $((NOW - 90000)) > "$WORK/state/watchdog/last_status"; : > "$WORK/dockerlog"
run 0
check "a display that sent nothing for over a day (waiting to be paired, or removed) is left alone" "[ \$(calls 'systemctl restart') = 0 ] && [ \$(calls 'systemctl reboot') = 0 ]"
reset; touch "$WORK/cloud_ok"; : > "$WORK/dockerlog"; run 0
check "a display that never sent a status is left alone" "[ \$(calls 'systemctl restart') = 0 ]"
reset; touch "$WORK/cloud_ok"; mkdir -p "$WORK/state/watchdog"; echo $((NOW - 600)) > "$WORK/state/watchdog/last_status"; date -u -d "@$((NOW - 120))" +%Y-%m-%dT%H:%M:%S.000000000Z > "$WORK/started2"
cp "$WORK/started" "$WORK/started.keep"; cp "$WORK/started2" "$WORK/started"; : > "$WORK/dockerlog"; run 0
check "a container started two minutes ago has no log to judge by: nothing is done" "[ \$(calls 'systemctl restart') = 0 ]"
cp "$WORK/started.keep" "$WORK/started"
reset; touch "$WORK/cloud_ok" "$WORK/docker_fail"; mkdir -p "$WORK/state/watchdog"; echo $((NOW - 600)) > "$WORK/state/watchdog/last_status"; : > "$WORK/out"; run 0
check "docker cannot be asked: it says so and does nothing (a silent log is not proof of a stuck page)" "[ \$(calls 'systemctl restart') = 0 ] && grep -q '\"action\":\"container\"' $WORK/out"
reset; touch "$WORK/cloud_ok" "$WORK/nokiosk"; mkdir -p "$WORK/state/watchdog"; echo $((NOW - 600)) > "$WORK/state/watchdog/last_status"; : > "$WORK/out"; : > "$WORK/dockerlog"; run 0
check "no kiosk service (not a kiosk install): nothing to restart, and it says so" "[ \$(calls 'systemctl restart') = 0 ] && grep -q '\"action\":\"no_kiosk\"' $WORK/out"

# --- the port, and a junk state file ---
reset; echo 'FAMHOMEBASE_PORT=8081' > "$WORK/etc/famhomebase.env"; run 0
check "the health check goes to the port in the settings file" "grep -q 'http://127.0.0.1:8081/api/famhomebase/health' $CALLS"
rm "$WORK/etc/famhomebase.env"
reset; mkdir -p "$WORK/state/watchdog"; echo abc > "$WORK/state/watchdog/down_since"; run 0; st=$?
check "a junk state file does not make it fail" "[ $st = 0 ]"

echo "$n tests, $fail failed"; [ "$fail" -eq 0 ]
