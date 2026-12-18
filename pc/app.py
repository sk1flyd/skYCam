"""DinoCam для Windows — окно программы (pywebview / Edge WebView2)."""

import argparse
import os
import sys
import time

from core import Core


def main():
    p = argparse.ArgumentParser(description="DinoCam")
    p.add_argument("--browser", action="store_true", help="открыть интерфейс в браузере вместо окна")
    p.add_argument("--no-vcam", action="store_true", help="без виртуальной камеры")
    p.add_argument("--backend", default=None, help="obs / unitycapture")
    args = p.parse_args()

    core = Core(use_vcam=not args.no_vcam, backend=args.backend)
    core.start()
    core.ready.wait(15)
    url = f"http://127.0.0.1:{core.ui_port}/"

    if not args.browser:
        try:
            import webview
            webview.create_window(
                "DinoCam", url,
                width=1280, height=800, min_size=(980, 640),
                background_color="#0c110e", text_select=False,
            )
            webview.start()
            core.stop()
            os._exit(0)
        except Exception as e:  # нет WebView2 и т.п. — откроем в браузере
            print(f"Окно не открылось ({e}), открываю в браузере")

    import webbrowser
    print(f"DinoCam: {url}")
    webbrowser.open(url)
    try:
        while True:
            time.sleep(1)
    except KeyboardInterrupt:
        core.stop()
        sys.exit(0)


if __name__ == "__main__":
    main()
