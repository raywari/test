#!/bin/bash
# u-relay selfcheck: здоровье ретранслятора + автолечение + обновление current-url.txt.
# Запускается systemd-таймером u-selfcheck.timer каждые 5 минут.
set -u
BASE="$HOME/u-relay"
HEALTH="$BASE/health.json"
URL_FILE="$BASE/current-url.txt"
# URL, который реально опубликован на GitHub (записывается после успешного publish).
# Сравнение идёт с ним, а не с current-url.txt: publish повторяется каждый прогон,
# пока push не пройдёт, — гонка «pub!=200 в момент смены URL» исчезает.
PUBLISHED_FILE="$BASE/published-url.txt"
PUBLISHED_URL=$(tail -1 "$PUBLISHED_FILE" 2>/dev/null | tr -d '[:space:]')

# 1) актуальный URL туннеля из journalctl
URL=$(sudo -n journalctl -u u-tunnel --no-pager -n 400 2>/dev/null | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | tail -1)
[ -n "$URL" ] && echo "$URL" > "$URL_FILE"

# 2) состояния компонентов
XRAY=$(systemctl is-active xray 2>/dev/null)
CONT=$(sudo -n docker inspect -f '{{.State.Running}}' u-relay 2>/dev/null)
[ -z "$CONT" ] && CONT="unknown"
LOCAL=$(curl -s -o /dev/null -m 8 -w '%{http_code}' http://127.0.0.1:8080/playlist.m3u)
if [ -n "$URL" ]; then PUB=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "$URL/playlist.m3u"); else PUB="000"; fi
SEG="000"
if [ "$PUB" = "200" ]; then
  SEGNAME=$(curl -s -m 10 "$URL/live/u_720/index.m3u8" | grep -v '^#' | tail -1)
  [ -n "$SEGNAME" ] && SEG=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "$URL/live/u_720/$SEGNAME")
fi

# 3) автолечение
if [ "$XRAY" != "active" ]; then sudo -n systemctl restart xray; sleep 3; XRAY=$(systemctl is-active xray 2>/dev/null); fi
if [ "$CONT" != "true" ]; then sudo -n docker start u-relay >/dev/null 2>&1; sleep 2; CONT=$(sudo -n docker inspect -f '{{.State.Running}}' u-relay 2>/dev/null); [ -z "$CONT" ] && CONT="unknown"; fi
if [ "$LOCAL" != "200" ] && [ "$CONT" = "true" ]; then sudo -n docker restart u-relay >/dev/null 2>&1; sleep 6; LOCAL=$(curl -s -o /dev/null -m 8 -w '%{http_code}' http://127.0.0.1:8080/playlist.m3u); fi
if [ "$PUB" != "200" ]; then
  sudo -n systemctl restart u-tunnel
  sleep 10
  URL=$(sudo -n journalctl -u u-tunnel --no-pager -n 50 2>/dev/null | grep -oE 'https://[a-z0-9-]+\.trycloudflare\.com' | tail -1)
  if [ -n "$URL" ]; then echo "$URL" > "$URL_FILE"; PUB=$(curl -s -o /dev/null -m 15 -w '%{http_code}' "$URL/playlist.m3u"); else PUB="000"; fi
fi

# 4) URL туннеля отличается от ОПУБЛИКОВАННОГО на GitHub -> публикуем relay-playlist.m3u.
#    Без гейта PUB=200: если туннель ещё поднимается, publish всё равно запишет
#    правильный URL в плейлист; retry на следующем прогоне закроет остальное.
if [ -n "$URL" ] && [ "$URL" != "$PUBLISHED_URL" ]; then
  if bash "$BASE/publish_relay_playlist.sh" >> "$BASE/publish.log" 2>&1; then
    echo "$URL" > "$PUBLISHED_FILE"
  fi
fi

# 5) health.json + syslog
printf '{"ts":"%s","xray":"%s","container":"%s","local_8080":"%s","public":"%s","segment":"%s","tunnel_url":"%s"}\n' \
  "$(date -Is)" "$XRAY" "$CONT" "$LOCAL" "$PUB" "$SEG" "$URL" > "$HEALTH"
logger -t u-selfcheck "xray=$XRAY cont=$CONT local=$LOCAL pub=$PUB seg=$SEG url=${URL:-none}"

# EPG push (throttle 30 мин): если epg.xml изменился
if [ -s /home/ubuntu/u-now/epg.xml ]; then
  if ! diff -q /home/ubuntu/u-now/epg.xml ~/u-relay/epg.xml >/dev/null 2>&1; then
    epg_now=$(date +%s); epg_last=0
    [ -s /home/ubuntu/u-relay-state/epg.push.ts ] && epg_last=$(cat /home/ubuntu/u-relay-state/epg.push.ts)
    if [ $((epg_now-epg_last)) -ge 1800 ]; then
      cp /home/ubuntu/u-now/epg.xml ~/u-relay/epg.xml
      (cd ~/u-relay && git add epg.xml && git -c user.name="oracle-relay" -c user.email="oracle-relay@users.noreply.github.com" commit -q -m "epg update" && git push -q origin main) >/dev/null 2>&1 || true
      echo $epg_now > /home/ubuntu/u-relay-state/epg.push.ts
    fi
  fi
fi
