#!/usr/bin/env bats

setup() {
  TEST_TMP="$(mktemp -d)"
  MOCK_BIN="${TEST_TMP}/bin"
  mkdir -p "${MOCK_BIN}"
  export PATH="${MOCK_BIN}:${PATH}"
  export RUNNER_TEMP="${TEST_TMP}"
  export OC_NAMESPACE="abc123-dev"
  export EXPECTED_SA="github-actions"
  export TARGET="42"
  export FILES_JSON="[]"
  export PARAMETERS=""
}

teardown() {
  rm -rf "${TEST_TMP}"
}

create_mock_oc() {
  local whoami_val="${1:-system:serviceaccount:abc123-dev:github-actions}"
  local can_i_fail="${2:-}"
  local ns_fail="${3:-false}"
  cat > "${MOCK_BIN}/oc" <<EOF
#!/usr/bin/env bash
case "\$1" in
  whoami) echo "${whoami_val}" ;;
  get)
    if [ "${ns_fail}" = "true" ]; then exit 1; fi
    exit 0
    ;;
  auth)
    if [ -n "${can_i_fail}" ] && [ "\$3 \$4" = "${can_i_fail}" ]; then
      exit 1
    fi
    exit 0
    ;;
  process)
    cat "\${MOCK_TPL_JSON}"
    ;;
esac
EOF
  chmod +x "${MOCK_BIN}/oc"
}

@test "passes when identity, namespace, capabilities, and no files" {
  create_mock_oc
  run bash "${BATS_TEST_DIRNAME}/../../../security-guard/scripts/guard.sh"
  [ "$status" -eq 0 ]
}

@test "fails when oc whoami does not match expected service account" {
  create_mock_oc "system:serviceaccount:other-ns:github-actions"
  run bash "${BATS_TEST_DIRNAME}/../../../security-guard/scripts/guard.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Unexpected oc identity"* ]]
}

@test "fails when oc auth can-i fails" {
  create_mock_oc "system:serviceaccount:abc123-dev:github-actions" "create deployments"
  run bash "${BATS_TEST_DIRNAME}/../../../security-guard/scripts/guard.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"lacks 'create' permission"* ]]
}

@test "fails when rendered template contains forbidden RoleBinding" {
  create_mock_oc
  export MOCK_TPL_JSON="${TEST_TMP}/tpl.json"
  echo '{"items":[{"kind":"RoleBinding","metadata":{"name":"bad-rb"}}]}' > "${MOCK_TPL_JSON}"
  touch "${TEST_TMP}/t.yml"
  export FILES_JSON="[\"${TEST_TMP}/t.yml\"]"
  run bash "${BATS_TEST_DIRNAME}/../../../security-guard/scripts/guard.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Forbidden resource kind(s)"* ]]
}

@test "fails when Secret name does not match target" {
  create_mock_oc
  export MOCK_TPL_JSON="${TEST_TMP}/tpl.json"
  echo '{"items":[{"kind":"Secret","metadata":{"name":"wrong-prod-db"}}]}' > "${MOCK_TPL_JSON}"
  touch "${TEST_TMP}/t.yml"
  export FILES_JSON="[\"${TEST_TMP}/t.yml\"]"
  run bash "${BATS_TEST_DIRNAME}/../../../security-guard/scripts/guard.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"do not match target '-42'"* ]]
}

@test "passes when rendered template has Deployment and target-matched Secret" {
  create_mock_oc
  export MOCK_TPL_JSON="${TEST_TMP}/tpl.json"
  echo '{"items":[{"kind":"Deployment","metadata":{"name":"app"}},{"kind":"Secret","metadata":{"name":"app-42-database"}}]}' > "${MOCK_TPL_JSON}"
  touch "${TEST_TMP}/t.yml"
  export FILES_JSON="[\"${TEST_TMP}/t.yml\"]"
  run bash "${BATS_TEST_DIRNAME}/../../../security-guard/scripts/guard.sh"
  [ "$status" -eq 0 ]
}

@test "fails when oc get namespace fails" {
  create_mock_oc "system:serviceaccount:abc123-dev:github-actions" "" "true"
  run bash "${BATS_TEST_DIRNAME}/../../../security-guard/scripts/guard.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"is not reachable"* ]]
}

@test "fails when rendered template contains ServiceAccount or unnamed Secret" {
  create_mock_oc
  export MOCK_TPL_JSON="${TEST_TMP}/tpl.json"
  echo '{"items":[{"kind":"ServiceAccount","metadata":{"name":"sa"}}]}' > "${MOCK_TPL_JSON}"
  touch "${TEST_TMP}/t.yml"
  export FILES_JSON="[\"${TEST_TMP}/t.yml\"]"
  run bash "${BATS_TEST_DIRNAME}/../../../security-guard/scripts/guard.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Forbidden resource kind(s)"* ]]

  echo '{"items":[{"kind":"Secret","metadata":{"generateName":"gen-"}}]}' > "${MOCK_TPL_JSON}"
  run bash "${BATS_TEST_DIRNAME}/../../../security-guard/scripts/guard.sh"
  [ "$status" -ne 0 ]
  [[ "$output" == *"<unnamed>"* ]]
}

@test "shared/inputs.sh input_bool and input_list work for security-guard" {
  run bash -c '
    set -euo pipefail
    source "'"${BATS_TEST_DIRNAME}"'/../../../shared/inputs.sh"
    b="$(input_bool require_db_password "true" true)"
    [ "$b" = "true" ]
    l="$(input_list files $'\''a.yml\nb.yml'\'')"
    j="$(jq -Rsc '\''split("\n") | map(select(. != ""))'\'' <<< "$l")"
    [ "$j" = '\''["a.yml","b.yml"]'\'' ]
  '
  [ "$status" -eq 0 ]
}
