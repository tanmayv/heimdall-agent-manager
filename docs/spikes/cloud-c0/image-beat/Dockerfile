# C0 probe 2: outbound-only container. It never listens on a port; it only
# posts a heartbeat to the Worker so we can see how long it stays alive.
FROM --platform=linux/amd64 alpine:3.22
RUN apk add --no-cache curl
COPY beat.sh /beat.sh
RUN chmod +x /beat.sh
ENTRYPOINT ["/beat.sh"]
