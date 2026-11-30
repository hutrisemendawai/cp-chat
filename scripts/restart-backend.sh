#!/usr/bin/env bash
# Rebuild, migrate, and restart all CP Chat backend services.
#
# Usage:
#   ./scripts/restart-backend.sh [options]
#
# Options:
#   --no-build         Restart containers without rebuilding Docker images
#   --no-cache         Rebuild Docker images without build cache
#   --skip-migrate     Skip applying SQL database migrations
#   --restart-infra    Also restart postgres, redis, and minio containers
#   --with-livekit     Force-include the LiveKit SFU container
#   --without-livekit  Skip the LiveKit SFU container even if configured in .env
#   -h, --help         Show this help message

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${ROOT_DIR}"

NO_BUILD=0
NO_CACHE=0
SKIP_MIGRATE=0
RESTART_INFRA=0
LIVEKIT_MODE="auto" # auto | force | skip

usage() {
  sed -n '2,15p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-build)        NO_BUILD=1 ;;
    --no-cache)        NO_CACHE=1 ;;
    --skip-migrate)    SKIP_MIGRATE=1 ;;
    --restart-infra|--all) RESTART_INFRA=1 ;;
    --with-livekit)    LIVEKIT_MODE="force" ;;
    --without-livekit) LIVEKIT_MODE="skip" ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      echo >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

if [[ -t 1 ]]; then
  C_INFO='\033[1;36m'
  C_OK='\033[1;32m'
  C_WARN='\033[1;33m'
  C_ERR='\033[1;31m'
  C_RESET='\033[0m'
else
  C_INFO='' C_OK='' C_WARN='' C_ERR='' C_RESET=''
fi

log()  { printf "%b[restart-backend]%b %s\n" "${C_INFO}" "${C_RESET}" "$*"; }
ok()   { printf "%b[restart-backend]%b %s\n" "${C_OK}"   "${C_RESET}" "$*"; }
warn() { printf "%b[restart-backend]%b %s\n" "${C_WARN}" "${C_RESET}" "$*" >&2; }
err()  { printf "%b[restart-backend]%b %s\n" "${C_ERR}"  "${C_RESET}" "$*" >&2; }

if ! command -v docker >/dev/null 2>&1; then
  err "docker is not installed or not on PATH."
  exit 1
fi

if ! docker compose version >/dev/null 2>&1; then
  err "docker compose v2 plugin is required."
  exit 1
fi

if [[ ! -f .env ]]; then
  if [[ -f .env.example ]]; then
    warn ".env not found — copying .env.example to .env"
    cp .env.example .env
  else
    err ".env not found and .env.example is missing."
    exit 1
  fi
fi

# Safely read a single key from .env without executing shell syntax.
read_env_var() {
  local key="$1"
  local default_val="${2:-}"
  local val=""
  if [[ -n "${!key:-}" ]]; then
    printf '%s' "${!key}"
    return 0
  fi
  val="$(awk -F= -v k="${key}" '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    {
      lhs = $1
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", lhs)
      if (lhs == k) {
        rhs = substr($0, index($0, "=") + 1)
        sub(/\r$/, "", rhs)
        gsub(/^[[:space:]]+|[[:space:]]+$/, "", rhs)
        if ((rhs ~ /^".*"$/) || (rhs ~ /^'\''.*'\''$/)) {
          rhs = substr(rhs, 2, length(rhs) - 2)
        }
        val = rhs
      }
    }
    END { print val }
  ' .env)"
  if [[ -n "${val}" ]]; then
    printf '%s' "${val}"
  else
    printf '%s' "${default_val}"
  fi
}

API_PORT="$(read_env_var API_PORT 8080)"
GATEWAY_PORT="$(read_env_var GATEWAY_PUBLISHED_PORT 8081)"
LIVEKIT_API_KEY="$(read_env_var LIVEKIT_API_KEY "")"
LIVEKIT_API_SECRET="$(read_env_var LIVEKIT_API_SECRET "")"
LIVEKIT_CONFIG_FILE="$(read_env_var LIVEKIT_CONFIG_FILE "./infra/livekit/livekit.dev.yaml")"
BROKER="$(read_env_var BROKER "redis")"
MESSAGE_STORE="$(read_env_var MESSAGE_STORE "postgres")"

COMPOSE_PROFILES=()
if [[ "${BROKER}" == "kafka" ]]; then
  COMPOSE_PROFILES+=(--profile kafka)
fi
if [[ "${MESSAGE_STORE}" == "scylla" ]]; then
  COMPOSE_PROFILES+=(--profile scylla)
fi

compose() {
  docker compose "${COMPOSE_PROFILES[@]}" "$@"
}

wait_for_service_health() {
  local service="$1"
  local timeout="${2:-90}"
  local elapsed=0
  local cid status

  cid="$(compose ps -q "${service}")"
  if [[ -z "${cid}" ]]; then
    err "Container for service '${service}' not found."
    return 1
  fi

  while (( elapsed < timeout )); do
    status="$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "${cid}" 2>/dev/null || echo "missing")"
    case "${status}" in
      healthy|running)
        ok "Service '${service}' is ${status}."
        return 0
        ;;
      unhealthy|exited|dead)
        err "Service '${service}' entered state '${status}'. Recent logs:"
        compose logs --tail=50 "${service}" >&2 || true
        return 1
        ;;
    esac
    sleep 2
    elapsed=$((elapsed + 2))
  done

  err "Timed out after ${timeout}s waiting for '${service}' (last status: ${status:-unknown}). Recent logs:"
  compose logs --tail=50 "${service}" >&2 || true
  return 1
}

wait_for_http() {
  local name="$1"
  local url="$2"
  local timeout="${3:-45}"
  local elapsed=0

  while (( elapsed < timeout )); do
    if curl -fsS --max-time 3 "${url}" >/dev/null 2>&1; then
      ok "${name} responded OK at ${url}"
      return 0
    fi
    sleep 2
    elapsed=$((elapsed + 2))
  done

  err "Timed out after ${timeout}s waiting for ${name} at ${url}"
  return 1
}

# 1. Infrastructure services
INFRA_SERVICES=(postgres redis minio)
if [[ "${BROKER}" == "kafka" ]]; then
  INFRA_SERVICES+=(kafka)
fi
if [[ "${MESSAGE_STORE}" == "scylla" ]]; then
  INFRA_SERVICES+=(scylla)
fi

if [[ "${RESTART_INFRA}" -eq 1 ]]; then
  log "Restarting infrastructure services: ${INFRA_SERVICES[*]}"
  compose up -d --force-recreate "${INFRA_SERVICES[@]}"
else
  log "Ensuring infrastructure services are running: ${INFRA_SERVICES[*]}"
  compose up -d "${INFRA_SERVICES[@]}"
fi

for svc in "${INFRA_SERVICES[@]}"; do
  wait_for_service_health "${svc}" 90
done

# Ensure MinIO bucket exists (fast, idempotent)
compose up -d minio-init >/dev/null

# 2. Apply pending SQL migrations
if [[ "${SKIP_MIGRATE}" -eq 0 ]]; then
  log "Applying pending database migrations..."
  docker compose --profile tools run --rm --user "$(id -u):$(id -g)" migrate up
  ok "Database migrations are up to date."
else
  warn "Skipping database migrations (--skip-migrate)."
fi

# 3. Build backend application images
BACKEND_SERVICES=(api gateway)
if [[ "${NO_BUILD}" -eq 0 ]]; then
  BUILD_ARGS=()
  if [[ "${NO_CACHE}" -eq 1 ]]; then
    BUILD_ARGS+=(--no-cache)
  fi
  log "Building backend images (${BACKEND_SERVICES[*]})..."
  compose build "${BUILD_ARGS[@]}" "${BACKEND_SERVICES[@]}"
else
  warn "Skipping image build (--no-build)."
fi

# 4. Determine whether to start/restart LiveKit SFU
INCLUDE_LIVEKIT=0
case "${LIVEKIT_MODE}" in
  force)
    INCLUDE_LIVEKIT=1
    ;;
  skip)
    INCLUDE_LIVEKIT=0
    ;;
  auto)
    if [[ -n "${LIVEKIT_API_KEY}" && -n "${LIVEKIT_API_SECRET}" ]]; then
      INCLUDE_LIVEKIT=1
    elif [[ -n "$(docker compose ps -q livekit 2>/dev/null || true)" ]]; then
      INCLUDE_LIVEKIT=1
    fi
    ;;
esac

if [[ "${INCLUDE_LIVEKIT}" -eq 1 ]]; then
  if [[ -z "${LIVEKIT_API_KEY}" || -z "${LIVEKIT_API_SECRET}" ]]; then
    err "LIVEKIT_API_KEY and LIVEKIT_API_SECRET must both be set in .env before starting LiveKit."
    exit 1
  fi
  if (( ${#LIVEKIT_API_SECRET} < 32 )); then
    err "LIVEKIT_API_SECRET must be at least 32 characters long (current length: ${#LIVEKIT_API_SECRET})."
    exit 1
  fi
  if [[ ! -f "${LIVEKIT_CONFIG_FILE}" ]]; then
    err "LiveKit config file not found: ${LIVEKIT_CONFIG_FILE}"
    exit 1
  fi
  BACKEND_SERVICES+=(livekit)
else
  warn "Skipping LiveKit SFU (LIVEKIT_API_KEY/LIVEKIT_API_SECRET not set in .env; pass --with-livekit to include it)."
fi

# 5. Recreate and restart backend services
log "Restarting backend services: ${BACKEND_SERVICES[*]}"
compose up -d --force-recreate --no-deps "${BACKEND_SERVICES[@]}"

# 6. Verify health of all restarted backend services
for svc in api gateway; do
  wait_for_service_health "${svc}" 90
done

if command -v curl >/dev/null 2>&1; then
  wait_for_http "REST API (/healthz)" "http://127.0.0.1:${API_PORT}/healthz" 30
  wait_for_http "Chat Gateway (/readyz)" "http://127.0.0.1:${GATEWAY_PORT}/readyz" 30
fi

if [[ "${INCLUDE_LIVEKIT}" -eq 1 ]]; then
  wait_for_service_health livekit 45
  if command -v curl >/dev/null 2>&1; then
    wait_for_http "LiveKit SFU" "http://127.0.0.1:7880" 30
  fi
  if compose exec -T api node -e "fetch(process.env.LIVEKIT_URL).then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))" >/dev/null 2>&1; then
    ok "REST API container can reach LiveKit at SERVICE_LIVEKIT_URL."
  else
    err "REST API container cannot reach LiveKit at SERVICE_LIVEKIT_URL (check host firewall / docker0 UFW rules)."
    exit 1
  fi
fi

echo
log "Current stack status:"
compose ps
echo
ok "Backend restart complete."
echo "  REST API:     http://127.0.0.1:${API_PORT}"
echo "  Chat Gateway: ws://127.0.0.1:${GATEWAY_PORT}/ws"
if [[ "${INCLUDE_LIVEKIT}" -eq 1 ]]; then
  echo "  LiveKit SFU:  http://127.0.0.1:7880"
fi
