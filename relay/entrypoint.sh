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
# Персистентное состояние (кэш мастеров, lastre): переживает пересоздание контейнера,
# если каталог смонтирован volume'ом; иначе живёт внутри контейнера.
STATE="/mnt/state"; [ -d "$STATE" ] || STATE="$LIVE"

fetch_api() { # $1=video_id -> тело API (в нём и title, и ссылка на мастер)
    curl -s -m 30 -x "$PROXY" -A "$UA" -H "Referer: https://rutube.ru/" \
        "https://rutube.ru/api/play/options/${1}/?format=json"
}

api_master() { # $1=api_body -> master url
    # Приоритет: master_playlist_url -> livestream-мастер (Rutub переехал туда для части каналов)
    local m
    m=$(printf '%s' "$1" | grep -oE '"master_playlist_url":"https://[^"]+\.m3u8[^"]*"' | head -1 | cut -d'"' -f4)
    [ -z "$m" ] && m=$(printf '%s' "$1" | grep -oE 'https://bl\.rutube\.ru/livestream/[^"]+\.m3u8[^"]*' | head -1)
    [ -z "$m" ] && m=$(printf '%s' "$1" | grep -oE 'https://[^"]+\.m3u8[^"]*' | head -1)
    printf '%s' "$m" | sed 's/\\u0026/\&/g' | tr -d '"'
}

api_title() { # $1=api_body -> название канала
    printf '%s' "$1" | grep -oE '"title":"[^"]{0,120}"' | head -1 | cut -d'"' -f4
}

fetch_master() { # $1=master url -> тело мастера (Origin обязателен: livestream-хост без него 403)
    curl -s -m 30 -x "$PROXY" -A "$UA" -H "Referer: https://rutube.ru/" -H "Origin: https://rutube.ru" -H "Accept: */*" "$1"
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
# Пресет veryfast (mbtree) + жёсткий CBR (nal-hrd=cbr): битрейт константный,
# пиков нет -> телевизору нечему буферизоваться при резкой смене кадров.
ENC720=(-c:v libx264 -preset veryfast -threads 2 -b:v 1800k -maxrate 1800k -bufsize 3600k \
    -x264-params "nal-hrd=cbr:force-cfr=1" \
    -force_key_frames "expr:gte(t,n_forced*6)" -c:a copy)
# 1080p s2/s3: superfast 2800k CBR (запас CPU).
ENC1080=(-c:v libx264 -preset superfast -threads 2 -b:v 2800k -maxrate 2800k -bufsize 5600k \
    -x264-params "nal-hrd=cbr:force-cfr=1" \
    -force_key_frames "expr:gte(t,n_forced*6)" -c:a copy)
# 360p: энкод из того же входа, что и топ-слот — единый таймлайн, ABR-переключение без микрофризов.
ENC360=(-c:v libx264 -preset superfast -threads 1 -b:v 900k -maxrate 900k -bufsize 1800k \
    -x264-params "nal-hrd=cbr:force-cfr=1" -vf "scale=-2:360" \
    -force_key_frames "expr:gte(t,n_forced*6)" -c:a copy)
# 720p: средняя ступень лестницы s2/s3 (энкод из топ-входа со скейлом вниз).
ENC720S=(-c:v libx264 -preset superfast -threads 1 -b:v 1800k -maxrate 1800k -bufsize 3600k \
    -x264-params "nal-hrd=cbr:force-cfr=1" -vf "scale=-2:720" \
    -force_key_frames "expr:gte(t,n_forced*6)" -c:a copy)

regen_root_playlist() { # корневой playlist.m3u: только реально живущие выходы
    local out f dir prefix res title logo fbres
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
        fbres=""
        [ -s "$LIVE/$prefix.map" ] && fbres=$(grep -m1 "^${dir}=" "$LIVE/$prefix.map" 2>/dev/null | cut -d= -f2)
        nowtxt=""
        [ -r "/mnt/now/$prefix.json" ] && nowtxt=$(sed -n 's/.*"now"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "/mnt/now/$prefix.json" 2>/dev/null | head -1)
        out+=$'\n'"#EXTINF:-1 tvg-logo=\"$logo\",$title — ${res}p${fbres:+ → $fbres fallback}${nowtxt:+ · $nowtxt} (relay)"$'\n'"live/$dir/index.m3u8"
    done
    # master-плейлисты ABR: один URL на канал, плеер сам переключает качество.
    # Лестница: 1080 -> 720 -> 360 (при провале скорости); в мастер пишутся
    # только реально существующие ступени (при деградации часть выпадает).
    for m in u s2 s3; do
        { echo "#EXTM3U"; echo "#EXT-X-VERSION:3"
          for step in 1080 720 360; do
              [ "$m" = u ] && [ "$step" = 1080 ] && continue
              [ -s "$LIVE/${m}_${step}/index.m3u8" ] || continue
              case "$step" in
                  1080) echo '#EXT-X-STREAM-INF:BANDWIDTH=3200000,RESOLUTION=1920x1080';;
                  720)  echo '#EXT-X-STREAM-INF:BANDWIDTH=2100000,RESOLUTION=1280x720';;
                  360)  echo '#EXT-X-STREAM-INF:BANDWIDTH=1100000,RESOLUTION=640x360';;
              esac
              echo "${m}_${step}/index.m3u8"
          done; } > "$LIVE/${m}_master.m3u8"
        title=""; [ -s "$LIVE/$m.title" ] && title=$(cat "$LIVE/$m.title")
        case "$m" in u) title="Ю";; s2) [ -z "$title" ] && title="Rutube 24/7 (Кино и сериалы)";; s3) [ -z "$title" ] && title="Rutube 24/7 (канал №3)";; esac
        nowtxt=""
        [ -r "/mnt/now/$m.json" ] && nowtxt=$(sed -n 's/.*"now"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "/mnt/now/$m.json" 2>/dev/null | head -1)
        out+=$'\n'"#EXTINF:-1 tvg-logo=\"$LOGO_U\",$title — ABR авто-качество${nowtxt:+ · $nowtxt} (relay)"$'\n'"live/${m}_master.m3u8"
    done
    printf '%s\n' "$out" > "$ROOT/playlist.m3u"
    [ -s /mnt/now/epg.xml ] && cp /mnt/now/epg.xml "$ROOT/epg.xml" 2>/dev/null || true
}

pick_slot() { # $1=слот (1080|720|360) $2=master_body -> "res url": лучший ≤ слота, иначе худший выше
    local slot=$1 body=$2 res url bestres="" best="" upres="" up=""
    for res in 1080 720 360; do
        url=$(pick_variant "$body" "$res" || true)
        [ -z "$url" ] && continue
        if [ "$res" -le "$slot" ] 2>/dev/null; then
            if [ -z "$bestres" ] || [ "$res" -gt "$bestres" ]; then bestres=$res; best=$url; fi
        else
            if [ -z "$upres" ] || [ "$res" -lt "$upres" ]; then upres=$res; up=$url; fi
        fi
    done
    if [ -n "$bestres" ]; then echo "$bestres $best"; else echo "$upres $up"; fi
}

plan_score() { # $1=master_body $2=variants -> сумма выбранных под слоты разрешений (качество плана)
    local body=$1 v res mode sum=0
    for v in $2; do
        res=${v%%:*}; mode=${v##*:}
        case "$mode" in
            enc360)  sum=$((sum+360));  continue ;;
            enc720s) sum=$((sum+720));  continue ;;
        esac
        read -r res _ <<< "$(pick_slot "$res" "$body")"
        [ -n "$res" ] && sum=$((sum+res))
    done
    echo $sum
}

run_rutube_stream() { # $1="id1 id2 ..." $2=prefix $3=fallback_title $4=варианты "1080:copy 720:copy 360:copy"
    # Слоты (1080/720/360) заполняются реальными вариантами: вниз к лучшему, вверх к худшему.
    # Дубликаты не качаются дважды (один вход -> несколько выходов). Выбирается id с лучшим планом.
    # Если набор неполный — раз в 90с перепроверяем и перезапускаемся на лучший план.
    local ids=$1 prefix=$2 fb=$3 variants=$4
    local want wsum v res mode id api master body title
    local ins outs idx best_have best_id best_api best_body fpid cand have api2 master2 body2
    local sres surl mlines score
    want=$(echo $variants | wc -w)
    wsum=0; for v in $variants; do wsum=$((wsum+${v%%:*})); done
    while true; do
        best_have=-1; best_id=""; best_api=""; best_body=""
        for id in $ids; do
            api=$(fetch_api "$id" || true)
            [ "${#api}" -lt 100 ] && { sleep 3; continue; }
            master=$(api_master "$api")
            [ -z "$master" ] && { sleep 3; continue; }
            body=$(fetch_master "$master" || true)
            cand=$(plan_score "$body" "$variants")
            [ "$cand" -gt "$best_have" ] && { best_have=$cand; best_id=$id; best_api=$api; best_body=$body; }
            [ "$best_have" -eq "$wsum" ] && break
            sleep 3
        done
        # Флап-защита: свежий источник пуст -> играем последний рабочий мастер (URL живут часами)
        if [ -z "$best_id" ] || [ "$best_have" -le 0 ]; then
            if [ -s "$STATE/$prefix.cache" ]; then
                age=$(( $(date +%s) - $(cat "$STATE/$prefix.cache.ts" 2>/dev/null || echo 0) ))
                if [ "$age" -lt 21600 ]; then
                    best_body=$(cat "$STATE/$prefix.cache"); best_id="cache"
                    best_have=$(plan_score "$best_body" "$variants")
                    echo "[$(date -u +%T)] $prefix: API пусто, играю по кэшу мастера (возраст ${age}с, score=$best_have)"
                fi
            fi
        fi
        if [ -z "$best_id" ] || [ "$best_have" -le 0 ]; then
            echo "[$(date -u +%T)] $prefix: ни один id не дал вариантов, retry 15с"; sleep 15; continue
        fi
        if [ "$best_id" != "cache" ]; then
            printf '%s' "$best_body" > "$STATE/$prefix.cache"
            date +%s > "$STATE/$prefix.cache.ts"
        fi
        title=$(api_title "$best_api"); [ -z "$title" ] && title="$fb"
        printf '%s' "$title" > "$LIVE/$prefix.title"
        ins=(); outs=(); idx=0; score=0; mlines=""
        : > "$LIVE/$prefix.map"
        local -A in_idx=()
        local top_idx=""
        for v in $variants; do
            res=${v%%:*}; mode=${v##*:}
            if [ "$mode" = "enc360" ]; then
                # 360p всегда энкодится из лучшего (первого) входа — единый таймлайн для ABR
                if [ -z "$top_idx" ]; then continue; fi
                mkdir -p "$LIVE/${prefix}_${res}"
                outs+=(-map "$top_idx" "${ENC360[@]}" $(hls_out "${prefix}_${res}"))
                score=$((score+360))
                continue
            fi
            if [ "$mode" = "enc720s" ]; then
                # 720p — средняя ступень ABR, тоже энкод из топ-входа (со скейлом).
                # Апскейл 360p->720p смысла не имеет — ступень пропускаем.
                if [ -z "$top_idx" ] || [ "${top_res:-}" = "360" ]; then continue; fi
                mkdir -p "$LIVE/${prefix}_${res}"
                outs+=(-map "$top_idx" "${ENC720S[@]}" $(hls_out "${prefix}_${res}"))
                score=$((score+720))
                continue
            fi
            read -r sres surl <<< "$(pick_slot "$res" "$best_body")"
            [ -z "$sres" ] && continue
            if [ -z "${in_idx[$sres]:-}" ]; then
                ins+=(-user_agent "$UA" -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 10 \
                    -reconnect_on_http_error "404,410,429,500,502,503,504" -i "$surl")
                in_idx[$sres]=$idx; top_idx=$idx; top_res=$sres; idx=$((idx+1))
            fi
            mkdir -p "$LIVE/${prefix}_${res}"
            if [ "$mode" = "enc720" ] && [ "$sres" = "720" ]; then
                outs+=(-map "${in_idx[$sres]}" "${ENC720[@]}" $(hls_out "${prefix}_${res}"))
            elif [ "$mode" = "enc1080" ] && [ "$sres" = "1080" ]; then
                outs+=(-map "${in_idx[$sres]}" "${ENC1080[@]}" $(hls_out "${prefix}_${res}"))
            else
                outs+=(-map "${in_idx[$sres]}" -c copy $(hls_out "${prefix}_${res}"))
            fi
            score=$((score+sres))
            [ "$sres" != "$res" ] && mlines+="${prefix}_${res}=${sres}p"$'\n'
        done
        printf '%s' "$mlines" > "$LIVE/$prefix.map"
        echo "[$(date -u +%T)] $prefix ($title): ffmpeg, слотов $idx (score=$score/$wsum, id=${best_id:0:8})"
        ffmpeg -hide_banner -loglevel warning -nostdin "${ins[@]}" "${outs[@]}" &
        fpid=$!
        # Гистерезис: перезапуск на улучшение только если оно подтверждено 2 замерами подряд,
        # даёт >=720 (целую ступень качества) и прошло >=900с с прошлого перезапуска.
        imp=0; last_re=0
        [ -s "$STATE/$prefix.lastre" ] && last_re=$(cat "$STATE/$prefix.lastre")
        while kill -0 $fpid 2>/dev/null; do
            if [ "$score" -lt "$wsum" ]; then
                sleep 90
                cand=0
                for id in $ids; do
                    api2=$(fetch_api "$id" || true)
                    [ "${#api2}" -lt 100 ] && continue
                    master2=$(api_master "$api2"); [ -z "$master2" ] && continue
                    body2=$(fetch_master "$master2" || true)
                    have=$(plan_score "$body2" "$variants")
                    [ "$have" -gt "$cand" ] && cand=$have
                    [ "$cand" -ge "$wsum" ] && break
                    sleep 3
                done
                now=$(date +%s)
                if [ "$cand" -gt "$score" ]; then
                    imp=$((imp+1))
                    if [ "$imp" -ge 2 ] && [ $((cand-score)) -ge 360 ] && [ $((now-last_re)) -ge 900 ]; then
                        echo "[$(date -u +%T)] $prefix: улучшение стабильно (score $score->$cand) — перезапуск ffmpeg"
                        echo $now > "$STATE/$prefix.lastre"
                        kill "$fpid" 2>/dev/null
                        break
                    fi
                else
                    imp=0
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
    local die_count=0 start lived pause
    while true; do
        Z=$(fetch_zabava || true)
        if [ -z "$Z" ]; then echo "[$(date -u +%T)] zabava: манифест недоступен, retry 15с"; sleep 15; continue; fi
        mkdir -p "$LIVE/u_450"
        start=$(date +%s)
        ffmpeg -hide_banner -loglevel warning -nostdin -user_agent "$UA" \
            -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 10 \
            -reconnect_on_http_error "404,410,429,500,502,503,504" -i "$Z" \
            -map 0 -c copy $(hls_out u_450)
        lived=$(( $(date +%s) - start ))
        if [ "$lived" -gt 120 ]; then die_count=0; else die_count=$((die_count+1)); fi
        if [ "$die_count" -ge 3 ]; then pause=60; else pause=5; fi
        echo "[$(date -u +%T)] zabava: ffmpeg завершился (код $?, жил ${lived}с), retry ${pause}с"
        sleep $pause
    done
}

nginx   # daemon-режим, слушает 127.0.0.1:8080 (см. nginx.conf)

# потоки: Ю (720=перекод fast, 360=copy), два rutube 24/7 (все copy), zabava
run_rutube_stream "5c9327074e25ca86f3111d4085cbbb65" "u"  "Ю"                          "720:enc720 360:enc360" &
sleep 4
run_rutube_stream "300560a65014ec501a25b1f79df9ad90" "s2" "Rutube 24/7 (Кино и сериалы)" "1080:enc1080 720:enc720s 360:enc360" &
sleep 4
run_rutube_stream "b3019a8983105f5e33f038246f860c32" "s3" "Rutube 24/7 (канал №3)"      "1080:enc1080 720:enc720s 360:enc360" &
sleep 4
run_zabava &

( while true; do regen_root_playlist; sleep 30; done ) &

wait -n
echo "[$(date -u +%T)] один из воркеров завершился — перезапускаю контейнер"
sleep 10