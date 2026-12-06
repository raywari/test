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

LOGO = "https://pic.rtbcdn.ru/user/aa/d1/aad18574ca01169022fd46514b0c69ed.jpg"
OUT = "relay-playlist.m3u"
STREAMS = [
    ("Ю — 720p (relay, перекод ~1.8М)", "live/u_720/index.m3u8"),
    ("Ю — 360p (relay)", "live/u_360/index.m3u8"),
    ("Ю — 450p (relay, zabava)", "live/u_450/index.m3u8"),
    ("Кино и сериалы без перерывов — 1080p (relay)", "live/s2_1080/index.m3u8"),
    ("Кино и сериалы без перерывов — 720p (relay)", "live/s2_720/index.m3u8"),
    ("Кино и сериалы без перерывов — 360p (relay)", "live/s2_360/index.m3u8"),
    ("Аниме без перерыва — 1080p (relay)", "live/s3_1080/index.m3u8"),
    ("Аниме без перерыва — 720p (relay)", "live/s3_720/index.m3u8"),
    ("Аниме без перерыва — 360p (relay)", "live/s3_360/index.m3u8"),
]


def main() -> int:
    url = (sys.argv[1] if len(sys.argv) > 1 else os.environ.get("TUNNEL_URL", "")).strip().rstrip("/")
    if not re.match(r"^https://[a-z0-9-]+\.trycloudflare\.com$", url):
        print(f"Ошибка: нужен URL вида https://<xxx>.trycloudflare.com, got: {url!r}", file=sys.stderr)
        return 1

    if os.path.exists(OUT):
        cur = open(OUT, encoding="utf-8").read()
        if url in cur:
            print(f"relay-playlist.m3u уже указывает на {url} — без изменений")
            return 0

    base = f'#EXTINF:-1 tvg-id="u" tvg-name="Ю" tvg-logo="{LOGO}" group-title="Развлекательные"'
    lines = ['#EXTM3U url-tvg="http://www.teleguide.info/download/new3/xmltv.xml.gz"']
    for res, src, path in STREAMS:
        lines.append(f"{base},Ю — {res} ({src})")
        lines.append(f"{url}/{path}")
    with open(OUT, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    print(f"relay-playlist.m3u записан, туннель: {url}")
    return 0


if __name__ == "__main__":
    sys.exit(main())