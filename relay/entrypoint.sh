#!/bin/bash
# Ретранслятор: канал Ю + два rutube 24/7-потока -> локальный HLS на 127.0.0.1:8080
# Источники:
#   Rutube live: API+мастер через VLESS-прокси (PROXY), сам CDN (rtbcdn.ru) напрямую (не геоблокнут).
#                Один API-запрос на цикл потока — title и все варианты берутся из одного ответа.
# Перекод: ABR-лестницы, все ступени из одного входа (единый таймлайн, без микрофризов при переключении).
# Окно HLS у всех: 6с x 12 = 72с.
set -u

UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
PROXY="${PROXY:-http://127.0.0.1:10809}"          # http-inbound xray (см. setup_vless.py)
LOGO_U="https://pic.rtbcdn.ru/user/aa/d1/aad18574ca01169022fd46514b0c69ed.jpg"

ROOT=/usr/share/nginx/html
LIVE="$ROOT/live"
mkdir -p "$LIVE"
# Персистентное состояние (кэш мастеров, lastre): переживает пересоздание контейнера,
# если каталог смонтирован volume'ом; иначе живёт внутри контейнера.
STATE="/mnt/state"; [ -d "$STATE" ] || STATE="$LIVE"

fetch_api() { # $1=video_id -> тело API (в нём и title, и ссылка на мастер)
    # Dual-path: сначала через прокси (основной путь — API геоблокнут из ЕС),
    # при пустом ответе — прямая попытка (fallback на случай смерти VLESS-сервера)
    local out
    out=$(curl -s -m 30 -x "$PROXY" -A "$UA" -H "Referer: https://rutube.ru/" \
        "https://rutube.ru/api/play/options/${1}/?format=json" 2>/dev/null) || true
    if [ "${#out}" -lt 100 ]; then
        out=$(curl -s -m 20 -A "$UA" -H "Referer: https://rutube.ru/" \
            "https://rutube.ru/api/play/options/${1}/?format=json" 2>/dev/null) || true
        [ -n "$out" ] && echo "[$(date -u +%T)] fetch_api: прокси мёртв, отвечено напрямую (${#out} байт)" >&2
    fi
    printf '%s' "$out"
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

hls_out() { # $1=dir — окно 12x6с=72с, чтобы плеер переживал просадки канала
    echo -f hls -hls_time 6 -hls_list_size 12 -hls_flags delete_segments+append_list \
        -hls_segment_filename "$LIVE/$1/seg_%05d.ts" "$LIVE/$1/index.m3u8"
}

# Delayed-каналы (24/7-миксы): ffmpeg пишет raw-ось 2.5ч, клиент получает сегменты
# со сдвигом DELAY_S (2 часа) — сбои источника отрабатываются «за кадром».
DELAYED="s2 s3"
DELAY_S=7200

hls_out_raw() { # $1=dir — raw-ось для delayed-каналов: окно 2400x6с=4ч на диске.
    # 2400, а не 1500: сдвиг клиента 1200 сегментов + запас 1200 — клиент,
    # отставший/догоняющий, никогда не упирается в уже удалённый delete_segments'ом файл.
    mkdir -p "$LIVE/${1}_raw"
    echo -f hls -hls_time 6 -hls_list_size 2400 -hls_flags delete_segments+append_list \
        -hls_segment_filename "$LIVE/${1}_raw/seg_%05d.ts" "$LIVE/${1}_raw/index.m3u8"
}

gen_delayed() { # $1=prefix — клиентский index.m3u8: окно 20 сегментов на отставании
    # 1200 сегментов (2ч) от КРАЯ ЗАПИСИ по НОМЕРУ (не по mtime — устойчиво к паузам
    # записи и мержу старых/новых осей). Окно всегда целиком внутри дискового окна
    # ffmpeg (2400) — никаких удалённых файлов и дыр в sequence.
    local p=$1
    local raw="$LIVE/${p}_720_raw/index.m3u8" out="$LIVE/${p}_720/index.m3u8"
    [ -s "$raw" ] || return 0
    # край записи = последний сегмент в raw-index (ffmpeg-порядок)
    local edge name inf buf="" line n first last
    edge=$(grep -oE "seg_[0-9]+" "$raw" | tail -1 | tr -dc 0-9)
    edge=$((10#$edge))
    [ "$edge" -lt 1220 ] && return 0   # ось моложе 2ч: манифест не трогаем (нет прыжков)
    # окно: [edge-1219 .. edge-1200] — 20 сегментов, скользит за краем на 2ч
    local lo=$((edge-1219)) hi=$((edge-1200))
    # вырезаем EXTINF-пары для диапазона одним проходом
    while IFS= read -r line; do
        case "$line" in
            \#EXTINF*) inf="$line";;
            seg_*.ts)
                name="$line"; n=$((10#$(printf '%s' "$name" | tr -dc 0-9)))
                if [ "$n" -ge "$lo" ] && [ "$n" -le "$hi" ]; then
                    buf="$buf"$'\n'"$inf"$'\n'"../${p}_720_raw/$name"
                fi
                inf=""
                ;;
        esac
    done < "$raw"
    local body
    body=$(printf '%s' "$buf" | tail -40)
    [ -z "$body" ] && return 0
    local firstseq
    firstseq=$(printf '%s' "$body" | grep -oE "seg_[0-9]+\.ts" | head -1 | tr -dc 0-9)
    firstseq=$((10#$firstseq))
    {
        echo "#EXTM3U"; echo "#EXT-X-VERSION:3"; echo "#EXT-X-TARGETDURATION:6"
        echo "#EXT-X-MEDIA-SEQUENCE:$firstseq"
        printf '%s\n' "$body"
    } > "$out"
}

# Единый 720p-энкод для всех каналов: вход = нативный 720 (1080 не трогаем),
# 1500k CBR superfast (юзер: безопасно для 720p, минус трафик).
ENC720=(-c:v libx264 -preset superfast -threads 2 -b:v 1500k -maxrate 1500k -bufsize 3000k \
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


regen_root_playlist() { # корневой playlist.m3u: только реально живущие выходы
    local out f dir prefix res title logo fbres
    out="#EXTM3U"
    for f in "$LIVE"/*/index.m3u8; do
        [ -f "$f" ] || continue
        dir=$(basename "$(dirname "$f")")
        case "$dir" in *_raw) continue;; esac
        prefix="${dir%_*}"; res="${dir##*_}"
        title=""; logo=""
        if [ -s "$LIVE/$prefix.title" ]; then title=$(cat "$LIVE/$prefix.title"); fi
        case "$prefix" in
            u)  logo="$LOGO_U" ;;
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
    # delayed-плейлисты s2/s3: клиентское окно со сдвигом DELAY_S (2 часа)
    for p in $DELAYED; do gen_delayed "$p"; done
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
    local sres surl mlines score used_cache=0 plan_start=0
    want=$(echo $variants | wc -w)
    wsum=0; for v in $variants; do wsum=$((wsum+${v%%:*})); done
    while true; do
        best_have=-1; best_id=""; best_api=""; best_body=""; used_cache=0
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
                # 7 дней: variant-токены Рутуба живут сутками (наблюдалось 33+ часов),
                # кэш-план может стримить дни, пока прокси/API мертвы
                if [ "$age" -lt 604800 ]; then
                    best_body=$(cat "$STATE/$prefix.cache"); best_id="cache"; used_cache=1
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

            read -r sres surl <<< "$(pick_slot "$res" "$best_body")"
            [ -z "$sres" ] && continue
            if [ -z "${in_idx[$sres]:-}" ]; then
                ins+=(-user_agent "$UA" -reconnect 1 -reconnect_streamed 1 -reconnect_delay_max 10 \
                    -reconnect_on_http_error "404,410,429,500,502,503,504" -i "$surl")
                in_idx[$sres]=$idx; top_idx=$idx; top_res=$sres; idx=$((idx+1))
            fi
            mkdir -p "$LIVE/${prefix}_${res}"
            if [ "$mode" = "enc720d" ]; then
                # delayed-канал: любые выходы пишутся в raw-ось (клиент получит со сдвигом DELAY_S)
                if [ "$sres" = "720" ]; then
                    outs+=(-map "${in_idx[$sres]}" "${ENC720[@]}" $(hls_out_raw "${prefix}_${res}"))
                else
                    outs+=(-map "${in_idx[$sres]}" -c copy $(hls_out_raw "${prefix}_${res}"))
                fi
            elif [ "$mode" = "enc720" ] && [ "$sres" = "720" ]; then
                outs+=(-map "${in_idx[$sres]}" "${ENC720[@]}" $(hls_out "${prefix}_${res}"))
            else
                outs+=(-map "${in_idx[$sres]}" -c copy $(hls_out "${prefix}_${res}"))
            fi
            score=$((score+sres))
            [ "$sres" != "$res" ] && mlines+="${prefix}_${res}=${sres}p"$'\n'
        done
        printf '%s' "$mlines" > "$LIVE/$prefix.map"
        echo "[$(date -u +%T)] $prefix ($title): ffmpeg, слотов $idx (score=$score/$wsum, id=${best_id:0:8})"
        plan_start=$(date +%s)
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
        # Спокойный фоллбэк: если играли по кэшу и ffmpeg умер быстро (<120с),
        # кэш содержит мёртвые URL — инвалидируем, следующий цикл возьмёт свежий API
        # (реальный деградировавший набор, напр. 360p -> ремукс) без крашлупа.
        if [ "$used_cache" = "1" ] && [ $(( $(date +%s) - plan_start )) -lt 120 ]; then
            rm -f "$STATE/$prefix.cache"
            echo "[$(date -u +%T)] $prefix: кэш-план умер за <120с — кэш инвалидирован, цикл берёт свежий API"
        fi
        echo "[$(date -u +%T)] $prefix: ffmpeg завершился (код $?), retry 5с"
        sleep 5
    done
}

nginx   # daemon-режим, слушает 127.0.0.1:8080 (см. nginx.conf)

# потоки: Ю (720-энкод + 360-энкод), два rutube 24/7 (1080/720/360 — энкоды одного входа)
# Один 720p-выход на канал. Ю — live (телепрограмма). s2/s3 — delayed (энкод в raw-ось,
# клиент получает со сдвигом DELAY_S=2ч: сбои источников отрабатываются за кадром).
run_rutube_stream "5c9327074e25ca86f3111d4085cbbb65" "u"  "Ю"                          "720:enc720" &
sleep 4
run_rutube_stream "300560a65014ec501a25b1f79df9ad90" "s2" "Rutube 24/7 (Кино и сериалы)" "720:enc720d" &
sleep 4
run_rutube_stream "b3019a8983105f5e33f038246f860c32" "s3" "Rutube 24/7 (канал №3)"      "720:enc720d" &
sleep 4

# regen каждые 10с: окно движется мелкими шагами, клиент не упирается
# в край на 30с между обновлениями (квантование окна = периодические фризы)
( while true; do regen_root_playlist; sleep 10; done ) &

# Watchdog зомби-энкодеров: ffmpeg жив, а сегменты канала застряли >3 мин
# (мёртвый инпут при живом процессе, как в инциденте 2026-12-08) — kill, цикл перепланирует
( while true; do
    sleep 60
    now=$(date +%s)
    for dir in u_720 s2_720_raw s3_720_raw; do
        d="$LIVE/$dir/"
        [ -d "$d" ] || continue
        newest=$(ls -t "$d" 2>/dev/null | grep "^seg_" | head -1)
        [ -z "$newest" ] && continue
        m=$(stat -c %Y "$d$newest" 2>/dev/null) || continue
        [ $((now - m)) -le 180 ] && continue
        pids=$(pgrep -f "$LIVE/$dir/seg_" 2>/dev/null) || continue
        echo "[$(date -u +%T)] watchdog: $dir застрял ($((now-m))с) — убиваю ffmpeg (${pids})"
        kill -9 $pids 2>/dev/null
    done
done ) &

wait -n
echo "[$(date -u +%T)] один из воркеров завершился — перезапускаю контейнер"
sleep 10