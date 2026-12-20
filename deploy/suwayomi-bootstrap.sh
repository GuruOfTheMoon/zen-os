#!/usr/bin/env bash
# ZenOS :: Suwayomi-Server bootstrap for Ubuntu homeserver
#
# Deploys Suwayomi on loopback only, with basic auth, ready for a Cloudflare
# Tunnel to expose it. Idempotent: safe to re-run (keeps the existing password).
#
# Architecture (since the cover-proxy update):
#   cloudflared -> 127.0.0.1:4567 (suwayomi-cover-proxy, nginx)
#                    |- /api/v1/manga/<id>/thumbnail -> suwayomi-cover-converter
#                    |    (forwards auth to Suwayomi, AVIF -> JPEG via
#                    |     suwayomi-converter; everything else passes through)
#                    `- everything else -> suwayomi:4567
#   suwayomi is also published on 127.0.0.1:4568 for direct debugging/rollback.
#
# Copy all three deploy files to the server first (they must sit next to this
# script), then run as root:
#
#   scp deploy/suwayomi-bootstrap.sh deploy/cover-proxy.py \
#       deploy/nginx-cover-proxy.conf <user>@<server>:/tmp/
#   ssh <user>@<server> 'sudo bash /tmp/suwayomi-bootstrap.sh'
#   ssh <user>@<server> 'sudo bash /tmp/suwayomi-bootstrap.sh --rotate-password'
#
# Then: Cloudflare Zero Trust -> Networks -> Tunnels -> add public hostname
#       suwayomi.<domain> -> http://localhost:4567   (unchanged)
set -euo pipefail

ROTATE_PASSWORD="${ROTATE_PASSWORD:-0}"
if [[ "${1:-}" == "--rotate-password" ]]; then
    ROTATE_PASSWORD=1
    shift
fi
if [[ $# -ne 0 ]]; then
    echo "usage: $0 [--rotate-password]" >&2
    exit 2
fi

INSTALL_DIR="${INSTALL_DIR:-/opt/suwayomi}"
AUTH_USER="${AUTH_USER:-zenos}"
CONTAINER_UID="${CONTAINER_UID:-1000}"
# The Cloudflare Tunnel target stays on 4567 (now nginx). Suwayomi itself moves
# to loopback port 4568 so nginx can own 4567.
PUBLIC_PORT="${PUBLIC_PORT:-4567}"
DIRECT_PORT="${DIRECT_PORT:-4568}"

if [[ ${EUID} -ne 0 ]]; then
    echo "error: run as root (sudo bash $0)" >&2
    exit 1
fi

for port in "${PUBLIC_PORT}" "${DIRECT_PORT}"; do
    if [[ ! "${port}" =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        echo "error: invalid port: ${port}" >&2
        exit 2
    fi
done
if [[ "${PUBLIC_PORT}" == "${DIRECT_PORT}" ]]; then
    echo "error: PUBLIC_PORT and DIRECT_PORT must differ (got ${PUBLIC_PORT})" >&2
    exit 2
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
COVER_PROXY_SRC="${COVER_PROXY_SRC:-${SCRIPT_DIR}/cover-proxy.py}"
NGINX_CONF_SRC="${NGINX_CONF_SRC:-${SCRIPT_DIR}/nginx-cover-proxy.conf}"
for src in "${COVER_PROXY_SRC}" "${NGINX_CONF_SRC}"; do
    if [[ ! -f "${src}" ]]; then
        echo "error: missing ${src}" >&2
        echo "copy the whole deploy set next to this script, e.g.:" >&2
        echo "  scp deploy/suwayomi-bootstrap.sh deploy/cover-proxy.py deploy/nginx-cover-proxy.conf <user>@<server>:/tmp/" >&2
        exit 1
    fi
done

if ! command -v docker >/dev/null 2>&1; then
    echo "error: docker is not installed" >&2
    exit 1
fi
if ! docker compose version >/dev/null 2>&1; then
    echo "error: the docker compose plugin is missing (apt install docker-compose-v2)" >&2
    exit 1
fi
if ! command -v curl >/dev/null 2>&1; then
    echo "[+] installing curl"
    apt-get install -y curl >/dev/null
fi
if ! command -v openssl >/dev/null 2>&1; then
    echo "error: openssl is missing (apt install openssl)" >&2
    exit 1
fi

TZ_NAME="$(timedatectl show -p Timezone --value 2>/dev/null || true)"
[[ -n "${TZ_NAME}" ]] || TZ_NAME="Etc/UTC"
echo "[+] container timezone: ${TZ_NAME}"

umask 022
install -d -m 0755 "${INSTALL_DIR}"
# The directory and the secret must be traversable/readable by the container's
# uid (1000), otherwise the entrypoint's `cat $AUTH_PASSWORD_FILE` fails silently
# and basic auth runs with an empty password.
install -d -m 0755 "${INSTALL_DIR}/secrets"
install -d -m 0755 "${INSTALL_DIR}/data"

if [[ "${ROTATE_PASSWORD}" == "1" ]]; then
    openssl rand -base64 48 | tr -d ':/+=\n' > "${INSTALL_DIR}/secrets/suwayomi_password"
    echo "[+] rotated the API password"
elif [[ ! -s "${INSTALL_DIR}/secrets/suwayomi_password" ]]; then
    openssl rand -base64 48 | tr -d ':/+=\n' > "${INSTALL_DIR}/secrets/suwayomi_password"
    echo "[+] generated a new API password"
else
    echo "[=] keeping the existing API password"
fi
chmod 644 "${INSTALL_DIR}/secrets/suwayomi_password"

# Mounted read-only into the cover-proxy (nginx) and cover-converter (Python)
# containers; both are plain files so the containers need no rebuild.
install -m 0644 "${COVER_PROXY_SRC}" "${INSTALL_DIR}/cover-proxy.py"
install -m 0644 "${NGINX_CONF_SRC}" "${INSTALL_DIR}/nginx-cover-proxy.conf"
echo "[+] installed cover-proxy.py and nginx-cover-proxy.conf into ${INSTALL_DIR}"

# Keep the previous compose file for rollback (see docs/plans/suwayomi-setup.md).
if [[ -f "${INSTALL_DIR}/compose.yml" ]]; then
    COMPOSE_BACKUP="${INSTALL_DIR}/compose.yml.bak.$(date +%Y%m%d-%H%M%S)"
    cp -a "${INSTALL_DIR}/compose.yml" "${COMPOSE_BACKUP}"
    echo "[+] backed up previous compose.yml -> ${COMPOSE_BACKUP}"
fi

cat > "${INSTALL_DIR}/compose.yml" <<YAML
services:
  suwayomi:
    image: ghcr.io/suwayomi/suwayomi-server:stable
    container_name: suwayomi
    environment:
      - TZ=${TZ_NAME}
      - AUTH_MODE=basic_auth
      - AUTH_USERNAME=${AUTH_USER}
      - AUTH_PASSWORD_FILE=/run/secrets/suwayomi_password
      - MAX_SOURCES_IN_PARALLEL=4
      - UPDATE_INTERVAL=12
      - DOWNLOAD_AS_CBZ=false
    volumes:
      - ${INSTALL_DIR}/data:/home/suwayomi/.local/share/Tachidesk
    ports:
      # Direct loopback access for debugging/rollback only; the tunnel and
      # clients use the nginx cover proxy on 127.0.0.1:${PUBLIC_PORT}.
      - "127.0.0.1:${DIRECT_PORT}:4567"
    secrets:
      - suwayomi_password
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
    restart: unless-stopped
  suwayomi-converter:
    image: ghcr.io/suwayomi/suwayomi-converter:latest
    container_name: suwayomi-converter
    environment:
      - TZ=${TZ_NAME}
      - IDLE_TIMEOUT=60
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
    restart: unless-stopped
  suwayomi-cover-converter:
    image: python:3.12-alpine
    container_name: suwayomi-cover-converter
    command: ["python3", "/app/cover-proxy.py"]
    environment:
      - TZ=${TZ_NAME}
      - PYTHONDONTWRITEBYTECODE=1
      - UPSTREAM_URL=http://suwayomi:4567
      # Keep in sync with the serveConversions target in configure_avif_conversion.
      - CONVERTER_URL=http://suwayomi-converter:5678/?out=jpeg&format=(%22quality%22:85)
      - LISTEN_HOST=0.0.0.0
      - LISTEN_PORT=5679
      - UPSTREAM_TIMEOUT=30
      - CONVERT_TIMEOUT=60
    volumes:
      - ${INSTALL_DIR}/cover-proxy.py:/app/cover-proxy.py:ro
    depends_on:
      - suwayomi
      - suwayomi-converter
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
    restart: unless-stopped
  suwayomi-cover-proxy:
    image: nginx:1.27-alpine
    container_name: suwayomi-cover-proxy
    environment:
      - TZ=${TZ_NAME}
    volumes:
      - ${INSTALL_DIR}/nginx-cover-proxy.conf:/etc/nginx/conf.d/default.conf:ro
    ports:
      # Cloudflare Tunnel target: http://localhost:${PUBLIC_PORT} (unchanged).
      - "127.0.0.1:${PUBLIC_PORT}:80"
    depends_on:
      - suwayomi
      - suwayomi-cover-converter
    logging:
      driver: json-file
      options:
        max-size: "10m"
        max-file: "3"
    restart: unless-stopped

secrets:
  suwayomi_password:
    file: ${INSTALL_DIR}/secrets/suwayomi_password
YAML

# The image runs as uid 1000; its data volume must be writable by that uid.
chown -R "${CONTAINER_UID}:${CONTAINER_UID}" "${INSTALL_DIR}/data"

cd "${INSTALL_DIR}"
echo "[+] pulling images (first run also unpacks the bundled Chromium)"
docker compose pull

PASS="$(cat "${INSTALL_DIR}/secrets/suwayomi_password")"

# The container only re-reads the secret (and rewrites server.conf) when it is
# recreated, so a regenerated password needs --force-recreate. Recreating all
# services also releases the old Suwayomi port 4567 before nginx binds it.
docker compose up -d --force-recreate

PROXY_URL="${PROXY_URL:-http://127.0.0.1:${PUBLIC_PORT}}"

echo "[+] waiting for the API to answer through the cover proxy (${PROXY_URL})"
state="timeout"
for _ in $(seq 1 90); do
    code=$(curl -sS -o /dev/null -m 5 -w '%{http_code}' \
        -u "${AUTH_USER}:${PASS}" \
        -X POST "${PROXY_URL}/api/graphql" \
        -H 'Content-Type: application/json' \
        -d '{"query":"{ sources { nodes { name } } }"}' 2>/dev/null || true)
    case "${code}" in
        200) state="ok"; break ;;
        401) state="auth"; break ;;
        # 502/503/504: nginx is up but Suwayomi is still starting (or the
        # cover-converter is not ready yet). Keep waiting instead of failing.
        000|""|502|503|504) : ;;
        *) state="http:${code}"; break ;;
    esac
    sleep 2
done

configure_avif_conversion() {
    local response
    response="$(curl -sS -u "${AUTH_USER}:${PASS}" -X POST "${PROXY_URL}/api/graphql" \
        -H 'Content-Type: application/json' \
        --data-binary @- <<'JSON'
{"query":"mutation { setSettings(input: {settings: {serveConversions: [{mimeType: \"image/avif\", target: \"http://suwayomi-converter:5678/?out=jpeg&format=(%22quality%22:85)\", callTimeout: \"PT60S\", connectTimeout: \"PT10S\"}]}}) { settings { serveConversions { mimeType target } } } }"}
JSON
)"
    printf '%s\n' "${response}"
    if grep -q '"errors"' <<<"${response}"; then
        echo "warning: could not configure AVIF page conversion (see response above)" >&2
        return 1
    fi
}

echo
case "${state}" in
    ok)    echo "================ Suwayomi is up ================" ;;
    auth)  echo "========= Suwayomi is up, auth MISMATCH ========"
           echo "the API rejects the password from the secret file."
           echo "check: docker exec suwayomi sh -c 'wc -c < /run/secrets/suwayomi_password'" ;;
    http:*) echo "======= Suwayomi answered HTTP ${state#http:} ======="
           echo "expected 200 on POST /api/graphql; check the logs" ;;
    *)     echo "========== Suwayomi did NOT answer yet =========="
           echo "check: docker compose -f ${INSTALL_DIR}/compose.yml ps"
           echo "check: docker compose -f ${INSTALL_DIR}/compose.yml logs --tail=100"
           echo "check: ss -ltnp | grep -E ':(${PUBLIC_PORT}|${DIRECT_PORT})\b'  # port still held by an old container?" ;;
esac
if [[ "${state}" == "ok" ]]; then
    echo "[+] configuring AVIF page conversion (serveConversions -> suwayomi-converter)"
    configure_avif_conversion || true
fi
echo " install dir : ${INSTALL_DIR}"
echo " bind        : 127.0.0.1:${PUBLIC_PORT} (nginx cover proxy, loopback only; tunnel target)"
echo " Suwayomi    : 127.0.0.1:${DIRECT_PORT} (direct, loopback only; debug/rollback)"
echo " cover proxy : ${PUBLIC_PORT} routes /api/v1/manga/<id>/thumbnail through cover-converter"
echo "               (AVIF covers -> JPEG; all other requests pass through to Suwayomi)"
echo " API user    : ${AUTH_USER}"
echo " API pass    : ${PASS}"
echo " local check :"
echo "   curl -u ${AUTH_USER}:${PASS} -X POST ${PROXY_URL}/api/graphql \\"
echo "     -H 'Content-Type: application/json' \\"
echo "     -d '{\"query\":\"{ sources { nodes { name } } }\"}'"
echo " cover check (pick an Atsumaru manga id):"
echo "   curl -sS -o /dev/null -D - -u ${AUTH_USER}:${PASS} \\"
echo "     ${PROXY_URL}/api/v1/manga/<id>/thumbnail | grep -i '^content-type'"
echo "   (expected: content-type: image/jpeg; logs: docker logs -f suwayomi-cover-converter)"
echo "================================================="
echo
echo "next: Cloudflare Zero Trust -> Networks -> Tunnels ->"
echo "      Public hostname suwayomi.<domain> -> HTTP localhost:${PUBLIC_PORT}"
echo "      (keep Cloudflare Access OFF for this hostname)"
