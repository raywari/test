#!/bin/bash
# Ретранслятор: канал Ю + два rutube 24/7-потока + zabava-зеркало -> локальный HLS на 127.0.0.1:8080
# Источники:
#   Rutube live: API+мастер через VLESS-прокси (PROXY), сам CDN (rtbcdn.ru) напрямую (не геоблокнут).
#                Один API-запрос на цикл потока — title и все варианты берутся из одного ответа.
#   u450       — zabava-зеркало CH_U (dmi3y-tv.online), напрямую
# Перекод: только u720 (Ю) — x264 preset fast ~1.8 Мбит/с (путь Азия<->Франкфурт проседает).
# Остальные выходы — remux (-c copy). Окно HLS у всех: 6с x 12 = 72с.
set -u

UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
PROXY="${PROXY:-http://127.0.0.1:10809}"          # http-inbound xray (см. setup_vless.py)
ZABAVA_URL="${ZABAVA_URL:-http://dmi3y-tv.online/hls/zabava/CH_U.m3u8}"
LOGO_U="https://pic.rtbcdn.ru/user/aa/d1/aad18574ca01169022fd46514b0c69ed.jpg"

ROOT=/usr/share/nginx/html
LIVE="$ROOT/live"
mkdir -p "$LIVE"

fetch_api() { # $1=video_id -> тело API (в нём и title, и ссылка на мастер)
    curl -s -m 30 -x "$PROXY" -A "$UA" -H "Referer: https://rutube.ru/" \
        "https://rutube.ru/api/play/options/${1}/?format=json"
}

api_master() { # $1=api_body -> master url
    printf '%s' "$1" | grep -oE 'https://[^"]+\.m3u8[^"]*' | head -1 | sed 's/\\u0026/\&/g' | tr -d '"'
}

api_title() { # $1=api_body -> название канала
    printf '%s' "$1" | grep -oE '"title":"[^"]{0,120}"' | head -1 | cut -d'"' -f4
}

fetch_master() { # $1=master url -> тело мастера
    curl -s -m 30 -x "$PROXY" -A "$UA" -H "Referer: https://rutube.ru/" "$1"
}

pick_variant() { # $1=master_body $2=разрешение -> URL варианта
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

# 720p канала Ю: перекод вниз (путь Азия<->Франкфурт проседает до 1.5 Мбит/с).
# preset veryfast: качество почти как fast, CPU втрое дешевле (load ~1.2 против ~3).
ENC720=(-c:v libx264 -preset veryfast -b:v 1800k -maxrate 2000k -bufsize 3000k \
    -force_key_frames "expr:gte(t,n_forced*6)" -c:a copy)

regen_root_playlist() { # корневой playlist.m3u: только реально живущие выходы
    local out f dir prefix res title logo
    out="#EXTM3U"
    for f in "$LIVE"/*/index.m3u8; do
        [ -f "$f" ] || continue
        dir=$(basename "$(dirname "$f")")
        prefix="${dir%_*}"; res="${dir##*_}"
        title=""; logo=""
        if [ -s "$LIVE/$prefix.title" ]; then title=$(cat "$LIVE/$prefix.title"); fi
        case "$prefix" in
            u)  logo="$LOGO_U"; [ "$dir" = "u_450" ] && title="Ю" ;;
            s2) [ -z "$title" ] && title="Rutube 24/7 (Кино и сериалы)" ;;
            s3) [ -z "$title" ] && title="Rutube 24/7 (канал №3)" ;;
            *)  [ -z "$title" ] && title="$prefix" ;;
        esac
        out+=$'\n'"#EXTINF:-1 tvg-logo=\"$logo\",$title — ${res}p (relay)"$'\n'"live/$dir/index.m3u8"
    done
    printf '%s\n' "$out" > "$ROOT/playlist.m3u"
}

run_rutube_stream() { # $1="id1 id2 ..." $2=prefix $3=fallback_title $4=варианты "1080:copy 720:copy 360:copy"
    # Выбирает id с самым полным набором вариантов; если работаем не на полном наборе —
    # раз в 90с перепроверяет источник и перезапускается, когда варианты вернутся.
    local ids=$1 prefix=$2 fb=$3 variants=$4
    local want v res mode id api master body got title
    local ins outs idx best_have best_id best_api best_body fpid have api2 master2 body2 got2
    want=$(echo $variants | wc -w)
    while true; do
        best_have=0; best_id=""; best_api=""; best_body=""
        for id in $ids; do
            api=$(fetch_api "$id" || true)
            if [ "${#api}" -ge 100 ]; then
                master=$(api_master "$api")
                if [ -n "$master" ]; then
                    body=$(fetch_master "$master" || true)
                    got=0
                    for v in $variants; do [ -n "$(pick_variant "$body" "${v%%:*}")" ] && got=$((got+1)); done
                    if [ "$got" -gt "$best_have" ]; then
                        best_have=$got; best_id=$id; best_api=$api; best_body=$body
                    fi
                    [ "$best_have" -eq "$want" ] && break
                fi
            fi
            sleep 3
        done
        if [ -z "$best_id" ] || [ "$best_have" -eq 0 ]; then
            echo "[$(date -u +%T)] $prefix: ни один id не дал вариантов, retry 15с"; sleep 15; continue
        fi
        title=$(api_title "$best_api"); [ -z "$title" ] && title="$fb"
        printf '%s' "$title" > "$LIVE/$prefix.title"
        ins=(); outs=(); idx=0
        for v in $variants; do
            res=${v%%:*}; mode=${v##*:}
            url=$(pick_variant "$best_body" "$res" || true)
            [ -z "$url" ] && continue
            mkdir -p "$LIVE/${prefix}_${res}"
            ins+=(-user_agent "$UA" -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 5 -i "$url")
            if [ "$mode" = "enc" ]; then
                outs+=(-map "$idx" "${ENC720[@]}" $(hls_out "${prefix}_${res}"))
            else
                outs+=(-map "$idx" -c copy $(hls_out "${prefix}_${res}"))
            fi
            idx=$((idx+1))
        done
        echo "[$(date -u +%T)] $prefix ($title): ffmpeg, вариантов $idx/$want (id=${best_id:0:8})"
        ffmpeg -hide_banner -loglevel warning -nostdin "${ins[@]}" "${outs[@]}" &
        fpid=$!
        while kill -0 $fpid 2>/dev/null; do
            if [ "$idx" -lt "$want" ]; then
                sleep 90
                got2=0
                for id in $ids; do
                    api2=$(fetch_api "$id" || true)
                    [ "${#api2}" -lt 100 ] && continue
                    master2=$(api_master "$api2"); [ -z "$master2" ] && continue
                    body2=$(fetch_master "$master2" || true)
                    have=0
                    for v in $variants; do [ -n "$(pick_variant "$body2" "${v%%:*}")" ] && have=$((have+1)); done
                    [ "$have" -gt "$got2" ] && got2=$have
                    [ "$got2" -gt "$idx" ] && break
                    sleep 3
                done
                if [ "$got2" -gt "$idx" ]; then
                    echo "[$(date -u +%T)] $prefix: источник вернул вариантов $got2 (было $idx) — перезапуск ffmpeg"
                    kill "$fpid" 2>/dev/null
                fi
            else
                sleep 30
            fi
        done
        wait "$fpid" 2>/dev/null
        echo "[$(date -u +%T)] $prefix: ffmpeg завершился (код $?), retry 5с"
        sleep 5
    done
}

run_zabava() {
    while true; do
        Z=$(fetch_zabava || true)
        if [ -z "$Z" ]; then echo "[$(date -u +%T)] zabava: манифест недоступен, retry 15с"; sleep 15; continue; fi
        mkdir -p "$LIVE/u_450"
        ffmpeg -hide_banner -loglevel warning -nostdin -user_agent "$UA" \
            -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 5 -i "$Z" \
            -map 0 -c copy $(hls_out u_450)
        echo "[$(date -u +%T)] zabava: ffmpeg завершился (код $?), retry 5с"
        sleep 5
    done
}

nginx   # daemon-режим, слушает 127.0.0.1:8080 (см. nginx.conf)

# потоки: Ю (720=перекод fast, 360=copy), два rutube 24/7 (все copy), zabava
run_rutube_stream "5c9327074e25ca86f3111d4085cbbb65" "u"  "Ю"                          "720:enc 360:copy" &
sleep 4
run_rutube_stream "300560a65014ec501a25b1f79df9ad90" "s2" "Rutube 24/7 (Кино и сериалы)" "1080:copy 720:copy 360:copy" &
sleep 4
run_rutube_stream "b3019a8983105f5e33f038246f860c32" "s3" "Rutube 24/7 (канал №3)"      "1080:copy 720:copy 360:copy" &
sleep 4
run_zabava &

( while true; do regen_root_playlist; sleep 30; done ) &

wait -n
echo "[$(date -u +%T)] один из воркеров завершился — перезапускаю контейнер"
sleep 10