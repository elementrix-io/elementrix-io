#!/bin/bash
set -euo pipefail

# Always run from the directory containing this script (compose paths are relative)
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"

GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m'

NETWORK_NAME="elementrix"
WAIT_TIMEOUT="${WAIT_TIMEOUT:-300}"   # seconds to wait for containers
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

ORIG_ARGS=("$@")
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
README_MSG="Install Docker by following the 'Docker Installation' section of README.md, then run this script again."

has_internet() { curl -fsS --max-time 8 -o /dev/null https://get.docker.com 2>/dev/null; }

install_docker() {
    if [[ "$(uname -s)" != "Linux" ]]; then
        echo -e "${RED}❌ Docker is not installed and automatic install only supports Linux. $README_MSG${NC}"; exit 1
    fi
    if ! command -v curl >/dev/null 2>&1 || ! has_internet; then
        echo -e "${RED}❌ Docker is not installed and there is no internet access to download it.${NC}"
        echo -e "${YELLOW}   $README_MSG${NC}"; exit 1
    fi
    local SUDO=""
    if [[ $EUID -ne 0 ]]; then
        command -v sudo >/dev/null 2>&1 || { echo -e "${RED}❌ Docker is not installed and installing it needs root or sudo. $README_MSG${NC}"; exit 1; }
        SUDO="sudo"
    fi
    echo -e "${YELLOW}⚠ Docker is not installed.${NC}"
    if [[ -t 0 ]]; then
        read -r -p "   Install Docker Engine now using the official script from get.docker.com? [Y/n]: " answer
        case "${answer,,}" in n|no) echo -e "${RED}❌ Docker is required. $README_MSG${NC}"; exit 1 ;; esac
    else
        echo -e "${RED}❌ Not running interactively, so Docker was not installed. $README_MSG${NC}"; exit 1
    fi
    local tmp; tmp=$(mktemp)
    if ! curl -fsSL https://get.docker.com -o "$tmp" || ! $SUDO sh "$tmp"; then
        rm -f "$tmp"
        echo -e "${RED}❌ Docker installation failed. $README_MSG${NC}"; exit 1
    fi
    rm -f "$tmp"
    $SUDO systemctl enable --now docker >/dev/null 2>&1 || $SUDO service docker start >/dev/null 2>&1 || true
    if [[ $EUID -ne 0 ]] && ! docker info >/dev/null 2>&1; then
        $SUDO usermod -aG docker "$USER"
        echo "👤 Added $USER to the docker group."
        if [[ -z "${ELEMENTRIX_REEXEC:-}" ]] && command -v sg >/dev/null 2>&1; then
            # The current shell does not have the new group yet: restart the script under it
            export ELEMENTRIX_REEXEC=1
            exec sg docker -c "$(printf '%q ' "$(readlink -f "${BASH_SOURCE[0]}")" "${ORIG_ARGS[@]}")"
        fi
        echo -e "${YELLOW}Log out and back in (or run 'newgrp docker'), then run this script again.${NC}"; exit 0
    fi
    echo -e "${GREEN}✅ Docker installed.${NC}"
}

if ! command -v docker >/dev/null 2>&1; then
    install_docker
fi
if ! docker info >/dev/null 2>&1; then
    echo -e "${RED}❌ Docker daemon is not running or you lack permission (try sudo / docker group).${NC}"; exit 1
fi
if ! docker compose version >/dev/null 2>&1; then
    echo -e "${RED}❌ Docker Compose v2 plugin is required. $README_MSG${NC}"; exit 1
fi
for f in services-docker-compose.yml microservices-docker-compose.yml monitoring-stack/docker-compose.yml; do
    [[ -f "$f" ]] || { echo -e "${RED}❌ Missing file: $f${NC}"; exit 1; }
done

# Private registry login (the platform images are not public)
REGISTRY="elementrix.azurecr.io"
registry_ok() { timeout 30 docker manifest inspect "$REGISTRY/admin:latest" >/dev/null 2>&1; }

if ! registry_ok; then
    if [[ "$(curl -s -o /dev/null -m 8 -w '%{http_code}' "https://$REGISTRY/v2/" 2>/dev/null || true)" == "000" ]]; then
        echo -e "${YELLOW}⚠ Cannot reach $REGISTRY (no internet?). Skipping registry login: images must already be on this machine.${NC}"
    else
        echo "🔑 Docker login to $REGISTRY is required (the images are private)."
        echo "   Credentials come from your sales manager. Env: ELEMENTRIX_REGISTRY_USER / ELEMENTRIX_REGISTRY_PASSWORD."
        reg_user="${ELEMENTRIX_REGISTRY_USER:-}"; reg_pass="${ELEMENTRIX_REGISTRY_PASSWORD:-}"
        logged_in=false
        for attempt in 1 2 3; do
            if [[ -z "$reg_user" || -z "$reg_pass" ]]; then
                [[ -t 0 ]] || break
                read -r -p "   Registry username: " reg_user
                read -r -s -p "   Registry password (hidden): " reg_pass; echo ""
            fi
            if [[ -n "$reg_user" && -n "$reg_pass" ]] \
               && printf '%s' "$reg_pass" | docker login "$REGISTRY" -u "$reg_user" --password-stdin >/dev/null 2>&1; then
                logged_in=true; break
            fi
            echo -e "${YELLOW}   Login failed (attempt $attempt/3).${NC}"
            reg_user=""; reg_pass=""
        done
        unset reg_pass
        $logged_in || { echo -e "${RED}❌ Could not log in to $REGISTRY. Run 'docker login $REGISTRY' (see README, Registry Login) and try again.${NC}"; exit 1; }
        echo -e "${GREEN}✅ Logged in to $REGISTRY.${NC}"
    fi
fi
if [[ ! -f .env ]]; then
    [[ -f .env.example ]] || { echo -e "${RED}❌ Missing file: .env.example${NC}"; exit 1; }
    cp .env.example .env
    echo "📄 Created .env from .env.example"
fi
if [[ ! -f .env.frontend ]]; then
    [[ -f .env.frontend.example ]] || { echo -e "${RED}❌ Missing file: .env.frontend.example${NC}"; exit 1; }
    cp .env.frontend.example .env.frontend
    echo "📄 Created .env.frontend from .env.frontend.example"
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
    set_kv .env.frontend API_PORT               "9063"
    set_kv .env.frontend API_PROTOCOL           "http"
    set_kv .env.frontend DOCS_BASE_URL          "https://docs.elementrix.io"
    # Realm must match the one Keycloak is created with (KC_REALM in .env)
    FRONT_REALM=$(sed -nE 's/^KC_REALM[[:space:]]*[:=][[:space:]]*//p' .env 2>/dev/null | head -1 | tr -d "\"' \r")
    [[ -z "$FRONT_REALM" ]] || set_kv .env.frontend KEYCLOAK_REALM "$FRONT_REALM"
fi
echo ""

# ---------------------------------------------------------------------------
# Mail service (SMTP) and allowed e-mail domain. MANDATORY: skipping aborts.
# Values already in .env are offered as defaults (Enter keeps them; the
# password is never shown).
# ---------------------------------------------------------------------------
abort_mandatory() {
    echo -e "${RED}❌ $1 is mandatory. Skipping it is not accepted.${NC}"
    echo -e "${RED}   Setup aborted. Run the installer again and provide the mail service details and the allowed domain.${NC}"
    exit 1
}

env_value() {  # env_value <key>  -> value in .env, ignoring empty and template placeholders
    local v; v=$(get_kv "$1")
    [[ "$v" == "digitalforrest-me.com" ]] && v=""
    printf '%s' "$v"
}

set_env() {  # set_env <key> <value>  (safe for any characters; keeps the ':' or '=' separator)
    local key="$1" val="$2" tmp; tmp=$(mktemp)
    KEY="$key" VAL="$val" awk '
        BEGIN { k = ENVIRON["KEY"]; v = ENVIRON["VAL"]; done = 0 }
        !done && index($0, k) == 1 && substr($0, length(k) + 1) ~ /^[ \t]*[:=]/ {
            sep = substr($0, length(k) + 1); match(sep, /^[ \t]*[:=][ \t]*/)
            print k substr(sep, 1, RLENGTH) v; done = 1; next }
        { print }
        END { if (!done) print k "=" v }' .env > "$tmp" && cat "$tmp" > .env
    rm -f "$tmp"
}

ask_mail() {  # ask_mail <variable> <env key> <label> [hidden]
    local var="$1" key="$2" label="$3" hidden="${4:-}" current value=""
    current=$(env_value "$key")
    if [[ -t 0 ]]; then
        local shown=""
        if [[ -n "$current" ]]; then
            if [[ -n "$hidden" ]]; then shown=" [Enter keeps saved value]"; else shown=" [$current]"; fi
        fi
        if [[ -n "$hidden" ]]; then
            read -r -s -p "   $label${shown}: " value; echo ""
        else
            read -r -p "   $label${shown}: " value
        fi
    fi
    value="${value:-$current}"
    [[ -n "$value" ]] || abort_mandatory "$label"
    [[ "$value" != *[[:space:]\'\"]* ]] || { echo -e "${RED}❌ $label must not contain spaces or quotes. Setup aborted.${NC}"; exit 1; }
    printf -v "$var" '%s' "$value"
}

if [[ -f .env ]]; then
    echo "📧 Mail service and allowed domain (required)"
    echo "   Elementrix cannot run without them. Leaving a value empty aborts the setup."
    ask_mail MAIL_HOST   SPRING_MAIL_HOST     "SMTP host"
    ask_mail MAIL_PORT   SPRING_MAIL_PORT     "SMTP port"
    [[ "$MAIL_PORT" =~ ^[0-9]{1,5}$ ]] && (( MAIL_PORT >= 1 && MAIL_PORT <= 65535 )) \
        || { echo -e "${RED}❌ Invalid SMTP port: '$MAIL_PORT'. Setup aborted.${NC}"; exit 1; }
    ask_mail MAIL_USER   SPRING_MAIL_USERNAME "SMTP username"
    ask_mail MAIL_PASS   SPRING_MAIL_PASSWORD "SMTP password" hidden
    ask_mail MAIL_FROM   SPRING_MAIL_FROM     "Sender address (From)"
    [[ "$MAIL_FROM" =~ ^[^@]+@[^@]+\.[^@]+$ ]] \
        || { echo -e "${RED}❌ Invalid sender address: '$MAIL_FROM'. Setup aborted.${NC}"; exit 1; }
    ask_mail ALLOWED_DOM ALLOWED_DOMAIN       "Allowed domain (e.g. example.com)"
    [[ "$ALLOWED_DOM" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] \
        || { echo -e "${RED}❌ Invalid domain: '$ALLOWED_DOM'. Setup aborted.${NC}"; exit 1; }

    set_env SPRING_MAIL_HOST     "$MAIL_HOST"
    set_env SPRING_MAIL_PORT     "$MAIL_PORT"
    set_env SPRING_MAIL_USERNAME "$MAIL_USER"
    set_env SPRING_MAIL_PASSWORD "$MAIL_PASS"
    set_env SPRING_MAIL_FROM     "$MAIL_FROM"
    set_env ALLOWED_DOMAIN       "$ALLOWED_DOM"
    echo -e "${GREEN}✔ Mail service and allowed domain saved to .env${NC}"
    echo ""
fi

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
ensure_secret ELEMENTRIX_MCP_CLIENT_SECRET "$(random_secret)" ""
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
    # The microservices read their own Trino/Iceberg/MinIO settings from .env.
    # Reuse the answers above where possible; ask only for what is still empty.
    trino_val() { sed -nE "s|^$1=||p" .env.trino 2>/dev/null | head -1 | sed -E "s/^'(.*)'$/\1/"; }
    env_has()   { local v; v=$(get_kv "$1"); [[ -n "$v" && "$v" != "$MARK" ]]; }
    env_put() {  # env_put <key> <value>: escapes sed and compose specials, appends if missing
        local k="${1//./\\.}" v="$2"
        v="${v//\$/\$\$}"; v="${v//\\/\\\\}"; v="${v//&/\\&}"; v="${v//|/\\|}"
        if grep -qE "^${k}[[:space:]]*[:=]" .env; then
            sed -i -E "s|^(${k}[[:space:]]*[:=][[:space:]]*).*|\1${v}|" .env
        else
            [[ -z "$(tail -c1 .env)" ]] || echo >> .env
            printf '%s=%s\n' "$1" "${2//\$/\$\$}" >> .env
        fi
    }
    env_fill() {  # env_fill <key> <default> <prompt> <plain|secret> [value to reuse]
        local key="$1" def="$2" value="${5:-}" hide=""
        env_has "$key" && return 0
        [[ "$4" == secret ]] && hide="-s"
        if [[ -z "$value" && -t 0 ]]; then
            while [[ -z "$value" || "$value" == *[[:space:]\'\"]* ]]; do
                read -r $hide -p "   $3${def:+ [$def]}: " value
                [[ -z "$hide" ]] || echo ""
                value="${value:-$def}"
            done
        fi
        if [[ -n "$value" ]]; then
            env_put "$key" "$value"
        else
            echo -e "${YELLOW}⚠ $key is empty in .env: the SQL Interface will not work until you set it${NC}"
        fi
    }
    echo "🔧 Configuring Trino/Iceberg settings in .env..."
    env_fill ICEBERG_JDBC_URL     ""          "Iceberg catalog JDBC URL (jdbc:postgresql://host:5432/db)" plain  "$(trino_val ICEBERG_JDBC_URL)"
    env_fill ICEBERG_USERNAME     ""          "Iceberg catalog DB user"              plain  "$(trino_val ICEBERG_DB_USER)"
    env_fill ICEBERG_PASS         ""          "Iceberg catalog DB password"          secret "$(trino_val ICEBERG_DB_PASSWORD)"
    env_fill ICEBERG_WAREHOUSE    ""          "Iceberg warehouse (s3://bucket/path)" plain  "$(trino_val ICEBERG_WAREHOUSE_DIR)"
    env_fill ICEBERG_S3_ENDPOINT  ""          "MinIO/S3 endpoint URL"                plain  "$(trino_val ICEBERG_S3_ENDPOINT)"
    env_fill ICEBERG_S3_REGION    "us-east-1" "S3 region"                            plain  "$(trino_val ICEBERG_S3_REGION)"
    env_fill ICEBERG_S3_ACCESSKEY ""          "S3 access key ID"                     plain  "$(trino_val ICEBERG_S3_ACCESS_KEY)"
    env_fill ICEBERG_S3_SECRETKEY ""          "S3 secret access key"                 secret "$(trino_val ICEBERG_S3_SECRET_KEY)"
    env_fill TRINO_JDBC_URL       "jdbc:trino://trino:8080" "Trino JDBC URL"         plain
    [[ "$(get_kv TRINO_JDBC_URL)" != "jdbc:trino://trino:8080" ]] || env_put TRINO_SSL false
    env_fill TRINO_ADMIN_PASSWORD ""          "Trino admin password"                 secret
    chmod 600 .env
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
READY=true
if $WAIT; then
    READY=false
    GRACE="${GRACE:-60}"          # seconds a container without a healthcheck must stay running
    KC_REALM_NAME=$(get_kv KC_REALM); KC_REALM_NAME="${KC_REALM_NAME:-elementrix}"
    echo "⏳ Waiting for all services to be ready (timeout ${WAIT_TIMEOUT}s)..."

    # Prints the services that are not ready yet (comma separated)
    pending_services() {
        local svc state health code id started age now out=""
        now=$(date +%s)
        while read -r svc state health code id; do
            [[ -n "$svc" ]] || continue
            case "$state" in
                exited)  # one-shot jobs (e.g. keycloak-init) are fine when they succeeded
                    [[ "$code" == 0 ]] || out+="$svc(exit $code) " ;;
                running)
                    if [[ "$health" == healthy ]]; then :
                    elif [[ -n "$health" ]]; then out+="$svc($health) "
                    else  # no healthcheck: must have been up for GRACE seconds
                        started=$(docker inspect -f '{{.State.StartedAt}}' "$id" 2>/dev/null || true)
                        age=$(( now - $(date -d "${started:-now}" +%s 2>/dev/null || echo "$now") ))
                        (( age >= GRACE )) || out+="$svc(starting) "
                    fi ;;
                *) out+="$svc($state) " ;;
            esac
        done < <(docker compose "${COMPOSE_FILES[@]}" ps -a --format '{{.Service}} {{.State}} {{.Health}} {{.ExitCode}} {{.ID}}')
        echo "${out% }" | tr ' ' ',' 
    }

    # Portal and Keycloak must actually answer (an HTTP status below 500)
    http_ok() {
        command -v curl >/dev/null || return 0
        local code; code=$(curl -s -o /dev/null -m 5 -w '%{http_code}' "$1" 2>/dev/null || true)
        [[ "$code" =~ ^[0-9]{3}$ && "$code" -ge 200 && "$code" -lt 500 ]]
    }

    deadline=$((SECONDS + WAIT_TIMEOUT))
    while true; do
        pending=$(pending_services)
        if [[ -z "$pending" ]]; then
            if http_ok "http://127.0.0.1:80/" && http_ok "http://127.0.0.1:8080/realms/${KC_REALM_NAME}"; then
                READY=true; break
            fi
            pending="portal/keycloak not answering yet"
        fi
        if (( SECONDS >= deadline )); then
            echo -e "${RED}❌ Not ready after ${WAIT_TIMEOUT}s: ${pending}${NC}"
            break
        fi
        printf '   waiting: %s\n' "$pending"
        sleep 5
    done
fi
echo ""
docker compose "${COMPOSE_FILES[@]}" ps
echo ""

if ! $READY; then
    echo -e "${RED}⚠ Elementrix started but is NOT ready yet. Logging in may fail for a while.${NC}"
    echo "   Check logs:   docker compose ${COMPOSE_FILES[*]} logs <service>"
    echo "   Wait longer:  WAIT_TIMEOUT=600 $0"
    exit 1
fi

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
if $WAIT; then echo -e "${GREEN}✅ ELEMENTRIX PLATFORM IS READY${NC}"; else echo -e "${YELLOW}Elementrix started (readiness not checked: --no-wait)${NC}"; fi
echo ""
echo "🌐 Access URL:"
echo "   http://$SERVER_IP:80"
echo "🌐 Access Grafana URL:"
echo "   http://$SERVER_IP:3000"
echo "🌐 Access Prometheus URL:"
echo "   http://$SERVER_IP:9090"
echo "🌐 Access Alloy UI:"
echo "   http://$SERVER_IP:12345"
echo "🌐 Debezium Connect REST API (see https://docs.elementrix.io/en/debezium-guide):"
echo "   Debezium Connect 1 (connect):       http://$SERVER_IP:8083"
echo "   Debezium Connect 2 (kafka-connect): http://$SERVER_IP:8084"
echo "🌐 Access Keycloak URL:"
echo "   http://$SERVER_IP:8080"
echo "🌐 Access Kafka UI:"
echo "   http://$SERVER_IP:8085"
if $SQL_ENABLED; then
    echo "🌐 Access Trino (SQL Interface):"
    echo "   http://$SERVER_IP:6443"
fi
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
