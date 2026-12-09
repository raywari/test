#!/bin/bash
# 2-часовой мониторинг стрима v2 (мандат raywari):
#  - u_720: клиентский каталог (live)
#  - s2/s3: raw-ось (свежесть) + клиентское окно (сдвиг >= 7110с, иначе SHIFT-LOW)
#  - путь зрителя через туннель: 3 манифеста + сегмент s3 (нормализованный путь)
#  - РФ-плоскость: Рутуб API через прокси (байты)
# Лог: /home/ubuntu/u-relay/monitor2h.log, сводка: /home/ubuntu/u-relay/monitor2h.summary
set -Eeuo pipefail
export LC_ALL=C
BASE="/home/ubuntu/u-relay"
PROXY_SOCKS_PORT="${PROXY_SOCKS_PORT:-10809}"
LOG="$BASE/monitor2h.log"
SUM="$BASE/monitor2h.summary"
END=$(( $(date +%s) + 7200 ))
LAGS=0; SHIFTS=0; CHECKS=0
# Атомарная запись: temp в той же директории -> mv
atomic_write() {
  local target="$1" t
  t=$(mktemp "${target}.XXXXXX") || return 1
  cat > "$t"
  mv -f "$t" "$target"
}
printf '' | atomic_write "$LOG"
UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

seg_age() { # $1=каталог внутри контейнера -> возраст новейшего seg_, 9999 если пусто
  sudo -n docker exec u-relay sh -c "
    d='/usr/share/nginx/html/live/$1/'
    f=\$(ls -t \"\$d\" 2>/dev/null | grep ^seg_ | head -1)
    [ -n \"\$f\" ] || { echo 9999; exit 0; }
    m=\$(stat -c %Y \"\$d\$f\" 2>/dev/null || echo 0)
    echo \$(( \$(date +%s) - m ))"
}

shift_age() { # $1=s2|s3 -> возраст последнего сегмента клиентского окна (цель ~7200с)
  sudo -n docker exec u-relay sh -c "
    f=\$(grep -oE 'seg_[0-9]+' /usr/share/nginx/html/live/${1}_720/index.m3u8 2>/dev/null | tail -1)
    [ -n \"\$f\" ] || { echo 0; exit 0; }
    m=\$(stat -c %Y /usr/share/nginx/html/live/${1}_720_raw/\$f.ts 2>/dev/null || echo 0)
    echo \$(( \$(date +%s) - m ))"
}

while [ "$(date +%s)" -lt "$END" ]; do
  ts=$(date -u +%H:%M:%S)
  line="$ts"
  # u_720: клиентская свежесть (live)
  a=$(seg_age u_720)
  line="$line |u:${a}s"
  if [ "$a" -gt 90 ]; then LAGS=$((LAGS+1)); line="$line LAG(u)"; fi
  # s2/s3: raw-свежесть + сдвиг клиентского окна
  for c in s2 s3; do
    ra=$(seg_age "${c}_720_raw")
    line="$line |${c}raw:${ra}s"
    if [ "$ra" -gt 90 ]; then LAGS=$((LAGS+1)); line="$line LAG(${c})"; fi
    n=$(shift_age "$c")
    line="$line |${c}shift:${n}s"
    if [ "$n" -lt 7110 ]; then SHIFTS=$((SHIFTS+1)); line="$line SHIFT-LOW(${c})"; fi
  done
  # путь зрителя через туннель
  T=$(tail -1 "$BASE/current-url.txt" 2>/dev/null | tr -d '[:space:]')
  for d in u_720 s2_720 s3_720; do
    code=$(curl -s --connect-timeout 5 -o /dev/null -m 12 -w '%{http_code}' "$T/live/$d/index.m3u8" 2>/dev/null)
    line="$line |tun$code"
  done
  S=$(curl -s --connect-timeout 5 -m 10 "$T/live/s3_720/index.m3u8" 2>/dev/null | grep "720_raw" | tail -1 | tr -d "\r" | sed "s|../s3_720_raw/||")
  if [ -n "$S" ]; then sc=$(curl -s --connect-timeout 5 -o /dev/null -m 15 -w '%{http_code}' "$T/live/s3_720_raw/$S" 2>/dev/null); line="$line |seg$sc"; fi
  # РФ-плоскость
  b=$(curl -s --connect-timeout 5 -m 20 -x "http://127.0.0.1:${PROXY_SOCKS_PORT:-10809}" -A "$UA" -H "Referer: https://rutube.ru/" "https://rutube.ru/api/play/options/5c9327074e25ca86f3111d4085cbbb65/?format=json" 2>/dev/null | wc -c)
  line="$line |api:${b}b"
  CHECKS=$((CHECKS+1))
  echo "$line" >> "$LOG"
  sleep 55
done

tmp=$(mktemp "$SUM.XXXXXX") || exit 1
{
  echo "=== 2h мониторинг v2 завершён $(date -u -Is) ==="
  echo "проверок: $CHECKS, LAG-событий: $LAGS, SHIFT-LOW: $SHIFTS"
  echo "u_720 свежесть: $(seg_age u_720)с; s2 raw: $(seg_age s2_720_raw)с; s3 raw: $(seg_age s3_720_raw)с"
  echo "сдвиг клиента: s2=$(shift_age s2)с, s3=$(shift_age s3)с (цель 7200с)"
  echo "туннель: $(tail -1 $BASE/current-url.txt 2>/dev/null)"
} > "$tmp"
mv -f "$tmp" "$SUM"
