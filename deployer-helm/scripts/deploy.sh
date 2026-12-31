#!/usr/bin/env bash
# Package and deploy a Helm chart to OpenShift.
# Invoked via $/oc-runner inside deployer-helm/action.yml.
set -euo pipefail

: "${CHART_DIR:?CHART_DIR is required}"
: "${VALUES_FILE:?VALUES_FILE is required}"
: "${REPO_NAME:?REPO_NAME is required}"
: "${GITHUB_REPO:?GITHUB_REPO is required}"
: "${IMAGE_TAG:?IMAGE_TAG is required}"
: "${RUN_NUMBER:?RUN_NUMBER is required}"
: "${CHART_VERSION:?CHART_VERSION is required}"
: "${RELEASE:?RELEASE is required}"
: "${DEPLOY_TIMEOUT:?DEPLOY_TIMEOUT is required}"
ATOMIC="${ATOMIC:-true}"
ROLLBACK_PENDING="${ROLLBACK_PENDING:-false}"
CLEANUP_SUCCEEDED_PODS="${CLEANUP_SUCCEEDED_PODS:-true}"
SET_CHART_NAME="${SET_CHART_NAME:-true}"
EXTRA_PARAMS="${EXTRA_PARAMS:-}"

if ! [[ "${DEPLOY_TIMEOUT}" =~ ^[1-9][0-9]*[mhs]$ ]]; then
  echo "::error::Invalid timeout '${DEPLOY_TIMEOUT}'. Use a positive duration like 30s, 10m, or 1h."
  exit 1
fi
if ! [[ "${REPO_NAME}" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
  echo "::error::Invalid repository name '${REPO_NAME}'."
  exit 1
fi
helm_release_re='^[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*$'
if [ "${#RELEASE}" -gt 53 ] || ! [[ "${RELEASE}" =~ $helm_release_re ]]; then
  echo "::error::Invalid Helm release name '${RELEASE}' (lowercase alphanumeric, '-' or '.', max 53 chars)."
  exit 1
fi

args_bin=""
cleanup() {
  if [ -n "${args_bin}" ]; then
    rm -f "${args_bin}"
  fi
}
trap cleanup EXIT

# Interrupt pending deployments (typical on PR re-runs)
if [ "${ROLLBACK_PENDING}" = "true" ]; then
  previous="$(helm status "${RELEASE}" -o json 2>/dev/null | jq -r '.info.status // empty' || true)"
  if [[ "${previous}" =~ pending ]]; then
    echo "Pending deployment detected (${previous}); triggering rollback/uninstall for ${RELEASE}"
    helm rollback "${RELEASE}" || helm uninstall "${RELEASE}"
  fi
fi

# Package chart
cd "${CHART_DIR}"
if [ ! -f Chart.yaml ]; then
  echo "::error::Chart.yaml not found in ${CHART_DIR}."
  exit 1
fi

if [ "${SET_CHART_NAME}" = "true" ]; then
  sed -i "s/^name:.*/name: ${REPO_NAME}/" Chart.yaml
  chart_name="${REPO_NAME}"
else
  chart_name="$(awk -v q="'" '/^name:[[:space:]]*/{sub(/^name:[[:space:]]*/,"");sub(/\r$/,"");if($0~/^"/){sub(/^"/,"");sub(/".*$/,"")}else if(substr($0,1,1)==q){$0=substr($0,2);sub(q".*$","")}else{sub(/[[:space:]]+#.*$/,"");sub(/[[:space:]]+$/,"")}print;exit}' Chart.yaml)"
  if [ -z "${chart_name}" ]; then
    echo "::error::Could not determine chart name from ${CHART_DIR}/Chart.yaml."
    exit 1
  fi
fi

helm package -u . \
  --app-version="tag-${IMAGE_TAG}_run-${RUN_NUMBER}" \
  --version="${CHART_VERSION}"

chart_tgz="./${chart_name}-${CHART_VERSION}.tgz"
if [ ! -f "${chart_tgz}" ]; then
  echo "::error::Expected packaged chart not found: ${chart_tgz}"
  exit 1
fi

# Build helm upgrade args without eval or glob expansion
upgrade_args=(
  upgrade
  --set-string "global.repository=${GITHUB_REPO}"
  --set-string "global.tag=${IMAGE_TAG}"
)
if [ -n "${EXTRA_PARAMS}" ]; then
  args_bin="$(mktemp)"
  python3 -c 'import os, shlex, sys; sys.stdout.buffer.write(b"".join(a.encode("utf-8") + b"\0" for a in shlex.split(os.environ["EXTRA_PARAMS"])))' > "${args_bin}"
  mapfile -d '' -t extra_args < "${args_bin}"
  rm -f "${args_bin}"
  args_bin=""
  if [ "${#extra_args[@]}" -gt 0 ]; then
    upgrade_args+=("${extra_args[@]}")
  fi
fi

upgrade_args+=(--install --wait)
if [ "${ATOMIC}" = "true" ]; then
  upgrade_args+=(--atomic)
fi
upgrade_args+=(
  "${RELEASE}"
  --timeout "${DEPLOY_TIMEOUT}"
  --values "${VALUES_FILE}"
  "${chart_tgz}"
)

# Deploy and report history
helm "${upgrade_args[@]}"
helm history "${RELEASE}"

if [ "${CLEANUP_SUCCEEDED_PODS}" = "true" ]; then
  oc delete po --field-selector=status.phase==Succeeded || true
fi
