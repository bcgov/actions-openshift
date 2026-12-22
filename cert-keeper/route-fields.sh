#!/usr/bin/env bash
# Validates optional Route spec.path and spec.port.targetPort inputs.
# Errors print a ::error annotation on stdout and return 1, matching shared/inputs.sh.

normalize_route_path() {
  local p="${1:-}"
  while [ "${#p}" -gt 1 ] && [ "${p%/}" != "$p" ]; do
    p="${p%/}"
  done
  [ -n "$p" ] || p="/"
  printf '%s' "$p"
}

validate_route_path() {
  local LC_ALL=C
  local v="${1:-}"
  [ -n "$v" ] || return 0
  if [[ ! "$v" =~ ^/[A-Za-z0-9._~/%-]*$ ]]; then
    echo "::error title=path: invalid format::Invalid path input: ${v//[^[:print:]]/?}. Start with '/' and use only ASCII URL path characters (e.g. /api)."
    return 1
  fi
  if [[ "$v" == *//* ]] || [[ "$v" =~ /\.\.?($|/) ]]; then
    echo "::error title=path: invalid format::Invalid path input: ${v}. Do not use empty segments (//) or dot segments (/., /..)."
    return 1
  fi
  if [[ "$v" == *%* ]]; then
    local rest="$v"
    while [[ "$rest" == *%* ]]; do
      rest="${rest#*%}"
      if [[ ! "$rest" =~ ^[0-9A-Fa-f]{2} ]]; then
        echo "::error title=path: invalid format::Invalid path input: ${v}. Percent-escapes must use two hex digits (e.g. %20)."
        return 1
      fi
    done
  fi
}

validate_target_port() {
  local LC_ALL=C
  local v="${1:-}"
  [ -n "$v" ] || return 0
  if [[ "$v" =~ ^[0-9]+$ ]]; then
    if [[ "$v" =~ ^0 ]] || [ "${#v}" -gt 5 ] || [ "$((10#$v))" -lt 1 ] || [ "$((10#$v))" -gt 65535 ]; then
      echo "::error title=target_port: invalid port::Invalid target_port input: ${v}. Use a port number from 1 to 65535 (e.g. 8080)."
      return 1
    fi
  elif [[ ! "$v" =~ ^[a-z0-9]([a-z0-9-]{0,13}[a-z0-9])?$ ]] || [[ ! "$v" =~ [a-z] ]] || [[ "$v" == *--* ]]; then
    echo "::error title=target_port: invalid format::Invalid target_port input: ${v//[^[:print:]]/?}. Use a port number (1-65535) or an IANA port name (1-15 lowercase alphanumeric/hyphen chars, at least one letter, no '--', e.g. http or 8080-tcp)."
    return 1
  fi
}
