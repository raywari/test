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
import tempfile

LOGO_U = "https://pic.rtbcdn.ru/user/aa/d1/aad18574ca01169022fd46514b0c69ed.jpg"
LOGO_FILMACH = "https://pic.rtbcdn.ru/user/d0/24/d02422c0078c8517a1a4c2678a25529b.jpg"
LOGO_ANIMACH = "https://pic.rtbcdn.ru/user/3c/0b/3c0babf7d93dab49051fd17c08b634b1.jpg"
OUT = "relay-playlist.m3u"
STREAMS = [
    # Прямые 720-ссылки (ABR выключен 2026-12-07; режим сохранён в ветке abr-backup
    # и в коде entrypoint — мастера /live/*_master.m3u8 всё ещё генерятся на сервере)
    ("Ю 720p", "live/u_720/index.m3u8", LOGO_U, "u"),
    ("Фильмач 720p", "live/s2_720/index.m3u8", LOGO_FILMACH, "s2"),
    ("Анимач 720p", "live/s3_720/index.m3u8", LOGO_ANIMACH, "s3"),
]


def atomic_write_text(path: str, content: str) -> None:
    d = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(dir=d, prefix=os.path.basename(path) + ".", suffix=".tmp")
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(content)
        f.flush()
        os.fsync(f.fileno())
    os.chmod(tmp, 0o644)
    os.replace(tmp, path)


def main() -> int:
    url = (sys.argv[1] if len(sys.argv) > 1 else os.environ.get("TUNNEL_URL", "")).strip().rstrip("/")
    if not re.match(r"^https://[a-z0-9-]+\.trycloudflare\.com$", url):
        print(f"Ошибка: нужен URL вида https://<xxx>.trycloudflare.com, got: {url!r}", file=sys.stderr)
        return 1

    # Записываем всегда; публикация решает по git diff, пушить или нет.
    # EPG — с того же хоста, что и видео (туннель): если играет видео, EPG точно доступен.
    # x-tvg-url — дубль url-tvg: старые плееры ищут только его.
    epg = f"{url}/epg.xml"
    lines = [f'#EXTM3U url-tvg="{epg}" x-tvg-url="{epg}"']
    for label, path, logo, tvg_id in STREAMS:
        entry = f'#EXTINF:-1 tvg-id="{tvg_id}" tvg-name="{label.split()[0]}" tvg-logo="{logo}" group-title="Развлекательные"'
        lines.append(f"{entry},{label}")
        lines.append(f"{url}/{path}")
    atomic_write_text(OUT, "\n".join(lines) + "\n")
    print(f"relay-playlist.m3u записан, туннель: {url}")
    return 0


if __name__ == "__main__":
    sys.exit(main())