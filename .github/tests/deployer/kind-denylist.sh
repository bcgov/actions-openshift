#!/usr/bin/env bash
# Offline regression test for the RBAC / ServiceAccount kind deny-list in
# deployer/action.yml. Extracts and executes the real jq filter directly from
# action.yml so the test cannot drift from the action.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
ACTION_FILE="${REPO_ROOT}/deployer/action.yml"

# Extract the jq program between `denied_objects="$(jq -r '` and `' "${TEMPLATE_FILE}")"`.
JQ_PROG="$(awk '
  /denied_objects="\$\(jq -r \x27/ { in_jq=1; next }
  in_jq && /\x27 "\$\{TEMPLATE_FILE\}"\)"/ { in_jq=0; exit }
  in_jq { print }
' "${ACTION_FILE}")"

if [ -z "${JQ_PROG}" ]; then
  echo "FAIL: could not extract deny-list jq program from ${ACTION_FILE}" >&2
  exit 1
fi

# Verify the guard runs before any mutating oc command.
deny_line="$(grep -n 'denied_objects=' "${ACTION_FILE}" | head -n 1 | cut -d: -f1)"
delete_line="$(grep -n 'oc delete imagestream' "${ACTION_FILE}" | head -n 1 | cut -d: -f1)"
apply_line="$(grep -n 'oc apply ' "${ACTION_FILE}" | head -n 1 | cut -d: -f1)"
create_line="$(grep -n 'oc create -f' "${ACTION_FILE}" | head -n 1 | cut -d: -f1)"

for pair in "oc delete:${delete_line}" "oc apply:${apply_line}" "oc create:${create_line}"; do
  label="${pair%%:*}"
  ln="${pair##*:}"
  if [ -z "${deny_line}" ] || [ -z "${ln}" ] || [ "${deny_line}" -ge "${ln}" ]; then
    echo "FAIL: deny-list (line ${deny_line:-missing}) must run before ${label} (line ${ln:-missing})" >&2
    exit 1
  fi
done
echo "PASS: deny-list runs before oc delete, oc apply, and oc create"

run_filter() {
  jq -r "${JQ_PROG}" <<< "$1"
}

# Allowed kinds (including Secret).
out="$(run_filter '{"kind":"List","items":[{"kind":"Deployment","metadata":{"name":"app"}},{"kind":"Secret","metadata":{"name":"db"}},{"kind":"Service","metadata":{"name":"svc"}},{"kind":"Route","metadata":{"name":"rt"}},{"kind":"NetworkPolicy","metadata":{"name":"np"}}]}')"
if [ -n "${out}" ]; then
  echo "FAIL: allowed kinds rejected: ${out}" >&2
  exit 1
fi
echo "PASS: allowed kinds (including Secret) pass"

# All five denied kinds.
for k in Role RoleBinding ClusterRole ClusterRoleBinding ServiceAccount; do
  out="$(run_filter "{\"kind\":\"List\",\"items\":[{\"kind\":\"${k}\",\"metadata\":{\"name\":\"bad-${k}\"}}]}")"
  expected="${k}/bad-${k}"
  if [ "${out}" != "${expected}" ]; then
    echo "FAIL: expected '${expected}', got '${out}'" >&2
    exit 1
  fi
done
echo "PASS: all five denied kinds rejected"

# Nested .items and .objects plus mixed-case kind names.
nested='{"kind":"List","items":[{"kind":"List","items":[{"kind":"roleBinding","metadata":{"name":"nested-rb"}}]},{"kind":"Template","objects":[{"kind":"SERVICEACCOUNT","metadata":{"name":"nested-sa"}}]}]}'
out="$(run_filter "${nested}")"
expected="$(printf 'roleBinding/nested-rb\nSERVICEACCOUNT/nested-sa')"
if [ "${out}" != "${expected}" ]; then
  echo "FAIL: nested/mixed-case mismatch: expected '${expected}', got '${out}'" >&2
  exit 1
fi
echo "PASS: nested .items/.objects and mixed-case kinds rejected"
