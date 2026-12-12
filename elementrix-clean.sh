#!/bin/bash
set -euo pipefail

# Always run from the directory containing this script (compose paths are relative)
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

NETWORK_NAME="elementrix"
COMPOSE_FILES=(
  -f services-docker-compose.yml
  -f microservices-docker-compose.yml
  -f monitoring-stack/docker-compose.yml
  --profile sql   # also remove Trino and OPA
)

usage() {
    echo "Usage: $0 [--yes] [--keep-data] [--keep-images] [--keep-network] [-h|--help]"
    echo "  --yes           Skip the confirmation prompt"
    echo "  --keep-data     Keep named volumes (databases, Grafana, Loki, ...)"
    echo "  --keep-images   Keep downloaded images"
    echo "  --keep-network  Keep the '$NETWORK_NAME' Docker network"
}

ASSUME_YES=false; KEEP_DATA=false; KEEP_IMAGES=false; KEEP_NETWORK=false
for arg in "$@"; do
    case "$arg" in
        --yes|-y) ASSUME_YES=true ;;
        --keep-data) KEEP_DATA=true ;;
        --keep-images) KEEP_IMAGES=true ;;
        --keep-network) KEEP_NETWORK=true ;;
        -h|--help) usage; exit 0 ;;
        *) echo -e "${RED}Unknown option: $arg${NC}"; usage; exit 1 ;;
    esac
done

if ! docker info >/dev/null 2>&1; then
    echo -e "${RED}❌ Docker daemon is not running or you lack permission.${NC}"; exit 1
fi

echo -e "${YELLOW}"
echo "⚠ WARNING: This will remove only Elementrix resources defined in the compose files:"
echo "   - containers and orphans"
$KEEP_DATA     || echo "   - named volumes (ALL DATA WILL BE LOST)"
$KEEP_IMAGES   || echo "   - images used by the stack"
$KEEP_NETWORK  || echo "   - the '$NETWORK_NAME' network"
echo "Docker itself and unrelated containers/images/volumes are not touched."
echo -e "${NC}"

if ! $ASSUME_YES; then
    read -r -p "Are you sure you want to continue? (yes/no): " confirm
    if [[ "$confirm" != "yes" ]]; then
        echo "Operation cancelled."
        exit 0
    fi
fi

# Collect image names BEFORE tearing down
mapfile -t IMAGES < <(docker compose "${COMPOSE_FILES[@]}" config --images 2>/dev/null | sort -u)

echo
echo "🛑 Stopping and removing Elementrix platform..."
DOWN_ARGS=(--remove-orphans)
$KEEP_DATA || DOWN_ARGS+=(-v)
docker compose "${COMPOSE_FILES[@]}" down "${DOWN_ARGS[@]}"

if ! $KEEP_IMAGES; then
    echo
    echo "🧹 Removing Elementrix images..."
    for img in "${IMAGES[@]}"; do
        [[ -z "$img" ]] && continue
        if docker image inspect "$img" >/dev/null 2>&1; then
            echo "   Removing image: $img"
            docker rmi "$img" >/dev/null 2>&1 || echo -e "   ${YELLOW}skipped (in use by another container): $img${NC}"
        fi
    done
fi

if ! $KEEP_NETWORK; then
    echo
    if docker network inspect "$NETWORK_NAME" >/dev/null 2>&1; then
        echo "🌐 Removing network: $NETWORK_NAME"
        docker network rm "$NETWORK_NAME" >/dev/null 2>&1 \
            || echo -e "${YELLOW}   skipped (still used by other containers)${NC}"
    fi
fi

echo
echo -e "${GREEN}✅ ELEMENTRIX PLATFORM HAS BEEN SUCCESSFULLY REMOVED${NC}"
echo
echo "🧹 Cleanup completed at: $(date)"
