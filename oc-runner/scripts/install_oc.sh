#!/usr/bin/env bash
# oc-runner: download the oc CLI into the working directory (/usr/local/bin in the action).
# Env: OC_VERSION (4.N or latest). Writes pinned=true|false to $GITHUB_OUTPUT.
# Tries the stable, fast and latest mirror channels for that version, then one pinned
# release checked against its published sha256, so a channel the mirror drops (stable-4.18
# returned 404 in Dec 2026) does not fail every job that misses the oc cache.
# The action does not cache the pinned binary, so it never sticks under another version's key.

set -eo pipefail

GITHUB_OUTPUT="${GITHUB_OUTPUT:-/dev/null}"
MIRROR="https://mirror.openshift.com/pub/openshift-v4/clients/ocp"
# Last resort: one immutable release and its sha256 from the mirror's sha256sum.txt.
# Bump both together, to a release of the default oc_version in action.yml.
PINNED_VERSION="4.18.62"
PINNED_SHA256="c6ac03323a084f76bdba8e5f0732322b02a2e90687e7f95b0346ee6ae02f96b1"
ARCHIVE="oc.tar.gz"

if [[ ! "${OC_VERSION:-}" =~ ^(latest|4\.[0-9]+)$ ]]; then
  echo "::error::Invalid OC_VERSION '${OC_VERSION:-}'. Expected 4.N or latest."
  exit 1
fi

if [ "${OC_VERSION}" = latest ]; then
  channels=(stable fast latest)
else
  channels=("stable-${OC_VERSION}" "fast-${OC_VERSION}" "latest-${OC_VERSION}")
fi

# Download and extract oc; a failed download or a bad archive both return 1
fetch() {
  local ok=0
  wget --timeout=15 --tries=3 -qO "${ARCHIVE}" "$1" || ok=1
  if [ "${ok}" -eq 0 ] && [ -n "${2:-}" ]; then
    sha256sum -c --status <<< "$2  ${ARCHIVE}" || { echo "::error::Pinned OpenShift CLI ${PINNED_VERSION} failed its sha256 check."; ok=1; }
  fi
  if [ "${ok}" -eq 0 ]; then
    tar -xzf "${ARCHIVE}" oc || ok=1
  fi
  rm -f "${ARCHIVE}"
  return "${ok}"
}

for channel in "${channels[@]}"; do
  url="${MIRROR}/${channel}/openshift-client-linux.tar.gz"
  echo "Downloading OpenShift CLI from ${url}..."
  if fetch "${url}"; then
    echo "pinned=false" >> "$GITHUB_OUTPUT"
    echo "Installed OpenShift CLI from ${channel}"
    exit 0
  fi
  echo "::warning::OpenShift CLI download or extract failed: ${url}"
done

url="${MIRROR}/${PINNED_VERSION}/openshift-client-linux.tar.gz"
echo "::warning title=oc fallback::No oc ${OC_VERSION} channel could be downloaded; using pinned oc ${PINNED_VERSION} from ${url}"
if fetch "${url}" "${PINNED_SHA256}"; then
  echo "pinned=true" >> "$GITHUB_OUTPUT"
  echo "Installed OpenShift CLI from ${PINNED_VERSION}"
  exit 0
fi
rm -f oc
echo "::error::Failed to install OpenShift CLI from every source (${channels[*]}, ${PINNED_VERSION})."
exit 1
