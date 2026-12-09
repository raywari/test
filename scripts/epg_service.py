#!/usr/bin/env python3
# EPG-сервис релея Ю/Фильмач/Анимач. stdlib only.
# s2/s3: чат Рутуба (REST /api/chat/<id>) -> цепочка анонсов "Сейчас в эфире: X":
#        текущая + 3 прошлых, тайминги = ts анонсов (эпизоды ~25 мин)
# u: каталог tvprogramm -> сетка дня u-tv.ru -> сейчас + следующие
# Каждые 60с строит epg.xml (XMLTV, московское время +0300) в /home/ubuntu/u-now/.
# Совместимость: display-name x2 (короткое + "ABR"), title/desc/category с lang,
# icon на каналах и программах, гарантия покрытия "сейчас" (дыры чата не оставляют пустого EPG).
import json
import os
import random
import statistics
import time
import urllib.request
from datetime import datetime, timedelta, timezone
from xml.sax.saxutils import escape

OUT_DIR = "/home/ubuntu/u-now"
PROXY_SOCKS_PORT = os.environ.get("PROXY_SOCKS_PORT", "10809")
PROXY = f"socks5h://127.0.0.1:{PROXY_SOCKS_PORT}"
UA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
CHAT_IDS = {"s2": "300560a65014ec501a25b1f79df9ad90", "s3": "b3019a8983105f5e33f038246f860c32"}
PREFIX = "Сейчас в эфире: "


def backoff_sleep(attempt):
    """Экспоненциальный backoff с jitter (первые попытки короткие)."""
    base = min(30, 2 ** (attempt - 1))
    return int(base * (0.5 + random.random()))
MSK = timezone(timedelta(hours=3))
LOGOS = {
    "u": "https://pic.rtbcdn.ru/user/aa/d1/aad18574ca01169022fd46514b0c69ed.jpg",
    "s2": "https://pic.rtbcdn.ru/user/d0/24/d02422c0078c8517a1a4c2678a25529b.jpg",
    "s3": "https://pic.rtbcdn.ru/user/3c/0b/3c0babf7d93dab49051fd17c08b634b1.jpg",
}
NAMES = {"u": "Ю", "s2": "Фильмач", "s3": "Анимач"}
CATS = {"u": "Развлекательные", "s2": "Кино и сериалы", "s3": "Аниме"}

def http_get(url, use_proxy=False, timeout=10):
    # Оператор создаётся на каждый вызов: соединение с proxy перезапускается,
    # чтобы после падения прокси новые запросы шли напрямую/через новый канал.
    if use_proxy:
        opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({"http": PROXY, "https": PROXY}))
    else:
        opener = urllib.request.build_opener()
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "*/*"})
    with opener.open(req, timeout=timeout) as resp:
        return resp.read()


def atomic_write(path, content):
    import tempfile
    d = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(dir=d, prefix=os.path.basename(path) + ".", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def fetch_chat_history(video_id, max_pages=2):
    """-> список анонсов по возрастанию времени: [{"title","ts"}]. Свежие в results первыми."""
    anns, time_cursor = [], int(time.time())
    for _ in range(max_pages):
        url = (f"https://rutube.ru/api/chat/{video_id}"
               f"?time={time_cursor}&direction=backward&format=json&limit=100&only_active=true")
        data = None
        for use_proxy in (False, True):
            try:
                data = json.loads(http_get(url, use_proxy=use_proxy).decode("utf-8"))
                break
            except Exception:
                backoff_sleep(1)
        if not data:
            break
        for msg in data.get("results", []):
            text = (msg.get("payload") or {}).get("text", "")
            ts = msg.get("created_ts_real")
            if text.startswith(PREFIX) and ts:
                anns.append({"title": text[len(PREFIX):].split(". ")[0].strip(), "ts": ts})
        if len(anns) >= 4 or not data.get("has_next", False):
            break
        time_cursor = min(a["ts"] for a in anns) - 1 if anns else time_cursor - 3600
    anns.sort(key=lambda a: a["ts"])
    seen, uniq = set(), []
    for a in anns:
        if a["ts"] not in seen:
            seen.add(a["ts"])
            uniq.append(a)
    return uniq


def fetch_yu_card():
    """Официальная сетка Ю: https://www.u-tv.ru/tvguide/ (доступна из Германии напрямую).
    Пункты title/alt; слоты <05:00 — послеполуночь следующего дня. Полный день: прошлые+сейчас+будущие."""
    import re
    url = "https://www.u-tv.ru/tvguide/"
    html = None
    for use_proxy in (False, True):
        try:
            html = http_get(url, use_proxy=use_proxy, timeout=25).decode("utf-8", "ignore")
            if len(html) > 5000:
                break
        except Exception:
            html = None
        backoff_sleep(1)
    if not html or len(html) < 5000:
        return None
    raw = re.findall(
        r'teleprogram__item([^>]*)>\s*<div class="teleprogram__time">(\d{2}:\d{2})</div>.*?'
        r'<a href="[^"]*/shows/([a-z0-9-]+)/".*?alt="([^"]{2,60})"',
        html, re.S)
    if not raw:
        return None
    now_msk = datetime.now(MSK)
    day0 = now_msk.replace(hour=0, minute=0, second=0, microsecond=0)
    if now_msk.hour < 5:
        day0 -= timedelta(days=1)  # после полуночи сетка ещё вчерашнего дня
    items = []
    for flags, hhmm, slug, alt in raw:
        hh, mm = hhmm.split(":")
        start = day0.replace(hour=int(hh), minute=int(mm))
        if int(hh) < 5:
            start += timedelta(days=1)
        title = alt.strip()
        items.append({"title": title, "start": start.astimezone(timezone.utc)})
    items.sort(key=lambda it: it["start"])
    for i, it in enumerate(items):
        it["stop"] = items[i + 1]["start"] if i + 1 < len(items) else it["start"] + timedelta(hours=3)
    now = nxt = None
    now_utc = now_msk.astimezone(timezone.utc)
    for i, it in enumerate(items):
        if it["start"] <= now_utc < it["stop"]:
            now = it["title"]
            nxt = items[i + 1]["title"] if i + 1 < len(items) else None
    if now is None:
        for it in items:
            if it["start"] > now_utc:
                nxt = it["title"]
                break
    return {"items": items, "now": now, "next": nxt}


def yu_card_to_files(card):
    if not card:
        return
    atomic_write(os.path.join(OUT_DIR, "u.json"),
                 json.dumps({"now": card.get("now"), "next": card.get("next")},
                            ensure_ascii=False))
    sched = [{"title": it["title"],
              "start": it["start"].astimezone(MSK).strftime("%Y%m%d%H%M%S +0300"),
              "stop": it["stop"].astimezone(MSK).strftime("%Y%m%d%H%M%S +0300")}
             for it in card["items"]]
    atomic_write(os.path.join(OUT_DIR, "u_schedule.json"),
                 json.dumps({"items": sched}, ensure_ascii=False))


def build_epg_xml(yu_items, histories):
    now_utc = datetime.now(timezone.utc)
    progs = {"u": [], "s2": [], "s3": []}
    for it in (yu_items or []):
        if it["start"] < now_utc - timedelta(hours=10) or it["start"] > now_utc + timedelta(hours=48):
            continue
        if it["stop"] <= it["start"]:
            continue
        progs["u"].append((it["start"], it["stop"], it["title"]))
    for prefix, anns in histories.items():
        if not anns:
            continue
        gaps = [anns[i + 1]["ts"] - anns[i]["ts"] for i in range(len(anns) - 1)] or [1800]
        gap = int(statistics.median(gaps)) or 1800
        for i, a in enumerate(anns):
            start = datetime.fromtimestamp(a["ts"], tz=timezone.utc)
            stop = datetime.fromtimestamp(anns[i + 1]["ts"], tz=timezone.utc) if i + 1 < len(anns) \
                else datetime.fromtimestamp(a["ts"] + gap, tz=timezone.utc)
            if stop <= start:
                stop = start + timedelta(minutes=30)
            progs[prefix].append((start, stop, a["title"]))
    # Гарантия покрытия «сейчас»: дыры чата/сетки не должны оставлять пустой EPG
    u_now = None
    try:
        u_now = (read_json(os.path.join(OUT_DIR, "u.json")) or {}).get("now")
    except Exception:
        pass
    for cid, lst in progs.items():
        lst.sort()
        covered = any(s <= now_utc < e for s, e, _ in lst)
        if covered:
            s, e, t = lst[-1]
            if e < now_utc + timedelta(hours=1):
                lst[-1] = (s, now_utc + timedelta(hours=1), t)
        else:
            title = (lst[-1][2] if lst else None) or u_now or NAMES[cid]
            lst.append((now_utc - timedelta(minutes=5), now_utc + timedelta(hours=2), title))
    x = ['<?xml version="1.0" encoding="UTF-8"?>',
         '<tv generator-info-name="u-relay-epg" source-info-name="relay">']
    for cid in ("u", "s2", "s3"):
        # lang="ru" ОБЯЗАТЕЛЕН: парсер Lampa IPTV требует атрибут у display-name
        # (регексп <display-name[^>]+> не матчит тег без атрибутов)
        x.append(f'<channel id="{cid}">'
                 f'<display-name lang="ru">{NAMES[cid]}</display-name>'
                 f'<display-name lang="ru">{NAMES[cid]} ABR</display-name>'
                 f'<icon src="{LOGOS[cid]}"/><url>https://rutube.ru</url></channel>')
    for cid in ("u", "s2", "s3"):
        for s, e, t in sorted(progs[cid]):
            live = s <= now_utc < e
            desc = f"Сейчас в эфире: {t}." if live else f"Смотрите: {t}."
            x.append(f'<programme start="{s.astimezone(MSK).strftime("%Y%m%d%H%M%S +0300")}" '
                     f'stop="{e.astimezone(MSK).strftime("%Y%m%d%H%M%S +0300")}" channel="{cid}">'
                     f'<title lang="ru">{escape(t)}</title>'
                     f'<desc lang="ru">{escape(desc)}</desc>'
                     f'<category lang="ru">{CATS[cid]}</category>'
                     f'<icon src="{LOGOS[cid]}"/></programme>')
    # Канарейка: парсер Lampa IPTV теряет ПОСЛЕДНИЙ канал файла (буфер не пишется на 'end').
    # Завершающая программа-приманка заставляет его записать предыдущий канал (s3).
    canary_start = now_utc + timedelta(days=3)
    x.append(f'<programme start="{canary_start.astimezone(MSK).strftime("%Y%m%d%H%M%S +0300")}" '
             f'stop="{(canary_start + timedelta(hours=1)).astimezone(MSK).strftime("%Y%m%d%H%M%S +0300")}" channel="u">'
             f'<title lang="ru">.</title><desc lang="ru">.</desc></programme>')
    x.append("</tv>")
    return "\n".join(x)


def read_json(path):
    try:
        return json.load(open(path, encoding="utf-8"))
    except Exception:
        return None


def main():
    import signal
    def _term(signum, frame):
        raise SystemExit(0)
    signal.signal(signal.SIGTERM, _term)
    signal.signal(signal.SIGINT, _term)
    os.makedirs(OUT_DIR, exist_ok=True)
    last_catalog = 0
    yu_items = None
    while True:
        histories = {}
        for prefix, vid in CHAT_IDS.items():
            anns = fetch_chat_history(vid)
            histories[prefix] = anns
            if anns:
                current = anns[-1]
                prev = list(reversed(anns[-4:-1]))[:3]
                atomic_write(os.path.join(OUT_DIR, f"{prefix}.json"),
                             json.dumps({"now": current["title"], "ts": current["ts"],
                                         "prev": [{"title": p["title"], "ts": p["ts"]} for p in prev]},
                                        ensure_ascii=False))
        # Кэш-фоллбэк: чат молчит -> берём последний «сейчас» из {prefix}.json
        for prefix in ("s2", "s3"):
            if not histories.get(prefix):
                cached = read_json(os.path.join(OUT_DIR, f"{prefix}.json"))
                if cached and cached.get("now") and cached.get("ts"):
                    histories[prefix] = [{"title": cached["now"], "ts": cached["ts"]}]
        if time.time() - last_catalog >= 300:
            card = fetch_yu_card()
            if card:
                yu_items = card["items"]
                yu_card_to_files(card)
            last_catalog = time.time()
        else:
            cached = read_json(os.path.join(OUT_DIR, "u_schedule.json"))
            if cached:
                yu_items = [{"title": it["title"],
                             "start": datetime.strptime(it["start"], "%Y%m%d%H%M%S %z"),
                             "stop": datetime.strptime(it["stop"], "%Y%m%d%H%M%S %z")}
                            for it in cached.get("items", [])]
        atomic_write(os.path.join(OUT_DIR, "epg.xml"),
                     build_epg_xml(yu_items, {k: v for k, v in histories.items() if v}))
        print(f"cycle ok {datetime.now(timezone.utc).isoformat()}", flush=True)
        time.sleep(60)


if __name__ == "__main__":
    main()
