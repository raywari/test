#!/bin/bash
# Ретранслятор канала Ю -> локальный HLS на 127.0.0.1:8080
# Источники:
#   u720/u360 — Rutube live (VIDEO_ID): API+master через VLESS-прокси (PROXY),
#               сам CDN (rtbcdn.ru) забирается напрямую (не геоблокнут)
#   u450      — zabava-зеркало CH_U (dmi3y-tv.online), напрямую
# u720 перекодируется до ~1.8 Мбит/с (x264 ultrafast, CPU ок), u360/u450 — remux (-c copy).
set -u

UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
VIDEO_ID="${VIDEO_ID:-5c9327074e25ca86f3111d4085cbbb65}"
PROXY="${PROXY:-http://127.0.0.1:10809}"          # http-inbound xray (см. setup_vless.py)
ZABAVA_URL="${ZABAVA_URL:-http://dmi3y-tv.online/hls/zabava/CH_U.m3u8}"
LOGO="https://pic.rtbcdn.ru/user/aa/d1/aad18574ca01169022fd46514b0c69ed.jpg"

ROOT=/usr/share/nginx/html
LIVE="$ROOT/live"
mkdir -p "$LIVE/u720" "$LIVE/u360" "$LIVE/u450"

# Плейлист с подписанным разрешением и источником; пути относительные — резолвятся плеером от URL плейлиста
cat > "$ROOT/playlist.m3u" <<EOF
#EXTM3U
#EXTINF:-1 tvg-id="u" tvg-name="Ю" tvg-logo="$LOGO" group-title="Эфирные",Ю — 720p (Rutube via VLESS)
live/u720/index.m3u8
#EXTINF:-1 tvg-id="u" tvg-name="Ю" tvg-logo="$LOGO" group-title="Эфирные",Ю — 360p (Rutube via VLESS)
live/u360/index.m3u8
#EXTINF:-1 tvg-id="u" tvg-name="Ю" tvg-logo="$LOGO" group-title="Эфирные",Ю — 450p (zabava mirror, direct)
live/u450/index.m3u8
EOF

fetch_manifest() { # один запрос API + мастер через прокси -> manifest в stdout
    local api master
    api="https://rutube.ru/api/play/options/${VIDEO_ID}/?format=json"
    master=$(curl -s -m 25 -x "$PROXY" -A "$UA" -H "Referer: https://rutube.ru/" "$api" \
        | grep -oE 'https://[^"]+\.m3u8[^"]*' | head -1 | sed 's/\\u0026/\&/g' | tr -d '"')
    [ -z "$master" ] && return 1
    curl -s -m 25 -x "$PROXY" -A "$UA" -H "Referer: https://rutube.ru/" "$master"
}

pick_variant() { # $1=manifest $2=720|360 -> echo URL
    printf '%s\n' "$1" | grep -E "/${2}p[^/ ]*\.m3u8" | head -1 | tr -d '\r' | xargs
}

fetch_zabava() { # напрямую, без прокси; берём лучший вариант
    local manifest line
    manifest=$(curl -s -m 25 -A "$UA" "$ZABAVA_URL")
    line=$(printf '%s\n' "$manifest" | grep -E '\.m3u8' | grep -v '^#' | head -1 | tr -d '\r' | xargs)
    [ -z "$line" ] && return 1
    case "$line" in http*) echo "$line" ;; *) echo "${ZABAVA_URL%/*}/${line}" ;; esac
}

hls_out() { # $1=dir — окно 12x6с=72с, чтобы плеер переживал просадки канала
    echo -f hls -hls_time 6 -hls_list_size 12 -hls_flags delete_segments+append_list \
        -hls_segment_filename "$LIVE/$1/seg_%05d.ts" "$LIVE/$1/index.m3u8"
}

# 720p перекодируется вниз до ~1.8 Мбит/с (x264 ultrafast) — путь Азия<->Франкфурт
# проседает до 1.5 Мбит/с, оригинальные ~3.5 Мбит/с плеер не успевает.
ENC720=(-c:v libx264 -preset ultrafast -b:v 1800k -maxrate 2000k -bufsize 3000k \
    -force_key_frames "expr:gte(t,n_forced*6)" -c:a copy)

nginx   # daemon-режим, слушает 127.0.0.1:8080 (см. nginx.conf)

while true; do
    MANIFEST=$(fetch_manifest || true)
    R720=$(pick_variant "$MANIFEST" 720 || true)
    R360=$(pick_variant "$MANIFEST" 360 || true)
    ZAB=$(fetch_zabava || true)
    echo "[$(date -u +%T)] rutube720=${R720:0:80} rutube360=${R360:0:80} zabava=${ZAB:0:80}"

    ins=(); outs=(); idx=0
    # CDN rutube забираем напрямую (rtbcdn не геоблокнут), прокси нужен только для API
    if [ -n "$R720" ]; then
        ins+=(-user_agent "$UA" -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 5 -i "$R720")
        outs+=(-map "$idx" "${ENC720[@]}" $(hls_out u720)); idx=$((idx+1))
    fi
    if [ -n "$R360" ]; then
        ins+=(-user_agent "$UA" -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 5 -i "$R360")
        outs+=(-map "$idx" -c copy $(hls_out u360)); idx=$((idx+1))
    fi
    if [ -n "$ZAB" ]; then
        ins+=(-user_agent "$UA" -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 5 -i "$ZAB")
        outs+=(-map "$idx" -c copy $(hls_out u450)); idx=$((idx+1))
    fi

    if [ "${#ins[@]}" -eq 0 ]; then
        echo "[$(date -u +%T)] ни один источник не доступен, retry через 15с"
        sleep 15; continue
    fi

    ffmpeg -hide_banner -loglevel warning -nostdin "${ins[@]}" "${outs[@]}"
    echo "[$(date -u +%T)] ffmpeg завершился (код $?), пересоздаю источники через 5с"
    sleep 5
done