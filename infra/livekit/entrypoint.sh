#!/bin/sh
# Renders a LiveKit YAML template with runtime environment variables before
# starting `livekit-server`:
#   - Validates LIVEKIT_API_KEY and LIVEKIT_API_SECRET (>= 32 chars) so the SFU
#     and REST API can never drift onto mismatched fallback keys.
#   - Injects webhook.api_key and webhook.urls using API_PORT (default 8080).
#   - Injects rtc.node_ip (and disables loopback candidates) when LIVEKIT_NODE_IP
#     is set, preventing Docker bridge / 127.0.0.1 ICE candidates on LAN/VPS hosts.
#   - Substitutes LIVEKIT_TURN_DOMAIN in production configs.

set -eu

TEMPLATE="${LIVEKIT_TEMPLATE_FILE:-/etc/livekit.template.yaml}"
RESOLVED="/tmp/livekit.resolved.yaml"

API_KEY="${LIVEKIT_API_KEY:-}"
API_SECRET="${LIVEKIT_API_SECRET:-}"
API_PORT_VAL="${API_PORT:-8080}"
NODE_IP_VAL="${LIVEKIT_NODE_IP:-}"
TURN_DOMAIN_VAL="${LIVEKIT_TURN_DOMAIN:-turn.cpchat.example.com}"

if [ -z "${API_KEY}" ] || [ -z "${API_SECRET}" ]; then
  echo "[livekit-entrypoint] ERROR: LIVEKIT_API_KEY and LIVEKIT_API_SECRET must both be set." >&2
  exit 1
fi

if [ "${#API_SECRET}" -lt 32 ]; then
  echo "[livekit-entrypoint] ERROR: LIVEKIT_API_SECRET must be at least 32 characters long." >&2
  exit 1
fi

export LIVEKIT_KEYS="${API_KEY}: ${API_SECRET}"

awk \
  -v api_key="${API_KEY}" \
  -v api_port="${API_PORT_VAL}" \
  -v node_ip="${NODE_IP_VAL}" \
  -v turn_domain="${TURN_DOMAIN_VAL}" '
{
  line = $0
  gsub(/__LIVEKIT_API_KEY__/, api_key, line)
  gsub(/__API_PORT__/, api_port, line)
  gsub(/__LIVEKIT_TURN_DOMAIN__/, turn_domain, line)

  if (line ~ /__LIVEKIT_NODE_IP__/) {
    if (node_ip == "") {
      next
    }
    gsub(/__LIVEKIT_NODE_IP__/, node_ip, line)
  }

  if (node_ip != "" && line ~ /^[[:space:]]*enable_loopback_candidate:[[:space:]]*true/) {
    sub(/true/, "false", line)
  }

  print line
}
' "${TEMPLATE}" > "${RESOLVED}"

exec /livekit-server --config "${RESOLVED}" "$@"
