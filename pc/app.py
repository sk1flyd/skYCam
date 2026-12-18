"""skYCam для Windows — окно программы (pywebview / Edge WebView2) + значок в трее."""

import argparse
import os
import sys
import threading
import time

from core import BASE, Core


def make_tray(core, on_open, on_exit):
    """Значок возле часов: открыть окно, пауза видео, выход."""
    import pystray
    from PIL import Image

    try:
        image = Image.open(BASE / "skycam.ico")
    except Exception:
        image = Image.new("RGB", (64, 64), (31, 191, 85))

    def toggle_video(icon, item):
        core.update_settings({"video_on": not core.settings["video_on"]})

    menu = pystray.Menu(
        pystray.MenuItem("Открыть skYCam", lambda i, it: on_open(), default=True),
        pystray.MenuItem("Видео включено", toggle_video, checked=lambda it: core.settings["video_on"]),
        pystray.Menu.SEPARATOR,
        pystray.MenuItem("Выход", lambda i, it: on_exit()),
    )
    icon = pystray.Icon("skYCam", image, "skYCam", menu)

    def status_loop():
        while not core.stopping.is_set():
            try:
                if not core.settings["video_on"]:
                    t = "skYCam — видео на паузе"
                elif core.live():
                    t = f"skYCam — трансляция идёт ({core.rx_fps} к/с)"
                else:
                    t = "skYCam — ждём телефон"
                if icon.title != t:
                    icon.title = t
            except Exception:
                pass
            time.sleep(1.5)

    threading.Thread(target=status_loop, daemon=True).start()
    return icon


def main():
    p = argparse.ArgumentParser(description="skYCam")
    p.add_argument("--browser", action="store_true", help="открыть интерфейс в браузере вместо окна")
    p.add_argument("--no-vcam", action="store_true", help="без виртуальной камеры")
    p.add_argument("--backend", default=None, help="obs / unitycapture")
    p.add_argument("--tray", action="store_true", help="запуститься свёрнутым в трей")
    args = p.parse_args()

    core = Core(use_vcam=not args.no_vcam, backend=args.backend)
    core.start()
    core.ready.wait(15)
    url = f"http://127.0.0.1:{core.ui_port}/"

    if not args.browser:
        try:
            import webview
        except Exception as e:
            print(f"Окно недоступно ({e}), открываю в браузере")
            webview = None

        if webview is not None:
            state = {"quitting": False, "notified": False}
            window = webview.create_window(
                "skYCam", url,
                width=1280, height=800, min_size=(980, 640),
                background_color="#0c110e", text_select=False,
                hidden=args.tray,
            )
            tray = None

            def show_window():
                window.show()
                window.restore()

            def exit_app():
                state["quitting"] = True
                if tray is not None:
                    tray.stop()
                core.stop()
                try:
                    window.destroy()
                finally:
                    os._exit(0)

            def on_closing():
                # Крестик = свернуть в трей, программа и камера продолжают работать.
                if state["quitting"] or tray is None:
                    return True
                window.hide()
                if not state["notified"]:
                    state["notified"] = True
                    try:
                        tray.notify("skYCam работает в фоне. Значок — возле часов.", "skYCam")
                    except Exception:
                        pass
                return False

            try:
                tray = make_tray(core, show_window, exit_app)
                tray.run_detached()
            except Exception as e:
                print(f"Трей недоступен ({e})")
                tray = None

            window.events.closing += on_closing
            webview.start()
            # окно закрылось окончательно
            if tray is not None:
                tray.stop()
            core.stop()
            os._exit(0)

    import webbrowser
    print(f"skYCam: {url}")
    webbrowser.open(url)
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        core.stop()
        sys.exit(0)


if __name__ == "__main__":
    main()
