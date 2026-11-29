#!/usr/bin/env bash
#
# Description: Builds, exports, loads, and runs the single-container observability stack.
# Created by: Mustafa Can Caliskan
# Date: 2026-11-19

set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
IMAGE="${OBSERVABILITY_IMAGE:-local/observability-stack:1.1.0}"
CONTAINER="${OBSERVABILITY_CONTAINER:-observability-stack}"
DATA_DIR="${OBSERVABILITY_DATA_DIR:-$SCRIPT_DIR/data}"
CONFIG_ROOT="${OBSERVABILITY_CONFIG_DIR:-$SCRIPT_DIR/config}"
CONFIG_MANIFEST="bundle.env"
ENTRYPOINT_PATH="scripts/container-entrypoint.sh"
# Short enough for readable directory names, long enough to avoid collisions between bundles.
CHECKSUM_LENGTH=16

usage() {
    printf 'Usage:\n  %s package [image.tar]\n  %s load-run <image.tar> <log-directory>\n  %s start <log-directory>\n  %s save-config [config.tar.gz]\n  %s load-config <config.tar.gz> <log-directory>\n  %s stop|status|verify\n' "$0" "$0" "$0" "$0" "$0" "$0"
}

# Starts the stack container. With a config directory, its docker/ tree and
# entrypoint are bind-mounted over the copies baked into the image.
run_container() {
    local log_directory="$1"
    local config_directory="${2:-}"
    local config_mounts=()
    if [[ ! -d "$log_directory" ]]; then
        printf 'Log directory does not exist: %s\n' "$log_directory" >&2
        return 2
    fi
    log_directory="$(cd -- "$log_directory" && pwd -P)"
    if [[ -n "$config_directory" ]]; then
        config_mounts=(
            --mount "type=bind,src=${config_directory}/docker,dst=/etc/observability,readonly"
            --mount "type=bind,src=${config_directory}/${ENTRYPOINT_PATH},dst=/usr/local/bin/container-entrypoint,readonly"
        )
    fi
    mkdir -p "$DATA_DIR"
    if docker container inspect "$CONTAINER" >/dev/null 2>&1; then
        docker rm -f "$CONTAINER" >/dev/null
    fi
    docker run -d \
        --name "$CONTAINER" \
        --network host \
        --restart unless-stopped \
        -e "GF_SECURITY_ADMIN_PASSWORD=${GRAFANA_ADMIN_PASSWORD:-admin}" \
        -v "$DATA_DIR:/data" \
        --mount "type=bind,src=${log_directory},dst=/var/log/observability,readonly" \
        "${config_mounts[@]}" \
        "$IMAGE"
    printf 'Grafana: http://localhost:3000 (admin / configured password)\n'
    printf 'Jaeger:  http://localhost:16686\n'
    printf 'OTLP:    localhost:4317 (gRPC), localhost:4318 (HTTP)\n'
    printf 'File logs: %s/*.log (mounted read-only)\n' "$log_directory"
}

# Writes the service configs and entrypoint to a gzip tar, with a manifest
# pinning the image tag and ID the configs were made for.
save_config() {
    local archive="$1"
    local image_id staging
    if ! image_id="$(docker image inspect --format '{{.Id}}' "$IMAGE" 2>/dev/null)"; then
        printf 'Image %s is not available locally; build or load it first.\n' "$IMAGE" >&2
        return 1
    fi
    staging="$(mktemp -d)"
    printf 'IMAGE=%s\nIMAGE_ID=%s\n' "$IMAGE" "$image_id" >"$staging/$CONFIG_MANIFEST"
    mkdir -p "$(dirname -- "$archive")"
    tar -czf "$archive" -C "$SCRIPT_DIR" docker "$ENTRYPOINT_PATH" -C "$staging" "$CONFIG_MANIFEST"
    rm -f "$staging/$CONFIG_MANIFEST"
    rmdir "$staging"
    printf 'Saved configs for %s (%s) to %s\n' "$IMAGE" "$image_id" "$archive"
}

# Extracts a config bundle under CONFIG_ROOT/<checksum> (reused if already
# extracted), checks that the bundle's image is loaded with the same ID, and
# starts the container with the bundle's configs mounted.
load_config() {
    local archive="$1"
    local log_directory="$2"
    local checksum target extraction expected_image expected_id actual_id
    if [[ ! -f "$archive" ]]; then
        printf 'Config bundle does not exist: %s\n' "$archive" >&2
        return 2
    fi
    checksum="$(sha256sum -- "$archive" | cut -c1-"$CHECKSUM_LENGTH")"
    mkdir -p "$CONFIG_ROOT"
    target="$(cd -- "$CONFIG_ROOT" && pwd -P)/$checksum"
    if [[ ! -d "$target" ]]; then
        extraction="$(mktemp -d "$CONFIG_ROOT/.extract.XXXXXX")"
        tar -xzf "$archive" -C "$extraction"
        mv -- "$extraction" "$target"
    fi
    expected_image="$(sed -n 's/^IMAGE=//p' "$target/$CONFIG_MANIFEST")"
    expected_id="$(sed -n 's/^IMAGE_ID=//p' "$target/$CONFIG_MANIFEST")"
    if [[ -z "$expected_image" || -z "$expected_id" ]]; then
        printf 'Config bundle has no valid %s manifest: %s\n' "$CONFIG_MANIFEST" "$archive" >&2
        return 1
    fi
    if ! actual_id="$(docker image inspect --format '{{.Id}}' "$expected_image" 2>/dev/null)"; then
        printf 'Image %s required by the config bundle is not loaded.\n' "$expected_image" >&2
        return 1
    fi
    if [[ "$actual_id" != "$expected_id" ]]; then
        printf 'Image %s is %s, but the config bundle was saved for %s.\n' "$expected_image" "$actual_id" "$expected_id" >&2
        return 1
    fi
    IMAGE="$expected_image"
    run_container "$log_directory" "$target"
    printf 'Configs: %s (mounted read-only)\n' "$target"
}

verify_stack() {
    local attempt
    for attempt in {1..30}; do
        if curl --fail --silent http://127.0.0.1:3000/api/health >/dev/null \
            && curl --fail --silent http://127.0.0.1:16686/ >/dev/null \
            && curl --fail --silent http://127.0.0.1:3100/ready >/dev/null \
            && curl --fail --silent http://127.0.0.1:3200/ready >/dev/null \
            && curl --fail --silent http://127.0.0.1:9009/ready >/dev/null; then
            printf 'Grafana, Jaeger, Loki, Tempo, and Mimir are ready.\n'
            if curl --fail --silent --get --data-urlencode 'query=demo_requests_total' \
                http://127.0.0.1:9009/prometheus/api/v1/query \
                | grep -Eq '"result":[[:space:]]*\[[[:space:]]*\{'; then
                printf 'Demo metric demo_requests_total is present in Mimir.\n'
            else
                printf 'Stack is healthy; start examples/java to generate the demo signals.\n'
            fi
            return 0
        fi
        sleep 2
    done
    printf 'Stack did not become ready. Inspect logs with: docker logs %s\n' "$CONTAINER" >&2
    return 1
}

command="${1:-}"
case "$command" in
    package)
        archive="${2:-$SCRIPT_DIR/observability-stack.tar}"
        docker build -t "$IMAGE" "$SCRIPT_DIR"
        mkdir -p "$(dirname -- "$archive")"
        docker save --output "$archive" "$IMAGE"
        printf 'Saved %s to %s\n' "$IMAGE" "$archive"
        ;;
    load-run)
        if [[ $# -ne 3 ]]; then
            usage
            exit 2
        fi
        docker load --input "$2"
        run_container "$3"
        ;;
    start)
        if [[ $# -ne 2 ]]; then
            usage
            exit 2
        fi
        if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
            printf 'Image %s is not loaded. Run package or load-run first.\n' "$IMAGE" >&2
            exit 1
        fi
        run_container "$2"
        ;;
    save-config)
        save_config "${2:-$SCRIPT_DIR/observability-config.tar.gz}"
        ;;
    load-config)
        if [[ $# -ne 3 ]]; then
            usage
            exit 2
        fi
        load_config "$2" "$3"
        ;;
    stop)
        docker stop "$CONTAINER"
        ;;
    status)
        docker ps --filter "name=^/${CONTAINER}$" --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
        ;;
    verify)
        command -v curl >/dev/null || { printf 'curl is required for verification.\n' >&2; exit 1; }
        verify_stack
        ;;
    *)
        usage
        exit 2
        ;;
esac