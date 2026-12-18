"""
skYCam core: приём кадров с телефона, виртуальная камера, API для окна программы.

Порты:
  8080  — приложение skYCam на айфоне (ws://)
  8443  — браузер телефона (https://, запасной режим)
  127.0.0.1:<случайный> — интерфейс программы на ПК (только локально)
"""

import asyncio
import datetime
import ipaddress
import json
import os
import socket
import ssl
import sys
import threading
import time
from pathlib import Path

import cv2
import numpy as np
from aiohttp import WSMsgType, web

VERSION = "1.1"
BASE = Path(getattr(sys, "_MEIPASS", Path(__file__).resolve().parent))
DATA = Path(os.environ.get("APPDATA") or Path.home() / ".config") / "skYCam"

DEFAULTS = {
    "width": 1280, "height": 720, "fps": 30,
    "mode": "fit",        # fit — вписать, fill — заполнить
    "mirror": False,
    "rotate": 0,          # 0 / 90 / 180 / 270
    "video_on": True,
}
RESOLUTIONS = {"720p": (1280, 720), "1080p": (1920, 1080), "480p": (854, 480)}


def log(*a):
    try:
        print(*a, flush=True)
    except Exception:
        pass


# ───────────────────────── сеть ─────────────────────────

def local_ips():
    ips = []
    try:
        s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        s.connect(("8.8.8.8", 80))
        ips.append(s.getsockname()[0])
        s.close()
    except OSError:
        pass
    try:
        for ip in socket.gethostbyname_ex(socket.gethostname())[2]:
            if ip not in ips:
                ips.append(ip)
    except OSError:
        pass
    ips = [ip for ip in ips if not ip.startswith(("127.", "169.254."))]
    return ips or ["127.0.0.1"]


def free_port():
    s = socket.socket()
    s.bind(("127.0.0.1", 0))
    p = s.getsockname()[1]
    s.close()
    return p


def ensure_cert(folder: Path, ips):
    from cryptography import x509
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import rsa
    from cryptography.x509.oid import NameOID

    folder.mkdir(parents=True, exist_ok=True)
    crt, key, tag = folder / "cert.pem", folder / "key.pem", folder / "ips.txt"
    want = ",".join(sorted(ips))
    if crt.exists() and key.exists() and tag.exists() and tag.read_text() == want:
        return crt, key
    k = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "skYCam")])
    san = [x509.DNSName("localhost")] + [x509.IPAddress(ipaddress.ip_address(i)) for i in ips]
    now = datetime.datetime.now(datetime.timezone.utc)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name)
            .public_key(k.public_key()).serial_number(x509.random_serial_number())
            .not_valid_before(now - datetime.timedelta(days=1))
            .not_valid_after(now + datetime.timedelta(days=800))
            .add_extension(x509.SubjectAlternativeName(san), critical=False)
            .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
            .sign(k, hashes.SHA256()))
    key.write_bytes(k.private_bytes(serialization.Encoding.PEM,
                                    serialization.PrivateFormat.TraditionalOpenSSL,
                                    serialization.NoEncryption()))
    crt.write_bytes(cert.public_bytes(serialization.Encoding.PEM))
    tag.write_text(want)
    return crt, key


def device_label(ua: str):
    u = ua.lower()
    if "skycam" in u or "dinocam" in u or "cfnetwork" in u or "darwin" in u:
        return "iPhone", "app"
    if "iphone" in u or "ipad" in u:
        return "iPhone", "browser"
    if "android" in u:
        return "Android", "browser"
    return "Телефон", "browser"


# ───────────────────────── картинки ─────────────────────────

def fit_frame(img, W, H, mode):
    h, w = img.shape[:2]
    if (w, h) == (W, H):
        return img
    if mode == "fill":
        s = max(W / w, H / h)
        r = cv2.resize(img, (max(W, round(w * s)), max(H, round(h * s))),
                       interpolation=cv2.INTER_AREA if s < 1 else cv2.INTER_LINEAR)
        y, x = (r.shape[0] - H) // 2, (r.shape[1] - W) // 2
        return r[y:y + H, x:x + W]
    s = min(W / w, H / h)
    nw, nh = max(1, round(w * s)), max(1, round(h * s))
    r = cv2.resize(img, (nw, nh), interpolation=cv2.INTER_AREA if s < 1 else cv2.INTER_LINEAR)
    out = np.zeros((H, W, 3), np.uint8)
    y, x = (H - nh) // 2, (W - nw) // 2
    out[y:y + nh, x:x + nw] = r
    return out


def placeholder(W, H, title, sub):
    """Заставка для виртуальной камеры, когда нет картинки."""
    img = np.zeros((H, W, 3), np.uint8)
    # мягкий зелёный градиент
    g = np.linspace(0, 1, H, dtype=np.float32)[:, None]
    img[:, :, 0] = (16 + 6 * g).astype(np.uint8)
    img[:, :, 1] = (24 + 14 * (1 - g)).astype(np.uint8)
    img[:, :, 2] = (14 + 4 * g).astype(np.uint8)
    cx, cy = W // 2, H // 2 - H // 10
    r = H // 9
    cv2.circle(img, (cx, cy), r, (60, 110, 70), -1, cv2.LINE_AA)
    # значок камеры
    bw, bh = int(r * 1.1), int(r * 0.7)
    cv2.rectangle(img, (cx - bw // 2, cy - bh // 2), (cx + bw // 2, cy + bh // 2), (140, 220, 111), -1, cv2.LINE_AA)
    cv2.circle(img, (cx, cy), int(bh * 0.32), (60, 110, 70), -1, cv2.LINE_AA)
    sc = H / 720
    for txt, size, col, dy in ((title, 1.3 * sc, (235, 245, 238), r + int(70 * sc)),
                               (sub, 0.75 * sc, (150, 175, 158), r + int(115 * sc))):
        (tw, _), _ = cv2.getTextSize(txt, cv2.FONT_HERSHEY_DUPLEX, size, 1)
        cv2.putText(img, txt, (cx - tw // 2, cy + dy), cv2.FONT_HERSHEY_DUPLEX, size, col, 1, cv2.LINE_AA)
    return img


# ───────────────────────── ядро ─────────────────────────

class Core:
    def __init__(self, app_port=8080, https_port=8443, use_vcam=True, backend=None):
        self.app_port, self.https_port = app_port, https_port
        self.ui_port = free_port()
        self.use_vcam, self.backend = use_vcam, backend
        self.ips = local_ips()
        self.settings = dict(DEFAULTS)
        self._load_settings()

        self.lock = threading.Lock()
        self.frame = None
        self.frame_ts = 0.0
        self.frame_seq = 0
        self.rx_count = 0
        self.rx_fps = 0

        self.clients = {}          # id -> info
        self.vcam = {"ok": False, "device": "", "error": "", "starting": use_vcam}
        self.errors = []
        self.preview_jpeg = None
        self.preview_seq = 0

        self.ready = threading.Event()
        self.stopping = threading.Event()
        self.loop = None
        self.zc = None

    # ── настройки ──
    def _load_settings(self):
        try:
            data = json.loads((DATA / "settings.json").read_text(encoding="utf-8"))
            for k in DEFAULTS:
                if k in data:
                    self.settings[k] = type(DEFAULTS[k])(data[k])
        except Exception:
            pass

    def _save_settings(self):
        try:
            DATA.mkdir(parents=True, exist_ok=True)
            (DATA / "settings.json").write_text(json.dumps(self.settings), encoding="utf-8")
        except Exception:
            pass

    def update_settings(self, patch: dict):
        s = dict(self.settings)
        if "resolution" in patch and patch["resolution"] in RESOLUTIONS:
            s["width"], s["height"] = RESOLUTIONS[patch["resolution"]]
        if "fps" in patch and int(patch["fps"]) in (15, 24, 30, 60):
            s["fps"] = int(patch["fps"])
        if patch.get("mode") in ("fit", "fill"):
            s["mode"] = patch["mode"]
        if "rotate" in patch and int(patch["rotate"]) in (0, 90, 180, 270):
            s["rotate"] = int(patch["rotate"])
        for b in ("mirror", "video_on"):
            if b in patch:
                s[b] = bool(patch[b])
        self.settings = s
        self._save_settings()
        return s

    # ── кадры ──
    def put_jpeg(self, data: bytes, cid=None) -> bool:
        img = cv2.imdecode(np.frombuffer(data, np.uint8), cv2.IMREAD_COLOR)
        if img is None:
            return False
        with self.lock:
            self.frame, self.frame_ts = img, time.time()
            self.frame_seq += 1
            self.rx_count += 1
            if cid in self.clients:
                c = self.clients[cid]
                c["last"] = self.frame_ts
                c["count"] += 1
                c["size"] = f"{img.shape[1]}×{img.shape[0]}"
        return True

    def live(self):
        return self.frame is not None and time.time() - self.frame_ts < 2.0

    # ── запуск/остановка ──
    def start(self):
        DATA.mkdir(parents=True, exist_ok=True)
        threading.Thread(target=self._run_server, daemon=True, name="server").start()
        threading.Thread(target=self._output_loop, daemon=True, name="output").start()
        self._advertise()

    def stop(self):
        self.stopping.set()
        if self.zc:
            try:
                self.zc.unregister_all_services()
                self.zc.close()
            except Exception:
                pass

    def _advertise(self):
        try:
            from zeroconf import ServiceInfo, Zeroconf
            name = (socket.gethostname() or "PC")[:40]
            self.zc = Zeroconf()
            info = ServiceInfo(
                "_skycam._tcp.local.", f"skYCam {name}._skycam._tcp.local.",
                addresses=[socket.inet_aton(ip) for ip in self.ips], port=self.app_port,
                properties={"ip": self.ips[0], "port": str(self.app_port)},
                server=f"skycam-{name.lower().replace(' ', '-')}.local.")
            self.zc.register_service(info)
        except Exception as e:
            self.errors.append(f"Автопоиск не работает: {e}")

    # ── виртуальная камера + превью ──
    def _output_loop(self):
        cam, cam_key, last_try = None, None, 0.0
        cached, cached_key = None, None
        idle_cache, last_preview, stat_t = {}, 0.0, time.time()

        while not self.stopping.is_set():
            s = self.settings
            W, H, fps = s["width"], s["height"], s["fps"]
            key = (W, H, fps)

            if self.use_vcam and key != cam_key and time.time() - last_try > 4:
                last_try = time.time()
                if cam is not None:
                    try:
                        cam.close()
                    except Exception:
                        pass
                    cam = None
                try:
                    import pyvirtualcam
                    cam = pyvirtualcam.Camera(width=W, height=H, fps=fps,
                                              fmt=pyvirtualcam.PixelFormat.BGR, backend=self.backend)
                    cam_key = key
                    self.vcam = {"ok": True, "device": cam.device, "error": "", "starting": False}
                except Exception as e:
                    cam, cam_key = None, None
                    self.vcam = {"ok": False, "device": "", "error": str(e), "starting": False}

            frame, seq = self.frame, self.frame_seq
            if not s["video_on"]:
                k = ("paused", W, H)
                out = idle_cache.get(k)
                if out is None:
                    out = idle_cache[k] = placeholder(W, H, "Video paused", "skYCam")
            elif not self.live():
                k = ("idle", W, H)
                out = idle_cache.get(k)
                if out is None:
                    out = idle_cache[k] = placeholder(W, H, "Waiting for phone...", f"skYCam  -  {self.ips[0]}")
            else:
                ck = (seq, W, H, s["mode"], s["mirror"], s["rotate"])
                if ck != cached_key:
                    img = frame
                    if s["rotate"] == 90:
                        img = cv2.rotate(img, cv2.ROTATE_90_CLOCKWISE)
                    elif s["rotate"] == 180:
                        img = cv2.rotate(img, cv2.ROTATE_180)
                    elif s["rotate"] == 270:
                        img = cv2.rotate(img, cv2.ROTATE_90_COUNTERCLOCKWISE)
                    if s["mirror"]:
                        img = cv2.flip(img, 1)
                    cached, cached_key = fit_frame(img, W, H, s["mode"]), ck
                out = cached

            if cam is not None:
                try:
                    cam.send(out)
                except Exception as e:
                    self.vcam = {"ok": False, "device": "", "error": str(e), "starting": False}
                    cam, cam_key = None, None

            now = time.time()
            if now - last_preview >= 1 / 20:
                last_preview = now
                pw = 960
                ph = round(out.shape[0] * pw / out.shape[1])
                small = cv2.resize(out, (pw, ph), interpolation=cv2.INTER_AREA)
                ok, jpg = cv2.imencode(".jpg", small, [cv2.IMWRITE_JPEG_QUALITY, 78])
                if ok:
                    self.preview_jpeg, self.preview_seq = jpg.tobytes(), self.preview_seq + 1

            if now - stat_t >= 1.0:
                with self.lock:
                    self.rx_fps, self.rx_count = self.rx_count, 0
                    for c in self.clients.values():
                        c["fps"], c["count"] = c["count"], 0
                    for cid in [k for k, c in self.clients.items() if c["kind"] == "http" and now - c["last"] > 3]:
                        del self.clients[cid]
                stat_t = now

            if cam is not None:
                cam.sleep_until_next_frame()
            else:
                time.sleep(1 / fps)

        if cam is not None:
            cam.close()

    # ── состояние для интерфейса ──
    def state(self):
        s = self.settings
        res = next((k for k, v in RESOLUTIONS.items() if v == (s["width"], s["height"])), f'{s["width"]}x{s["height"]}')
        with self.lock:
            clients = [{
                "id": str(cid), "label": c["label"], "kind": c["kind"], "ip": c["ip"],
                "since": c["since"], "fps": c.get("fps", 0), "size": c.get("size", ""),
                "active": time.time() - c["last"] < 2.0,
            } for cid, c in self.clients.items()]
        return {
            "version": VERSION,
            "live": self.live(),
            "rx_fps": self.rx_fps,
            "frame": f"{self.frame.shape[1]}×{self.frame.shape[0]}" if self.frame is not None else "",
            "clients": clients,
            "vcam": self.vcam,
            "ips": self.ips,
            "app_port": self.app_port,
            "https_url": f"https://{self.ips[0]}:{self.https_port}",
            "settings": {**s, "resolution": res},
            "errors": self.errors[-3:],
            "host": socket.gethostname(),
        }

    # ── сервер ──
    def _run_server(self):
        self.loop = asyncio.new_event_loop()
        asyncio.set_event_loop(self.loop)
        try:
            self.loop.run_until_complete(self._serve())
        except Exception as e:
            self.errors.append(f"Сервер: {e}")
        self.ready.set()
        self.loop.run_forever()

    async def _serve(self):
        MAX = 20 * 1024 * 1024
        phone_html = (BASE / "phone.html").read_bytes()
        ui_html = (BASE / "ui.html").read_bytes()

        # --- телефон ---
        pub = web.Application(client_max_size=MAX)

        async def phone_index(_):
            return web.Response(body=phone_html, content_type="text/html", charset="utf-8",
                                headers={"Cache-Control": "no-store"})

        async def ping(_):
            return web.json_response({"ok": True, "name": "skYCam", "version": VERSION})

        async def frame_post(request):
            ip = request.remote or "?"
            cid = f"http:{ip}"
            with self.lock:
                if cid not in self.clients:
                    label, _ = device_label(request.headers.get("User-Agent", ""))
                    self.clients[cid] = {"label": label, "kind": "http", "ip": ip, "since": time.time(),
                                         "last": time.time(), "count": 0, "ws": None}
            data = await request.read()
            ok = await asyncio.get_running_loop().run_in_executor(None, self.put_jpeg, data, cid)
            return web.Response(status=204 if ok else 400)

        async def ws_handler(request):
            ws = web.WebSocketResponse(max_msg_size=MAX, heartbeat=10)
            await ws.prepare(request)
            cid = f"ws:{id(ws)}"
            label, kind = device_label(request.headers.get("User-Agent", ""))
            with self.lock:
                self.clients[cid] = {"label": label, "kind": kind, "ip": request.remote, "since": time.time(),
                                     "last": time.time(), "count": 0, "ws": ws}
            loop = asyncio.get_running_loop()
            try:
                async for msg in ws:
                    if msg.type == WSMsgType.BINARY:
                        await loop.run_in_executor(None, self.put_jpeg, msg.data, cid)
                        await ws.send_str("k")
                    elif msg.type == WSMsgType.ERROR:
                        break
            finally:
                with self.lock:
                    self.clients.pop(cid, None)
            return ws

        pub.router.add_get("/", phone_index)
        pub.router.add_get("/ping", ping)
        pub.router.add_post("/frame", frame_post)
        pub.router.add_get("/ws", ws_handler)

        # --- интерфейс программы (только 127.0.0.1) ---
        ui = web.Application()

        async def ui_index(_):
            return web.Response(body=ui_html, content_type="text/html", charset="utf-8",
                                headers={"Cache-Control": "no-store"})

        async def api_state(_):
            return web.json_response(self.state())

        async def api_settings(request):
            patch = await request.json()
            return web.json_response(self.update_settings(patch))

        async def api_kick(request):
            cid = (await request.json()).get("id")
            with self.lock:
                c = self.clients.get(cid)
            if c and c.get("ws") is not None:
                await c["ws"].close()
            with self.lock:
                self.clients.pop(cid, None)
            return web.json_response({"ok": True})

        async def api_qr(_):
            import io
            import qrcode
            import qrcode.image.svg
            img = qrcode.make(self.state()["https_url"], image_factory=qrcode.image.svg.SvgPathImage, border=1)
            buf = io.BytesIO()
            img.save(buf)
            return web.Response(body=buf.getvalue(), content_type="image/svg+xml",
                                headers={"Cache-Control": "no-store"})

        async def preview(request):
            resp = web.StreamResponse(headers={
                "Content-Type": "multipart/x-mixed-replace; boundary=frame", "Cache-Control": "no-store"})
            await resp.prepare(request)
            last = -1
            try:
                while not self.stopping.is_set():
                    jpg, seq = self.preview_jpeg, self.preview_seq
                    if jpg is not None and seq != last:
                        last = seq
                        await resp.write(b"--frame\r\nContent-Type: image/jpeg\r\nContent-Length: "
                                         + str(len(jpg)).encode() + b"\r\n\r\n" + jpg + b"\r\n")
                    await asyncio.sleep(1 / 25)
            except (ConnectionResetError, ConnectionError, asyncio.CancelledError):
                pass
            return resp

        ui.router.add_get("/", ui_index)
        ui.router.add_get("/api/state", api_state)
        ui.router.add_post("/api/settings", api_settings)
        ui.router.add_post("/api/kick", api_kick)
        ui.router.add_get("/api/qr.svg", api_qr)
        ui.router.add_get("/preview.mjpg", preview)

        # --- запуск ---
        pub_runner = web.AppRunner(pub, access_log=None)
        await pub_runner.setup()
        ui_runner = web.AppRunner(ui, access_log=None)
        await ui_runner.setup()

        await web.TCPSite(ui_runner, "127.0.0.1", self.ui_port).start()
        try:
            await web.TCPSite(pub_runner, "0.0.0.0", self.app_port).start()
        except OSError:
            self.errors.append(f"Порт {self.app_port} занят — возможно, skYCam уже запущен")
        try:
            crt, key = ensure_cert(DATA / "cert", self.ips)
            ctx = ssl.create_default_context(ssl.Purpose.CLIENT_AUTH)
            ctx.load_cert_chain(crt, key)
            await web.TCPSite(pub_runner, "0.0.0.0", self.https_port, ssl_context=ctx).start()
        except Exception as e:
            self.errors.append(f"Браузерный режим недоступен: {e}")
