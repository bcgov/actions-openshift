#!/usr/bin/env bash
# oc-runner: download the oc CLI into the working directory (/usr/local/bin in the action).
# Env: OC_VERSION (4.N or latest).
# Tries the stable, fast and latest mirror channels for that version, then one pinned
# release checked against its published sha256, so a channel the mirror drops (stable-4.18
# returned 404 in Dec 2026) does not fail every job that misses the oc cache.

set -eo pipefail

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

fetch() {
  wget --timeout=15 --tries=3 -qO "${ARCHIVE}" "$1"
}

got=""
for channel in "${channels[@]}"; do
  url="${MIRROR}/${channel}/openshift-client-linux.tar.gz"
  echo "Downloading OpenShift CLI from ${url}..."
  if fetch "${url}"; then
    got="${channel}"
    break
  fi
  echo "::warning::OpenShift CLI download failed: ${url}"
done

if [ -z "${got}" ]; then
  url="${MIRROR}/${PINNED_VERSION}/openshift-client-linux.tar.gz"
  echo "::warning title=oc fallback::No oc ${OC_VERSION} channel could be downloaded; using pinned oc ${PINNED_VERSION} from ${url}"
  if ! fetch "${url}"; then
    rm -f "${ARCHIVE}"
    echo "::error::Failed to download OpenShift CLI from every source (${channels[*]}, ${PINNED_VERSION})."
    exit 1
  fi
  if ! sha256sum -c --status <<< "${PINNED_SHA256}  ${ARCHIVE}"; then
    rm -f "${ARCHIVE}"
    echo "::error::Pinned OpenShift CLI ${PINNED_VERSION} failed its sha256 check."
    exit 1
  fi
fi

if ! tar -xzf "${ARCHIVE}" oc; then
  rm -f "${ARCHIVE}"
  echo "::error::Failed to extract the oc binary."
  exit 1
fi
rm -f "${ARCHIVE}"
echo "Installed OpenShift CLI from ${got:-${PINNED_VERSION}}"
