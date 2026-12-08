<!-- Badges -->
[![Issues](https://img.shields.io/github/issues/bcgov/actions-openshift)](/../../issues)
[![Pull Requests](https://img.shields.io/github/issues-pr/bcgov/actions-openshift)](/../../pulls)
[![MIT License](https://img.shields.io/github/license/bcgov/actions-openshift.svg)](/LICENSE)
[![Lifecycle](https://img.shields.io/badge/Lifecycle-Experimental-339999)](https://github.com/bcgov/repomountie/blob/master/doc/lifecycle-badges.md)

<!-- Reference-Style link -->
[issues]: https://docs.github.com/en/issues/tracking-your-work-with-issues/creating-an-issue
[pull requests]: https://docs.github.com/en/desktop/contributing-and-collaborating-using-github-desktop/working-with-your-remote-repository-on-github-or-github-enterprise/creating-an-issue-or-pull-request

# OpenShift CLI (oc) Login and Runner

Action for running oc commands. Intended for use with the BC Government's OpenShift cluster.  We will do our best to keep the default oc runner version lined up with whatever the platform team currently has deployed to production.

Provide as few as zero commands to login only.  There is a separate parameter for cronjobs, with the ability to report success or failure.

# Usage

```yaml
- uses: bcgov/actions-openshift/oc-runner@vX.Y.Z
  with:
    ### Required
    
    # OpenShift project/namespace
    oc_namespace: abc123-dev

    # OpenShift server
    oc_server: https://api.silver.devops.gov.bc.ca:6443
    
    # OpenShift token
    # Usually available as a secret in your project/namespace
    oc_token: ${{ secrets.OC_TOKEN }}


    ### Typical / recommended

    # Command to run, generally oc commands
    commands: oc whoami

    # Cronjob to run and report on
    cronjob: repo-name-cronjob-etc

    # Paths to diff for triggering (one path per line); omit to always run
    triggers: |
      frontend/
      backend/
      database/


    ### Usually a bad idea / not recommended

    # Number of cronjob log lines to tail; use -1 for all
    cronjob_tail: 0

    # Base to diff triggers against; defaults to the default branch
    base: ${{ github.event.repository.default_branch }}

    # Override the oc version, >= 4.0; e.g. 4.14
    # Leave unset: the action selects the version that matches the cluster

    # Override repository to clone
    repository: ${{ github.repository }}

    # Override branch, tag or SHA to clone; omit to use the default branch
    ref: ''

    # Time limit for the commands block, and separately for the cronjob wait; e.g. 10m
    timeout: 10m

    # Enable command tracing with bash xtrace (set -x); also on for debug re-runs
    debug: false
```

# Example: Login only

Login only.

```yaml
login:
  name: Login Only
  runs-on: ubuntu-24.04
  steps:
    - uses: bcgov/actions-openshift/oc-runner@vX.Y.Z
      with:
        oc_namespace: ${{ vars.oc_namespace }}
        oc_server: ${{ vars.oc_server }}
        oc_token: ${{ secrets.OC_TOKEN }}
```

# Example: Run Multiple Commands Conditionally (w/ Triggers)

Run multiple commands if any trigger files/paths have changes.  Triggers are optional.

```yaml
whoareyou:
  name: Who Are You?
  runs-on: ubuntu-24.04
  steps:
    - uses: bcgov/actions-openshift/oc-runner@vX.Y.Z
      with:
        oc_namespace: ${{ vars.oc_namespace }}
        oc_server: ${{ vars.oc_server }}
        oc_token: ${{ secrets.OC_TOKEN }}
        triggers: |
          frontend/
          backend/
          database/
        commands: |
          oc whoami
          oc version
```

# Example: Run and Report on Cronjob (w/ Triggers)

Provide the name of a cronjob object.  It will be run timestamped and return a success or failure on completion.  Triggers are optional.

```yaml
cronjob:
  name: Run and Report on Cronjob
  runs-on: ubuntu-24.04
  steps:
    - uses: bcgov/actions-openshift/oc-runner@vX.Y.Z
      with:
        oc_namespace: ${{ vars.oc_namespace }}
        oc_server: ${{ vars.oc_server }}
        oc_token: ${{ secrets.OC_TOKEN }}
        triggers: |
          cronjobland/
          misc/
          whatever/
        cronjob: repo-name-cronjob-etc
```

# Output

This action returns:

- `triggered`: boolean (`'true'` or `'false'`) indicating whether trigger paths changed
- `commands`: generic command output channel from the `commands` step (usually empty unless explicitly set)
- `blocked`: `'true'` when login failed because this runner's IP can't reach the OpenShift API (IP blocked, not a code problem); re-run the job and ask your network admins to put GitHub runner IPs on their allow list
- `unreachable`: `'true'` when login failed because neither the OpenShift API nor the cluster router answered (outage)

`blocked` and `unreachable` are set even though the step fails, so a later step can react with `if: failure() && steps.<id>.outputs.blocked == 'true'`.

`commands` is expected to be empty in most runs. To populate it, write to `$GITHUB_OUTPUT` inside your `commands` input. Plain text lines are automatically mapped to the `commands` output (you do not need to prefix with `commands=`). Existing `commands=<value>` usage is still supported. The `commands` output is capped at 512 KiB (524288 bytes), since GitHub allows 1 MB of outputs per job counted as UTF-16. Larger output fails the step with a `commands output too large` error instead of being truncated; write large data to a file or artifact and put only a path or summary in `$GITHUB_OUTPUT`.

```yaml
jobs:
  command:
    runs-on: ubuntu-latest
    outputs:
      triggered: ${{ steps.oc.outputs.triggered }}
      commands: ${{ steps.oc.outputs.commands }}
    steps:
      - id: oc
        uses: bcgov/actions-openshift/oc-runner@vX.Y.Z
        with:
          oc_namespace: ${{ vars.oc_namespace }}
          oc_server: ${{ vars.oc_server }}
          oc_token: ${{ secrets.OC_TOKEN }}
          commands: |
            oc whoami
            echo "$(oc whoami)" >> "$GITHUB_OUTPUT"

  result:
    runs-on: ubuntu-latest
    needs: [command]
    steps:
      - run: |
          echo "Triggered = ${{ needs.command.outputs.triggered }}"
          echo "Command output = ${{ needs.command.outputs.commands }}"
```

# OpenShift Login Retry and Fail-Fast Behavior

To handle transient network drops, cluster API restarts, or runner configuration mistakes, the action implements validation gates and retry logic:
- **Pre-flight Reachability Check:** Before downloading `oc`, logging in or running any commands, the action sends an unauthenticated request to the API's `/version` (10-second timeout, TLS verified). Any HTTP response, including `401`/`403`, means the API is reachable and the job continues. If the connection is refused or times out, the action probes the same cluster's router (`api.<cluster>.devops.gov.bc.ca` maps to `console.apps.<cluster>.devops.gov.bc.ca`, e.g. gold, silver, golddr), logs the runner's public IP and fails immediately with one of the messages below. If `oc_server` doesn't match that pattern, there is no router to compare with, so it fails with a plain error that the API did not answer, and sets neither output:
  - **`IP blocked (not a code problem)`**: `IP blocked: this runner's IP (x.x.x.x) can't reach the OpenShift API (...). Re-run this job. Ask your network admins to put GitHub runner IPs on their allow list: https://api.github.com/meta` The router answered, so the cluster is up but this GitHub-hosted runner's IP is blocked. Re-running the job usually lands on a runner with a different IP. Sets the `blocked` output to `true`.
  - **`OpenShift unreachable (outage, not a code problem)`**: `Neither the OpenShift API (...) nor the <cluster> router answered this runner (IP x.x.x.x). OpenShift or the network looks down. Re-run this job once OpenShift is back.` Sets the `unreachable` output to `true`.

  Both are titled error annotations, so they show on the pull request's checks summary, and both are also written to the job's step summary.
- **Blocked After Pre-flight:** A runner IP can be blocked after the pre-flight passes. If the last token request fails to connect and `/version` no longer answers either, the action reports the blocked or outage message above instead of the generic `Failed to log in to OpenShift after N attempts`.
- **Early Input Validation:** Before executing any login attempts or downloading tools, the action validates that `oc_server`, `oc_namespace`, and `oc_token` are populated and that the server URL is properly formatted. If inputs are missing or malformed, the action fails fast immediately to prevent useless retries.
- **Fail Fast:** If the OpenShift API returns a non-retryable client error (such as `401 Unauthorized`, `403 Forbidden`, or `404 Not Found`), the action aborts immediately on the first attempt to save runner billing minutes.
- **Retry:** If the connection times out at the network layer (HTTP status `000`), hits a request timeout (`408`), gets rate-limited (`429`), or if the API returns a transient server error (HTTP status `5xx` during control-plane reboots), the action waits 2 seconds and retries once (a blocked runner IP stays blocked, so there is no further retry).
- **Few API Connections:** Login opens three connections to the OpenShift API: the pre-flight `/version`, the token request and `oc version`, which is also the first authenticated call. The kubeconfig for the minted token is written locally with `oc_namespace` as its namespace, so there is no `oc login` or `oc project` round trip. Every `oc` or `helm` process opens its own connection, and bursts of them from one runner have hit intermittent API connect timeouts, so prefer one `commands` block over several oc-runner steps, and `helm --wait` or `oc wait` over polling loops.
- **Connect-Timeout Retry for `commands`:** If the `commands` block fails and its output shows an OpenShift API connect timeout (`dial tcp <address>: i/o timeout`, or `Unable to connect to the server: ...timeout`), the action logs a `retrying commands` warning, waits 10 seconds and runs the **whole block** once more. Any other failure fails at once with its own exit code, and a second connect timeout fails the step. Outputs written by the failed attempt are dropped, and the retry gets the full `timeout` again. Because the whole block can run twice, keep it safe to re-run: `helm upgrade --install` and `oc apply` are, but one-off steps such as `oc create` of a named object, or a cronjob run, may need `--dry-run`/`--ignore-not-found` style guards or their own step. The `cronjob` step is not retried.
- **CLI Download & Cache:** When `oc_version` is unset (the default), pre-flight reads the cluster's `/version`, keys the `oc` cache on the cluster host and Kubernetes `gitVersion` (so cluster upgrades automatically roll the cache), and on a cache miss downloads `oc.tar` from the cluster's console (`downloads-openshift-console.apps.<cluster>.devops.gov.bc.ca/amd64/linux/oc.tar`) before falling back to `mirror.openshift.com`. When `oc_version` is set explicitly, or when the console download fails or `oc_server` is not a `*.devops.gov.bc.ca` cluster, it downloads from `mirror.openshift.com` (`stable-<version>`, `fast-<version>`, `latest-<version>`, or `stable`, `fast`, `latest` for `oc_version: latest`), warning on each miss, so a channel the mirror drops or serves a bad archive from does not fail the job. Each download attempt is capped with a 15-second timeout and 3 tries. If every channel fails, it downloads one pinned release (`4.18.62`), checks it against its published sha256 and logs an `oc fallback` warning. The pinned binary is not saved to the oc cache, because it may not match `oc_version`, so the next run tries the channels again.

# Troubleshooting

The `commands` block runs in strict shell mode. A command failure (including optional `grep` misses in pipelines) can stop the step immediately.

- For optional matches, use guards like `grep ... || true`
- Prefer explicit conditional checks when an empty result is valid
- `commands exceeded timeout <timeout>` means the `timeout` input stopped the `commands` block. A command inside the block that exits 124 on its own, such as one wrapped in its own `timeout`, is reported as `commands block failed with exit code 124` instead
- Set `debug: true` to enable `set -x` tracing for the `commands` block and internal output processing; enable it temporarily and only when you are confident sensitive values will not be printed

## Safe Debugging

When `debug: true` is enabled, shell tracing may show expanded command arguments, environment usage, and command output in logs. GitHub masks known secrets, but derived or partial secret values can still leak. Use this mode only for short-lived troubleshooting and avoid commands that print or interpolate sensitive values.

# Feedback

Please contribute your ideas!  [Issues] and [pull requests] are appreciated.

<!-- # Acknowledgements

This Action is provided courtesty of the Forestry Digital Services, part of the Government of British Columbia. -->

## Outputs

| Output | Description |
| --- | --- |
| `commands` | Data written to `$GITHUB_OUTPUT` by the `commands` step (may be empty) |
| `job_name` | Name of the Job created from the `cronjob` input |
| `triggered` | Whether path triggers fired (`true`/`false`) |
| `blocked` | `true` when the runner IP is blocked from the OpenShift API |
| `unreachable` | `true` when neither the API nor the cluster router answered |

