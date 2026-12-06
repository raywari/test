#!/usr/bin/env python3
"""Генерирует relay-playlist.m3u — плейлист, указывающий на ретранслятор (trycloudflare URL).

Использование:
    python3 scripts/update_relay_playlist.py https://<xxx>.trycloudflare.com
    TUNNEL_URL=https://<xxx>.trycloudflare.com python3 scripts/update_relay_playlist.py

Запускать из корня репозитория. Если текущий relay-playlist.m3u уже содержит
такой же URL — файл не перезаписывается (idempotent).
"""
import os
import re
import sys

LOGO_U = "https://pic.rtbcdn.ru/user/aa/d1/aad18574ca01169022fd46514b0c69ed.jpg"
LOGO_FILMACH = "https://pic.rtbcdn.ru/user/d0/24/d02422c0078c8517a1a4c2678a25529b.jpg"
LOGO_ANIMACH = "https://pic.rtbcdn.ru/user/3c/0b/3c0babf7d93dab49051fd17c08b634b1.jpg"
OUT = "relay-playlist.m3u"
STREAMS = [
    ("Ю 720p", "live/u_720/index.m3u8", LOGO_U, "u"),
    ("Ю 360p", "live/u_360/index.m3u8", LOGO_U, "u"),
    ("Ю 450p", "live/u_450/index.m3u8", LOGO_U, "u"),
    ("Фильмач 1080p", "live/s2_1080/index.m3u8", LOGO_FILMACH, "s2"),
    ("Фильмач 360p", "live/s2_360/index.m3u8", LOGO_FILMACH, "s2"),
    ("Анимач 1080p", "live/s3_1080/index.m3u8", LOGO_ANIMACH, "s3"),
    ("Анимач 360p", "live/s3_360/index.m3u8", LOGO_ANIMACH, "s3"),
    ("Ю ABR", "live/u_master.m3u8", LOGO_U, "u"),
    ("Фильмач ABR", "live/s2_master.m3u8", LOGO_FILMACH, "s2"),
    ("Анимач ABR", "live/s3_master.m3u8", LOGO_ANIMACH, "s3"),
]


def main() -> int:
    url = (sys.argv[1] if len(sys.argv) > 1 else os.environ.get("TUNNEL_URL", "")).strip().rstrip("/")
    if not re.match(r"^https://[a-z0-9-]+\.trycloudflare\.com$", url):
        print(f"Ошибка: нужен URL вида https://<xxx>.trycloudflare.com, got: {url!r}", file=sys.stderr)
        return 1

    # Записываем всегда; публикация решает по git diff, пушить или нет.
    lines = ['#EXTM3U url-tvg="https://raw.githubusercontent.com/raywari/test/main/epg.xml"']
    for label, path, logo, tvg_id in STREAMS:
        entry = f'#EXTINF:-1 tvg-id="{tvg_id}" tvg-name="{label.split()[0]}" tvg-logo="{logo}" group-title="Развлекательные"'
        lines.append(f"{entry},{label}")
        lines.append(f"{url}/{path}")
    with open(OUT, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    print(f"relay-playlist.m3u записан, туннель: {url}")
    return 0


if __name__ == "__main__":
    sys.exit(main())