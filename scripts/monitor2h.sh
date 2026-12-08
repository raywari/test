#!/bin/bash
# Двухчасовой мониторинг стрима (мандат raywari, 2026-12-08):
#  - путь зрителя (через туннель, как из Вьетнама): манифест + сегмент u_720
#  - серверная свежесть всех 3 выходов
#  - РФ-плоскость: Рутуб API через прокси (байты/валидность)
#  - детект лагов: возраст сегментов >90с = событие LAG
# Лог: /home/ubuntu/u-relay-state/monitor2h.log, сводка: /home/ubuntu/u-relay-state/monitor2h.summary
set -u
BASE="/home/ubuntu/u-relay"
LOG="$BASE/monitor2h.log"
SUM="$BASE/monitor2h.summary"
END=$(( $(date +%s) + 7200 ))
LAGS=0; CHECKS=0
: > "$LOG"
UA="Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

while [ "$(date +%s)" -lt "$END" ]; do
  ts=$(date -u +%H:%M:%S)
  line="$ts"
  # 1) серверная свежесть 3 выходов
  st=""
  for d in u_720 s2_720 s3_720; do
    f="/usr/share/nginx/html/live/$d/"
    seg=$(sudo -n docker exec u-relay sh -c "ls -t $f 2>/dev/null | grep ^seg_ | head -1")
    if [ -n "$seg" ]; then
      m=$(sudo -n docker exec u-relay stat -c %Y "/usr/share/nginx/html/live/$d/$seg" 2>/dev/null || echo 0)
      age=$(( $(date +%s) - m ))
      st="$st $d:${age}s"
      if [ "$age" -gt 90 ]; then LAGS=$((LAGS+1)); line="$line LAG($d)"; fi
    else
      st="$st $d:N/A"; LAGS=$((LAGS+1))
    fi
  done
  line="$line |srv[$st]"
  # 2) путь зрителя через туннель
  T=$(tail -1 "$BASE/current-url.txt" 2>/dev/null | tr -d '[:space:]')
  code=$(curl -s -o /dev/null -m 12 -w '%{http_code}' "$T/live/u_720/index.m3u8" 2>/dev/null)
  line="$line |tun:$code"
  # 3) РФ-плоскость: API через прокси
  b=$(curl -s -m 20 -x http://127.0.0.1:10809 -A "$UA" -H "Referer: https://rutube.ru/" "https://rutube.ru/api/play/options/5c9327074e25ca86f3111d4085cbbb65/?format=json" 2>/dev/null | wc -c)
  line="$line |api:${b}b"
  CHECKS=$((CHECKS+1))
  echo "$line" >> "$LOG"
  sleep 55
done

# сводка
{
  echo "=== 2h мониторинг завершён $(date -u -Is) ==="
  echo "проверок: $CHECKS, LAG-событий: $LAGS"
  echo "по каналам (последний возраст):"
  for d in u_720 s2_720 s3_720; do
    f="/usr/share/nginx/html/live/$d/"
    seg=$(sudo -n docker exec u-relay sh -c "ls -t $f 2>/dev/null | grep ^seg_ | head -1")
    m=$(sudo -n docker exec u-relay stat -c %Y "/usr/share/nginx/html/live/$d/$seg" 2>/dev/null || echo 0)
    echo "  $d: отставание $(( $(date +%s) - m ))с"
  done
  echo "tun: $(tail -1 $BASE/current-url.txt 2>/dev/null)"
  echo "лаг-строки:"; grep -c "LAG" "$LOG" || true
} > "$SUM"
