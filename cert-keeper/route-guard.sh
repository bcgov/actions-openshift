#!/usr/bin/env bash
# Refuses to let the install step touch a Route that is not this host's. On an
# existing Route, install.sh patches only spec.tls (plus any specified
# annotations), leaving spec.to, spec.path, spec.port, and alternateBackends
# intact; this script rejects host/termination mismatches before a certificate
# is issued so a refusal wastes none of the rate limit.
set -euo pipefail

ROUTE_NAME="${ROUTE_NAME:-}"
HOST="${HOST:-}"
TARGET_SERVICE="${TARGET_SERVICE:-}"
ROUTE_PATH="${ROUTE_PATH:-}"
TARGET_PORT="${TARGET_PORT:-}"
OC="${OC:-oc}"

die() {
  echo "::error title=cert-keeper::$1"
  echo "Fix: $2"
  exit 1
}

[ -n "$ROUTE_NAME" ] && [ -n "$HOST" ] || die "ROUTE_NAME and HOST are required." "Pass route_name and hostname."

row="$("$OC" get route "$ROUTE_NAME" --ignore-not-found -o 'jsonpath={.spec.host}|{.spec.tls.termination}|{.spec.to.name}|{.spec.path}|{.spec.port.targetPort}')" \
  || die "Could not read Route ${ROUTE_NAME}." "Check the token can get routes in the namespace and the API answers."

if [ -z "$row" ]; then
  echo "Route ${ROUTE_NAME} does not exist yet; the install step will create it."
  exit 0
fi

IFS='|' read -r r_host r_term r_svc r_path r_port <<< "$row"

[ "${r_host,,}" = "${HOST,,}" ] \
  || die "Route ${ROUTE_NAME} serves '${r_host}', not '${HOST}'." "Set route_name to the Route for ${HOST}, or to a new name. cert-keeper only rewrites a Route for the host it is given."

case "$r_term" in
  "" | edge) ;;
  *) die "Route ${ROUTE_NAME} uses ${r_term} termination; cert-keeper would change it to edge." "Terminate TLS on the Route (edge), or manage this Route's certificate another way." ;;
esac

if [ -n "$r_svc" ] && [ "$r_svc" != "$TARGET_SERVICE" ]; then
  echo "::warning title=cert-keeper::Route ${ROUTE_NAME} sends traffic to '${r_svc}'; existing-Route TLS patch leaves spec.to unchanged (ignoring '${TARGET_SERVICE}')."
fi
r_path_cmp="${r_path:-/}"
req_path_cmp="${ROUTE_PATH:-/}"
if [ -n "$ROUTE_PATH" ] && [ "$r_path_cmp" != "$req_path_cmp" ]; then
  echo "::warning title=cert-keeper::Route ${ROUTE_NAME} uses path '${r_path:-/}'; existing-Route TLS patch leaves spec.path unchanged (ignoring '${ROUTE_PATH}')."
fi
if [ -n "$TARGET_PORT" ] && [ "$r_port" != "$TARGET_PORT" ]; then
  echo "::warning title=cert-keeper::Route ${ROUTE_NAME} uses targetPort '${r_port:-none}'; existing-Route TLS patch leaves spec.port unchanged (ignoring '${TARGET_PORT}')."
fi
echo "Route ${ROUTE_NAME} is the Route for ${r_host} (${r_term:-no TLS yet})."
