#!/usr/bin/env bash
# ZenOS :: Suwayomi-Server bootstrap for Ubuntu homeserver
#
# Deploys Suwayomi on loopback only, with basic auth, ready for a Cloudflare
# Tunnel to expose it. Idempotent: safe to re-run (keeps the existing password).
#
#   sudo bash suwayomi-bootstrap.sh
#   sudo bash suwayomi-bootstrap.sh --rotate-password   # generate a new API password
#
# Then: Cloudflare Zero Trust -> Networks -> Tunnels -> add public hostname
#       suwayomi.<domain> -> http://localhost:4567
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

if [[ ${EUID} -ne 0 ]]; then
    echo "error: run as root (sudo bash $0)" >&2
    exit 1
fi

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
      - "127.0.0.1:4567:4567"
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

secrets:
  suwayomi_password:
    file: ${INSTALL_DIR}/secrets/suwayomi_password
YAML

# The image runs as uid 1000; its data volume must be writable by that uid.
chown -R "${CONTAINER_UID}:${CONTAINER_UID}" "${INSTALL_DIR}/data"

cd "${INSTALL_DIR}"
echo "[+] pulling image (first run also unpacks the bundled Chromium)"
docker compose pull

PASS="$(cat "${INSTALL_DIR}/secrets/suwayomi_password")"

# The container only re-reads the secret (and rewrites server.conf) when it is
# recreated, so a regenerated password needs --force-recreate.
docker compose up -d --force-recreate

echo "[+] waiting for the API to answer"
state="timeout"
for _ in $(seq 1 90); do
    code=$(curl -sS -o /dev/null -m 5 -w '%{http_code}' \
        -u "${AUTH_USER}:${PASS}" \
        -X POST http://127.0.0.1:4567/api/graphql \
        -H 'Content-Type: application/json' \
        -d '{"query":"{ sources { nodes { name } } }"}' 2>/dev/null || true)
    case "${code}" in
        200) state="ok"; break ;;
        401) state="auth"; break ;;
        000|"") : ;;                 # port not answering yet
        *) state="http:${code}"; break ;;
    esac
    sleep 2
done

configure_avif_conversion() {
    local response
    response="$(curl -sS -u "${AUTH_USER}:${PASS}" -X POST http://127.0.0.1:4567/api/graphql \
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
           echo "check: docker compose -f ${INSTALL_DIR}/compose.yml logs --tail=100" ;;
esac
if [[ "${state}" == "ok" ]]; then
    echo "[+] configuring AVIF page conversion (serveConversions -> suwayomi-converter)"
    configure_avif_conversion || true
fi
echo " install dir : ${INSTALL_DIR}"
echo " bind        : 127.0.0.1:4567 (loopback only)"
echo " API user    : ${AUTH_USER}"
echo " API pass    : ${PASS}"
echo " local check :"
echo "   curl -u ${AUTH_USER}:${PASS} -X POST http://127.0.0.1:4567/api/graphql \\"
echo "     -H 'Content-Type: application/json' \\"
echo "     -d '{\"query\":\"{ sources { nodes { name } } }\"}'"
echo "================================================="
echo
echo "next: Cloudflare Zero Trust -> Networks -> Tunnels ->"
echo "      Public hostname suwayomi.<domain> -> HTTP localhost:4567"
echo "      (keep Cloudflare Access OFF for this hostname)"
