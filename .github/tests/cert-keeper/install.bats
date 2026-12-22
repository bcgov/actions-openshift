#!/usr/bin/env bats
# install.sh validates the cert, key and CA chain order, backs up before apply,
# and prints only names and results

setup() {
  SCRIPT="${BATS_TEST_DIRNAME}/../../../cert-keeper/install.sh"
  D="$BATS_TEST_TMPDIR"
  printf 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n' > "${D}/ca.cnf"
  printf 'subjectAltName=DNS:app.example.gov.bc.ca\n' > "${D}/leaf.cnf"
  openssl req -x509 -newkey rsa:2048 -keyout "${D}/root.key" -out "${D}/root.pem" -days 30 -nodes -subj "/CN=Test Root" 2>/dev/null
  openssl req -newkey rsa:2048 -keyout "${D}/int.key" -out "${D}/int.csr" -nodes -subj "/CN=Test Issuing CA" 2>/dev/null
  openssl x509 -req -in "${D}/int.csr" -CA "${D}/root.pem" -CAkey "${D}/root.key" -CAcreateserial -out "${D}/int.pem" -days 30 -extfile "${D}/ca.cnf" 2>/dev/null
  openssl x509 -req -in "${D}/int.csr" -CA "${D}/root.pem" -CAkey "${D}/root.key" -CAcreateserial -out "${D}/int-expired.pem" -not_before 20200101000000Z -not_after 20210101000000Z -extfile "${D}/ca.cnf" 2>/dev/null
  openssl req -newkey rsa:2048 -keyout "${D}/leaf.key" -out "${D}/leaf.csr" -nodes -subj "/CN=app.example.gov.bc.ca" 2>/dev/null
  openssl x509 -req -in "${D}/leaf.csr" -CA "${D}/int.pem" -CAkey "${D}/int.key" -CAcreateserial -out "${D}/leaf.pem" -days 30 -extfile "${D}/leaf.cnf" 2>/dev/null
  openssl x509 -req -in "${D}/leaf.csr" -CA "${D}/int.pem" -CAkey "${D}/int.key" -CAcreateserial -out "${D}/leaf-expired.pem" -not_before 20200101000000Z -not_after 20210101000000Z -extfile "${D}/leaf.cnf" 2>/dev/null
  openssl pkey -in "${D}/leaf.key" -aes256 -passout pass:secret -out "${D}/leaf-encrypted.key"
  cat "${D}/int.pem" "${D}/root.pem" > "${D}/chain.pem"
  cat "${D}/root.pem" "${D}/int.pem" > "${D}/chain-reversed.pem"

  # oc stub: the route exists with an inline key unless ROUTE_KEY is empty
  bin="${D}/bin"
  mkdir -p "$bin"
  export OC_LOG="${D}/oc.log"
  : > "$OC_LOG"
  cat > "${bin}/oc" << 'STUB'
#!/bin/bash
echo "$1 $2 $3" >> "$OC_LOG"
if [ "$(wc -l < "$OC_LOG")" -le "${OC_DROPS:-0}" ]; then
  echo "Unable to connect to the server: dial tcp 192.0.2.1:6443: i/o timeout" >&2
  exit 1
fi
if [ "$1" = "get" ] && [ "$(grep -c '^get ' "$OC_LOG")" -le "${OC_GET_DROPS:-0}" ]; then
  echo "dial tcp 192.0.2.1:6443: connect: connection refused" >&2
  exit 1
fi
if [ -n "${OC_X509_APPLY-}" ] && { [ "$1" = "apply" ] || [ "$1" = "patch" ]; }; then
  echo "Unable to connect to the server: x509: certificate signed by unknown authority" >&2
  exit 1
fi
if [ -n "${OC_FORBID_APPLY-}" ] && { [ "$1" = "apply" ] || [ "$1" = "patch" ]; }; then
  echo "Error from server (Forbidden): routes are forbidden" >&2
  exit 1
fi
case "$1" in
  whoami) exit 1 ;;
  patch)
    prev=""
    for arg in "$@"; do
      if [ "$prev" = "--patch-file" ] && [ -n "${PATCH_CAPTURE-}" ]; then
        cp "$arg" "$PATCH_CAPTURE"
      fi
      prev="$arg"
    done
    ;;
  get)
    case "$*" in
      *spec.host*)
        [ -z "${ROUTE_ROWS-}" ] || printf '%s\n' "$ROUTE_ROWS"
        ;;
      *caCertificate*) printf 'ca\n' ;;
      *spec.tls.key*) printf '%s' "$ROUTE_KEY" ;;
      *spec.tls.certificate*) cat "$LEAF" ;;
      "get secret "*) exit 1 ;;
      *)
        if [ -z "${ROUTE_ABSENT-}" ]; then
          printf 'route.route.openshift.io/%s\n' "$3"
        fi
        ;;
    esac
    ;;
esac
exit 0
STUB
  chmod +x "${bin}/oc"
  cd "$D"
}

provision() {
  # $1 cert, $2 key, $3 CA, $4 dry run
  run env \
    PATH="${D}/bin:${PATH}" \
    OC_LOG="$OC_LOG" \
    OC_DROPS="${OC_DROPS:-0}" \
    OC_GET_DROPS="${OC_GET_DROPS:-0}" \
    OC_FORBID_APPLY="${OC_FORBID_APPLY-}" \
    OC_X509_APPLY="${OC_X509_APPLY-}" \
    OC_ATTEMPTS="${OC_ATTEMPTS:-12}" \
    RETRY_DELAY=0 \
    LEAF="${D}/leaf.pem" \
    ROUTE_KEY="${ROUTE_KEY-present}" \
    ROUTE_ABSENT="${ROUTE_ABSENT-}" \
    PATCH_CAPTURE="${PATCH_CAPTURE-}" \
    ROUTE_HOST="${ROUTE_HOST_OVERRIDE:-app.example.gov.bc.ca}" \
    ROUTE_NAME=app-vanity \
    TARGET_SERVICE=app \
    ROUTE_PATH="${ROUTE_PATH-}" \
    ROUTE_TARGET_PORT="${ROUTE_TARGET_PORT-}" \
    ROUTE_ROWS="${ROUTE_ROWS-}" \
    ROUTE_ANNOTATIONS="${ROUTE_ANNOTATIONS-}" \
    TLS_CERTIFICATE_FILE="$1" \
    TLS_PRIVATE_KEY_FILE="$2" \
    TLS_CA_CERTIFICATE_FILE="$3" \
    OC_NAMESPACE=abc123-prod \
    OC_SERVER=https://api.example.test:6443 \
    OC_TOKEN=token-should-not-leak \
    DRY_RUN="${4:-true}" \
    ROUTE_OUT="${D}/route.yml" \
    RUNNER_TEMP="$D" \
    "$SCRIPT" < /dev/null
  # Fix hints name the BEGIN/END markers, so check for PEM bodies instead
  [[ "$output" != *"PRIVATE KEY-----"* ]]
  for pem in leaf.key leaf.pem int.pem root.pem; do
    [[ "$output" != *"$(sed -n 2p "${D}/${pem}")"* ]]
  done
  [[ "$output" != *"token-should-not-leak"* ]]
}

@test "issuing CA then root passes and prints each check" {
  provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/chain.pem"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS: private key matches the certificate"* ]]
  [[ "$output" == *"PASS: certificate is not expired"* ]]
  [[ "$output" == *"PASS: CA chain (2 certificate(s)) issued the certificate, in order, none expired"* ]]
  [[ "$output" == *"PASS: certificate covers app.example.gov.bc.ca"* ]]
}

@test "issuing CA alone passes" {
  provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PASS: CA chain (1 certificate(s))"* ]]
}

@test "root before the issuing CA fails on chain order" {
  provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/chain-reversed.pem"
  [ "$status" -eq 1 ]
  [[ "$output" == *"TLS_CA_CERTIFICATE certificate 1 did not issue TLS_CERTIFICATE."* ]]
  [[ "$output" == *"Fix: Reorder TLS_CA_CERTIFICATE so the issuer of the leaf comes first, then its issuer, and so on"* ]]
}

@test "a CA that did not issue the one before it fails" {
  cat "${D}/int.pem" "${D}/leaf.pem" > "${D}/chain-bad.pem"
  provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/chain-bad.pem"
  [ "$status" -eq 1 ]
  [[ "$output" == *"TLS_CA_CERTIFICATE certificate 2 did not issue TLS_CA_CERTIFICATE certificate 1."* ]]
  [[ "$output" == *"Fix: Reorder TLS_CA_CERTIFICATE"* ]]
}

@test "a repeated issuing CA fails" {
  cat "${D}/int.pem" "${D}/int.pem" "${D}/root.pem" > "${D}/chain-repeat.pem"
  provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/chain-repeat.pem"
  [ "$status" -eq 1 ]
  [[ "$output" == *"TLS_CA_CERTIFICATE certificate 2 did not issue TLS_CA_CERTIFICATE certificate 1."* ]]
  [[ "$output" == *"Fix: Reorder TLS_CA_CERTIFICATE"* ]]
}

@test "a repeated self-signed certificate passes" {
  openssl req -x509 -newkey rsa:2048 -keyout "${D}/self.key" -out "${D}/self.pem" -days 30 -nodes -subj "/CN=app.example.gov.bc.ca" -addext "subjectAltName=DNS:app.example.gov.bc.ca" 2>/dev/null
  provision "${D}/self.pem" "${D}/self.key" "${D}/self.pem"
  [ "$status" -eq 0 ]
}

@test "expired certificate fails as expired, not as a chain error" {
  provision "${D}/leaf-expired.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Certificate has expired."* ]]
  [[ "$output" == *"Fix: Renew the certificate"*"openssl x509 -in leaf.pem -noout -enddate"* ]]
  [[ "$output" != *"did not issue"* ]]
}

@test "expired CA fails" {
  provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int-expired.pem"
  [ "$status" -eq 1 ]
  [[ "$output" == *"TLS_CA_CERTIFICATE certificate 1 has expired."* ]]
  [[ "$output" == *"Fix: Replace certificate 1 with the current CA"* ]]
}

@test "mismatched key fails with a fix" {
  provision "${D}/leaf.pem" "${D}/int.key" "${D}/int.pem"
  [ "$status" -eq 1 ]
  [[ "$output" == *"TLS certificate and private key do not match."* ]]
  [[ "$output" == *"Fix: Use the key that made this certificate's CSR."* ]]
}

@test "certificate that does not cover the host fails with a fix in the summary" {
  export GITHUB_STEP_SUMMARY="${D}/summary.md"
  : > "$GITHUB_STEP_SUMMARY"
  ROUTE_HOST_OVERRIDE=other.example.gov.bc.ca provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Certificate does not cover host 'other.example.gov.bc.ca' (CN/SAN mismatch)."* ]]
  [[ "$output" == *"Fix: Set hostname to a name the certificate covers"* ]]
  grep -F -- "- Fix: Set hostname to a name the certificate covers" "$GITHUB_STEP_SUMMARY"
  ! grep -F "$(sed -n 2p "${D}/leaf.pem")" "$GITHUB_STEP_SUMMARY"
}

@test "full chain in TLS_CERTIFICATE fails" {
  cat "${D}/leaf.pem" "${D}/int.pem" > "${D}/fullchain.pem"
  provision "${D}/fullchain.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 1 ]
  [[ "$output" == *"TLS_CERTIFICATE must hold only the leaf certificate (found 2)."* ]]
  [[ "$output" == *"Fix: Put only the leaf (first block) in TLS_CERTIFICATE and move the rest to TLS_CA_CERTIFICATE, issuer first: openssl x509 -in fullchain.pem -out leaf.pem"* ]]
}

@test "private key in the CA bundle fails without printing it" {
  cat "${D}/int.pem" "${D}/leaf.key" > "${D}/ca-with-key.pem"
  provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/ca-with-key.pem"
  [ "$status" -eq 1 ]
  [[ "$output" == *"TLS_CA_CERTIFICATE must hold only certificate PEM blocks, with no other text or keys."* ]]
  [[ "$output" == *"Fix: Strip everything outside the BEGIN/END lines: sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' ca.pem"* ]]
}

@test "text around the CA certificate fails" {
  { echo "subject=CN=Test Issuing CA"; cat "${D}/int.pem"; } > "${D}/ca-with-text.pem"
  provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/ca-with-text.pem"
  [ "$status" -eq 1 ]
  [[ "$output" == *"TLS_CA_CERTIFICATE must hold only certificate PEM blocks"* ]]
  [[ "$output" == *"Fix: Strip everything outside the BEGIN/END lines"* ]]
}

@test "private key after the leaf fails without printing it" {
  cat "${D}/leaf.pem" "${D}/leaf.key" > "${D}/leaf-with-key.pem"
  provision "${D}/leaf-with-key.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 1 ]
  [[ "$output" == *"TLS_CERTIFICATE must hold only the certificate PEM block, with no other text or keys."* ]]
  [[ "$output" == *"Fix: Strip everything outside the BEGIN/END lines: sed -n '/-----BEGIN CERTIFICATE-----/,/-----END CERTIFICATE-----/p' leaf.pem"* ]]
}

@test "encrypted private key fails without prompting" {
  provision "${D}/leaf.pem" "${D}/leaf-encrypted.key" "${D}/int.pem"
  [ "$status" -eq 1 ]
  [[ "$output" == *"TLS private key is invalid or encrypted."* ]]
  [[ "$output" == *"Fix: Decrypt it first (asks for the passphrase): openssl pkey -in key.pem -out key-decrypted.pem."* ]]
}

@test "existing route TLS is backed up before TLS-only merge patch" {
  PATCH_CAPTURE="${D}/captured-patch.json" \
    provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem" false
  [ "$status" -eq 0 ]
  [[ "$output" == *"Certificates archived to secret: app-vanity-backup-"* ]]
  create="$(grep -n '^create secret generic' "$OC_LOG" | cut -d: -f1)"
  patch="$(grep -n '^patch route app-vanity$' "$OC_LOG" | cut -d: -f1)"
  [ -n "$create" ] && [ -n "$patch" ] && [ "$create" -lt "$patch" ]
  ! grep -q '^apply ' "$OC_LOG"
  [ -f "${D}/captured-patch.json" ]
  jq -e '
    (keys == ["spec"]) and
    (.spec | keys == ["tls"]) and
    (.spec.tls.termination == "edge") and
    (.spec.tls.insecureEdgeTerminationPolicy == "Redirect") and
    (.spec.tls.certificate | contains("BEGIN CERTIFICATE")) and
    (.spec.tls.key | contains("BEGIN PRIVATE KEY")) and
    (.spec.tls.caCertificate | contains("BEGIN CERTIFICATE"))
  ' "${D}/captured-patch.json"
  # No PEM material on oc argv (log captures only $1 $2 $3, and patch uses --patch-file)
  ! grep -q 'BEGIN ' "$OC_LOG"
}

@test "existing route patch merges annotations when set without touching routing fields" {
  PATCH_CAPTURE="${D}/captured-patch.json" \
    ROUTE_ANNOTATIONS="$(printf '%s\n' \
      'haproxy.router.openshift.io/timeout=300s' \
      "'example.com/note=say \"hi\": 300'")" \
    provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem" false
  [ "$status" -eq 0 ]
  jq -e '
    (keys | sort == ["metadata", "spec"]) and
    (.metadata | keys == ["annotations"]) and
    (.metadata.annotations["haproxy.router.openshift.io/timeout"] == "300s") and
    (.metadata.annotations["example.com/note"] == "say \"hi\": 300") and
    (.spec | keys == ["tls"])
  ' "${D}/captured-patch.json"
}

@test "new route is created with oc apply instead of oc patch" {
  ROUTE_ABSENT=1 ROUTE_PATH="/api" ROUTE_TARGET_PORT="8080" \
    provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem" false
  [ "$status" -eq 0 ]
  grep -q '^apply ' "$OC_LOG"
  ! grep -q '^patch ' "$OC_LOG"
  grep -Fx '  path: "/api"' "${D}/route.yml"
  grep -Fx '    targetPort: 8080' "${D}/route.yml"
}

@test "existing route patch normalizes CRLF PEM line endings" {
  sed 's/$/\r/' "${D}/leaf.pem" > "${D}/leaf-crlf.pem"
  sed 's/$/\r/' "${D}/leaf.key" > "${D}/leaf-crlf.key"
  sed 's/$/\r/' "${D}/int.pem" > "${D}/int-crlf.pem"
  PATCH_CAPTURE="${D}/captured-patch.json" \
    provision "${D}/leaf-crlf.pem" "${D}/leaf-crlf.key" "${D}/int-crlf.pem" false
  [ "$status" -eq 0 ]
  jq -e '
    (.spec.tls.certificate | contains("\r") | not) and
    (.spec.tls.key | contains("\r") | not) and
    (.spec.tls.caCertificate | contains("\r") | not)
  ' "${D}/captured-patch.json"
}

@test "existing route skips host+path collision check when path is omitted" {
  ROUTE_ROWS=$'app-root|app.example.gov.bc.ca|' \
    ROUTE_PATH="" \
    PATCH_CAPTURE="${D}/captured-patch.json" \
    provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem" false
  [ "$status" -eq 0 ]
  grep -q '^patch route app-vanity$' "$OC_LOG"
}

@test "route without an inline key says there is nothing to back up" {
  ROUTE_KEY='' provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem" false
  [ "$status" -eq 0 ]
  [[ "$output" == *"Route app-vanity has no inline key. Nothing to back up."* ]]
  ! grep -q '^create ' "$OC_LOG"
}

@test "API drops are retried and the route is still patched" {
  OC_GET_DROPS=3 provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem" false
  [ "$status" -eq 0 ]
  [[ "$output" == *"attempt 3 of 12"* ]]
  # The warning must not leak into a captured value
  [[ "$output" == *"Existing route found"* ]]
  grep -q '^patch route app-vanity$' "$OC_LOG"
}

@test "an API outage past the last attempt fails" {
  OC_GET_DROPS=99 OC_ATTEMPTS=2 provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem" false
  [ "$status" -ne 0 ]
  ! grep -q '^patch ' "$OC_LOG"
  ! grep -q '^apply ' "$OC_LOG"
}

@test "a TLS verification failure is not retried" {
  OC_X509_APPLY=1 provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem" false
  [ "$status" -ne 0 ]
  [ "$(grep -c '^patch ' "$OC_LOG")" -eq 1 ]
}

@test "a non-network oc failure is not retried" {
  OC_FORBID_APPLY=1 provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem" false
  [ "$status" -ne 0 ]
  [ "$(grep -c '^patch ' "$OC_LOG")" -eq 1 ]
  [[ "$output" == *"Forbidden"* ]]
}

@test "route omits annotations when unset and renders valid annotations as YAML strings" {
  provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 0 ]
  ! grep -q '^  annotations:' "${D}/route.yml"

  ROUTE_ANNOTATIONS="$(printf '%s\n' \
    'haproxy.router.openshift.io/timeout=300s' \
    "'example.com/note=say \"hi\": 300'" \
    'example.com/flag=true' \
    'null=value' \
    '01=leading-zero' \
    'example.com/empty=')" \
    provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 0 ]
  grep -Fx '  annotations:' "${D}/route.yml"
  grep -Fx '    "haproxy.router.openshift.io/timeout": "300s"' "${D}/route.yml"
  grep -Fx '    "example.com/note": "say \"hi\": 300"' "${D}/route.yml"
  grep -Fx '    "example.com/flag": "true"' "${D}/route.yml"
  grep -Fx '    "null": "value"' "${D}/route.yml"
  grep -Fx '    "01": "leading-zero"' "${D}/route.yml"
  grep -Fx '    "example.com/empty": ""' "${D}/route.yml"
}

@test "invalid route annotations fail with error and summary" {
  export GITHUB_STEP_SUMMARY="${D}/summary.md"
  for bad in \
    "no-equals" \
    "bad key/name=1" \
    "=missing-key" \
    "kubectl.kubernetes.io/last-applied-configuration=x" \
    $'a=1\na=2' \
    "a=1, b=2"; do
    : > "$GITHUB_STEP_SUMMARY"
    ROUTE_ANNOTATIONS="$bad" provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error title=annotations:"* ]]
    grep -F 'Invalid annotations input.' "$GITHUB_STEP_SUMMARY"
  done
}

@test "route omits path and port when unset and renders path and numeric or named targetPort" {
  provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 0 ]
  ! grep -q '^  path:' "${D}/route.yml"
  ! grep -q '^  port:' "${D}/route.yml"

  ROUTE_PATH="/api" ROUTE_TARGET_PORT="" \
    provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 0 ]
  grep -Fx '  path: "/api"' "${D}/route.yml"
  ! grep -q '^  port:' "${D}/route.yml"

  ROUTE_PATH="" ROUTE_TARGET_PORT="8080" \
    provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 0 ]
  ! grep -q '^  path:' "${D}/route.yml"
  grep -Fx '    targetPort: 8080' "${D}/route.yml"

  ROUTE_PATH="/" ROUTE_TARGET_PORT="" \
    provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 0 ]
  grep -Fx '  path: "/"' "${D}/route.yml"

  for special in "/api:v1" "/@app" "/a+b"; do
    ROUTE_PATH="$special" ROUTE_TARGET_PORT="" \
      provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
    [ "$status" -eq 0 ]
    grep -Fx "  path: \"${special}\"" "${D}/route.yml"
  done

  ROUTE_PATH="/api" ROUTE_TARGET_PORT="8080" \
    provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 0 ]
  grep -Fx '  path: "/api"' "${D}/route.yml"
  grep -Fx '  port:' "${D}/route.yml"
  grep -Fx '    targetPort: 8080' "${D}/route.yml"

  ROUTE_PATH="/admin" ROUTE_TARGET_PORT="8080-tcp" \
    provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 0 ]
  grep -Fx '  path: "/admin"' "${D}/route.yml"
  grep -Fx '    targetPort: "8080-tcp"' "${D}/route.yml"
}

@test "invalid path and target_port fail with error and summary" {
  export GITHUB_STEP_SUMMARY="${D}/summary.md"
  for bad in "api" "/api?x=1" "/api#frag" "/api bad" '/api"x' "//api" "/api//v1" "/api/../etc" "/api/." "/api%ZZ" "/api/é"; do
    : > "$GITHUB_STEP_SUMMARY"
    LC_ALL=en_US.UTF-8 ROUTE_PATH="$bad" provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error title=path: invalid format::"* ]]
    grep -F 'Invalid path input.' "$GITHUB_STEP_SUMMARY"
  done
  for bad in "0" "080" "65536" "99999999999999999999" "HTTP" "-http" "http_80" "a--b" "abcdefghijklmnop" "8080-8443" "é"; do
    : > "$GITHUB_STEP_SUMMARY"
    LC_ALL=en_US.UTF-8 ROUTE_TARGET_PORT="$bad" provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
    [ "$status" -eq 1 ]
    [[ "$output" == *"::error title=target_port:"* ]]
    grep -F 'Invalid target_port input.' "$GITHUB_STEP_SUMMARY"
  done
}

@test "path-based routes may share a host on distinct paths and collide on the same path" {
  ROUTE_ABSENT=1 \
    ROUTE_ROWS=$'app-root|app.example.gov.bc.ca|\napp-public|app.example.gov.bc.ca|/public\napp-api-slash|app.example.gov.bc.ca|/api/\nno-host||/api' \
    ROUTE_PATH="/api" \
    provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 0 ]

  ROUTE_ABSENT=1 \
    ROUTE_ROWS=$'app-api-old|APP.example.gov.bc.ca|/api' \
    ROUTE_PATH="/api" \
    provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Host app.example.gov.bc.ca path /api is already claimed by route app-api-old. app-vanity would be rejected."* ]]

  ROUTE_ABSENT=1 \
    ROUTE_ROWS=$'app-api-only|app.example.gov.bc.ca|/api' \
    ROUTE_PATH="" \
    provision "${D}/leaf.pem" "${D}/leaf.key" "${D}/int.pem"
  [ "$status" -eq 0 ]
}
