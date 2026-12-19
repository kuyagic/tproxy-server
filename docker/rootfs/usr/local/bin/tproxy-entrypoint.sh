#!/usr/bin/env bash
# Single-container entrypoint for tproxy-server + official MTProxy backend.
# Supersedes s6/supervisord: starts both processes, supervises them, and
# forwards signals so `podman stop` tears everything down cleanly.
set -euo pipefail

log() { printf '[tproxy] %s\n' "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

: "${TPROXY_HOSTNAME:?TPROXY_HOSTNAME (public lowercase hostname used in the Telegram WEB proxy) is required}"
HOSTNAME_L="$TPROXY_HOSTNAME"
[[ "$HOSTNAME_L" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || die "TPROXY_HOSTNAME must be lowercase ASCII hostname"
[[ "$HOSTNAME_L" != *..* ]] || die "TPROXY_HOSTNAME is invalid"

# Client-facing MTProxy secret: 32 hex chars (16 bytes). Optional 0xdd/0xee prefix
# forms are accepted by the relay, but the plain 32-hex form is what users paste.
SECRET="${TPROXY_SECRET:?TPROXY_SECRET (32 hex chars, `openssl rand -hex 16`) is required}"
SECRET="${SECRET,,}"
[[ "$SECRET" =~ ^[0-9a-f]{32}$ ]] || die "TPROXY_SECRET must be 32 hex chars (use: openssl rand -hex 16)"

BASE_PATH="${TPROXY_BASE_PATH:-}"
BASE_PATH="${BASE_PATH#/}"; BASE_PATH="${BASE_PATH%/}"
CARRY_MODE="${TPROXY_CARRIER_MODE:-https}"
case "$CARRY_MODE" in
  https|https-lanes|websocket|websocket-lanes) ;;
  *) die "TPROXY_CARRIER_MODE must be https, https-lanes, websocket or websocket-lanes" ;;
esac

PUBLIC_ADDR="${TPROXY_PUBLIC_ADDR:-}"
MTPROXY_PORT="${MTPROXY_PORT:-2398}"
LISTEN="${TPROXY_LISTEN:-127.0.0.1:8080}"
ADMIN_LISTEN="${TPROXY_ADMIN_LISTEN:-127.0.0.1:8081}"
SITE_DIR="${TPROXY_SITE_DIR:-/srv/tproxy-site}"
TOKEN_KEY_FILE="${TPROXY_TOKEN_KEY_FILE:-}"
PUBLIC_UPSTREAM="${TPROXY_PUBLIC_UPSTREAM:-}"
STATIC_ROUTES="${TPROXY_STATIC_ROUTES:-exact}"
LIMITS_JSON="${TPROXY_LIMITS_JSON:-}"
TIMEOUTS_JSON="${TPROXY_TIMEOUTS_JSON:-}"
MTPROXY_NAT="${MTPROXY_NAT_ARGS:-}"
# Bind address for the MTProxy -H listener (patched --http-bind option, see
# patches/0002-mtproxy-http-bind.patch). The relay reaches it over 127.0.0.1
# inside the same container, so loopback keeps the port off public interfaces
# even with host networking. Unlike --address this does not touch outbound
# connections to Telegram.
MTPROXY_BIND_ADDR="${MTPROXY_BIND_ADDR:-127.0.0.1}"
REFRESH_HOURS="${MTPROXY_REFRESH_HOURS:-24}"

# ── Token key (persistent, never rotated by accident) ───────────────────────
KEY_DIR="${TPROXY_KEY_DIR:-/var/lib/tproxy}"
KEY_FILE="${TOKEN_KEY_FILE:-$KEY_DIR/token.key}"
mkdir -p "$KEY_DIR" "$(dirname "$KEY_FILE")"
if [[ ! -f "$KEY_FILE" ]]; then
  umask 077
  head -c 32 /dev/urandom > "$KEY_FILE"
  log "generated new token.key in $KEY_FILE (persist this volume)"
fi
[[ "$(wc -c < "$KEY_FILE")" -eq 32 ]] || die "$KEY_FILE must be exactly 32 bytes"
chmod 0400 "$KEY_FILE"

# ── MTProxy backend config (fetch once, refresh happens in background) ───────
MTPROXY_DIR=/etc/mtproxy
SECRET_FILE="$MTPROXY_DIR/proxy-secret"
MULTI_FILE="$MTPROXY_DIR/proxy-multi.conf"
fetch_mtproxy_files() {
  local s tmp
  tmp="$(mktemp "$MTPROXY_DIR/.fetch.XXXXXX")"
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --output "$tmp" https://core.telegram.org/getProxySecret
  [[ "$(wc -c < "$tmp")" -eq 128 ]] || { rm -f "$tmp"; die "bad getProxySecret"; }
  mv -f "$tmp" "$SECRET_FILE"
  tmp="$(mktemp "$MTPROXY_DIR/.fetch.XXXXXX")"
  curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --tlsv1.2 \
    --output "$tmp" https://core.telegram.org/getProxyConfig
  grep -q '^default ' "$tmp" && grep -q '^proxy_for ' "$tmp" || { rm -f "$tmp"; die "bad getProxyConfig"; }
  mv -f "$tmp" "$MULTI_FILE"
}
if [[ ! -s "$SECRET_FILE" || ! -s "$MULTI_FILE" ]]; then
  log "fetching official MTProxy secret/config"
  fetch_mtproxy_files
fi

# ── NAT detection: MTProxy hashes its own source address into middle-end keys.
# Inside a container (podman bridge) that address is private, so unless the
# public egress IP is supplied the proxy accepts clients but never answers.
NAT_ARGS=()
if [[ -n "$MTPROXY_NAT" ]]; then
  read -r -a NAT_ARGS <<< "$MTPROXY_NAT"
else
  LOCAL_ADDR="${MTPROXY_LOCAL_ADDR:-}"
  if [[ -z "$LOCAL_ADDR" ]]; then
    # Inside a container netns the socket leaves via the container's own
    # interface address; that is what MTProxy hashes into its middle-end keys.
    LOCAL_ADDR="$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1 || true)"
  fi
  if [[ -z "$LOCAL_ADDR" ]]; then
    LOCAL_ADDR="$(ip -4 route get 149.154.175.50 2>/dev/null | sed -n 's/.* src \([0-9.]\+\).*/\1/p' | head -n1 || true)"
  fi
  PUBLIC_ADDR="${PUBLIC_ADDR:-}"
  if [[ -z "$PUBLIC_ADDR" ]]; then
    for probe in https://api.ipify.org https://ifconfig.co/ip https://icanhazip.com; do
      c="$(curl --fail --silent --max-time 5 --ipv4 "$probe" 2>/dev/null | tr -d '[:space:]')" || continue
      [[ "$c" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && { PUBLIC_ADDR="$c"; break; }
    done
  fi
  if [[ -n "$LOCAL_ADDR" && -n "$PUBLIC_ADDR" && "$LOCAL_ADDR" != "$PUBLIC_ADDR" ]]; then
    NAT_ARGS=(--nat-info "$LOCAL_ADDR:$PUBLIC_ADDR")
    log "MTProxy behind NAT ($LOCAL_ADDR -> $PUBLIC_ADDR)"
  else
    log "MTProxy NAT mode disabled (local=${LOCAL_ADDR:-none} public=${PUBLIC_ADDR:-none})"
  fi
fi

# ── Relay config ────────────────────────────────────────────────────────────
# The relay only listens on loopback by design; HAProxy terminates TLS and
# forwards (by SNI) to it. The front proxy must be either on the same network
# namespace (host network / same pod) or accept that Relay sees the HAProxy IP.
TPROXY_DIR=/etc/tproxy-server
PROFILES="$TPROXY_DIR/profiles.json"
CONFIG="$TPROXY_DIR/config.json"
umask 077
cat > "$PROFILES" <<EOF
{"profiles":[{"name":"default","secret":"$SECRET","backend":"127.0.0.1:${MTPROXY_PORT}","carrier_mode":"$CARRY_MODE"}]}
EOF
public_source="\"public_dir\": \"$SITE_DIR\""
[[ -n "$PUBLIC_UPSTREAM" ]] && public_source="\"public_upstream\": \"$PUBLIC_UPSTREAM\""
extra=""
[[ -n "$LIMITS_JSON" ]] && extra+=", \"limits\": $LIMITS_JSON"
[[ -n "$TIMEOUTS_JSON" ]] && extra+=", \"timeouts\": $TIMEOUTS_JSON"
cat > "$CONFIG" <<EOF
{
  "public_hostname": "$HOSTNAME_L",
  "base_path": "$BASE_PATH",
  "listen": "${LISTEN}",
  "admin_listen": "${ADMIN_LISTEN}",
  $public_source,
  "static_routes": "$STATIC_ROUTES",
  "profiles_file": "$PROFILES",
  "token_key_file": "$KEY_FILE"$extra
}
EOF
chmod 0400 "$PROFILES"; chmod 0600 "$CONFIG"

/usr/local/bin/tproxy-server -config "$CONFIG" -profiles-file "$PROFILES" -check \
  || die "configuration validation failed"

# ── Start processes ─────────────────────────────────────────────────────────
MTPROXY_STATS_PORT="${MTPROXY_STATS_PORT:-8888}"
MTPROXY_WORKERS="${MTPROXY_WORKERS:-1}"
MTPROXY_MAX_CONNECTIONS="${MTPROXY_MAX_CONNECTIONS:-4096}"

MTPROXY_BIND_ARGS=()
if [[ -n "$MTPROXY_BIND_ADDR" ]]; then
  MTPROXY_BIND_ARGS=(--http-bind "$MTPROXY_BIND_ADDR")
fi
start_mtproxy() {
  /opt/MTProxy/objs/bin/mtproto-proxy -u mtproxy \
    -p "$MTPROXY_STATS_PORT" -H "$MTPROXY_PORT" \
    "${MTPROXY_BIND_ARGS[@]}" \
    -S "$SECRET" "${NAT_ARGS[@]}" \
    --aes-pwd "$SECRET_FILE" "$MULTI_FILE" \
    -M "$MTPROXY_WORKERS" -C "$MTPROXY_MAX_CONNECTIONS" &
  MTPROXY_PID=$!
  local i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    kill -0 "$MTPROXY_PID" 2>/dev/null || { log "mtproto-proxy failed to start"; return 1; }
    (exec 3<>"/dev/tcp/127.0.0.1/$MTPROXY_PORT") 2>/dev/null && return 0
    sleep 0.3
  done
}
start_relay() {
  /usr/local/bin/tproxy-server -config "$CONFIG" -profiles-file "$PROFILES" &
  RELAY_PID=$!
}

log "starting: hostname=$HOSTNAME_L base_path=${BASE_PATH:-<root>} carrier=$CARRY_MODE listen=$LISTEN admin=$ADMIN_LISTEN"
start_mtproxy || die "mtproto-proxy did not come up"
start_relay

# ── Daily refresh of proxy-multi.conf (restart MTProxy only if changed) ──────
(
  while sleep $((REFRESH_HOURS * 3600)); do
    TMP="$(mktemp "$MTPROXY_DIR/.multi.XXXXXX")"
    if curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' --tlsv1.2 \
         --output "$TMP" https://core.telegram.org/getProxyConfig &&
       grep -q '^default ' "$TMP" && grep -q '^proxy_for ' "$TMP"; then
      if ! cmp -s "$TMP" "$MULTI_FILE"; then
        mv -f "$TMP" "$MULTI_FILE"
        log "proxy-multi.conf updated; restarting MTProxy"
        kill -TERM "$MTPROXY_PID" 2>/dev/null || true
        wait "$MTPROXY_PID" 2>/dev/null || true
        start_mtproxy
      else
        rm -f "$TMP"
      fi
    else
      rm -f "$TMP"
    fi
  done
) &
REFRESH_PID=$!

shutdown() {
  log "shutting down"
  trap - TERM INT
  kill -TERM "$RELAY_PID" "$MTPROXY_PID" "$REFRESH_PID" 2>/dev/null || true
  wait 2>/dev/null || true
  exit 0
}
trap shutdown TERM INT

# wait -n returns as soon as either child exits; wait again before restarting
# so a stop signal never races a spawn.
while true; do
  set +e
  wait -n "$RELAY_PID" "$MTPROXY_PID"
  set -e
  if ! kill -0 "$RELAY_PID" 2>/dev/null; then
    log "tproxy-server exited; restarting"
    sleep 1
    start_relay
    continue
  fi
  if ! kill -0 "$MTPROXY_PID" 2>/dev/null; then
    log "mtproto-proxy exited; restarting"
    sleep 1
    start_mtproxy
  fi
done