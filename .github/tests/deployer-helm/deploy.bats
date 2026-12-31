#!/usr/bin/env bats

setup() {
  TEST_TMP="$(mktemp -d)"
  STUB_BIN="${TEST_TMP}/bin"
  CALL_LOG="${TEST_TMP}/calls.log"
  mkdir -p "${STUB_BIN}"
  cp -r "${BATS_TEST_DIRNAME}/chart" "${TEST_TMP}/chart"

  cat > "${STUB_BIN}/helm" <<'EOF'
#!/usr/bin/env bash
printf 'helm' >> "${CALL_LOG}"
for arg in "$@"; do
  printf ' [%s]' "$arg" >> "${CALL_LOG}"
done
printf '\n' >> "${CALL_LOG}"

case "$1" in
  status)
    printf '{"info":{"status":"%s"}}\n' "${MOCK_HELM_STATUS:-deployed}"
    ;;
  rollback)
    [ "${MOCK_ROLLBACK_RC:-0}" -eq 0 ]
    ;;
  package)
    name="$(awk -v q="'" '/^name:[[:space:]]*/{sub(/^name:[[:space:]]*/,"");sub(/\r$/,"");if($0~/^"/){sub(/^"/,"");sub(/".*$/,"")}else if(substr($0,1,1)==q){$0=substr($0,2);sub(q".*$","")}else{sub(/[[:space:]]+#.*$/,"");sub(/[[:space:]]+$/,"")}print;exit}' Chart.yaml)"
    ver=""
    for arg in "$@"; do
      case "$arg" in
        --version=*) ver="${arg#--version=}" ;;
      esac
    done
    touch "./${name}-${ver}.tgz"
    ;;
  upgrade|history|uninstall)
    ;;
esac
EOF
  chmod +x "${STUB_BIN}/helm"

  cat > "${STUB_BIN}/oc" <<'EOF'
#!/usr/bin/env bash
printf 'oc' >> "${CALL_LOG}"
for arg in "$@"; do
  printf ' [%s]' "$arg" >> "${CALL_LOG}"
done
printf '\n' >> "${CALL_LOG}"
EOF
  chmod +x "${STUB_BIN}/oc"

  export PATH="${STUB_BIN}:${PATH}"
  export CALL_LOG
  export SCRIPT="${BATS_TEST_DIRNAME}/../../../deployer-helm/scripts/deploy.sh"
  export CHART_DIR="${TEST_TMP}/chart"
  export VALUES_FILE="values.yaml"
  export REPO_NAME="my-app"
  export GITHUB_REPO="bcgov/my-app"
  export IMAGE_TAG="42"
  export RUN_NUMBER="7"
  export CHART_VERSION="42"
  export RELEASE="my-app-42"
  export DEPLOY_TIMEOUT="10m"
  export ATOMIC="true"
  export ROLLBACK_PENDING="false"
  export CLEANUP_SUCCEEDED_PODS="true"
  export SET_CHART_NAME="true"
  export EXTRA_PARAMS=""
}

teardown() {
  rm -rf "${TEST_TMP}"
}

@test "packages with repo name, deploys atomically, shows history, cleans succeeded pods" {
  run bash "${SCRIPT}"
  [ "$status" -eq 0 ]
  grep -qx 'name: my-app' "${CHART_DIR}/Chart.yaml"
  grep -qF 'helm [package] [-u] [.] [--app-version=tag-42_run-7] [--version=42]' "${CALL_LOG}"
  grep -qF 'helm [upgrade] [--set-string] [global.repository=bcgov/my-app] [--set-string] [global.tag=42] [--install] [--wait] [--atomic] [my-app-42] [--timeout] [10m] [--values] [values.yaml] [./my-app-42.tgz]' "${CALL_LOG}"
  grep -qF 'helm [history] [my-app-42]' "${CALL_LOG}"
  grep -qF 'oc [delete] [po] [--field-selector=status.phase==Succeeded]' "${CALL_LOG}"
}

@test "preserves quoted spaces, CRLF, and shell metacharacters in EXTRA_PARAMS" {
  export EXTRA_PARAMS=$'--set-string greeting="hello world"\r\n--set literal='\''$(echo NOPE)'\'''
  run bash "${SCRIPT}"
  [ "$status" -eq 0 ]
  grep -qF '[--set-string] [greeting=hello world] [--set] [literal=$(echo NOPE)]' "${CALL_LOG}"
}

@test "fails loudly on unmatched quotes in EXTRA_PARAMS" {
  export EXTRA_PARAMS='--set greeting="unclosed'
  run bash "${SCRIPT}"
  [ "$status" -ne 0 ]
}

@test "respects set_chart_name=false, atomic=false, and cleanup_succeeded_pods=false" {
  export SET_CHART_NAME="false"
  export ATOMIC="false"
  export CLEANUP_SUCCEEDED_PODS="false"
  run bash "${SCRIPT}"
  [ "$status" -eq 0 ]
  grep -qx 'name: fixture-app' "${CHART_DIR}/Chart.yaml"
  grep -qF '[./fixture-app-42.tgz]' "${CALL_LOG}"
  ! grep -qF '[--atomic]' "${CALL_LOG}"
  ! grep -qF 'oc [delete]' "${CALL_LOG}"
}

@test "rolls back pending release when rollback_pending=true" {
  export ROLLBACK_PENDING="true"
  export MOCK_HELM_STATUS="pending-upgrade"
  run bash "${SCRIPT}"
  [ "$status" -eq 0 ]
  grep -qF 'helm [rollback] [my-app-42]' "${CALL_LOG}"
  ! grep -qF 'helm [uninstall]' "${CALL_LOG}"
}

@test "falls back to uninstall when pending rollback fails" {
  export ROLLBACK_PENDING="true"
  export MOCK_HELM_STATUS="pending-install"
  export MOCK_ROLLBACK_RC="1"
  run bash "${SCRIPT}"
  [ "$status" -eq 0 ]
  grep -qF 'helm [rollback] [my-app-42]' "${CALL_LOG}"
  grep -qF 'helm [uninstall] [my-app-42]' "${CALL_LOG}"
}

@test "parses Chart.yaml name with CRLF and inline comment when set_chart_name=false" {
  export SET_CHART_NAME="false"
  printf 'apiVersion: v2\r\nname: my-commented-chart # inline comment\r\nversion: 0.1.0\r\n' > "${CHART_DIR}/Chart.yaml"
  run bash "${SCRIPT}"
  [ "$status" -eq 0 ]
  grep -qF '[./my-commented-chart-42.tgz]' "${CALL_LOG}"
}

@test "rejects invalid timeout, repo name, and release name" {
  DEPLOY_TIMEOUT="0m" run bash "${SCRIPT}"
  [ "$status" -ne 0 ]
  REPO_NAME="-bad" run bash "${SCRIPT}"
  [ "$status" -ne 0 ]
  RELEASE="../bad" run bash "${SCRIPT}"
  [ "$status" -ne 0 ]
  RELEASE="WALLY-42" run bash "${SCRIPT}"
  [ "$status" -ne 0 ]
  RELEASE="my_app-42" run bash "${SCRIPT}"
  [ "$status" -ne 0 ]
  RELEASE="my-app-" run bash "${SCRIPT}"
  [ "$status" -ne 0 ]
  RELEASE="$(printf 'a%.0s' {1..54})" run bash "${SCRIPT}"
  [ "$status" -ne 0 ]
}
