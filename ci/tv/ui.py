#!/usr/bin/env python3
"""Remote-control helpers for the BOWZR TV runtime test (runs on the CI host, talks to the emulator over adb).

  ui.py texts                 print visible texts (UI + WebView accessibility nodes)
  ui.py has TEXT              exit 0 if TEXT is on screen
  ui.py goto TEXT [MAX]       D-pad until the focused element contains TEXT, then OK (falls back to a tap, logged)
  ui.py focus                 print the focused element
  ui.py tap TEXT              touch the element (page buttons)
  ui.py key NAME...           send keys (up down left right ok back menu home play)
"""
import re, subprocess, sys, time, xml.etree.ElementTree as ET

KEYS = {"up": 19, "down": 20, "left": 21, "right": 22, "ok": 23, "back": 4, "menu": 82, "home": 3,
        "play": 85, "pause": 127, "enter": 66}


def adb(*a, timeout=40):
    return subprocess.run(["adb", *a], capture_output=True, text=True, timeout=timeout)


def key(name):
    adb("shell", "input", "keyevent", str(KEYS.get(name, name)))
    time.sleep(0.45)


def dump(tries=2):
    """uiautomator needs an idle screen; a playing video can keep it busy, so retry."""
    for i in range(tries):
        r = adb("shell", "uiautomator", "dump", "--compressed", "/sdcard/ui.xml", timeout=20)
        if "dumped" in (r.stdout + r.stderr):
            x = adb("exec-out", "cat", "/sdcard/ui.xml").stdout
            try:
                return ET.fromstring(x)
            except ET.ParseError:
                pass
        time.sleep(1.5)
    return None


def nodes(root):
    out = []
    if root is None:
        return out
    for n in root.iter("node"):
        b = re.findall(r"\d+", n.get("bounds", ""))
        if len(b) != 4:
            continue
        out.append({"text": (n.get("text") or "").strip(), "desc": (n.get("content-desc") or "").strip(),
                    "focused": n.get("focused") == "true", "cls": n.get("class", ""), "pkg": n.get("package", ""),
                    "b": tuple(int(v) for v in b)})
    return out


def label(n):
    return (n["text"] + " " + n["desc"]).strip()


def inside(inner, outer):
    return inner[0] >= outer[0] - 2 and inner[1] >= outer[1] - 2 and inner[2] <= outer[2] + 2 and inner[3] <= outer[3] + 2


def find(ns, text):
    t = text.lower()
    # Last match wins: overlays (quick menu, dialogs) are added after the screen behind them.
    exact = [n for n in ns if label(n).lower() == t]
    return (exact or [n for n in ns if t in label(n).lower()] or [None])[-1]


def goto(text, limit=40):
    last = None
    misses = 0
    for step in range(limit):
        root = dump()
        if root is None:  # screen never idle (video playing): stop wasting minutes
            misses += 1
            if misses >= 3:
                print(f"goto '{text}': screen never idle (playing video?), gave up after {step} moves")
                return 3
        ns = nodes(root)
        target = find(ns, text)
        focused = [n for n in ns if n["focused"]]
        f = focused[-1] if focused else None
        small = f is not None and (f["b"][2] - f["b"][0]) * (f["b"][3] - f["b"][1]) < 1920 * 1080 * 0.2  # not the page itself
        if f and (text.lower() in label(f).lower() or (small and any(text.lower() in label(n).lower() and inside(n["b"], f["b"]) for n in ns))):
            key("ok")
            print(f"goto '{text}': OK after {step} moves")
            return 0
        if target is None:
            direction = "down"
        elif f is None:
            direction = "down"
        else:
            ty = (target["b"][1] + target["b"][3]) / 2
            tx = (target["b"][0] + target["b"][2]) / 2
            if ty > f["b"][3]:
                direction = "down"
            elif ty < f["b"][1]:
                direction = "up"
            elif tx > f["b"][2]:
                direction = "right"
            else:
                direction = "left"
        print(f"  move {step}: focus='{label(f)[:40] if f else '-'}' target={'yes' if target else 'no'} → {direction}", file=sys.stderr)
        key(direction)
        last = target
    if last:
        b = last["b"]
        adb("shell", "input", "tap", str((b[0] + b[2]) // 2), str((b[1] + b[3]) // 2))
        time.sleep(0.8)
        print(f"goto '{text}': D-pad did not reach it in {limit} moves, FALLBACK tap (navigation finding)")
        return 2
    print(f"goto '{text}': not found on screen")
    return 1


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 1
    cmd = sys.argv[1]
    if cmd == "texts":
        seen = []
        for n in nodes(dump()):
            if label(n) and label(n) not in seen:
                seen.append(label(n))
        print("\n".join(seen))
        return 0
    if cmd == "has":
        return 0 if find(nodes(dump()), sys.argv[2]) else 1
    if cmd == "focus":
        f = [n for n in nodes(dump()) if n["focused"]]
        print(label(f[-1]) if f else "(nothing focused)")
        return 0
    if cmd == "goto":
        return goto(sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 40)
    if cmd == "tap":  # touch, for page elements the D-pad cursor can't target by name (logged as touch)
        n = find(nodes(dump()), sys.argv[2])
        if not n:
            print(f"tap '{sys.argv[2]}': not found"); return 1
        b = n["b"]; adb("shell", "input", "tap", str((b[0] + b[2]) // 2), str((b[1] + b[3]) // 2))
        print(f"tap '{sys.argv[2]}' (touch)"); return 0
    if cmd == "key":
        for k in sys.argv[2:]:
            key(k)
        return 0
    print(__doc__)
    return 1


if __name__ == "__main__":
    sys.exit(main())
