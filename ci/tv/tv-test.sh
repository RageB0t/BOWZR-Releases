#!/usr/bin/env bash
# BOWZR Android TV runtime test. Runs inside reactivecircus/android-emulator-runner (adb on PATH, emulator booted).
#   tv-test.sh SUITE MINUTES
#   SUITE: smoke | fixtures | yomi | full      MINUTES: hands-off playback per page (fixtures / yomi)
# Writes everything to out/: steps.log, results.txt, shots/*.png, logcat.txt, bowzr-report-*.txt, ui-*.txt, rec-*.mp4
set -u
SUITE="${1:-smoke}"; MIN="${2:-10}"
PKG=app.marquee.tv   # becomes app.marquee.tv.debug for a debug build (DevTools recorder on)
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
top() { adb shell dumpsys activity activities 2>/dev/null | grep -m1 -E "topResumedActivity|mResumedActivity" | sed 's/.*{//; s/}.*//' | awk '{print $3}' | sed "s#/\.#/app.marquee.tv.#"; }
ours() { case "$(top)" in "$PKG/"*) return 0;; esac; return 1; }
cdp_start() { [ "$DEBUG" = 1 ] && { python3 "$HERE/cdp.py" "$OUT/cdp-$1" "$2" > /dev/null 2>&1 & } ; true; }
texts() { $UI texts > "$OUT/ui-$1.txt" 2>/dev/null || true; }
OPENED=0   # every VIEW intent opens one tab; any tab beyond these was opened by a page
open_url() { OPENED=$((OPENED+1)); adb shell am start -W -a android.intent.action.VIEW -d "$1" -n "$ACT" >/dev/null; }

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
adb shell pm list packages | grep -q "package:app.marquee.tv.debug" && PKG=app.marquee.tv.debug
ACT="$PKG/app.marquee.tv.ui.MainActivity"
DEBUG=0; [ "$PKG" = "app.marquee.tv.debug" ] && DEBUG=1 && res "debug build: DevTools recorder enabled (diagnosis only, not an acceptance result)"
res "install: $(tail -1 "$OUT/install.txt") · $(adb shell dumpsys package $PKG | grep -m1 versionName | tr -d ' \r')"
adb logcat -c
(adb logcat -v time > "$OUT/logcat.txt" 2>&1 &)
adb shell am start -W -n "$ACT" > "$OUT/launch.txt" 2>&1
res "launch: $(grep -E 'TotalTime|WaitTime' "$OUT/launch.txt" | tr -d '\r' | tr '\n' ' ')"
sleep 6; shot 01-first-launch; texts 01-first-launch
grep -q "Welcome" "$OUT/ui-01-first-launch.txt" && { key ok; log "welcome dismissed with OK"; }
ours && res "PASS launcher activity in front" || { res "FAIL: BOWZR not in front after launch ($(top))"; FAIL=1; }

# Shield downloads its lists ~3 s after start and compiles them; give it time once.
log "waiting 75 s for Shield list download + compile"; sleep 75

# ---------- 3. D-pad: Settings › BOWZR Shield › Record popup decisions ----------
menu() { # open the quick menu (retry once if the page swallowed the key)
  key menu; sleep 1.2
  $UI has "Exit" || { key back; sleep 0.5; key menu; sleep 1.2; }
}
shield_settings() { # D-pad: quick menu › Settings › BOWZR Shield, then into the options pane
  menu
  $UI goto "Settings" 30 >> "$OUT/steps.log" 2>> "$OUT/focus.log"; sleep 1.5
  $UI goto "BOWZR Shield" 30 >> "$OUT/steps.log" 2>> "$OUT/focus.log"; sleep 1.5
  key right; sleep 0.8
}
trace_on() {
  # Quick menu from Home: D-pad check (finding in run 50650196431: focus did not reach Settings from Home).
  menu
  $UI goto "Settings" 30 >> "$OUT/steps.log" 2>> "$OUT/focus.log"; local rc=$?
  [ $rc = 0 ] && res "PASS D-pad reaches Settings in the quick menu from Home" || res "FAIL D-pad could not reach Settings in the quick menu from Home (rc $rc, see focus.log)"
  for i in 1 2 3 4; do key back; done; sleep 1
  # Then the real path, from a page.
  open_url "https://example.org/"; sleep 8
  shield_settings
  $UI goto "Record popup decisions" 60 >> "$OUT/steps.log" 2>> "$OUT/focus.log"; sleep 1
  texts 02-shield-settings; shot 02-shield-settings
  grep -q "Recording" "$OUT/ui-02-shield-settings.txt" && res "PASS diagnostics recording on (D-pad)" || { res "WARN: could not confirm 'Recording'"; }
  for i in 1 2 3 4; do key back; done; sleep 1
}
report() { # $1 = label, $2 = host the tab must still be on. Pause media, D-pad to Save report, pull it.
  key pause; sleep 1
  shield_settings
  $UI goto "Save report to Downloads" 80 >> "$OUT/steps.log" 2>> "$OUT/focus.log"; sleep 2
  local f; f=$(adb shell ls -t /sdcard/Download/ 2>/dev/null | tr -d '\r' | grep -m1 bowzr-diagnostics)
  if [ -n "$f" ]; then adb pull "/sdcard/Download/$f" "$OUT/bowzr-report-$1.txt" >/dev/null; adb shell rm "/sdcard/Download/$f"
    res "report $1: $(grep -m1 '^Tabs' "$OUT/bowzr-report-$1.txt") · $(grep -m1 '^Current site' "$OUT/bowzr-report-$1.txt")"
    if [ -n "${2:-}" ]; then grep -m1 '^Current site' "$OUT/bowzr-report-$1.txt" | grep -q "Shield: ${2}:" && res "PASS $1: tab still on $2" || { res "FAIL $1: tab left $2 (redirect) — $(grep -m1 '^Current site' "$OUT/bowzr-report-$1.txt" | cut -c1-80)"; FAIL=1; }; fi
    grep -m1 '^Tabs' "$OUT/bowzr-report-$1.txt" | grep -q "^Tabs: $OPENED open" && res "PASS $1: $OPENED tab(s), all opened by the test" || { res "FAIL $1: tab count is not $OPENED (a page opened a tab?)"; FAIL=1; }
  else res "WARN: no diagnostics report saved for $1"; fi
  for i in 1 2 3 4; do key back; done; sleep 1
}
trace_on

# ---------- 4. Hands-off watch: screenshots, foreground app, page state ----------
PRESS_EVERY="${PRESS_EVERY:-0}"   # seconds between OK presses on the player during yomi playback (0 = hands off)
watch() { # $1 = label, $2 = seconds, $3 = press OK every N s (optional)
  local n=0 t0; t0=$(date +%s); local away=0 every="${3:-0}" nextp; nextp=$(( t0 + ${3:-0} ))
  adb shell screenrecord --time-limit 170 --bit-rate 2000000 "/sdcard/rec-$1.mp4" >/dev/null 2>&1 &
  while [ $(( $(date +%s) - t0 )) -lt "$2" ]; do
    sleep 20; n=$((n+1))
    timeout 15 adb shell true >/dev/null 2>&1 || { res "INFRA FAIL: the emulator stopped responding during $1 (not a BOWZR result; re-run)"; echo "suite $SUITE: INFRA FAILURE" >> "$OUT/results.txt"; exit 3; }
    if [ "$every" -gt 0 ] && [ "$(date +%s)" -ge "$nextp" ]; then
      key ok; log "$1 +$(( $(date +%s) - t0 ))s: OK pressed on the player"; sleep 5; shot "$1-press-$n"; nextp=$(( $(date +%s) + every ))
    fi
    local tp; tp=$(top)
    if ! ours; then away=$((away+1)); log "$1 +$(( $(date +%s) - t0 ))s: FOREGROUND IS $tp"; shot "$1-away-$n"; fi
    [ $((n % 3)) -eq 0 ] && shot "$1-$(printf %03d $(( $(date +%s) - t0 )))"
  done
  sleep 2; adb pull "/sdcard/rec-$1.mp4" "$OUT/rec-$1.mp4" >/dev/null 2>&1 || true
  texts "$1-end"; shot "$1-end"
  [ "$away" = "0" ] && res "PASS $1: BOWZR stayed in front for $2 s (no other app/activity)" || { res "FAIL $1: another app/activity was in front $away time(s)"; FAIL=1; }
}

fixture_result() { # read the test page's own counters from the WebView accessibility tree
  local s; s=$(grep -m1 -E "Video played|Not started" "$OUT/ui-$1-end.txt" 2>/dev/null)
  res "page $1: ${s:-(page summary not readable)}"
  if echo "$s" | grep -q "windows created: 0"; then res "PASS $1: page reports 0 windows created"
  elif echo "$s" | grep -q "windows created"; then res "FAIL $1: page created windows"; FAIL=1
  else res "FAIL $1: the page's own counters were not readable, so this mode is not verified"; FAIL=1; fi
  grep -q "BOWZR popup torture test" "$OUT/ui-$1-end.txt" && res "PASS $1: still on the test page (no redirect)" || { res "FAIL $1: test page not on screen at the end (redirected?)"; FAIL=1; }
}

if [ "$SUITE" = "smoke" ] || [ "$SUITE" = "fixtures" ] || [ "$SUITE" = "full" ]; then
  SECS=$(( MIN * 60 )); [ "$SUITE" = "smoke" ] && SECS=90
  log "fixture: inline playback, hands off for $SECS s"
  open_url "$FIX"; sleep 12; shot fx-inline-start; texts fx-inline-start
  grep -q "Video played" "$OUT/ui-fx-inline-start.txt" && res "PASS video autoplayed on the fixture" || res "WARN: fixture video did not report playing yet"
  watch fx-inline "$SECS"; fixture_result fx-inline
  report fx-inline rageb0t.github.io
fi

if [ "$SUITE" = "fixtures" ] || [ "$SUITE" = "full" ]; then
  log "fixture: website fullscreen (touch on the page's fullscreen button), hands off $(( MIN * 60 / 2 )) s"
  open_url "$FIX"; sleep 12
  $UI tap "Enter fullscreen" >> "$OUT/steps.log"; sleep 4; shot fx-fullscreen-start
  watch fx-fullscreen $(( MIN * 60 / 2 ))
  grep -q "fullscreen" "$OUT/ui-fx-fullscreen-end.txt" && res "PASS still fullscreen at the end" || res "WARN: not fullscreen at the end (or not readable)"
  fixture_result fx-fullscreen
  key back; sleep 2
  report fx-fullscreen rageb0t.github.io

  log "fixture: BOWZR Player (native) via Video options"
  open_url "$FIX"; sleep 12
  menu; $UI goto "Video options" 30 >> "$OUT/steps.log"; sleep 1.5; texts fx-videooptions
  $UI goto "Play in" 20 >> "$OUT/steps.log"; sleep 6; shot fx-player-start
  top | grep -q PlayerActivity && res "PASS BOWZR Player opened from Video options (D-pad)" || res "WARN: BOWZR Player not in front ($(top))"
  watch fx-player $(( MIN * 60 / 2 ))
  key back; sleep 3; texts fx-player-after; shot fx-player-after
  grep -q "BOWZR popup torture test" "$OUT/ui-fx-player-after.txt" && res "PASS back from BOWZR Player to the same page" || { res "FAIL page changed while the BOWZR Player was in front"; FAIL=1; }
  report fx-player rageb0t.github.io
fi

if [ "$SUITE" = "yomi" ] || [ "$SUITE" = "full" ]; then
  SECS=$(( MIN * 60 ))
  if [ "$DEBUG" = 0 ] && [ "${SITE_MODE:-default}" = shield-off ]; then
    # Release build: turn Shield off for yomi.to through the UI (Shield button › Shield on this site), as a user could.
    open_url "$YOMI_HOME"; sleep 15
    menu; $UI goto "Shield ·" 30 >> "$OUT/steps.log" 2>> "$OUT/focus.log"; sleep 1.5
    $UI goto "Shield on this site" 30 >> "$OUT/steps.log" 2>> "$OUT/focus.log"; sleep 1
    texts site-shield; shot site-shield
    grep -A2 "Shield on this site" "$OUT/ui-site-shield.txt" | grep -q "^Off" || { $UI goto "Shield on this site" 5 >> "$OUT/steps.log"; sleep 1; texts site-shield; }
    res "site setting via D-pad: Shield on this site = $(grep -A1 'Shield on this site' "$OUT/ui-site-shield.txt" | tail -1)"
    for i in 1 2 3; do key back; done; sleep 1
  fi
  if [ "$DEBUG" = 1 ] && [ "${SITE_MODE:-default}" != default ]; then
    adb shell am start -n "$ACT" --es ci_site yomi.to --es ci_mode "$SITE_MODE" >/dev/null; sleep 2
    res "debug: yomi.to site setting forced to '$SITE_MODE' (as a user could have set it)"
  fi
  cdp_start yomi $(( 120 + SECS + 150 ))   # DevTools recorder from before the first page load
  log "yomi.to: home page, hands off 120 s (the reported 'immediate' popup)"
  open_url "$YOMI_HOME"; sleep 15; shot yomi-home-start; texts yomi-home-start
  watch yomi-home 120
  log "yomi.to: episode page, one OK press on the player (cursor starts mid-screen), then hands off $SECS s"
  open_url "$YOMI_EP"; sleep 20; shot yomi-ep-loaded; texts yomi-ep-loaded
  key ok; sleep 8; shot yomi-ep-after-ok
  watch yomi-ep "$SECS" "$PRESS_EVERY"
  report yomi yomi.to
fi

pkill -f "adb logcat" 2>/dev/null || true
grep -E "FATAL EXCEPTION|ANR in $PKG" -A8 "$OUT/logcat.txt" > "$OUT/crashes.txt" 2>/dev/null || true
[ -s "$OUT/crashes.txt" ] && { res "FAIL: crash/ANR in logcat (crashes.txt)"; FAIL=1; } || res "PASS no crash or ANR in logcat"
res "suite $SUITE: $([ $FAIL = 0 ] && echo PASSED || echo FAILED)"
exit $FAIL
