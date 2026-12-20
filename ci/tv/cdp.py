#!/usr/bin/env python3
"""DevTools recorder for a BOWZR *debug* build (release builds don't expose WebView debugging).

  cdp.py OUT_DIR SECONDS

Attaches to every BOWZR WebView page target over adb and records, as JSON lines in OUT_DIR/cdp.jsonl:
  window.open / link / form attempts (Page.windowOpen, Page.frameRequestedNavigation with disposition),
  navigations (Page.frameNavigated), JS dialogs, console messages, third-party script/document requests,
  and every 20 s a list of large fixed/absolute overlays in each frame it can reach. Stdlib only.
"""
import base64, json, os, random, re, socket, struct, subprocess, sys, time, urllib.request

OUT, SECS = sys.argv[1], int(sys.argv[2])
os.makedirs(OUT, exist_ok=True)
LOG = open(os.path.join(OUT, "cdp.jsonl"), "a", buffering=1)
PORT = 9333


def rec(kind, **kw):
    kw.update(t=round(time.time(), 1), kind=kind)
    LOG.write(json.dumps(kw)[:4000] + "\n")


class WS:
    def __init__(self, url):
        m = re.match(r"ws://([^:/]+):(\d+)(/.*)", url)
        self.s = socket.create_connection((m.group(1), int(m.group(2))), timeout=5)
        key = base64.b64encode(os.urandom(16)).decode()
        self.s.sendall((f"GET {m.group(3)} HTTP/1.1\r\nHost: {m.group(1)}:{m.group(2)}\r\nUpgrade: websocket\r\n"
                        f"Connection: Upgrade\r\nSec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
        buf = b""
        while b"\r\n\r\n" not in buf:
            buf += self.s.recv(4096)
        self.rest = buf.split(b"\r\n\r\n", 1)[1]
        self.n = 0

    def send(self, method, **params):
        self.n += 1
        data = json.dumps({"id": self.n, "method": method, "params": params}).encode()
        mask = os.urandom(4)
        hdr = bytes([0x81])
        L = len(data)
        hdr += bytes([0x80 | L]) if L < 126 else (bytes([0x80 | 126]) + struct.pack(">H", L) if L < 65536 else bytes([0x80 | 127]) + struct.pack(">Q", L))
        self.s.sendall(hdr + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))
        return self.n

    def _read(self, n):
        while len(self.rest) < n:
            chunk = self.s.recv(65536)
            if not chunk:
                raise ConnectionError("closed")
            self.rest += chunk
        out, self.rest = self.rest[:n], self.rest[n:]
        return out

    def recv(self):
        msg = b""
        while True:
            h = self._read(2)
            fin, op, L = h[0] & 0x80, h[0] & 0x0F, h[1] & 0x7F
            if L == 126:
                L = struct.unpack(">H", self._read(2))[0]
            elif L == 127:
                L = struct.unpack(">Q", self._read(8))[0]
            payload = self._read(L)
            if op == 8:
                raise ConnectionError("closed")
            if op in (0, 1, 2):
                msg += payload
                if fin:
                    return json.loads(msg)


# Logs how the page tries to open windows, in every frame, before its own scripts run (the wrappers look native).
PROBE = r"""(() => { const T = '[bz-probe]', H = location.host, ua = () => !!(navigator.userActivation && navigator.userActivation.isActive);
 const nat = (f, n) => { try { f.toString = () => 'function ' + n + '() { [native code] }'; } catch (e) {} return f; };
 const o = window.open; window.open = nat(function (u, n) { console.log(T, 'window.open', String(u).slice(0, 160), n || '', 'activation=' + ua(), H); return o.apply(this, arguments); }, 'open');
 const s = HTMLFormElement.prototype.submit; HTMLFormElement.prototype.submit = nat(function () { console.log(T, 'form.submit', String(this.action).slice(0, 160), this.target, 'activation=' + ua(), H); return s.apply(this, arguments); }, 'submit');
 const c = HTMLAnchorElement.prototype.click; HTMLAnchorElement.prototype.click = nat(function () { console.log(T, 'a.click', String(this.href).slice(0, 160), this.target, 'activation=' + ua(), H); return c.apply(this, arguments); }, 'click');
 document.addEventListener('click', e => console.log(T, 'click', 'trusted=' + e.isTrusted, (e.target && e.target.tagName) || '', H), true);
})()"""

OVERLAYS = r"""(() => { const out = []; const vw = innerWidth, vh = innerHeight;
 for (const el of document.querySelectorAll('body *')) { if (out.length > 12) break;
  const cs = getComputedStyle(el); if (cs.position !== 'fixed' && cs.position !== 'absolute') continue;
  const r = el.getBoundingClientRect(); if (r.width * r.height < vw * vh * 0.15) continue;
  if (cs.display === 'none' || cs.visibility === 'hidden') continue;
  out.push({tag: el.tagName, id: el.id, cls: String(el.className).slice(0, 60), z: cs.zIndex, op: cs.opacity,
            w: Math.round(r.width), h: Math.round(r.height), src: (el.src || el.href || '').slice(0, 120),
            text: (el.innerText || '').slice(0, 60)}); }
 return {url: location.href.slice(0, 160), overlays: out, iframes: [...document.querySelectorAll('iframe')].map(f => (f.src || 'srcdoc').slice(0, 120)).slice(0, 15)}; })()"""


def sock_name():
    r = subprocess.run(["adb", "shell", "cat", "/proc/net/unix"], capture_output=True, text=True).stdout
    m = re.findall(r"@(webview_devtools_remote_\d+)", r)
    return m[-1] if m else None


def targets():
    try:
        return json.load(urllib.request.urlopen(f"http://127.0.0.1:{PORT}/json/list", timeout=5))
    except Exception:
        return []


def main():
    end = time.time() + SECS
    conns, last_probe, forwarded = {}, 0, None
    while time.time() < end:
        name = sock_name()
        if name and name != forwarded:
            subprocess.run(["adb", "forward", f"tcp:{PORT}", f"localabstract:{name}"], capture_output=True)
            forwarded = name; rec("devtools", socket=name)
        for t in targets():
            if t.get("type") != "page" or t["id"] in conns or "webSocketDebuggerUrl" not in t:
                continue
            try:
                ws = WS(t["webSocketDebuggerUrl"].replace("localhost", "127.0.0.1"))
                for m in ("Page.enable", "Network.enable", "Runtime.enable"):
                    ws.send(m)
                ws.send("Page.addScriptToEvaluateOnNewDocument", source=PROBE)
                ws.s.settimeout(0.2)
                conns[t["id"]] = ws; rec("attach", url=t.get("url", "")[:160])
            except Exception as e:
                rec("attach-failed", err=str(e))
        for tid, ws in list(conns.items()):
            try:
                while True:
                    m = ws.recv()
                    meth, p = m.get("method"), m.get("params", {})
                    if meth == "Page.windowOpen":
                        rec("WINDOW.OPEN", tab=tid[:6], url=p.get("url"), gesture=p.get("userGesture"), features=p.get("windowFeatures"))
                    elif meth == "Page.frameRequestedNavigation":
                        rec("NAV.REQUEST", tab=tid[:6], url=p.get("url"), reason=p.get("reason"), disposition=p.get("disposition"), frame=p.get("frameId", "")[:6])
                    elif meth == "Page.frameNavigated":
                        f = p.get("frame", {}); rec("NAVIGATED", tab=tid[:6], url=f.get("url", "")[:200], main=not f.get("parentId"))
                    elif meth == "Page.javascriptDialogOpening":
                        rec("DIALOG", tab=tid[:6], type=p.get("type"), msg=p.get("message", "")[:120])
                    elif meth == "Runtime.consoleAPICalled":
                        rec("CONSOLE", tab=tid[:6], text=" ".join(str(a.get("value", a.get("description", "")))[:200] for a in p.get("args", [])))
                    elif meth == "Network.requestWillBeSent":
                        rq, ty = p.get("request", {}), p.get("type")
                        if ty in ("Script", "Document", "XHR", "Fetch", "Other") or p.get("redirectResponse"):
                            rec("REQ", tab=tid[:6], type=ty, url=rq.get("url", "")[:200], init=(p.get("initiator") or {}).get("type"),
                                redirect=bool(p.get("redirectResponse")))
                    elif meth == "Network.loadingFailed" and p.get("blockedReason") is None and p.get("errorText"):
                        rec("REQ.FAILED", tab=tid[:6], err=p.get("errorText"))
                    elif "result" in m and m.get("id", 0) >= 1000:
                        rec("OVERLAYS", tab=tid[:6], value=(m["result"].get("result") or {}).get("value"))
            except socket.timeout:
                pass
            except Exception as e:
                rec("detach", tab=tid[:6], err=str(e)); conns.pop(tid, None)
        if time.time() - last_probe > 20:
            last_probe = time.time()
            for ws in conns.values():
                try:
                    ws.n = max(ws.n, 999); ws.send("Runtime.evaluate", expression=OVERLAYS, returnByValue=True)
                except Exception:
                    pass
        time.sleep(0.3)
    rec("end", attached=len(conns))


if __name__ == "__main__":
    main()
