#!/bin/sh
# Maps Railway onto Headscale:
# - one listener on $PORT (8080) for everything. Devices reach it through the TCP proxy,
#   because Railway's HTTPS edge drops the protocol upgrade the Tailscale client needs;
#   the HTTPS domain still serves the REST API and the healthcheck;
# - the config is written on every boot from a few variables. Database, keys and policy
#   live on the volume at /var/lib/headscale;
# - /var/lib/headscale/config.yaml, if you create one, replaces the generated config;
# - once the server answers, the first user is created and a join command with a
#   pre-auth key is printed, so the first device can connect without a shell;
# - a malformed variable is logged and replaced with a safe default, and if the server
#   exits within 60 s of starting, a notice page is served instead of a crash loop.
set -u
log() { echo "[railway] $*"; }

DATA=/var/lib/headscale
mkdir -p "$DATA" /etc/headscale /var/run/headscale

PORT="${PORT:-8080}"
case "$PORT" in '' | *[!0-9]*) log "PORT=$PORT is not a number, using 8080"; PORT=8080 ;; esac

# Go otherwise sizes its heap from the host's RAM, not the container's limit.
limit=$(cat /sys/fs/cgroup/memory.max 2>/dev/null || echo max)
case "$limit" in '' | max | *[!0-9]*) limit= ;; esac
if [ -n "$limit" ] && [ -z "${GOMEMLIMIT:-}" ]; then
  export GOMEMLIMIT=$(( limit / 100 * 80 ))
fi

# --- the address devices log in to -------------------------------------------------
valid_url() { echo "$1" | grep -Eq '^https?://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?$'; }
url="${HEADSCALE_SERVER_URL:-}"
url="${url%/}"
if ! valid_url "$url"; then
  [ -n "$url" ] && log "HEADSCALE_SERVER_URL=$url is not a URL like http://host:port, working it out from the TCP proxy"
  if [ -n "${RAILWAY_TCP_PROXY_DOMAIN:-}" ] && [ -n "${RAILWAY_TCP_PROXY_PORT:-}" ]; then
    url="http://$RAILWAY_TCP_PROXY_DOMAIN:$RAILWAY_TCP_PROXY_PORT"
  else
    url="http://127.0.0.1:$PORT"
    log "WARNING: this service has no TCP proxy, so no device can connect. Add one for port $PORT"
    log "WARNING: under Settings > Networking > TCP Proxy, then redeploy."
  fi
fi
host=${url#*://}; host=${host%%:*}
if [ -n "${RAILWAY_PUBLIC_DOMAIN:-}" ] && [ "$host" = "$RAILWAY_PUBLIC_DOMAIN" ]; then
  log "WARNING: HEADSCALE_SERVER_URL points at the Railway HTTPS domain. Railway's edge drops the"
  log "WARNING: upgrade request Tailscale clients send, so they fail to log in. Use the TCP proxy URL."
fi
# Headscale reads HEADSCALE_* variables itself and they win over the config file, so the
# corrected value has to be exported too.
export HEADSCALE_SERVER_URL="$url"

# --- MagicDNS base domain ----------------------------------------------------------
base="${HEADSCALE_DNS_BASE_DOMAIN:-tailnet.internal}"
base=$(echo "$base" | tr 'A-Z' 'a-z')
if ! echo "$base" | grep -Eq '^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$'; then
  log "HEADSCALE_DNS_BASE_DOMAIN=$base is not a domain like tailnet.internal, using tailnet.internal"
  base=tailnet.internal
fi
case "$host" in
  "$base" | *."$base")
    log "HEADSCALE_DNS_BASE_DOMAIN=$base contains the server's own address ($host), using tailnet.internal"
    base=tailnet.internal ;;
esac
export HEADSCALE_DNS_BASE_DOMAIN="$base"

# --- config ------------------------------------------------------------------------
conf=/etc/headscale/config.yaml
rm -f "$conf"
if [ -s "$DATA/config.yaml" ]; then
  # The CLI looks in /etc/headscale, so `railway ssh` + `headscale ...` keeps working.
  ln -s "$DATA/config.yaml" "$conf"
  log "using your own config at $DATA/config.yaml (HEADSCALE_SERVER_URL and HEADSCALE_DNS_BASE_DOMAIN still apply on top)"
else
  if [ -s "$DATA/policy.hujson" ]; then
    policy_mode=file; policy_path="$DATA/policy.hujson"
    log "using the ACL policy file at $policy_path"
  else
    # No file: the policy is kept in the database, so `headscale policy set` and admin
    # UIs can change it. With none set, every device can reach every other one.
    policy_mode=database; policy_path=
  fi
  cat > "$conf" <<EOF
server_url: $url
listen_addr: "[::]:$PORT"
# Metrics, /debug and gRPC stay inside the container; the CLI uses the unix socket.
metrics_listen_addr: 127.0.0.1:9090
grpc_listen_addr: 127.0.0.1:50443
grpc_allow_insecure: false
# Empty on purpose: the TCP proxy passes requests through untouched, so trusting
# X-Forwarded-For here would let any client choose the address that gets logged.
trusted_proxies: []
noise:
  private_key_path: $DATA/noise_private.key
prefixes:
  v4: 100.64.0.0/10
  v6: fd7a:115c:a1e0::/48
  allocation: sequential
derp:
  server:
    # The embedded relay needs UDP (STUN) and its own TLS port, which Railway doesn't
    # offer. Devices use Tailscale's public relays when they can't connect directly.
    enabled: false
  urls:
    - https://controlplane.tailscale.com/derpmap/default
  paths: []
  auto_update_enabled: true
  update_frequency: 3h
disable_check_updates: true
node:
  expiry: 0
  ephemeral:
    inactivity_timeout: 30m
database:
  type: sqlite
  sqlite:
    path: $DATA/db.sqlite
    write_ahead_log: true
    wal_autocheckpoint: 1000
log:
  level: info
  format: text
policy:
  mode: $policy_mode
  path: "$policy_path"
dns:
  magic_dns: true
  base_domain: $base
  override_local_dns: true
  nameservers:
    global:
      - 1.1.1.1
      - 1.0.0.1
      - 2606:4700:4700::1111
      - 2606:4700:4700::1001
    split: {}
  search_domains: []
  extra_records: []
unix_socket: /var/run/headscale/headscale.sock
unix_socket_permission: "0770"
logtail:
  enabled: false
taildrop:
  enabled: true
EOF
fi

# --- first user and join command ---------------------------------------------------
user="${HEADSCALE_USER:-admin}"
if ! echo "$user" | grep -Eq '^[a-z][a-z0-9._-]{1,62}$'; then
  log "HEADSCALE_USER=$user must be 2-63 lowercase letters, digits, dots, dashes or underscores, starting with a letter; using admin"
  user=admin
fi
expiry="${HEADSCALE_JOIN_KEY_EXPIRY:-24h}"
case "$expiry" in
  off | OFF | Off | false | no | 0) expiry=off ;;
  *) if ! echo "$expiry" | grep -Eq '^[1-9][0-9]{0,4}[mhd]$'; then
       log "HEADSCALE_JOIN_KEY_EXPIRY=$expiry is not a time like 30m, 24h or 7d (or off), using 24h"
       expiry=24h
     fi ;;
esac

bootstrap() {
  n=0
  until wget -q -T 2 -O /dev/null "http://127.0.0.1:$PORT/health" 2>/dev/null; do
    n=$((n + 1))
    kill -0 "$pid" 2>/dev/null || return 0
    [ "$n" -ge 90 ] && { log "Headscale did not answer within 90 s; skipping the first-user setup"; return 0; }
    sleep 1
  done
  kill -0 "$pid" 2>/dev/null || return 0

  uid=$(headscale users list -o json 2>/dev/null | jq -r --arg n "$user" '(. // [])[] | select(.name == $n) | .id' 2>/dev/null | head -n 1)
  if [ -z "$uid" ]; then
    uid=$(headscale users create "$user" -o json 2>/dev/null | jq -r '.id // empty' 2>/dev/null)
    if [ -z "$uid" ]; then
      log "could not create the user $user; create it yourself: railway ssh, then: headscale users create NAME"
      return 0
    fi
    log "created the user $user"
  fi

  log "Headscale is ready. Devices log in at $url"
  if [ "$expiry" = off ]; then
    log "Join keys are off (HEADSCALE_JOIN_KEY_EXPIRY). Create one with: headscale preauthkeys create -u $uid"
    return 0
  fi

  # Reuse the saved key while Headscale still lists it as valid for 10 more minutes, so a
  # restart doesn't pile up keys. The list masks keys, so the full one is kept beside the
  # database (mode 600).
  f="$DATA/.railway-join-key"
  key=; until_s=
  if [ -s "$f" ]; then
    read -r kid kuid key < "$f"
    if [ "$kuid" = "$uid" ]; then
      until_s=$(headscale preauthkeys list -o json 2>/dev/null |
        jq -r --arg id "$kid" '(. // [])[] | select((.id | tostring) == $id) | .expiration.seconds // empty' 2>/dev/null | head -n 1)
    fi
    case "$until_s" in '' | *[!0-9]*) key= ;; *) [ "$until_s" -gt $(( $(date +%s) + 600 )) ] || key= ;; esac
  fi
  if [ -z "$key" ]; then
    out=$(headscale preauthkeys create -u "$uid" --reusable -e "$expiry" -o json 2>/dev/null)
    key=$(echo "$out" | jq -r '.key // empty' 2>/dev/null)
    kid=$(echo "$out" | jq -r '.id // empty' 2>/dev/null)
    until_s=$(echo "$out" | jq -r '.expiration.seconds // empty' 2>/dev/null)
    if [ -z "$key" ] || [ -z "$kid" ]; then
      log "could not create a join key; create one yourself: railway ssh, then: headscale preauthkeys create -u $uid"
      return 0
    fi
    ( umask 077; echo "$kid $uid $key" > "$f" )
  fi
  log "Connect a device (the key works until $(date -u -d "@$until_s" '+%Y-%m-%d %H:%M UTC' 2>/dev/null || echo "it expires"); restart the service for a new one):"
  log "  tailscale up --login-server $url --authkey $key"
}

notice() {
  dir=/tmp/notice
  mkdir -p "$dir"
  echo '{"status":"notice"}' > "$dir/health"
  cat > "$dir/index.html" <<HTML
<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<title>Headscale is not running</title>
<body style="font:16px/1.5 system-ui,sans-serif;max-width:40em;margin:4em auto;padding:0 1em">
<h1>Headscale is not running</h1>
<p>The server stopped right after starting ($1). Open this service's <b>Deploy Logs</b> on Railway:
the lines above "[railway] showing a notice page" say what to fix (a variable, or your own
config.yaml or policy.hujson on the volume). Fix it, then redeploy. Your users, devices and keys
on the volume are untouched.</p>
</body>
HTML
  log "showing a notice page until the problem is fixed"
  exec httpd -f -p "[::]:$PORT" -h "$dir"
}

started=$(date +%s)
headscale serve &
pid=$!
bootstrap &
stopping=
trap 'stopping=1; kill -TERM "$pid" 2>/dev/null' TERM INT
wait "$pid"; rc=$?
# wait returns early when the trap fires; wait again for the real exit status.
while kill -0 "$pid" 2>/dev/null; do wait "$pid"; rc=$?; done
[ -n "$stopping" ] && exit "$rc"
if [ $(( $(date +%s) - started )) -lt 60 ]; then
  notice "exit code $rc"
fi
exit "$rc"
