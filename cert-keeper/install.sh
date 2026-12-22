#!/usr/bin/env bash
# Installs a certificate on an OpenShift Route. Run by cert-keeper (action.yml).
# Run this file locally with the same env vars.
set -euo pipefail

DRY_RUN="${DRY_RUN:-false}"
ROUTE_PATH="${ROUTE_PATH:-}"
ROUTE_TARGET_PORT="${ROUTE_TARGET_PORT:-}"
TLS_CA_CERTIFICATE="${TLS_CA_CERTIFICATE:-}"
OC_NAMESPACE="${OC_NAMESPACE:-}"
OC_SERVER="${OC_SERVER:-}"
OC_TOKEN="${OC_TOKEN:-}"

err() {
  if [ -n "${GITHUB_ACTIONS:-}" ]; then
    echo "::error::$*"
  else
    echo "error: $*" >&2
  fi
}

summarize() {
  echo "::notice title=Route TLS::$1"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "### Route TLS" "" "- $1" >> "$GITHUB_STEP_SUMMARY"
  fi
}

# $1 = error, $2 = optional fix hint. Hints are fixed text: never put PEM input in them.
die() {
  err "$1"
  if [ -n "${2:-}" ] && [ -n "${GITHUB_ACTIONS:-}" ]; then
    echo "Fix: $2"
  elif [ -n "${2:-}" ]; then
    echo "Fix: $2" >&2
  fi
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "### Route TLS" "" "- dry_run=${DRY_RUN}. Failed: $1" >> "$GITHUB_STEP_SUMMARY"
    [ -z "${2:-}" ] || printf '%s\n' "- Fix: $2" >> "$GITHUB_STEP_SUMMARY"
  fi
  exit 1
}

# set -e exits before die on oc login, backup, oc patch, and oc apply. Report the line and
# status only. BASH_COMMAND can contain the token or the private key.
# shellcheck disable=SC2154 # rc and line are assigned inside the trap string
trap 'rc=$?; line=${LINENO}; trap - ERR; die "Command failed at line ${line} (exit status ${rc}). See the step log for details."' ERR

load_file() {
  # $1 = destination var, $2 = optional *_FILE path. File wins when set.
  local dest="$1" file_var="$2"
  local file="${!file_var:-}"
  if [ -n "$file" ]; then
    [ -f "$file" ] || die "PEM file not found: $file"
    local value
    value="$(cat "$file")"
    printf -v "$dest" '%s' "$value"
  fi
}

host_matches_name() {
  local host name suffix
  host="$(printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
  name="$(printf '%s' "$2" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
  [ "$name" = "$host" ] && return 0
  if [ "${name#\*.}" != "$name" ]; then
    suffix="${name#\*}"
    [ "${host%"$suffix"}" != "$host" ] && [ "${host#*.}" = "${name#\*.}" ] && return 0
  fi
  return 1
}

cert_covers_host() {
  local pem="$1" host="$2" name cn
  local sans
  sans="$(openssl x509 -in "$pem" -noout -ext subjectAltName 2>/dev/null | tr ',' '\n' | sed -n 's/.*DNS:[[:space:]]*\([^[:space:]]*\).*/\1/p')"
  if [ -n "$sans" ]; then
    while IFS= read -r name; do
      [ -n "$name" ] && host_matches_name "$host" "$name" && return 0
    done <<< "$sans"
    return 1
  fi
  cn="$(openssl x509 -in "$pem" -noout -subject -nameopt RFC2253 2>/dev/null | sed -n 's/.*CN=\([^,]*\).*/\1/p')"
  [ -n "$cn" ] && host_matches_name "$host" "$cn"
}

# Every non-blank line sits inside a complete BEGIN/END CERTIFICATE block.
certs_only() {
  awk '/^-----BEGIN CERTIFICATE-----\r?$/ { if (b) bad = 1; b = 1; next }
    /^-----END CERTIFICATE-----\r?$/ { if (!b) bad = 1; b = 0; next }
    !b && /[^[:space:]]/ { bad = 1 }
    END { exit (bad || b) }' "$1"
}

load_file TLS_CERTIFICATE TLS_CERTIFICATE_FILE
load_file TLS_PRIVATE_KEY TLS_PRIVATE_KEY_FILE
load_file TLS_CA_CERTIFICATE TLS_CA_CERTIFICATE_FILE

[ -n "${ROUTE_HOST:-}" ] || die "ROUTE_HOST is required (the Route host, not a URL)"
case "$ROUTE_HOST" in
  *://*) die "ROUTE_HOST must be a hostname (got '$ROUTE_HOST'). Drop the scheme." ;;
esac
[ -n "${TARGET_SERVICE:-}" ] || die "TARGET_SERVICE is required"
if [ -z "${ROUTE_NAME:-}" ]; then
  ROUTE_NAME="${GITHUB_REPOSITORY##*/}-vanity-url"
fi
[ -n "$ROUTE_NAME" ] && [ "$ROUTE_NAME" != "-vanity-url" ] || die "ROUTE_NAME is required"
[ -n "${TLS_CERTIFICATE:-}" ] || die "TLS_CERTIFICATE or TLS_CERTIFICATE_FILE is required"
[ -n "${TLS_PRIVATE_KEY:-}" ] || die "TLS_PRIVATE_KEY or TLS_PRIVATE_KEY_FILE is required"
[ -n "${TLS_CA_CERTIFICATE:-}" ] || die "TLS_CA_CERTIFICATE or TLS_CA_CERTIFICATE_FILE is required"

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/annotations.sh"
if ! ANNOTATIONS_YAML="$(parse_annotations "${ROUTE_ANNOTATIONS:-}")"; then
  echo "$ANNOTATIONS_YAML"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "### Route TLS" "" "- dry_run=${DRY_RUN}. Failed: Invalid annotations input." >> "$GITHUB_STEP_SUMMARY"
  fi
  exit 1
fi

# shellcheck source=/dev/null
source "$(dirname "${BASH_SOURCE[0]}")/route-fields.sh"
if ! ROUTE_PATH_ERR="$(validate_route_path "$ROUTE_PATH")"; then
  echo "$ROUTE_PATH_ERR"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "### Route TLS" "" "- dry_run=${DRY_RUN}. Failed: Invalid path input." >> "$GITHUB_STEP_SUMMARY"
  fi
  exit 1
fi
if ! TARGET_PORT_ERR="$(validate_target_port "$ROUTE_TARGET_PORT")"; then
  echo "$TARGET_PORT_ERR"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "### Route TLS" "" "- dry_run=${DRY_RUN}. Failed: Invalid target_port input." >> "$GITHUB_STEP_SUMMARY"
  fi
  exit 1
fi

umask 077
WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

CERT_PEM="$WORKDIR/cert.pem"
KEY_PEM="$WORKDIR/key.pem"
CA_PEM="$WORKDIR/ca.pem"
printf '%s\n' "$TLS_CERTIFICATE" > "$CERT_PEM"
printf '%s\n' "$TLS_PRIVATE_KEY" > "$KEY_PEM"
printf '%s\n' "$TLS_CA_CERTIFICATE" > "$CA_PEM"

echo "Validating certificate, private key and CA chain. PEM contents are not printed."
cert_count="$(grep -c -e '-----BEGIN CERTIFICATE-----' "$CERT_PEM" || true)"
[ "$cert_count" -ge 1 ] || die "TLS_CERTIFICATE holds no PEM certificate." \
  "Use the leaf PEM (<host>.pem, starts with -----BEGIN CERTIFICATE-----). From DER: openssl x509 -inform der -in leaf.der -out leaf.pem"
[ "$cert_count" -eq 1 ] || die "TLS_CERTIFICATE must hold only the leaf certificate (found ${cert_count})." \
  "Put only the leaf (first block) in TLS_CERTIFICATE and move the rest to TLS_CA_CERTIFICATE, issuer first: openssl x509 -in fullchain.pem -out leaf.pem && sed '1,/-----END CERTIFICATE-----/d' fullchain.pem > ca.pem"
certs_only "$CERT_PEM" || die "TLS_CERTIFICATE must hold only the certificate PEM block, with no other text or keys." \
  "Strip everything outside the BEGIN/END lines: sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' leaf.pem > leaf-clean.pem"
if ! CERT_PUB_SHA="$(openssl x509 -in "$CERT_PEM" -noout -pubkey 2>/dev/null | openssl pkey -pubin -outform der 2>/dev/null | sha256sum | cut -d' ' -f1)"; then
  die "TLS certificate is invalid." \
    "Use the leaf PEM from the certificate package (<host>.pem). Check it: openssl x509 -in leaf.pem -noout -subject"
fi
if ! KEY_PUB_SHA="$(openssl pkey -in "$KEY_PEM" -passin pass: -pubout -outform der 2>/dev/null | sha256sum | cut -d' ' -f1)"; then
  die "TLS private key is invalid or encrypted." \
    "Decrypt it first (asks for the passphrase): openssl pkey -in key.pem -out key-decrypted.pem. Store key-decrypted.pem as TLS_PRIVATE_KEY."
fi
if [ -z "$CERT_PUB_SHA" ] || [ -z "$KEY_PUB_SHA" ] || [ "$CERT_PUB_SHA" != "$KEY_PUB_SHA" ]; then
  die "TLS certificate and private key do not match." \
    "Use the key that made this certificate's CSR. These two hashes must match: openssl x509 -in leaf.pem -noout -pubkey | sha256sum; openssl pkey -in key.pem -pubout | sha256sum"
fi
echo "PASS: private key matches the certificate"

if ! openssl x509 -in "$CERT_PEM" -noout -checkend 0 >/dev/null 2>&1; then
  die "Certificate has expired." \
    "Renew the certificate, then update TLS_CERTIFICATE (and TLS_PRIVATE_KEY if it changed). Check: openssl x509 -in leaf.pem -noout -enddate"
fi
if ! openssl x509 -in "$CERT_PEM" -noout -checkend 1209600 >/dev/null 2>&1; then
  echo "warning: certificate expires within 14 days"
fi
echo "PASS: certificate is not expired"

# Chain order: CA 1 issued the leaf, and each later CA issued the one before it.
ca_count="$(grep -c -e '-----BEGIN CERTIFICATE-----' "$CA_PEM" || true)"
[ "$ca_count" -ge 1 ] || die "TLS_CA_CERTIFICATE holds no certificate." \
  "Set TLS_CA_CERTIFICATE to the issuing CA PEM (e.g. CHAIN_SwissSign RSA TLS OV ICA 2026 - 1.pem or Entrust OV TLS Issuing RSA CA 2.pem)."
certs_only "$CA_PEM" || die "TLS_CA_CERTIFICATE must hold only certificate PEM blocks, with no other text or keys." \
  "Strip everything outside the BEGIN/END lines: sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' ca.pem > ca-clean.pem"
awk -v dir="$WORKDIR" '/-----BEGIN CERTIFICATE-----/ { n++ } n { print > (dir "/ca-" n ".pem") }' "$CA_PEM"
child="$CERT_PEM"
child_name="TLS_CERTIFICATE"
for i in $(seq 1 "$ca_count"); do
  ca="${WORKDIR}/ca-${i}.pem"
  openssl x509 -in "$ca" -noout >/dev/null 2>&1 || die "TLS_CA_CERTIFICATE certificate ${i} is invalid." \
    "Replace it with the CA PEM from the certificate package. List the bundle: openssl crl2pkcs7 -nocrl -certfile ca.pem | openssl pkcs7 -print_certs -noout"
  openssl x509 -in "$ca" -noout -checkend 0 >/dev/null 2>&1 || die "TLS_CA_CERTIFICATE certificate ${i} has expired." \
    "Replace certificate ${i} with the current CA from the certificate package. Check dates: openssl x509 -in ca.pem -noout -subject -enddate"
  # A certificate may only issue itself if it is self-signed; -partial_chain would trust it as is.
  partial=(-partial_chain)
  [ "$(openssl x509 -in "$ca" -noout -fingerprint -sha256)" != "$(openssl x509 -in "$child" -noout -fingerprint -sha256)" ] || partial=()
  if ! openssl verify "${partial[@]}" -trusted "$ca" "$child" >/dev/null 2>&1; then
    die "TLS_CA_CERTIFICATE certificate ${i} did not issue ${child_name}." \
      "Reorder TLS_CA_CERTIFICATE so the issuer of the leaf comes first, then its issuer, and so on (or use the right CA). Compare: openssl x509 -in leaf.pem -noout -issuer; openssl crl2pkcs7 -nocrl -certfile ca.pem | openssl pkcs7 -print_certs -noout"
  fi
  child="$ca"
  child_name="TLS_CA_CERTIFICATE certificate ${i}"
done
echo "PASS: CA chain (${ca_count} certificate(s)) issued the certificate, in order, none expired"

if ! cert_covers_host "$CERT_PEM" "$ROUTE_HOST"; then
  die "Certificate does not cover host '$ROUTE_HOST' (CN/SAN mismatch)." \
    "Set hostname to a name the certificate covers, or use a certificate for this host. List its names: openssl x509 -in leaf.pem -noout -subject -ext subjectAltName"
fi
echo "PASS: certificate covers ${ROUTE_HOST}"

openssl x509 -in "$CERT_PEM" -noout -subject -issuer -dates
openssl x509 -in "$CERT_PEM" -noout -ext subjectAltName 2>/dev/null || true

if [ "$DRY_RUN" = "true" ]; then
  ROUTE_OUT="${ROUTE_OUT:-route.yml}"
else
  ROUTE_OUT="${RUNNER_TEMP:-$WORKDIR}/route.yml"
fi

{
  cat <<EOF
apiVersion: route.openshift.io/v1
kind: Route
metadata:
  name: ${ROUTE_NAME}
EOF
  if [ -n "$ANNOTATIONS_YAML" ]; then
    echo "  annotations:"
    printf '%s\n' "$ANNOTATIONS_YAML"
  fi
  cat <<EOF
spec:
  host: ${ROUTE_HOST}
EOF
  if [ -n "$ROUTE_PATH" ]; then
    printf '  path: "%s"\n' "$ROUTE_PATH"
  fi
  cat <<EOF
  to:
    kind: Service
    name: ${TARGET_SERVICE}
    weight: 100
EOF
  if [ -n "$ROUTE_TARGET_PORT" ]; then
    echo "  port:"
    if [[ "$ROUTE_TARGET_PORT" =~ ^[0-9]+$ ]]; then
      printf '    targetPort: %s\n' "$ROUTE_TARGET_PORT"
    else
      printf '    targetPort: "%s"\n' "$ROUTE_TARGET_PORT"
    fi
  fi
  cat <<EOF
  tls:
    termination: edge
    insecureEdgeTerminationPolicy: Redirect
    certificate: |
EOF
  printf '%s\n' "$TLS_CERTIFICATE" | sed 's/^/      /'
  echo "    key: |"
  printf '%s\n' "$TLS_PRIVATE_KEY" | sed 's/^/      /'
  echo "    caCertificate: |"
  printf '%s\n' "$TLS_CA_CERTIFICATE" | sed 's/^/      /'
} > "$ROUTE_OUT"

if ! grep -q '^    certificate: |' "$ROUTE_OUT" || ! grep -q '^    key: |' "$ROUTE_OUT"; then
  die "Generated Route YAML is missing spec.tls.certificate/key."
fi
grep -q '^    caCertificate: |' "$ROUTE_OUT" || die "caCertificate was not nested under spec.tls."
grep -q '^  caCertificate:' "$ROUTE_OUT" && die "caCertificate was written as a spec sibling; expected spec.tls.caCertificate."

[ -n "$OC_NAMESPACE" ] || die "OC_NAMESPACE is required"
[ -n "$OC_SERVER" ] || die "OC_SERVER is required"
[ -n "$OC_TOKEN" ] || die "OC_TOKEN is required"
command -v oc >/dev/null || die "oc is not on PATH"

# The API can drop for a minute or two, and losing the run here wastes an issued
# certificate. Retry network failures only; anything else, including TLS
# verification errors, is a real error.
OC_ATTEMPTS="${OC_ATTEMPTS:-12}"
RETRY_DELAY="${RETRY_DELAY:-10}"
oc() {
  local attempt=1 rc err_file
  err_file="$(mktemp)"
  while true; do
    rc=0
    command oc "$@" 2>"$err_file" || rc=$?
    if [ "$rc" -eq 0 ] || [ "$attempt" -ge "$OC_ATTEMPTS" ] \
      || ! grep -qE 'i/o timeout|connection refused|connection reset|no route to host|TLS handshake timeout' "$err_file"; then
      cat "$err_file" >&2
      rm -f "$err_file"
      return "$rc"
    fi
    echo "::warning title=Route TLS::OpenShift API unreachable (attempt ${attempt} of ${OC_ATTEMPTS}); retrying." >&2
    attempt=$((attempt + 1))
    sleep "$RETRY_DELAY"
  done
}

if oc whoami >/dev/null 2>&1; then
  oc project "$OC_NAMESPACE" >/dev/null || die "oc is logged in, but not to namespace $OC_NAMESPACE"
else
  oc login --server="$OC_SERVER" --token="$OC_TOKEN" --insecure-skip-tls-verify=true >/dev/null
  oc project "$OC_NAMESPACE" >/dev/null
fi

# --ignore-not-found: absence is empty output. Any other failure is an error.
if ! route_ref="$(oc get route "$ROUTE_NAME" --ignore-not-found -o name)"; then
  die "Could not read Route ${ROUTE_NAME}."
fi

if [ -n "$route_ref" ]; then
  command -v jq >/dev/null || die "jq is required to patch an existing Route."
fi

# OpenShift admits one route per host+path pair. Only check when creating a new
# Route; patching an existing Route leaves its host and path unchanged.
if [ -z "$route_ref" ]; then
  req_path_norm="$(normalize_route_path "$ROUTE_PATH")"
  if ! host_rows="$(oc get route -o 'jsonpath={range .items[*]}{.metadata.name}|{.spec.host}|{.spec.path}{"\n"}{end}')"; then
    die "Could not list Routes."
  fi
  while IFS='|' read -r other_name other_host other_path; do
    [ -n "$other_name" ] || continue
    other_path_norm="$(normalize_route_path "$other_path")"
    if [ "${other_host,,}" = "${ROUTE_HOST,,}" ] && [ "$other_name" != "$ROUTE_NAME" ] && [ "$other_path_norm" = "$req_path_norm" ]; then
      if [ "$req_path_norm" = "/" ]; then
        die "Host ${ROUTE_HOST} is already claimed by route ${other_name}. ${ROUTE_NAME} would be rejected."
      fi
      die "Host ${ROUTE_HOST} path ${req_path_norm} is already claimed by route ${other_name}. ${ROUTE_NAME} would be rejected."
    fi
  done <<< "$host_rows"
fi

if [ "$DRY_RUN" = "true" ]; then
  if [ -n "$route_ref" ]; then
    route_state="Route ${ROUTE_NAME} exists."
    dry_action="No Secret and no patch."
  else
    route_state="Route ${ROUTE_NAME} does not exist."
    dry_action="No Secret and no apply."
  fi
  echo "DRY RUN: cert/key match, host covered, logged in. ${route_state} ${dry_action} YAML at $ROUTE_OUT (contains the private key; not printed)."
  summarize "dry_run=true. Validated ${ROUTE_HOST}. ${route_state} The route was not changed."
  exit 0
fi

if [ -n "$route_ref" ]; then
  echo "Existing route found. Archiving working certificates..."
  OLD_CERT="$(oc get route "$ROUTE_NAME" -o jsonpath='{.spec.tls.certificate}')"
  OLD_KEY="$(oc get route "$ROUTE_NAME" -o jsonpath='{.spec.tls.key}')"
  OLD_CA="$(oc get route "$ROUTE_NAME" -o jsonpath='{.spec.tls.caCertificate}')"
  if [ -n "$OLD_KEY" ]; then
    CERT_HASH="$(printf '%s' "$OLD_CERT" | sha256sum | cut -d' ' -f1)"
    BACKUP_NAME="${ROUTE_NAME}-backup-${CERT_HASH:0:8}"
    if oc get secret "$BACKUP_NAME" >/dev/null 2>&1; then
      echo "Backup already exists: $BACKUP_NAME"
    else
      oc create secret generic "$BACKUP_NAME" \
        --from-literal=tls.crt="$OLD_CERT" \
        --from-literal=tls.key="$OLD_KEY" \
        --from-literal=ca.crt="$OLD_CA"
      oc label secret "$BACKUP_NAME" backup-type=route-tls
      echo "Certificates archived to secret: $BACKUP_NAME"
    fi
  else
    echo "Route ${ROUTE_NAME} has no inline key. Nothing to back up."
  fi
else
  echo "No existing route found. Skipping archival backup."
fi

if [ -n "$route_ref" ]; then
  PATCH_OUT="$WORKDIR/route-patch.json"
  if [ -n "$ANNOTATIONS_YAML" ]; then
    ANNOTATIONS_FILE="$WORKDIR/annotations.json"
    printf '{\n%s\n}\n' "$(printf '%s\n' "$ANNOTATIONS_YAML" | sed '$!s/$/,/' )" > "$ANNOTATIONS_FILE"
    jq -n \
      --rawfile cert "$CERT_PEM" \
      --rawfile key "$KEY_PEM" \
      --rawfile ca "$CA_PEM" \
      --slurpfile annotations "$ANNOTATIONS_FILE" \
      '{
        metadata: { annotations: $annotations[0] },
        spec: {
          tls: {
            termination: "edge",
            insecureEdgeTerminationPolicy: "Redirect",
            certificate: ($cert | gsub("\r\n"; "\n")),
            key: ($key | gsub("\r\n"; "\n")),
            caCertificate: ($ca | gsub("\r\n"; "\n"))
          }
        }
      }' > "$PATCH_OUT"
  else
    jq -n \
      --rawfile cert "$CERT_PEM" \
      --rawfile key "$KEY_PEM" \
      --rawfile ca "$CA_PEM" \
      '{
        spec: {
          tls: {
            termination: "edge",
            insecureEdgeTerminationPolicy: "Redirect",
            certificate: ($cert | gsub("\r\n"; "\n")),
            key: ($key | gsub("\r\n"; "\n")),
            caCertificate: ($ca | gsub("\r\n"; "\n"))
          }
        }
      }' > "$PATCH_OUT"
  fi
  # Patch only spec.tls (and specified annotations) so existing spec.path,
  # spec.port, spec.to, alternateBackends, and other fields stay intact.
  oc patch route "$ROUTE_NAME" --type=merge --patch-file "$PATCH_OUT"
  op_noun="patch"
  op_past="patched"
else
  oc apply -f "$ROUTE_OUT"
  op_noun="apply"
  op_past="applied"
fi

if ! LIVE_CERT="$(oc get route "$ROUTE_NAME" -o jsonpath='{.spec.tls.certificate}')"; then
  die "Could not read Route ${ROUTE_NAME} after ${op_noun}."
fi
[ -n "$LIVE_CERT" ] || die "Route ${ROUTE_NAME} has no certificate after ${op_noun}."
if ! LIVE_PUB_SHA="$(printf '%s\n' "$LIVE_CERT" | openssl x509 -noout -pubkey 2>/dev/null | openssl pkey -pubin -outform der 2>/dev/null | sha256sum | cut -d' ' -f1)"; then
  die "Route ${ROUTE_NAME} certificate could not be read after ${op_noun}."
fi
if [ -z "$LIVE_PUB_SHA" ] || [ "$LIVE_PUB_SHA" != "$CERT_PUB_SHA" ]; then
  die "Route ${ROUTE_NAME} certificate does not match the certificate that was ${op_past}."
fi
if ! LIVE_NOT_AFTER="$(printf '%s\n' "$LIVE_CERT" | openssl x509 -noout -enddate 2>/dev/null | sed 's/^notAfter=//')"; then
  die "Route ${ROUTE_NAME} certificate expiry could not be read after ${op_noun}."
fi
[ -n "$LIVE_NOT_AFTER" ] || die "Route ${ROUTE_NAME} certificate has no expiry after ${op_noun}."
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "not_after=${LIVE_NOT_AFTER}" >> "$GITHUB_OUTPUT"
fi

if [ -n "$route_ref" ]; then
  echo "Patched TLS on existing route ${ROUTE_NAME} (host ${ROUTE_HOST}). Certificate expires ${LIVE_NOT_AFTER}."
  summarize "dry_run=false. Patched TLS on existing route ${ROUTE_NAME} for ${ROUTE_HOST}. Certificate expires ${LIVE_NOT_AFTER}."
else
  echo "Applied route $ROUTE_NAME -> $TARGET_SERVICE (host $ROUTE_HOST). Certificate expires ${LIVE_NOT_AFTER}."
  summarize "dry_run=false. Applied route ${ROUTE_NAME} to ${TARGET_SERVICE} for ${ROUTE_HOST}. Certificate expires ${LIVE_NOT_AFTER}."
fi
