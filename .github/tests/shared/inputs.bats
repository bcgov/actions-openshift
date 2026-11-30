#!/usr/bin/env bats
# shared/inputs.sh: list, bool, enum and debug parsing

setup() {
  # shellcheck source=../../../shared/inputs.sh
  source "${BATS_TEST_DIRNAME}/../../../shared/inputs.sh"
}

@test "list: one item per line, or a single value" {
  [ "$(input_list triggers $'backend/\n\n frontend/ ')" = $'backend/\nfrontend/' ]
  [ "$(input_list triggers $'src/{a,b}/**\nc/')" = $'src/{a,b}/**\nc/' ]
  [ "$(input_list triggers 'backend/')" = 'backend/' ]
  [ "$(input_list triggers "'my path/'")" = 'my path/' ]
  [ -z "$(input_list triggers '')" ]
}

@test "list: comma separated line fails with a one-per-line example" {
  run input_list triggers 'backend/, frontend/'
  [ "$status" -eq 1 ]
  [[ "$output" == *"Invalid triggers input: backend/, frontend/"* ]]
  [[ "$output" == *"triggers takes one item per line, or a single value."* ]]
  [[ "$output" == *"%0A  triggers: |%0A    backend/%0A    frontend/"* ]]
  [[ "$output" == *"Multiline input syntax: https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#jobsjob_idstepswith" ]]
}

@test "list: other formats fail" {
  for raw in "('backend/' 'frontend/')" '["backend/", "frontend/"]' 'a b' 'a;b' 'a,b' \
    "$(printf "(\n'backend/'\n'frontend/'\n)")" $'a/\nb/, c/' $'a/\nb/ c/'; do
    run input_list triggers "$raw"
    [ "$status" -eq 1 ]
  done
}

@test "list: error keeps quotes on items with spaces" {
  run input_list triggers '["my path/", "other path/"]'
  [ "$status" -eq 1 ]
  [[ "$output" == *'%0A  triggers: |%0A    "my path/"%0A    "other path/"%0A'* ]]
  [ "$(input_list triggers $'"my path/"\n"other path/"')" = $'my path/\nother path/' ]
}

@test "bool, enum and debug" {
  [ "$(input_bool dry_run TRUE false)" = true ]
  [ "$(input_bool dry_run '' true)" = true ]
  run input_bool dry_run yes false
  [ "$status" -eq 1 ]
  [[ "$output" == *"Invalid dry_run input: yes"* ]]
  [ "$(input_enum mode Upgrade 'upgrade rehearse' upgrade)" = upgrade ]
  run input_enum mode x 'upgrade rehearse' upgrade
  [ "$status" -eq 1 ]
  [[ "$output" == *"Use one of: upgrade, rehearse"* ]]
  [ "$(RUNNER_DEBUG= input_debug '')" = false ]
  [ "$(RUNNER_DEBUG=1 input_debug '')" = true ]
}

@test "list: every list input's declared default parses with input_list" {
  root="${BATS_TEST_DIRNAME}/../../.."
  checked=0
  for action in "$root"/*/action.yml; do
    dir="$(dirname "$action")"
    # List inputs: names passed to input_list in the action or its scripts
    names="$(grep -rhoE 'input_list [a-z_]+ ' "$dir" --include=action.yml --include='*.sh' | awk '{print $2}' | sort -u)"
    for name in $names; do
      [ "$(yq ".inputs | has(\"${name}\")" "$action")" = true ] || continue
      default="$(yq ".inputs.${name}.default // \"\"" "$action")"
      [[ -n "$default" && "$default" != *'${{'* ]] || continue
      run input_list "$name" "$default"
      if [ "$status" -ne 0 ]; then
        echo "${action#"$root"/}: ${name} default does not parse: ${output}"
        return 1
      fi
      checked=$((checked + 1))
    done
  done
  [ "$checked" -gt 0 ]
}

@test "match: empty passes, a matching value is echoed, anything else fails with an annotation" {
  run input_match oc_namespace '' '^[a-z0-9]{6}-(dev|test|prod|tools)$' abc123-dev
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(input_match oc_namespace abc123-tools '^[a-z0-9]{6}-(dev|test|prod|tools)$' abc123-dev)" = abc123-tools ]
  run input_match oc_namespace abc123-stage '^[a-z0-9]{6}-(dev|test|prod|tools)$' abc123-dev
  [ "$status" -eq 1 ]
  [[ "$output" == "::error title=oc_namespace: invalid format::"*"abc123-stage"*"abc123-dev"* ]]
}

@test "match: a newline cannot smuggle a second line past the pattern" {
  run input_match oc_version $'4.18\ndebug=true' '^(latest|4\.[0-9]+)$' 4.18
  [ "$status" -eq 1 ]
  [[ "$output" != *$'\n'debug=true* ]]
}

@test "match: the formats oc-runner enforces accept real values and reject near misses" {
  # Negated commands are exempt from errexit in bash, so a rejection check must return 1 itself
  ok() { input_match "$@" >/dev/null; }
  bad() { if input_match "$@" >/dev/null; then echo "accepted but should be rejected: $*"; return 1; fi; }
  ok oc_server https://api.silver.devops.gov.bc.ca:6443 '^https://.*:6443$' x
  bad oc_server http://api.silver.devops.gov.bc.ca:6443 '^https://.*:6443$' x
  bad oc_server https://api.silver.devops.gov.bc.ca '^https://.*:6443$' x
  ok repository bcgov/quickstart-openshift '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' x
  ok repository bcgov/foo.bar '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' x
  bad repository bcgov '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$' x
  ok timeout 90s '^[0-9]+[mhs]$' x
  bad timeout 10 '^[0-9]+[mhs]$' x
  ok cronjob_tail -1 '^(-1|[0-9]+)$' x
  ok cronjob_tail 100 '^(-1|[0-9]+)$' x
  bad cronjob_tail -2 '^(-1|[0-9]+)$' x
  ok oc_version latest '^(latest|4\.[0-9]+)$' x
  ok oc_version 4.9 '^(latest|4\.[0-9]+)$' x
  bad oc_version 4.18.3 '^(latest|4\.[0-9]+)$' x
}

@test "oc_version: every action that calls oc-runner declares it and forwards it" {
  root="${BATS_TEST_DIRNAME}/../../.."
  checked=0
  for action in "$root"/*/action.yml; do
    dir="$(basename "$(dirname "$action")")"
    [ "$dir" != oc-runner ] || continue
    grep -qF '$/oc-runner' "$action" || continue
    grep -q '^  oc_version:' "$action" || { echo "${dir}: calls oc-runner but does not declare oc_version"; return 1; }
    grep -qF 'oc_version: ${{ inputs.oc_version }}' "$action" || { echo "${dir}: declares oc_version but does not forward it to oc-runner"; return 1; }
    checked=$((checked + 1))
  done
  [ "$checked" -gt 0 ]
}
