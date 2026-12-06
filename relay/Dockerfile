FROM nginx:alpine

# ffmpeg — ремукс потока, curl — получение свежих подписанных ссылок Rutube API
RUN apk add --no-cache ffmpeg curl bash

COPY nginx.conf /etc/nginx/conf.d/default.conf
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh && mkdir -p /usr/share/nginx/html/live

# Важно: nginx слушает ТОЛЬКО 127.0.0.1:8080 (см. nginx.conf), наружу — только cloudflared quick tunnel
EXPOSE 8080

ENTRYPOINT ["/entrypoint.sh"]