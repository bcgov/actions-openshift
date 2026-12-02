#!/usr/bin/env bash
# Parses optional Route metadata.annotations (one key=value per line via shared/inputs.sh)
# and prints 4-space-indented YAML entries (empty when unset). Errors print a
# ::error annotation on stdout and return 1, matching shared/inputs.sh.

parse_annotations() {
  local raw="${1:-}" parsed line key val prefix name
  local -A seen=()
  local key_re='^([a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)*/)?[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$'

  if ! declare -F input_list >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    source "$(dirname "${BASH_SOURCE[0]}")/../shared/inputs.sh"
  fi

  parsed="$(input_list annotations "$raw")" || { printf '%s\n' "$parsed"; return 1; }
  [ -n "$parsed" ] || return 0

  command -v jq >/dev/null || {
    echo "::error title=annotations: missing dependency::jq is required to format Route annotations."
    return 1
  }

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    if [[ "$line" != *=* ]]; then
      echo "::error title=annotations: invalid format::Invalid annotations entry '${line}'. Use key=value, for example haproxy.router.openshift.io/timeout=300s."
      return 1
    fi
    key="${line%%=*}"
    val="${line#*=}"
    if [[ ! "$key" =~ $key_re ]]; then
      echo "::error title=annotations: invalid key::Invalid annotation key '${key}'. Use a Kubernetes annotation key like haproxy.router.openshift.io/timeout."
      return 1
    fi
    name="${key##*/}"
    prefix=""
    [[ "$key" == */* ]] && prefix="${key%%/*}"
    if [ "${#name}" -gt 63 ] || [ "${#prefix}" -gt 253 ]; then
      echo "::error title=annotations: key too long::Annotation key '${key}' exceeds Kubernetes length limits (prefix <= 253, name <= 63)."
      return 1
    fi
    if [ "$key" = "kubectl.kubernetes.io/last-applied-configuration" ]; then
      echo "::error title=annotations: reserved key::Annotation key '${key}' is managed by oc apply and cannot be set."
      return 1
    fi
    if [[ -n "${seen[$key]+x}" ]]; then
      echo "::error title=annotations: duplicate key::Duplicate annotation key '${key}'."
      return 1
    fi
    seen["$key"]=1
    jq -rn --arg k "$key" --arg v "$val" '"    \($k | tojson): \($v | tojson)"'
  done <<< "$parsed"
}
