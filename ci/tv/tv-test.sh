#!/usr/bin/env bash
# BOWZR Android TV runtime test. Runs inside reactivecircus/android-emulator-runner (adb on PATH, emulator booted).
#   tv-test.sh SUITE MINUTES
#   SUITE: smoke | fixtures | yomi | full      MINUTES: hands-off playback per page (fixtures / yomi)
# Writes everything to out/: steps.log, results.txt, shots/*.png, logcat.txt, bowzr-report-*.txt, ui-*.txt, rec-*.mp4
set -u
SUITE="${1:-smoke}"; MIN="${2:-10}"
PKG=app.marquee.tv
ACT="$PKG/.ui.MainActivity"
FIX="https://rageb0t.github.io/BOWZR-Releases/test/popups.html"
YOMI_HOME="https://yomi.to/"
YOMI_EP="${YOMI_EP:-https://yomi.to/watch/black-clover-season-2-195604/1}"
OUT=out; mkdir -p "$OUT/shots"
HERE="$(cd "$(dirname "$0")" && pwd)"
UI="python3 $HERE/ui.py"
FAIL=0

log() { echo "[$(date -u +%T)] $*" | tee -a "$OUT/steps.log"; }
res() { echo "$*" | tee -a "$OUT/results.txt"; }
shot() { adb exec-out screencap -p > "$OUT/shots/$1.png" 2>/dev/null || true; }
key() { $UI key "$@"; }
top() { adb shell dumpsys activity activities 2>/dev/null | grep -m1 -E "topResumedActivity|mResumedActivity" | sed 's/.*{//; s/}.*//' | awk '{print $3}'; }
texts() { $UI texts > "$OUT/ui-$1.txt" 2>/dev/null || true; }
open_url() { adb shell am start -W -a android.intent.action.VIEW -d "$1" -n "$ACT" >/dev/null; }

# ---------- 1. Environment: must be a real Android TV image ----------
adb wait-for-device
for i in $(seq 1 60); do [ "$(adb shell getprop sys.boot_completed | tr -d '\r')" = "1" ] && break; sleep 3; done
REL=$(adb shell getprop ro.build.version.release | tr -d '\r'); SDK=$(adb shell getprop ro.build.version.sdk | tr -d '\r')
CHAR=$(adb shell getprop ro.build.characteristics | tr -d '\r'); MODEL=$(adb shell getprop ro.product.model | tr -d '\r')
LEANBACK=$(adb shell pm list features | grep -c "android.software.leanback$" || true)
WV=$(adb shell dumpsys webviewupdate | grep -m1 -i "Current WebView package" | sed 's/.*(//; s/).*//' | tr -d '\r')
res "device: $MODEL · Android $REL (API $SDK) · characteristics=$CHAR · leanback=$LEANBACK"
res "webview: ${WV:-unknown}"
if [ "$LEANBACK" != "1" ]; then res "FAIL: not an Android TV image (no android.software.leanback). Refusing to report TV results."; exit 1; fi
adb shell settings put global stay_on_while_plugged_in 7 >/dev/null 2>&1 || true
adb shell svc power stayon true >/dev/null 2>&1 || true

# ---------- 2. Install and launch ----------
log "install $(sha256sum apk/BOWZR.apk | cut -c1-16)…"
adb install -r -g apk/BOWZR.apk > "$OUT/install.txt" 2>&1 || { res "FAIL: install: $(tail -1 "$OUT/install.txt")"; exit 1; }
res "install: $(tail -1 "$OUT/install.txt") · $(adb shell dumpsys package $PKG | grep -m1 versionName | tr -d ' \r')"
adb logcat -c
(adb logcat -v time > "$OUT/logcat.txt" 2>&1 &)
adb shell am start -W -n "$ACT" > "$OUT/launch.txt" 2>&1
res "launch: $(grep -E 'TotalTime|WaitTime' "$OUT/launch.txt" | tr -d '\r' | tr '\n' ' ')"
sleep 6; shot 01-first-launch; texts 01-first-launch
grep -q "Welcome" "$OUT/ui-01-first-launch.txt" && { key ok; log "welcome dismissed with OK"; }
[ "$(top)" = "$ACT" ] && res "PASS launcher activity in front" || { res "FAIL: BOWZR not in front after launch ($(top))"; FAIL=1; }

# Shield downloads its lists ~3 s after start and compiles them; give it time once.
log "waiting 75 s for Shield list download + compile"; sleep 75

# ---------- 3. D-pad: Settings › BOWZR Shield › Record popup decisions ----------
trace_on() {
  key menu; sleep 1
  $UI goto "Settings" 30 | tee -a "$OUT/steps.log"; sleep 1.5
  $UI goto "Shield" 30 | tee -a "$OUT/steps.log"; sleep 1.5
  $UI goto "Record popup decisions" 60 | tee -a "$OUT/steps.log"; sleep 1
  texts 02-shield-settings; shot 02-shield-settings
  grep -q "Recording" "$OUT/ui-02-shield-settings.txt" && res "PASS diagnostics recording on (D-pad)" || { res "WARN: could not confirm 'Recording'"; }
  for i in 1 2 3 4; do key back; done; sleep 1
}
report() { # $1 = label. Pause media, D-pad to Save report, pull it.
  key pause; sleep 1
  key menu; sleep 1
  $UI goto "Settings" 30 >> "$OUT/steps.log"; sleep 1.5
  $UI goto "Shield" 30 >> "$OUT/steps.log"; sleep 1.5
  $UI goto "Save report to Downloads" 80 >> "$OUT/steps.log"; sleep 2
  local f; f=$(adb shell ls -t /sdcard/Download/ 2>/dev/null | tr -d '\r' | grep -m1 bowzr-diagnostics)
  if [ -n "$f" ]; then adb pull "/sdcard/Download/$f" "$OUT/bowzr-report-$1.txt" >/dev/null; res "report $1: $(grep -m1 '^Tabs' "$OUT/bowzr-report-$1.txt")"
  else res "WARN: no diagnostics report saved for $1"; fi
  for i in 1 2 3 4; do key back; done; sleep 1
}
trace_on

# ---------- 4. Hands-off watch: screenshots, foreground app, page state ----------
watch() { # $1 = label, $2 = seconds
  local n=0 t0; t0=$(date +%s); local away=0
  adb shell screenrecord --time-limit 170 --bit-rate 2000000 "/sdcard/rec-$1.mp4" >/dev/null 2>&1 &
  while [ $(( $(date +%s) - t0 )) -lt "$2" ]; do
    sleep 20; n=$((n+1))
    local tp; tp=$(top)
    if [ "$tp" != "$ACT" ] && [ "$tp" != "$PKG/.media.PlayerActivity" ]; then away=$((away+1)); log "$1 +$(( $(date +%s) - t0 ))s: FOREGROUND IS $tp"; shot "$1-away-$n"; fi
    [ $((n % 3)) -eq 0 ] && shot "$1-$(printf %03d $(( $(date +%s) - t0 )))"
  done
  sleep 2; adb pull "/sdcard/rec-$1.mp4" "$OUT/rec-$1.mp4" >/dev/null 2>&1 || true
  texts "$1-end"; shot "$1-end"
  [ "$away" = "0" ] && res "PASS $1: BOWZR stayed in front for $2 s (no other app/activity)" || { res "FAIL $1: another app/activity was in front $away time(s)"; FAIL=1; }
}

fixture_result() { # read the test page's own counters from the WebView accessibility tree
  local s; s=$(grep -m1 -E "Video played|Not started" "$OUT/ui-$1-end.txt" 2>/dev/null)
  res "page $1: ${s:-(page summary not readable)}"
  echo "$s" | grep -q "windows created: 0" && res "PASS $1: page reports 0 windows created" || { echo "$s" | grep -q "windows created" && { res "FAIL $1: page created windows"; FAIL=1; }; }
  grep -q "BOWZR popup torture test" "$OUT/ui-$1-end.txt" && res "PASS $1: still on the test page (no redirect)" || { res "FAIL $1: test page not on screen at the end (redirected?)"; FAIL=1; }
}

if [ "$SUITE" = "smoke" ] || [ "$SUITE" = "fixtures" ] || [ "$SUITE" = "full" ]; then
  SECS=$(( MIN * 60 )); [ "$SUITE" = "smoke" ] && SECS=90
  log "fixture: inline playback, hands off for $SECS s"
  open_url "$FIX"; sleep 12; shot fx-inline-start; texts fx-inline-start
  grep -q "Video played" "$OUT/ui-fx-inline-start.txt" && res "PASS video autoplayed on the fixture" || res "WARN: fixture video did not report playing yet"
  watch fx-inline "$SECS"; fixture_result fx-inline
  report fx-inline
fi

if [ "$SUITE" = "fixtures" ] || [ "$SUITE" = "full" ]; then
  log "fixture: website fullscreen (touch on the page's fullscreen button), hands off $(( MIN * 60 / 2 )) s"
  open_url "$FIX"; sleep 12
  $UI tap "Enter fullscreen" >> "$OUT/steps.log"; sleep 4; shot fx-fullscreen-start
  watch fx-fullscreen $(( MIN * 60 / 2 ))
  grep -q "fullscreen" "$OUT/ui-fx-fullscreen-end.txt" && res "PASS still fullscreen at the end" || res "WARN: not fullscreen at the end (or not readable)"
  fixture_result fx-fullscreen
  key back; sleep 2
  report fx-fullscreen

  log "fixture: BOWZR Player (native) via Video options"
  open_url "$FIX"; sleep 12
  key menu; sleep 1; $UI goto "Video options" 30 >> "$OUT/steps.log"; sleep 1.5; texts fx-videooptions
  $UI goto "Play in" 20 >> "$OUT/steps.log"; sleep 6; shot fx-player-start
  [ "$(top)" = "$PKG/.media.PlayerActivity" ] && res "PASS BOWZR Player opened from Video options (D-pad)" || res "WARN: BOWZR Player not in front ($(top))"
  watch fx-player $(( MIN * 60 / 2 ))
  key back; sleep 3; texts fx-player-after; shot fx-player-after
  grep -q "BOWZR popup torture test" "$OUT/ui-fx-player-after.txt" && res "PASS back from BOWZR Player to the same page" || { res "FAIL page changed while the BOWZR Player was in front"; FAIL=1; }
  report fx-player
fi

if [ "$SUITE" = "yomi" ] || [ "$SUITE" = "full" ]; then
  SECS=$(( MIN * 60 ))
  log "yomi.to: home page, hands off 120 s (the reported 'immediate' popup)"
  open_url "$YOMI_HOME"; sleep 15; shot yomi-home-start; texts yomi-home-start
  watch yomi-home 120
  log "yomi.to: episode page, one OK press on the player (cursor starts mid-screen), then hands off $SECS s"
  open_url "$YOMI_EP"; sleep 20; shot yomi-ep-loaded; texts yomi-ep-loaded
  key ok; sleep 8; shot yomi-ep-after-ok
  watch yomi-ep "$SECS"
  report yomi
fi

pkill -f "adb logcat" 2>/dev/null || true
grep -E "FATAL EXCEPTION|ANR in $PKG" -A8 "$OUT/logcat.txt" > "$OUT/crashes.txt" 2>/dev/null || true
[ -s "$OUT/crashes.txt" ] && { res "FAIL: crash/ANR in logcat (crashes.txt)"; FAIL=1; } || res "PASS no crash or ANR in logcat"
res "suite $SUITE: $([ $FAIL = 0 ] && echo PASSED || echo FAILED)"
exit $FAIL
