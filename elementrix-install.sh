#!/bin/bash
set -euo pipefail

# Always run from the directory containing this script (compose paths are relative)
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

NETWORK_NAME="elementrix"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-180}"   # seconds to wait for containers
COMPOSE_FILES=(
  -f services-docker-compose.yml
  -f microservices-docker-compose.yml
  -f monitoring-stack/docker-compose.yml
)

usage() {
    echo "Usage: $0 [--host <ip-or-domain>] [--pull] [--no-wait] [-h|--help]"
    echo "  --host     IP/domain users reach the platform on (default: ask, auto-detected)"
    echo "  --pull     Pull the latest images before starting"
    echo "  --no-wait  Do not wait for containers to become healthy"
}

PULL=false
WAIT=true
HOST_ARG="${ELEMENTRIX_HOST:-}"
while [[ $# -gt 0 ]]; do
    case "$1" in
        --pull) PULL=true ;;
        --no-wait) WAIT=false ;;
        --host) [[ $# -ge 2 ]] || { echo -e "${RED}--host needs a value${NC}"; exit 1; }
                HOST_ARG="$2"; shift ;;
        --host=*) HOST_ARG="${1#--host=}" ;;
        -h|--help) usage; exit 0 ;;
        *) echo -e "${RED}Unknown option: $1${NC}"; usage; exit 1 ;;
    esac
    shift
done

echo "🚀 Starting ELEMENTRIX Platform..."
echo ""

# Pre-flight checks
if ! command -v docker >/dev/null 2>&1; then
    echo -e "${RED}❌ Docker is not installed.${NC}"; exit 1
fi
if ! docker info >/dev/null 2>&1; then
    echo -e "${RED}❌ Docker daemon is not running or you lack permission (try sudo / docker group).${NC}"; exit 1
fi
if ! docker compose version >/dev/null 2>&1; then
    echo -e "${RED}❌ Docker Compose v2 plugin is required.${NC}"; exit 1
fi
for f in services-docker-compose.yml microservices-docker-compose.yml monitoring-stack/docker-compose.yml; do
    [[ -f "$f" ]] || { echo -e "${RED}❌ Missing file: $f${NC}"; exit 1; }
done
if [[ ! -f .env ]]; then
    [[ -f .env.example ]] || { echo -e "${RED}❌ Missing file: .env.example${NC}"; exit 1; }
    cp .env.example .env
    echo "📄 Created .env from .env.example"
fi

# ---------------------------------------------------------------------------
# Configure the public host (IP or domain) in .env / .env.frontend.
# Idempotent: only the values of the listed keys are rewritten.
# ---------------------------------------------------------------------------
set_kv() {  # set_kv <file> <key> <value>  (keeps the file's ':' or '=' separator)
    local file="$1" key="${2//./\\.}" value="$3"
    if grep -qE "^${key}[[:space:]]*[:=]" "$file"; then
        sed -i -E "s|^(${key}[[:space:]]*[:=][[:space:]]*)[^[:space:]#]*|\\1${value}|" "$file"
    else
        echo -e "${YELLOW}⚠ ${2} not found in ${file} (skipped)${NC}"
    fi
}

DETECTED_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
CURRENT_HOST=$(sed -nE 's/^APP_HOST=//p' .env.frontend 2>/dev/null | head -1)
case "$CURRENT_HOST" in ""|127.0.0.1|localhost) CURRENT_HOST="" ;; esac
DEFAULT_HOST="${CURRENT_HOST:-${DETECTED_IP:-localhost}}"

PUBLIC_HOST="$HOST_ARG"
if [[ -z "$PUBLIC_HOST" ]]; then
    if [[ -t 0 ]]; then
        read -r -p "🌍 IP or domain users will use to reach Elementrix [$DEFAULT_HOST]: " PUBLIC_HOST
    fi
    PUBLIC_HOST="${PUBLIC_HOST:-$DEFAULT_HOST}"
fi
if [[ ! "$PUBLIC_HOST" =~ ^[A-Za-z0-9.-]+$ ]]; then
    echo -e "${RED}❌ Invalid host: '$PUBLIC_HOST' (use an IP or domain, no scheme/port)${NC}"; exit 1
fi

echo "🔧 Configuring platform for host: $PUBLIC_HOST"
for f in .env .env.frontend; do
    [[ -f "$f" && ! -f "$f.orig" ]] && cp "$f" "$f.orig"
done
if [[ -f .env ]]; then
    set_kv .env DATA_ELEMENT_PORTAL_URL "http://$PUBLIC_HOST"
    set_kv .env API_BASE_URL            "http://$PUBLIC_HOST"
    set_kv .env REGISTRATION_LINK       "http://$PUBLIC_HOST:80/register"
    set_kv .env app.frontend.homepage   "http://$PUBLIC_HOST:80/"
    set_kv .env KC_URL_PUB              "http://$PUBLIC_HOST:8080"
fi
if [[ -f .env.frontend ]]; then
    set_kv .env.frontend APP_HOST               "$PUBLIC_HOST"
    set_kv .env.frontend API_HOST               "$PUBLIC_HOST"
    set_kv .env.frontend KEYCLOAK_URL           "http://$PUBLIC_HOST:8080"
    set_kv .env.frontend KEYCLOAK_REDIRECT_URI  "http://$PUBLIC_HOST"
fi
echo ""

# Validate the merged compose config before touching anything
docker compose "${COMPOSE_FILES[@]}" config -q

# Ensure external Docker network exists
if ! docker network inspect "$NETWORK_NAME" >/dev/null 2>&1; then
    echo "🌐 Creating Docker network: $NETWORK_NAME"
    docker network create "$NETWORK_NAME" >/dev/null
else
    echo "🌐 Docker network '$NETWORK_NAME' already exists."
fi
echo ""

if $PULL; then
    echo "⬇ Pulling images..."
    docker compose "${COMPOSE_FILES[@]}" pull --ignore-buildable
    echo ""
fi

# Start Docker Compose
docker compose "${COMPOSE_FILES[@]}" up -d --remove-orphans

echo ""
echo "⏳ Waiting for containers (timeout ${WAIT_TIMEOUT}s)..."
if $WAIT; then
    deadline=$((SECONDS + WAIT_TIMEOUT))
    while true; do
        # containers that are restarting, exited, or running-but-not-yet-healthy
        pending=$(docker compose "${COMPOSE_FILES[@]}" ps --format '{{.Service}} {{.State}} {{.Health}}' \
                  | awk '$2=="restarting" || $2=="exited" || $2=="created" || $3=="starting" || $3=="unhealthy" {print $1}' | paste -sd, -)
        [[ -z "$pending" ]] && break
        if (( SECONDS >= deadline )); then
            echo -e "${YELLOW}⚠ Still not ready after ${WAIT_TIMEOUT}s: ${pending}${NC}"
            echo "   Check logs: docker compose ${COMPOSE_FILES[*]} logs <service>"
            break
        fi
        sleep 3
    done
fi
echo ""
docker compose "${COMPOSE_FILES[@]}" ps
echo ""

# Detect server IP automatically
SERVER_IP="$PUBLIC_HOST"

echo -e "${GREEN}"
echo "███████╗██╗     ███████╗███╗   ███╗███████╗███╗   ██╗████████╗██████╗ ██╗██╗  ██╗"
echo "██╔════╝██║     ██╔════╝████╗ ████║██╔════╝████╗  ██║╚══██╔══╝██╔══██╗██║╚██╗██╔╝"
echo "█████╗  ██║     █████╗  ██╔████╔██║█████╗  ██╔██╗ ██║   ██║   ██████╔╝██║ ╚███╔╝ "
echo "██╔══╝  ██║     ██╔══╝  ██║╚██╔╝██║██╔══╝  ██║╚██╗██║   ██║   ██╔══██╗██║ ██╔██╗ "
echo "███████╗███████╗███████╗██║ ╚═╝ ██║███████╗██║ ╚████║   ██║   ██║  ██║██║██╔╝ ██╗"
echo "╚══════╝╚══════╝╚══════╝╚═╝     ╚═╝╚══════╝╚═╝  ╚═══╝   ╚═╝   ╚═╝  ╚═╝╚═╝╚═╝  ╚═╝"
echo -e "${NC}"
echo ""
echo -e "${GREEN}✅ ELEMENTRIX PLATFORM IS READY${NC}"
echo ""
echo "🌐 Access URL:"
echo "   http://$SERVER_IP:80"
echo "🌐 Access Grafana URL:"
echo "   http://$SERVER_IP:3000"
echo "🌐 Access Prometheus URL:"
echo "   http://$SERVER_IP:9090"
echo "🌐 Access Alloy UI:"
echo "   http://$SERVER_IP:12345"
echo ""
echo "📅 Started at: $(date)"
echo ""

echo -e "${YELLOW}------------------------------------------------------------${NC}"
echo -e "${YELLOW}⚖ LICENSE NOTICE${NC}"
echo ""
echo -e "${YELLOW}Please note: A valid license is required to operate${NC}"
echo -e "${YELLOW}the Elementrix Platform in production environments.${NC}"
echo ""
echo -e "${YELLOW}For licensing inquiries, please contact us.${NC}"
echo -e "${YELLOW}Visit: https://elementrix.io/elementrix/${NC}"
echo -e "${YELLOW}------------------------------------------------------------${NC}"
echo ""
