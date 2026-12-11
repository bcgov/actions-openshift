#!/usr/bin/env bash
set -euo pipefail

# Pre-flight OpenShift security guard:
# 1. Token identity matches system:serviceaccount:<ns>:<expected_sa>
# 2. Target namespace is reachable
# 3. Positive capability check (create/update on core deployable resources)
# 4. Rendered templates contain no forbidden kinds or non-target Secrets

expected_identity="system:serviceaccount:${OC_NAMESPACE}:${EXPECTED_SA}"
actual_identity="$(oc whoami)"
if [ "${actual_identity}" != "${expected_identity}" ]; then
  echo "::error::Unexpected oc identity '${actual_identity}'; expected '${expected_identity}'."
  exit 1
fi
echo "Identity verified: ${actual_identity}"

if ! oc get namespace "${OC_NAMESPACE}" >/dev/null; then
  echo "::error::Namespace '${OC_NAMESPACE}' is not reachable."
  exit 1
fi
echo "Namespace reachable: ${OC_NAMESPACE}"

for resource in deployments services routes configmaps secrets; do
  for verb in create update; do
    if ! oc auth can-i "${verb}" "${resource}" -n "${OC_NAMESPACE}" >/dev/null; then
      echo "::error::Token lacks '${verb}' permission on '${resource}' in '${OC_NAMESPACE}'."
      exit 1
    fi
  done
done
echo "Capabilities verified in ${OC_NAMESPACE}."

if [ "${FILES_JSON:-[]}" = "[]" ]; then
  echo "No template files provided; skipping template deny-list check."
  exit 0
fi

umask 077
trap 'rm -f "${ARGS_FILE:-}" "${tpl_file:-}"' EXIT

ARGS=()
if [ -n "${PARAMETERS:-}" ]; then
  ARGS_FILE="$(mktemp)"
  if ! xargs printf '%s\0' <<< "${PARAMETERS}" > "${ARGS_FILE}"; then
    rm -f "${ARGS_FILE}"
    echo "::error::parameters contains invalid quoting."
    exit 1
  fi
  readarray -d '' ARGS < "${ARGS_FILE}"
  rm -f "${ARGS_FILE}"
fi

files_list="$(jq -r '.[]' <<< "${FILES_JSON}")"
while IFS= read -r file; do
  [ -z "${file}" ] && continue
  if [ ! -f "${file}" ]; then
    echo "::error::Template file '${file}' not found."
    exit 1
  fi

  tpl_file="$(mktemp "${RUNNER_TEMP:-/tmp}/security-guard-tpl.XXXXXX")"
  if ! oc process -f "${file}" "${ARGS[@]}" --local -o json > "${tpl_file}"; then
    rm -f "${tpl_file}"
    echo "::error::Failed to process template '${file}'."
    exit 1
  fi

  forbidden="$(jq -r '
    .items[]?
    | select(.kind == "RoleBinding" or .kind == "ClusterRoleBinding" or .kind == "Role" or .kind == "ClusterRole" or .kind == "ServiceAccount")
    | "\(.kind)/\(.metadata.name // "<unnamed>")"
  ' "${tpl_file}")"
  if [ -n "${forbidden}" ]; then
    rm -f "${tpl_file}"
    echo "::error::Forbidden resource kind(s) in '${file}': ${forbidden//$'\n'/, }"
    exit 1
  fi

  if [ -n "${TARGET:-}" ]; then
    bad_secrets="$(jq -r --arg target "${TARGET}" '
      .items[]?
      | select(.kind == "Secret")
      | (.metadata.name // "<unnamed>") as $n
      | select(($n | contains("-" + $target)) | not)
      | $n
    ' "${tpl_file}")"
    if [ -n "${bad_secrets}" ]; then
      rm -f "${tpl_file}"
      echo "::error::Secret(s) in '${file}' do not match target '-${TARGET}': ${bad_secrets//$'\n'/, }"
      exit 1
    fi
  fi

  rm -f "${tpl_file}"
  echo "Template check passed: ${file}"
done <<< "${files_list}"
