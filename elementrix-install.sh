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

# ---------------------------------------------------------------------------
# Passwords. A new install gets random ones. An existing install keeps its own:
# Postgres, Elasticsearch, Keycloak and Grafana store them on first start.
# ---------------------------------------------------------------------------
MARK="__GENERATE__"

random_secret() { head -c 1024 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9' | cut -c1-32; }

get_kv() {  # get_kv <key>  -> value from .env without surrounding quotes
    sed -nE "s|^${1//./\\.}[[:space:]]*[:=][[:space:]]*||p" .env | head -1 | sed -E "s/[[:space:]]*$//; s/^[\"'](.*)[\"']$/\1/"
}

EXISTING=false
volumes=$(docker volume ls -q --filter label=com.docker.compose.volume=postgres_data)
[[ -z "$volumes" ]] || EXISTING=true

ensure_secret() {  # ensure_secret <key> <value if new> <value if existing install>
    local current; current=$(get_kv "$1")
    [[ -z "$current" || "$current" == "$MARK" ]] || return 0
    if $EXISTING; then
        [[ -n "$3" ]] || { echo -e "${RED}❌ $1 is not set in .env, but data from an earlier install exists. Restore the old value.${NC}"; exit 1; }
        set -- "$1" "$3"
    fi
    if grep -qE "^${1//./\\.}[[:space:]]*[:=]" .env; then
        set_kv .env "$1" "$2"
    else
        [[ -z "$(tail -c1 .env)" ]] || echo >> .env
        printf '%s=%s\n' "$1" "$2" >> .env
    fi
}

ensure_secret DB_PASSWORD      "$(random_secret)" ""
ensure_secret ES_PASSWORD      "$(random_secret)" ""
ensure_secret JWT_SECRET_KEY   "$(random_secret)$(random_secret)" ""
client_secret=$(random_secret)
ensure_secret KC_CLIENT_SECRET "$client_secret" ""
ensure_secret keycloak.admin.client-secret "$(get_kv KC_CLIENT_SECRET)" "$(get_kv KC_CLIENT_SECRET)"

redis_current=$(sed -nE 's|^REDIS_URL[[:space:]]*[:=][[:space:]]*redis://:([^@]*)@.*|\1|p' .env | head -1)
[[ "$redis_current" != "$MARK" ]] || redis_current=""
ensure_secret REDIS_PASSWORD "${redis_current:-$(random_secret)}" "$redis_current"
sed -i -E "/^REDIS_URL/s|:$MARK@|:$(get_kv REDIS_PASSWORD)@|" .env

ensure_secret KAFKA_UI_PASSWORD "$(random_secret)" "admin"
chmod 600 .env

# ---------------------------------------------------------------------------
# SQL Interface (Trino + OPA). OPA needs S3; without it both services are
# left out: the "sql" compose profile stays off, so they are not pulled/started.
# ---------------------------------------------------------------------------
SQL_ENV_FILE=".env.sql"
SQL_SKIP_MSG="If you skip this configuration, the SQL Interface feature will be disabled and unavailable for use."

ask() {  # ask <variable> <prompt> [default]  (no default = required)
    local value=""
    while [[ -z "$value" ]]; do
        read -r -p "   $2${3:+ [$3]}: " value
        value="${value:-${3:-}}"
        [[ "$value" != *[[:space:]\'\"]* ]] || { echo -e "${YELLOW}   No spaces or quotes allowed${NC}"; value=""; }
    done
    printf -v "$1" '%s' "$value"
}

configure_s3() {
    local endpoint bucket region bundle access secret="" url
    ask bucket   "S3 bucket name"
    ask region   "S3 region" "us-east-1"
    read -r -p "   S3 endpoint URL, for MinIO or other S3-compatible storage (empty = AWS): " endpoint
    ask bundle   "OPA policy bundle path inside the bucket" "bundle.tar.gz"
    ask access   "S3 access key ID"
    while [[ -z "$secret" ]]; do
        read -r -s -p "   S3 secret access key (hidden): " secret; echo ""
        [[ "$secret" != *[[:space:]\'\"]* ]] || { echo -e "${YELLOW}   No spaces or quotes allowed${NC}"; secret=""; }
    done

    if [[ -n "$endpoint" ]]; then
        url="${endpoint%/}/$bucket"
    elif [[ "$bucket" == *.* ]]; then   # dotted names break the TLS wildcard
        url="https://s3.$region.amazonaws.com/$bucket"
    else
        url="https://$bucket.s3.$region.amazonaws.com"
    fi

    ( umask 077; printf "AWS_ACCESS_KEY_ID='%s'\nAWS_SECRET_ACCESS_KEY='%s'\nAWS_REGION='%s'\n" \
        "$access" "$secret" "$region" > "$SQL_ENV_FILE" )
    chmod 600 "$SQL_ENV_FILE"

    # Docker leaves an empty directory behind if the file was missing on a past run
    [[ -d opa-config.yaml ]] && rmdir opa-config.yaml
    [[ -f opa-config.yaml && ! -f opa-config.yaml.orig ]] && cp opa-config.yaml opa-config.yaml.orig
    cat > opa-config.yaml <<YAML
services:
  s3:
    url: "$url"
    credentials:
      s3_signing:
        environment_credentials: {}
bundles:
  authz:
    service: s3
    resource: "$bundle"
    polling:
      min_delay_seconds: 10
      max_delay_seconds: 30
YAML
    chmod 644 opa-config.yaml   # no secrets; the OPA container user must read it
}

SQL_ENABLED=false
SAVED=false
[[ -f "$SQL_ENV_FILE" && -f opa-config.yaml ]] && SAVED=true

if [[ -t 0 ]]; then
    echo "🗄 SQL Interface (Trino + OPA) requires S3 storage."
    echo -e "${YELLOW}   $SQL_SKIP_MSG${NC}"
    if $SAVED; then
        read -r -p "   Saved S3 configuration found. [K]eep, [r]econfigure or [s]kip? " answer
        case "${answer,,}" in
            r*) configure_s3; SQL_ENABLED=true ;;
            s*) ;;
            *)  SQL_ENABLED=true ;;
        esac
    else
        read -r -p "   Configure S3 now? [y/N]: " answer
        case "${answer,,}" in
            y|yes) configure_s3; SQL_ENABLED=true ;;
        esac
    fi
elif $SAVED; then
    SQL_ENABLED=true
fi

if $SQL_ENABLED; then
    for f in etc/config.properties etc/jvm.config etc/node.properties; do
        [[ -f "$f" ]] || { echo -e "${RED}❌ SQL Interface needs the Trino config file: $f${NC}"; exit 1; }
    done

    # Ask for any ${ENV:NAME} used in ./etc that .env.trino does not define yet
    names=$( { grep -rhv '^[[:space:]]*#' etc --include='*.properties' | grep -oE '\$\{ENV:[A-Za-z0-9_]+\}' || true; } \
             | sed -E 's/^\$\{ENV:|\}$//g' | sort -u)
    for name in $names; do
        grep -qE "^${name}=.+" .env.trino 2>/dev/null && continue
        if [[ "$name" == TRINO_SHARED_SECRET ]]; then   # internal only, no need to ask
            ( umask 077; printf "%s='%s'\n" "$name" "$(random_secret)" >> .env.trino )
            continue
        fi
        [[ -t 0 ]] || { echo -e "${RED}❌ $name is missing from .env.trino${NC}"; exit 1; }
        hide=""; [[ "$name" =~ PASSWORD|SECRET|KEY ]] && hide="-s"
        value=""
        while [[ -z "$value" || "$value" == *\'* ]]; do
            read -r $hide -p "   $name (no single quotes): " value
            [[ -z "$hide" ]] || echo ""
        done
        ( umask 077; printf "%s='%s'\n" "$name" "$value" >> .env.trino )
    done
    COMPOSE_FILES+=(--profile sql)
    echo "✅ SQL Interface enabled."
else
    echo -e "${YELLOW}⚠ SQL Interface disabled. $SQL_SKIP_MSG${NC}"
    # Stop containers left over from an earlier run that had SQL enabled
    docker compose "${COMPOSE_FILES[@]}" --profile sql rm -sf trino opa >/dev/null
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
echo "🔑 Default logins (change them now):  Keycloak admin / admin   Grafana admin / admin"
echo "   Generated passwords are stored in .env (Kafka UI: KAFKA_UI_PASSWORD)"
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