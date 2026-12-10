#!/bin/bash
# Ретранслятор: канал Ю + два rutube 24/7-потоки -> локальный HLS на 127.0.0.1:8080
# Источники:
#   Rutube live: API+мастер через VLESS-прокси (PROXY), сам CDN (rtbcdn.ru) напрямую (не геоблокнут).
#                Один API-запрос на цикл потока — title и все варианты берутся из одного ответа.
# Перекод: ABR-лестницы, все ступени из одного входа (единый таймлайн, без микрофризов при переключении).
# Окно HLS у канала Ю: 6с x 30 = 180с; у delayed-каналов клиентское окно 20 сегментов (120с).
set -Eeuo pipefail
export LC_ALL=C

UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
PROXY_SOCKS_PORT="${PROXY_SOCKS_PORT:-10809}"
PROXY="${PROXY:-http://127.0.0.1:${PROXY_SOCKS_PORT}}"
LOGO_U="https://pic.rtbcdn.ru/user/aa/d1/aad18574ca01169022fd46514b0c69ed.jpg"

ROOT=/usr/share/nginx/html
LIVE="$ROOT/live"
mkdir -p "$LIVE"

# Состояние (кэш мастеров, lastre, last_edge) — volume /var/lib/relay-state.
# Состояние (кэш мастеров, lastre, last_edge) — volume /mnt/state (монтируется в контейнер).
STATE="/mnt/state"; [ -d "$STATE" ] || STATE="$LIVE"
mkdir -p "$STATE"

# Атомарная запись: stdin -> временный файл в той же директории -> mv -f.
atomic_write() {
    local target="$1" t
    t=$(mktemp "${target}.XXXXXX") || return 1
    cat > "$t"
    chmod 644 "$t"
    mv -f "$t" "$target"
}

fetch_api() { # $1=video_id -> тело API (в нём и title, и ссылка на мастер)
    # Dual-path: сначала через прокси (основной путь — API геоблокнут из ЕС),
    # при пустом ответе — прямая попытка (fallback на случай смерти VLESS-сервера)
    local out
    out=$(curl -s --connect-timeout 5 -m 30 -x "$PROXY" -A "$UA" -H "Referer: https://rutube.ru/" \
        "https://rutube.ru/api/play/options/${1}/?format=json" 2>/dev/null) || true
    if [ "${#out}" -lt 100 ]; then
        out=$(curl -s --connect-timeout 5 -m 20 -A "$UA" -H "Referer: https://rutube.ru/" \
            "https://rutube.ru/api/play/options/${1}/?format=json" 2>/dev/null) || true
        if [ -n "$out" ]; then
            echo "[$(date -u +%T)] fetch_api: прокси мёртв, отвечено напрямую (${#out} байт)" >&2
        fi
    fi
    printf '%s' "$out"
}

api_master() { # $1=api_body -> master url
    # Приоритет: master_playlist_url -> livestream-мастер (Rutub переехал туда для части каналов)
    local m
    m=$(printf '%s' "$1" | grep -oE '"master_playlist_url":"https://[^"]+\.m3u8[^"]*"' | head -1 | cut -d'"' -f4) || m=""
    if [ -z "$m" ]; then
        m=$(printf '%s' "$1" | grep -oE 'https://bl\.rutube\.ru/livestream/[^"]+\.m3u8[^"]*' | head -1) || m=""
    fi
    if [ -z "$m" ]; then
        m=$(printf '%s' "$1" | grep -oE 'https://[^"]+\.m3u8[^"]*' | head -1) || m=""
    fi
    printf '%s' "$m" | sed 's/\\u0026/\&/g' | tr -d '"'
}

api_title() { # $1=api_body -> название канала
    local t
    t=$(printf '%s' "$1" | grep -oE '"title":"[^"]{0,120}"' | head -1 | cut -d'"' -f4) || t=""
    printf '%s' "$t"
}

fetch_master() { # $1=master url -> тело мастера (Origin обязателен: livestream-хост без него 403)
    curl -s --connect-timeout 5 -m 30 -x "$PROXY" -A "$UA" -H "Referer: https://rutube.ru/" -H "Origin: https://rutube.ru" -H "Accept: */*" "$1"
}

pick_variant() { # $1=master_body $2=разрешение -> URL варианта
    local url
    url=$(printf '%s\n' "$1" | grep -E "/${2}p[^/ ]*\.m3u8" | head -1 | tr -d '\r' | xargs) || url=""
    if [ -z "$url" ]; then
        return 0
    fi
    printf '%s\n' "$url"
}

# Окно HLS у канала Ю: 30x6с=180с, чтобы плеер пережил просадки канала.
# temp_file: сегменты пишутся во временный файл и только затем переименовываются —
# манифест/nginx не видят недописанный сегмент.
hls_out() { # $1=dir
    echo -f hls -hls_time 6 -hls_list_size 12 -hls_flags delete_segments+append_list+temp_file \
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
    echo -f hls -hls_time 6 -hls_list_size 2400 -hls_flags delete_segments+append_list+temp_file \
        -hls_segment_filename "$LIVE/${1}_raw/seg_%05d.ts" "$LIVE/${1}_raw/index.m3u8"
}

# Размер клиентского окна delayed-каналов (сегменты).
WINDOW_SIZE=20

gen_delayed() { # $1=prefix — клиентский index.m3u8: окно 20 сегментов на отставании
    # Окно формируется по НОМЕРУ сегмента (не по mtime — устойчиво к паузам записи
    # и переписыванию индекса). Защита от отката: край не уменьшается после публикации.
    local p=$1
    local raw="$LIVE/${p}_720_raw/index.m3u8" out="$LIVE/${p}_720/index.m3u8"
    if [ ! -s "$raw" ]; then
        return 0
    fi
    local edge name inf='' line n digits firstseq='' count=0
    local -a pairs=()
    local pending_disc=0
    edge=$(grep -oE "seg_[0-9]+" "$raw" | tail -1 | tr -dc 0-9) || edge=""
    if [ -z "$edge" ]; then
        echo "[$(date -u +%T)] $p: raw index пуст, окно не генерируется" >&2
        return 0
    fi
    edge=$((10#$edge))
    local last_edge_file="$STATE/last_edge_$p"
    local last_edge=-1
    if [ -s "$last_edge_file" ]; then
        last_edge=$(cat "$last_edge_file")
    fi
    if [ "$edge" -lt "$last_edge" ]; then
        echo "[$(date -u +%T)] $p: откат edge=$edge < last_edge=$last_edge — окно не откатывается" >&2
        return 0
    fi
    if [ "$edge" -lt 1220 ]; then
        echo "[$(date -u +%T)] $p: ось слишком короткая (edge=$edge < 1220), окно не генерируется" >&2
        return 0
    fi
    local lo=$((edge-1219)) hi=$((edge-1200))
    while IFS= read -r line; do
        case "$line" in
            \#EXT-X-DISCONTINUITY)
                pending_disc=1
                ;;
            \#EXTINF*)
                inf="$line"
                ;;
            seg_*.ts)
                name="$line"
                digits=${name#seg_}; digits=${digits%.ts}
                [[ $digits =~ ^[0-9]{1,16}$ ]] || return 0
                n=$((10#$digits))
                if [ "$n" -ge "$lo" ] && [ "$n" -le "$hi" ]; then
                    [[ -n $inf && $n -eq $((lo+count)) ]] || return 0
                    if [ -z "$firstseq" ]; then firstseq=$n; fi
                    if [ "$pending_disc" -eq 1 ]; then
                        pairs+=("#EXT-X-DISCONTINUITY")
                    fi
                    pairs+=("$inf" "../${p}_720_raw/$name")
                    count=$((count+1))
                fi
                inf=""; pending_disc=0
                ;;
        esac
    done < "$raw"
    # валидация: ровно WINDOW_SIZE сегментов и все они существуют/не пусты
    if [ "$count" -ne "$WINDOW_SIZE" ]; then
        echo "[$(date -u +%T)] $p: окно неполное (count=$count != $WINDOW_SIZE), манифест не обновлён" >&2
        return 0
    fi
    local l f bad=0
    for l in "${pairs[@]}"; do
        case "$l" in
            ../*)
                f="$LIVE/${l#../}"
                if [ ! -s "$f" ]; then
                    echo "[$(date -u +%T)] $p: сегмент ${l#../} отсутствует/пуст" >&2
                    bad=1
                    break
                fi
                ;;
        esac
    done
    if [ "$bad" -eq 1 ]; then
        return 0
    fi
    [[ -n $firstseq ]] || return 0
    local tmp
    tmp=$(mktemp "${out}.XXXXXX") || return 1
    chmod 644 "$tmp"
    {
        echo "#EXTM3U"
        echo "#EXT-X-VERSION:3"
        echo "#EXT-X-TARGETDURATION:6"
        echo "#EXT-X-MEDIA-SEQUENCE:$firstseq"
        for l in "${pairs[@]}"; do
            echo "$l"
        done
    } > "$tmp"
    mv -f "$tmp" "$out"
    # запоминаем опубликованный край (запрет отката)
    printf '%s' "$hi" | atomic_write "$last_edge_file"
}

# Единый 720p-энкод для всех каналов: вход = нативный 720 (1080 не трогаем),
# 1500k CBR superfast (юзер: безопасно для 720p, минус трафик).
# -threads 1: на 2 vCPU не давать libx264 растягивать потоки (LA был 5.65).
ENC720=(-c:v libx264 -preset superfast -threads 1 -b:v 1500k -maxrate 1500k -bufsize 3000k \
    -x264-params "nal-hrd=cbr:force-cfr=1" \
    -force_key_frames "expr:gte(t,n_forced*6)" -c:a copy)
# 1080p s2/s3: superfast 2800k CBR (запас CPU).
ENC1080=(-c:v libx264 -preset superfast -threads 1 -b:v 2800k -maxrate 2800k -bufsize 5600k \
    -x264-params "nal-hrd=cbr:force-cfr=1" \
    -force_key_frames "expr:gte(t,n_forced*6)" -c:a copy)
# 360p: энкод из того же входа, что и топ-слот — единый таймлайн, ABR-переключение без микрофризов.
ENC360=(-c:v libx264 -preset superfast -threads 1 -b:v 900k -maxrate 900k -bufsize 1800k \
    -x264-params "nal-hrd=cbr:force-cfr=1" -vf "scale=-2:360" \
    -force_key_frames "expr:gte(t,n_forced*6)" -c:a copy)

regen_root_playlist() { # корневой playlist.m3u: только реально живущие выходы
    local out f dir prefix res title logo fbres nowtxt
    out="#EXTM3U"
    for f in "$LIVE"/*/index.m3u8; do
        if [ -f "$f" ]; then
            dir=$(basename "$(dirname "$f")")
            case "$dir" in *_raw) continue;; esac
            prefix="${dir%_*}"; res="${dir##*_}"
            title=""; logo=""
            if [ -s "$LIVE/$prefix.title" ]; then title=$(cat "$LIVE/$prefix.title"); fi
            case "$prefix" in
                u)  logo="$LOGO_U" ;;
                s2) if [ -z "$title" ]; then title="Rutube 24/7 (Кино и сериалы)"; fi ;;
                s3) if [ -z "$title" ]; then title="Rutube 24/7 (канал №3)"; fi ;;
                *)  if [ -z "$title" ]; then title="$prefix"; fi ;;
            esac
            fbres=""
            if [ -s "$LIVE/$prefix.map" ]; then fbres=$(grep -m1 "^${dir}=" "$LIVE/$prefix.map" 2>/dev/null | cut -d= -f2) || fbres=''; fi
            nowtxt=""
            if [ -r "/mnt/now/$prefix.json" ]; then nowtxt=$(sed -n 's/.*"now"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "/mnt/now/$prefix.json" 2>/dev/null | head -1); fi
            out+=$'\n'"#EXTINF:-1 tvg-logo=\"$logo\",$title — ${res}p${fbres:+ → $fbres fallback}${nowtxt:+ · $nowtxt} (relay)"$'\n'"live/$dir/index.m3u8"
        fi
    done
    # master-плейлисты ABR: один URL на канал, плеер сам переключает качество.
    # Лестница: 1080 -> 720 -> 360 (при провале скорости часть выпадает).
    for m in u s2 s3; do
        {
            echo "#EXTM3U"; echo "#EXT-X-VERSION:3"
            for step in 1080 720 360; do
                if [ "$m" = u ] && [ "$step" = 1080 ]; then continue; fi
                if [ ! -s "$LIVE/${m}_${step}/index.m3u8" ]; then continue; fi
                case "$step" in
                    1080) echo '#EXT-X-STREAM-INF:BANDWIDTH=3200000,RESOLUTION=1920x1080';;
                    720)  echo '#EXT-X-STREAM-INF:BANDWIDTH=2100000,RESOLUTION=1280x720';;
                    360)  echo '#EXT-X-STREAM-INF:BANDWIDTH=1100000,RESOLUTION=640x360';;
                esac
                echo "${m}_${step}/index.m3u8"
            done
        } | atomic_write "$LIVE/${m}_master.m3u8"
        title=""
        if [ -s "$LIVE/$m.title" ]; then title=$(cat "$LIVE/$m.title"); fi
        case "$m" in
            u) title="Ю";;
            s2) if [ -z "$title" ]; then title="Rutube 24/7 (Кино и сериалы)"; fi;;
            s3) if [ -z "$title" ]; then title="Rutube 24/7 (канал №3)"; fi;;
        esac
        nowtxt=""
        if [ -r "/mnt/now/$m.json" ]; then nowtxt=$(sed -n 's/.*"now"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "/mnt/now/$m.json" 2>/dev/null | head -1); fi
        out+=$'\n'"#EXTINF:-1 tvg-logo=\"$LOGO_U\",$title — ABR авто-качество${nowtxt:+ · $nowtxt} (relay)"$'\n'"live/${m}_master.m3u8"
    done
    printf '%s\n' "$out" | atomic_write "$ROOT/playlist.m3u"
    if [ -s /mnt/now/epg.xml ]; then
        atomic_write "$ROOT/epg.xml" < /mnt/now/epg.xml
    fi
    # delayed-плейлисты s2/s3: клиентское окно со сдвигом DELAY_S (2 часа)
    for p in $DELAYED; do gen_delayed "$p"; done
}

pick_slot() { # $1=слот (1080|720|360) $2=master_body -> "res url": лучший ≤ слота, иначе худший выше
    local slot=$1 body=$2 res url bestres="" best="" upres="" up=""
    for res in 1080 720 360; do
        url=$(pick_variant "$body" "$res" || true)
        if [ -z "$url" ]; then
            continue
        fi
        if [ "$res" -le "$slot" ]; then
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
        if [ -n "$res" ]; then sum=$((sum+res)); fi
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
            if [ "${#api}" -lt 100 ]; then
                sleep 3
                continue
            fi
            master=$(api_master "$api")
            if [ -z "$master" ]; then
                sleep 3
                continue
            fi
            body=$(fetch_master "$master" || true)
            cand=$(plan_score "$body" "$variants")
            if [ "$cand" -gt "$best_have" ]; then
                best_have=$cand; best_id=$id; best_api=$api; best_body=$body
            fi
            if [ "$best_have" -eq "$wsum" ]; then
                break
            fi
            sleep 3
        done
        # Флап-защита: свежий источник пуст -> играем последний рабочий мастер (URL живут часами)
        if [ -z "$best_id" ] || [ "$best_have" -le 0 ]; then
            if [ -s "$STATE/$prefix.cache" ]; then
                age=$(( $(date +%s) - $(cat "$STATE/$prefix.cache.ts" 2>/dev/null || echo 0) ))
                # 24 часа: variant-токены Рутуба живут сутками (наблюдалось 33+ часов)
                if [ "$age" -lt 86400 ]; then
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
            printf '%s' "$best_body" | atomic_write "$STATE/$prefix.cache"
            printf '%s' "$(date +%s)" | atomic_write "$STATE/$prefix.cache.ts"
        fi
        title=$(api_title "$best_api")
        if [ -z "$title" ]; then title="$fb"; fi
        printf '%s' "$title" | atomic_write "$LIVE/$prefix.title"
        ins=(); outs=(); idx=0; score=0; mlines=""
        printf '' | atomic_write "$LIVE/$prefix.map"
        local -A in_idx=()
        local top_idx=""
        for v in $variants; do
            res=${v%%:*}; mode=${v##*:}

            read -r sres surl <<< "$(pick_slot "$res" "$best_body")"
            if [ -z "$sres" ]; then
                continue
            fi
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
            if [ "$sres" != "$res" ]; then
                mlines+="${prefix}_${res}=${sres}p"$'\n'
            fi
        done
        printf '%s' "$mlines" | atomic_write "$LIVE/$prefix.map"
        echo "[$(date -u +%T)] $prefix ($title): ffmpeg, слотов $idx (score=$score/$wsum, id=${best_id:0:8})"
        plan_start=$(date +%s)
        ffmpeg -hide_banner -loglevel warning -nostdin "${ins[@]}" "${outs[@]}" &
        fpid=$!
        # Гистерезис: перезапуск на улучшение только если оно подтверждено 2 замерами подряд,
        # даёт >=720 (целую ступень качества) и прошло >=900с с прошлого перезапуска.
        imp=0; last_re=0
        if [ -s "$STATE/$prefix.lastre" ]; then last_re=$(cat "$STATE/$prefix.lastre"); fi
        while kill -0 $fpid 2>/dev/null; do
            if [ "$score" -lt "$wsum" ]; then
                sleep 90
                cand=0
                for id in $ids; do
                    api2=$(fetch_api "$id" || true)
                    if [ "${#api2}" -lt 100 ]; then continue; fi
                    master2=$(api_master "$api2")
                    if [ -z "$master2" ]; then continue; fi
                    body2=$(fetch_master "$master2" || true)
                    have=$(plan_score "$body2" "$variants")
                    if [ "$have" -gt "$cand" ]; then cand=$have; fi
                    if [ "$cand" -ge "$wsum" ]; then break; fi
                    sleep 3
                done
                now=$(date +%s)
                if [ "$cand" -gt "$score" ]; then
                    imp=$((imp+1))
                    if [ "$imp" -ge 2 ] && [ $((cand-score)) -ge 360 ] && [ $((now-last_re)) -ge 900 ]; then
                        echo "[$(date -u +%T)] $prefix: улучшение стабильно (score $score->$cand) — перезапуск ffmpeg"
                        printf '%s\n' "$now" | atomic_write "$STATE/$prefix.lastre"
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
        wait "$fpid" || true
        # Спокойный фоллбэк: если играли по кэшу и ffmpeg умер быстро (<120с),
        # кэш содержит мёртвые URL — инвалидируем, следующий цикл возьмёт свежий API
        # (реальный деградировавший набор, напр. 360p -> ремукс) без крашлупа.
        if [ "$used_cache" = "1" ]; then
            if [ $(( $(date +%s) - plan_start )) -lt 120 ]; then
                rm -f "$STATE/$prefix.cache"
                echo "[$(date -u +%T)] $prefix: кэш-план умер за <120с — кэш инвалидирован, цикл берёт свежий API"
            fi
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
        if [ -d "$d" ]; then
            newest=$(awk '/^seg_[0-9]+\.ts$/ {s=$0} END {if (s!="") print s}' "${d}index.m3u8" 2>/dev/null) || continue
            if [ -n "$newest" ]; then
                m=$(stat -c %Y "$d$newest" 2>/dev/null) || continue
                if [ $((now - m)) -le 180 ]; then continue; fi
                pids=$(pgrep -f "$LIVE/$dir/seg_" 2>/dev/null) || continue
                echo "[$(date -u +%T)] watchdog: $dir застрял ($((now-m))с) — убиваю ffmpeg (${pids})"
                kill -9 $pids 2>/dev/null || :
            fi
        fi
    done
done ) &

wait -n
echo "[$(date -u +%T)] один из воркеров завершился — перезапускаю контейнер"
sleep 10
