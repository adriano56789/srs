#!/usr/bin/env bash
# Deploy SRS v8.0.3 to the VPS, in its own folder and its own container.
# Usage: ./deploy_srs_v8.sh {build|up|down}
set -euo pipefail
HOST_IP="${HOST_IP:-2.25.192.154}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/bolt_mongo}"
SSH_OPTS=(-i "$SSH_KEY" -F /dev/null -o IdentitiesOnly=yes -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o PreferredAuthentications=publickey -o PubkeyAcceptedAlgorithms=+ssh-rsa -o ConnectTimeout=10 -o ConnectionAttempts=1)
# Folder on the VPS for SRS only. Other services live in their own folders.
REMOTE_DIR=/opt/livego/srs
REMOTE_SRC=/opt/livego/srs-src
IMAGE="${IMAGE:-ossrs/srs:5}"
# Ports that must stay free on the VPS: 1935 (rtmp), 1985/8080 (http api/web),
# 8080/1985 were used by the old container. 1985 is also the RTC port for
# WebRTC in some setups; change here if another app uses them.
RTMP_PORT="${RTMP_PORT:-1935}"
HTTP_API_PORT="${HTTP_API_PORT:-1985}"
HTTP_SERVER_PORT="${HTTP_SERVER_PORT:-8080}"
RTC_PORT="${RTC_PORT:-1985}"
LOCAL_SRC="$(cd "$(dirname "$0")" && pwd)/trunk"
log() { printf '[deploy-srs] %s\n' "$*"; }
write_conf() {
  log "Gerando o srs.conf na VPS em ${REMOTE_DIR}"
  mkdir -p /tmp/srs-deploy
  cat > /tmp/srs-deploy/srs.conf <<'CONF'
var rtmp_port 1935;
var rtc_port 1985;
var http_api_port 1985;
var http_server_port 8080;

http_server {
    enabled on;
    root ./objs;
    browse on;
    dir ./objs;
    js_http_api off;
    cross_origin on;
}

http_hooks {
    enabled on;
    export http_hooks_html off;
    hook on_publish /api/srs/publish;
    hook on_unpublish /api/srs/unpublish;
    hook on_play /api/srs/play;
    hook on_stop /api/srs/stop;
}

forward {
    enabled on;
    vhost __defaultVhost_;
    source .*/live/.*/;
    target rtmp://127.0.0.1:1935/live/;
}
CONF
  scp -q -F /dev/null -o IdentitiesOnly=yes -o PreferredAuthentications=publickey /tmp/srs-deploy/srs.conf "${HOST_IP}:${REMOTE_DIR}/srs.conf"
  rm -rf /tmp/srs-deploy
}
build_on_host() {
  log "Enviando a fonte SRS para a VPS..."
  ssh "${SSH_OPTS[@]}" "$HOST_IP" "mkdir -p ${REMOTE_SRC}"
  tar --exclude=.git --exclude=objs -czf /tmp/srs-src.tgz -C "$(dirname "$LOCAL_SRC")" trunk
  scp -q -F /dev/null -o IdentitiesOnly=yes -o PreferredAuthentications=publickey /tmp/srs-src.tgz "$HOST_IP:/tmp/srs-src.tgz"
  ssh "${SSH_OPTS[@]}" "$HOST_IP" "set -e
    rm -rf ${REMOTE_SRC}/*
    tar xzf /tmp/srs-src.tgz -C ${REMOTE_SRC}
    cd ${REMOTE_SRC}/trunk
    tr -d '\r' < configure > configure.tmp
    mv configure.tmp configure
    chmod +x configure
    ./configure
    make -j\$(nproc)"
  log "Build feito. Copiando o binario para ${REMOTE_DIR}/bin/srs"
  ssh "${SSH_OPTS[@]}" "$HOST_IP" "set -e
    mkdir -p ${REMOTE_DIR}/bin
    cp ${REMOTE_SRC}/trunk/objs/srs ${REMOTE_DIR}/bin/srs
    chmod +x ${REMOTE_DIR}/bin/srs"
}
up_container() {
  write_conf
  log "Subindo o container app-srs-new (SRS)"
  ssh "${SSH_OPTS[@]}" "$HOST_IP" "set -e
    cd ${REMOTE_DIR}
    docker rm -f app-srs-new 2>/dev/null || true
    docker run -d --name app-srs-new --restart unless-stopped \
      -p ${RTMP_PORT}:1935 -p ${HTTP_API_PORT}:1985 -p ${HTTP_SERVER_PORT}:8080 -p ${RTC_PORT}:1985/udp \
      -v ${REMOTE_DIR}/srs.conf:/usr/local/srs/conf/docker.conf:ro \
      ${IMAGE}"
  log "Container app-srs-new iniciado."
}
test_srs() {
  log "Testando SRS..."
  ssh "${SSH_OPTS[@]}" "$HOST_IP" "set -e
    sleep 6
    echo -n 'API /api/v1/streams: '; curl -s -o /dev/null -w '%{http_code}\n' -m 5 http://127.0.0.1:1985/api/v1/streams || true
    echo -n 'HTTP /players/: '; curl -s -o /dev/null -w '%{http_code}\n' -m 5 http://127.0.0.1:8080/players/ || true
    docker ps --filter name=app-srs-new --format '{{.Names}} {{.Status}}' || true
    docker logs app-srs-new --tail 15 2>&1 | tail -15 || true"
}
down() {
  ssh "${SSH_OPTS[@]}" "$HOST_IP" "docker rm -f app-srs-new 2>/dev/null || true"
  log "Container app-srs-new removido. Os outros containers nao foram tocados."
}

case "${1:-up}" in
  build) build_on_host; up_container; test_srs ;;
  up) up_container; test_srs ;;
  down) down ;;
  *) echo "Uso: $0 {build|up|down}"; exit 1 ;;
esac
