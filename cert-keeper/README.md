# Cert Keeper

Keeps one hostname's SSL/TLS certificate valid on an OpenShift Route. When the host has no certificate of its own, or is running low, it gets a free [Let's Encrypt](https://letsencrypt.org/) certificate, installs it on your Route, and cleans up. No Service Desk ticket and no paid certificate per renewal, once the host's DNS already points at the cluster router.

Each repo opts in and runs it for its own hosts. If you must install a pre-supplied certificate (for example, a SwissSign or Entrust certificate stored in GitHub Secrets, replacing the removed `route-tls` action), pass `tls_certificate`, `tls_private_key`, and `tls_ca_certificate` to skip Let's Encrypt issuance and run the install step directly (see [Pre-supplied certificates](#pre-supplied-certificates-github-secrets)). Out of scope: wildcards and DNS-01 for Let's Encrypt (see `bcgov/cert-manager-proxy`), several hosts on one Let's Encrypt certificate, and platforms other than OpenShift Routes.

## In plain words

Every hostname served over HTTPS needs a certificate, and certificates expire. Getting one by hand means a Service Desk ticket and a paid certificate, and the maximum lifetime keeps shrinking: 90 days now, 64 from February 2027 and 45 from February 2028 (Let's Encrypt's schedule), and 47 days by industry rule from March 2029. By then that is roughly a dozen renewals a year for every host.

`cert-keeper` does the renewing. Once a day, a scheduled workflow in your repo looks at the certificate your site is actually serving. If it is fine, nothing happens. If the host has no certificate of its own, or the certificate has a third of its life or less left, `cert-keeper` gets a free certificate from Let's Encrypt, installs it on your OpenShift Route, and cleans up after itself.

To issue a certificate, Let's Encrypt wants proof that you control the hostname. `cert-keeper` gives it by starting a small temporary Pod in your namespace that answers Let's Encrypt's check over plain HTTP, then deleting it. That is why it needs no cluster admin and no access to DNS: only an OpenShift token for your own namespace.

```mermaid
flowchart TD
    A["Daily run"] --> B{"Does the site serve a valid certificate for the host, with more than a third of its life left?"}
    B -- "yes" --> C["Do nothing"]
    B -- "no" --> D["Check port 80 and the Route"]
    D --> E["A temporary Pod answers Let's Encrypt's ownership check"]
    E --> F["Let's Encrypt issues the certificate"]
    F --> G["Install it on the OpenShift Route"]
    G --> H["Delete the temporary objects"]
    I["nr-cert-monitor watches the certificate itself and alerts people if renewal stalls"] -.-> B
```

## How it decides

Every run first reads the certificate the host serves today and does nothing unless one of these is true:

| Situation | What it means |
|---|---|
| The served certificate does not cover the host | A new host: with no Route of its own it is served the router's default wildcard certificate |
| The certificate has expired | Renewal was missed |
| A third of its own lifetime or less is left | Time to renew |
| `force: true` | Reissue now, for example after a private key leak |

The "third" comes from each certificate's own lifetime, so one rule fits every length: renewal starts at about 66 days left on a 198 day certificate, 30 on 90, 21 on 64, and 15 to 16 on 45 to 47. Let's Encrypt moves its default to 64 days on 2027-02-10 and 45 days on 2028-02-16 ([schedule](https://letsencrypt.org/2025/12/02/from-90-to-45)), and industry rules cap lifetimes at 47 days from 2029-03-15 ([lifetimes](https://letsencrypt.org/docs/cert-lifetimes/)). At 47 days that is about one renewal a month.

When a certificate is due:

1. Checks that plain HTTP on port 80 answers for the host (any answer, even a redirect or a 503). Without it, validation cannot work, so it fails early with the reason.
2. Logs in through [`oc-runner`](../oc-runner) and checks the Route (see [What it touches](#what-it-touches)) before spending a certificate.
3. Creates a throwaway Pod (`lego` plus an idle helper), Service, NetworkPolicy and Route named `cert-keeper-<hash>`, labelled `app.kubernetes.io/managed-by=cert-keeper`.
   - The Route is **plain HTTP** with `path: /.well-known/acme-challenge` on the same host. The router prefers the longer path, so the vanity Route (edge plus `Redirect`) keeps serving everything else.
   - The NetworkPolicy lets the OpenShift router reach the Pod in default-deny namespaces.
   - lego waits 20 s after starting so the router can load the Route before validation.
   - If the host is owned by a Route in another namespace the challenge Route is not admitted and the action fails fast.
4. Waits for lego (`timeout`, default 300 s), copies the PEMs out with `oc exec` (retried for up to 15 minutes through API drops, with the Pod kept alive that long), and checks the leaf matches the host.
5. Deletes the Pod, Service, NetworkPolicy and Route on success **and** failure. If a runner dies mid-run, sweep with `oc delete route,service,pod,networkpolicy -l app.kubernetes.io/managed-by=cert-keeper`.
6. Installs the certificate: it checks the certificate, key and chain, saves the old certificate as a backup Secret and patches `spec.tls` on an existing Route (or creates a missing Route with `oc apply`), and reads the certificate back to confirm.

The ACME account key is ephemeral (one per run). Both containers use `goacme/lego`, pinned by digest.

## What it touches

- **One namespace:** `oc_namespace`, and only what the token allows. Nothing outside it.
- **Temporary objects:** the `cert-keeper-<hash>` Pod, Service, NetworkPolicy and challenge Route, deleted at the end.
- **One Route:** `route_name`. When the Route already exists, the install step uses a merge patch (`oc patch --type=merge --patch-file`) to update only `spec.tls` (edge TLS with an HTTP redirect) plus any `metadata.annotations` you pass, so existing `spec.path`, `spec.port`, `spec.to`, `alternateBackends`, and other annotations stay intact even when `path` and `target_port` are omitted. When the Route does not exist yet, it is created with `oc apply` using `hostname`, `target_service`, and optional `path`, `target_port`, and `annotations`. Before spending a certificate, `cert-keeper` refuses if an existing Route serves a different host or terminates TLS as `passthrough` or `reencrypt`; differing `target_service`, `path`, or `target_port` inputs only warn because the patch leaves routing unchanged.
- **Other Routes:** never changed. Multiple path-based Routes may share a host as long as each has a distinct `spec.path`; another Route name claiming the same host and path stops the install.
- **Any public hostname works,** not only `*.nrs.gov.bc.ca`: one lowercase FQDN whose DNS points at this cluster's router, with port 80 reachable. A host whose DNS points elsewhere fails validation and leaves nothing behind. In Let's Encrypt mode, call the action once per host; for multiple path-based Routes sharing one host, use pre-supplied certificate mode (see [Path-based Routes](#path-based-routes-multiple-routes-on-one-host)). Wildcards are not supported.

## Add a host, step by step

1. **DNS and port 80.** The host's A or CNAME record must already point at the cluster router (a one-time Service Desk step for a new name), and plain HTTP on port 80 must reach it (`curl -sI http://myapp.nrs.gov.bc.ca/` returns any HTTP status, including `302` or `503`).
2. **Existing Route and service (when migrating an existing vanity URL).** Inspect and back up the live Route in OpenShift (`oc get route -n abc123-prod` and `oc get route <route-name> -n abc123-prod -o yaml > route-backup.yaml`), confirm it uses standard edge TLS (when updating an existing Route, `cert-keeper` patches only `spec.tls` and any `annotations` you pass, so existing `spec.path`, `spec.port`, `spec.to`, `alternateBackends`, and unspecified annotations are preserved automatically; `path`, `target_port`, and `annotations` are still used when creating a new Route), and set `route_name` and `target_service` to match it (legacy templates often use `<repo>-prod-frontend-vanity` instead of `<repo>-vanity-url`). Leave the existing Route in place—do not delete it first; `cert-keeper` backs up the old TLS material to a Secret and updates the Route in place. **Remove any vanity Route step from your deploy workflow/template** so PROD releases do not overwrite `cert-keeper`'s certificate on every rollout. Note that single-host Let's Encrypt certificates drop secondary SANs such as `www.<host>` unless managed on a separate Route.
3. **GitHub Environment and variables.** Create or reuse a `prod` GitHub Environment with branch protection allowing `main` and no required reviewers—or, if `prod` already gates deployments with required reviewers, use a separate `main`-restricted environment (for example `cert-keeper`) holding only its variables and secret so scheduled runs are not blocked without weakening `prod` approvals (`OC_SERVER` is the same for every Silver namespace):

   ```bash
   gh variable set VANITY_HOST  --env prod --body "myapp.nrs.gov.bc.ca"
   gh variable set OC_NAMESPACE --env prod --body "abc123-prod"
   gh variable set OC_SERVER    --env prod --body "https://api.silver.devops.gov.bc.ca:6443"
   gh secret set OC_TOKEN --env prod   # paste the token when prompted
   ```

4. **Token permissions.** Verify the workflow `OC_TOKEN` itself (not a personal cluster login) can `create`, `get`, and `delete` pods, services, networkpolicies, and routes (`list`, `get`, `create`, `patch` on routes), `create` on `pods/exec`, `get` on `pods/log`, and `get`, `create`, and `patch` on secrets (the install step checks/creates/labels the backup Secret, patches existing Routes, or lists/creates new Routes). Check with `oc auth can-i --token="<OC_TOKEN>" -n abc123-prod ...`. Events are listed for diagnostics only.
5. **Failure alerts (`CODEOWNERS`).** Ensure `.github/CODEOWNERS` or `.github/codeowners` contains at least one uncommented `@user` handle so `workflow-notifier` (`v0.14.0+`) can open an alert issue on failure without a checkout step.
6. **Add the workflow** from [Usage](#usage) as `.github/workflows/cert-keeper.yml`, with your own Route and Service names, in a pull request.
7. **First run.** Run it from the Actions tab. If the current certificate has a third or less of its lifetime left (or none), it renews immediately; otherwise it exits `due=false`. By default it asks for a real, browser-trusted certificate. To rehearse first, add `ca: letsencrypt-staging`, but be careful: staging installs an **untrusted** certificate on the Route, so browsers show a warning. The daily check only looks at dates and the host name, so it will not replace that certificate until a third of its life is left. After a rehearsal, run once with `force: true` and the default `ca` to put a trusted certificate back. Use staging only on a host nobody is using yet.
8. **Check it worked.** `ssl_verify=0` means the certificate is trusted:

   ```bash
   curl -sS -o /dev/null -w 'http=%{http_code} ssl_verify=%{ssl_verify_result}\n' https://myapp.nrs.gov.bc.ca/
   ```

9. **Optional second pair of eyes.** Add the host to [`nr-cert-monitor`](https://github.com/bcgov/nr-cert-monitor) with a pull request to its `rules.yml`.

## Usage

Both modes below are supported first-class patterns; never put either in `merge.yml` or deploy pipelines:

- **Let's Encrypt self-renewal (recommended):** automatic daily renewal via `schedule` (no manual renewals or secrets to rotate).
- **Pre-supplied certificates (e.g., SwissSign):** `workflow_dispatch` with a `dry_run` input (`"true"` / `"false"`), for teams required to use an organization-issued certificate (see [Pre-supplied certificates](#pre-supplied-certificates-github-secrets)).

For Let's Encrypt, run it from its own scheduled workflow, daily. The check is cheap and does nothing when the certificate is fine, and a daily schedule tolerates GitHub dropping a run. A complete `.github/workflows/cert-keeper.yml`:

```yaml
name: Cert Keeper

on:
  schedule:
    - cron: "17 15 * * *" # daily, 08:17 PT
  workflow_dispatch:
    inputs:
      force:
        description: Get a new certificate even if the current one is not due
        type: boolean
        default: false

concurrency:
  group: cert-keeper
  cancel-in-progress: false

permissions: {}

jobs:
  cert-keeper:
    name: Keep certificate valid
    environment: prod
    runs-on: ubuntu-26.04
    permissions:
      contents: read
      issues: write
    timeout-minutes: 15
    steps:
      - uses: bcgov/actions-openshift/cert-keeper@<sha> # vX.Y.Z
        with:
          hostname: ${{ vars.VANITY_HOST }}
          route_name: ${{ github.event.repository.name }}-vanity-url
          target_service: ${{ github.event.repository.name }}-prod-frontend
          force: ${{ inputs.force }}
          oc_namespace: ${{ vars.OC_NAMESPACE }}
          oc_server: ${{ vars.OC_SERVER }}
          oc_token: ${{ secrets.OC_TOKEN }}

      - name: Notify CODEOWNERS
        if: failure()
        uses: bcgov/actions/workflow-notifier@vX.Y.Z # Replace with latest release tag
        with:
          title: "Certificate renewal failed"
          notify_author: "false"
          notify_codeowners: "always"
```

Pin to a release SHA, never `@main`. Also add the host to [`nr-cert-monitor`](https://github.com/bcgov/nr-cert-monitor) if you want a second set of eyes: it checks the certificate itself, so it still alerts if this workflow stops running.

### Before the first run on a new host

- The host's A or CNAME record already points at the cluster router (a one-time Service Desk step).
- Plain HTTP on port 80 reaches the router.
- No Route in another namespace already claims the host.
- To rehearse, `ca: letsencrypt-staging` proves it end to end, but it installs an untrusted certificate on the Route that the daily check will not replace on its own (run once with `force: true` afterwards), so use it only on a host nobody is using yet.

## Pre-supplied certificates (GitHub Secrets)

Both modes are supported. Let's Encrypt self-renewal (above) is recommended when your team can use it; when you are required to use an organization-issued certificate (such as SwissSign) or are migrating from the removed `route-tls` action, pass `tls_certificate`, `tls_private_key`, and `tls_ca_certificate`. When all three are provided, `cert-keeper` skips the Let's Encrypt check and `lego` Pod, validates the PEMs with `openssl`, backs up the existing Route's certificate to a `<route_name>-backup-<hash>` Secret, and patches `spec.tls` on the existing Route (or creates a new Route with `oc apply`).

### Package mapping (`prod` GitHub Environment secrets)

| Secret | SwissSign (Operation Zurich) | Entrust (legacy) | Notes |
|---|---|---|---|
| `TLS_CERTIFICATE` | `<host>.pem` | `<host>.pem` | Leaf certificate only (CN/SAN covers `hostname`) |
| `TLS_PRIVATE_KEY` | `<host>.key` | `<host>.key` | Unencrypted private key (`BEGIN PRIVATE KEY`) |
| `TLS_CA_CERTIFICATE` | `CHAIN_SwissSign RSA TLS OV ICA 2026 - 1.pem` | `Entrust OV TLS Issuing RSA CA 2.pem` | Issuing intermediate CA only (issuer of the leaf first). Exclude root CAs (e.g. `ROOT_SwissSign RSA TLS Root CA 2022 - 1.pem`) and `.csr` |

```bash
CERT_HOST='myapp.gov.bc.ca'
gh secret set TLS_CERTIFICATE    --env prod < "${CERT_HOST}/${CERT_HOST}.pem"
gh secret set TLS_PRIVATE_KEY    --env prod < "${CERT_HOST}/${CERT_HOST}.key"
# SwissSign (Operation Zurich); for legacy Entrust use "${CERT_HOST}/Entrust OV TLS Issuing RSA CA 2.pem"
gh secret set TLS_CA_CERTIFICATE --env prod < "${CERT_HOST}/CHAIN_SwissSign RSA TLS OV ICA 2026 - 1.pem"
```

### Standalone `workflow_dispatch` example (pre-supplied certificates)

```yaml
name: Cert Keeper (pre-supplied)

on:
  workflow_dispatch:
    inputs:
      dry_run:
        description: "Dry run: true = validate PEMs and check Route only, false = apply"
        required: true
        type: choice
        default: "true"
        options:
          - "true"
          - "false"

concurrency:
  group: cert-keeper
  cancel-in-progress: false

permissions: {}

jobs:
  cert-keeper:
    name: Cert Keeper (dry_run=${{ inputs.dry_run }})
    environment: prod
    runs-on: ubuntu-24.04
    permissions:
      contents: read
      issues: write
    timeout-minutes: 30
    steps:
      - name: Install certificate on vanity Route
        uses: bcgov/actions-openshift/cert-keeper@<sha> # vX.Y.Z
        with:
          hostname: ${{ vars.VANITY_HOST }}
          # Keep the existing Route name when migrating: unless told otherwise, vanity
          # Routes end in -vanity (legacy route-tls or manual setups often own
          # <repository>-prod-frontend-vanity in the cluster even when the repo's
          # openshift.deploy.yml defines <repository>-prod-frontend; dry_run: "true"
          # reports the claiming Route name if they differ). Use -vanity-url only for a new standalone Route.
          route_name: ${{ github.event.repository.name }}-vanity-url
          target_service: ${{ github.event.repository.name }}-prod-frontend
          tls_certificate: ${{ secrets.TLS_CERTIFICATE }}
          tls_private_key: ${{ secrets.TLS_PRIVATE_KEY }}
          tls_ca_certificate: ${{ secrets.TLS_CA_CERTIFICATE }}
          dry_run: ${{ inputs.dry_run }}
          oc_namespace: ${{ vars.OC_NAMESPACE }}
          oc_server: ${{ vars.OC_SERVER }}
          oc_token: ${{ secrets.OC_TOKEN }}

      - name: Notify on failure
        if: failure()
        uses: bcgov/actions/workflow-notifier@<sha> # vX.Y.Z
        with:
          title: "Cert Keeper failed"
          notify_author: "true"
          notify_codeowners: "fallback"
```

To move from pre-supplied secrets to automatic Let's Encrypt renewals later, remove `tls_certificate`, `tls_private_key`, `tls_ca_certificate`, and `dry_run`, add the daily `schedule` trigger from [Usage](#usage), and delete the three `TLS_*` secrets from the `prod` environment.

### Path-based Routes (multiple Routes on one host)

If an application shares one hostname across multiple Routes (for example `/`, `/api`, and `/admin`), invoke `cert-keeper` once per Route with its own `route_name` and `target_service` (plus `path` and `target_port` when creating a new Route; existing Routes keep their live `spec.path` and `spec.port` automatically via TLS-only patch). `cert-keeper` allows creating multiple Routes on the same host when their `spec.path` values differ, and still stops if another Route already claims the same host and path.

This per-Route pattern applies to **pre-supplied certificate mode** (below). In Let's Encrypt mode, the first invocation installs a fresh certificate on the shared host, so subsequent invocations see a healthy certificate during `check.sh`/`decide.sh` and skip (`due=false`) without updating their Routes (and passing `force: true` spends one rate-limit slot per Route).

```yaml
- uses: bcgov/actions-openshift/cert-keeper@<sha> # vX.Y.Z
  with:
    hostname: ${{ vars.VANITY_HOST }}
    route_name: myapp-api-vanity
    target_service: myapp-api
    path: /api
    target_port: 8080
    tls_certificate: ${{ secrets.TLS_CERTIFICATE }}
    tls_private_key: ${{ secrets.TLS_PRIVATE_KEY }}
    tls_ca_certificate: ${{ secrets.TLS_CA_CERTIFICATE }}
    oc_namespace: ${{ vars.OC_NAMESPACE }}
    oc_server: ${{ vars.OC_SERVER }}
    oc_token: ${{ secrets.OC_TOKEN }}
```

## Inputs

| Input | Required | Default | Notes |
|---|---|---|---|
| `hostname` | yes | | One lowercase FQDN, no scheme, port or wildcard |
| `email` | no | none | Optional contact for the ACME account. Let's Encrypt no longer sends expiry emails and each run uses a new account, so leave it out unless you want one |
| `route_name` | yes | | Route to create or update |
| `target_service` | yes | | Service the Route sends traffic to |
| `path` | no | none | Optional Route `spec.path` when creating a new path-based Route (e.g. `/api`). Existing Routes keep their live `spec.path` via TLS-only patch |
| `target_port` | no | none | Optional Route `spec.port.targetPort` when creating a new Route (port number `1`-`65535` or IANA port name: `1`-`15` lowercase alphanumeric/hyphen chars, at least one letter, no `--`, e.g. `http` or `8080-tcp`). Existing Routes keep their live `spec.port` via TLS-only patch |
| `annotations` | no | none | Optional Route `metadata.annotations`, one `key=value` per line (e.g. `haproxy.router.openshift.io/timeout=300s`). Merged onto existing Routes; other annotations are preserved |
| `ca` | no | `letsencrypt` | `letsencrypt` or `letsencrypt-staging`. An omitted value selects production |
| `force` | no | `false` | Reissue now even if not due |
| `tls_certificate` | no | none | Pre-supplied leaf certificate PEM. Pass all three `tls_*` inputs to skip Let's Encrypt and install the provided certificate |
| `tls_private_key` | no | none | Pre-supplied unencrypted private key PEM |
| `tls_ca_certificate` | no | none | Pre-supplied issuing CA chain PEM (issuer of the leaf first) |
| `dry_run` | no | `false` | Pre-supplied mode only: validate PEMs, log in, and check the Route without creating the backup Secret or applying |
| `timeout` | no | `300` | Seconds to wait for issuance, at least 30 |
| `oc_namespace`, `oc_server`, `oc_token` | yes | | The token needs create, get and delete on pods, services, networkpolicies, and routes (`list`, `get`, `create`, `patch` on routes), `pods/exec`, pod logs, and create on secrets (see [Add a host](#add-a-host-step-by-step)) |
| `oc_version` | no | `""` | Override the oc version, >= 4.0. Leave unset: oc-runner selects the version that matches the cluster (edge cases only) |

## Outputs

| Output | Meaning |
|---|---|
| `due` | `true` when a certificate was needed (or pre-supplied), `false` when the current one was left alone |
| `reason` | Why |
| `not_after` | Expiry of the installed certificate; empty when nothing was installed |

## Limits

### Let's Encrypt's limits

These come from Let's Encrypt's [rate limits page](https://letsencrypt.org/docs/rate-limits/).

| Limit | Allowance | Who shares it | In practice |
|---|---|---|---|
| Certificates for one exact hostname | 5 per 7 days, one more every 34 hours | Everyone, for that hostname | Renewals count. A normal host uses about one a month. Repeated `force` runs or testing can use it up. No override. |
| New certificates per registered domain | 50 per 7 days, one more every 202 minutes | Everyone under `gov.bc.ca`, across all accounts | `bc.ca` is on the Public Suffix List, so the whole province shares this one. Renewals do not count, only first-time names. An override form exists and takes weeks. |
| New accounts per IP address | 10 per 3 hours | Everyone on that IP | Each run that issues registers a fresh account from a GitHub runner, and runner IPs are shared. No override. |
| Failed validations | 5 per hour per host, counted per account | Per host and account | `cert-keeper` registers a new account every run, so one run's failures do not carry over to the next and this rarely bites. It matters if you run `lego` by hand with one account while debugging. |

### Limits of `cert-keeper` itself

- **One hostname per run.** No wildcards. Call it once per host.
- **HTTP-01 on OpenShift Routes only.** The host must be public, its DNS must point at the cluster router, and port 80 must be reachable.
- **Shrinking lifetimes.** The one-third rule adapts, but renewals become more frequent as certificates get shorter.
- **OpenShift API reliability.** The connection from GitHub runners to the API has dropped during testing. `cert-keeper` retries for up to 15 minutes while copying the certificate out, and the install step retries network errors up to 12 times. A longer outage fails that run: the current certificate keeps serving, the code owners are alerted, and the next daily run tries again.
- **Scheduling.** GitHub can delay or drop scheduled runs, and disables schedules in public repos after 60 days without activity.
- **Dependencies.** The cluster pulls the `lego` image from Docker Hub, pinned by digest.
- **Policy.** Whether Let's Encrypt is approved for your domain is for your organization to settle; `cert-keeper` does not decide it.

## Rolling it out

- Only first-time names count against the shared 50 a week, so adding many new hosts in one week is what can reach it. Renewals do not.
- Pick your own minute in the `cron` line, so repos do not all run at the same moment.
- Rehearse on a host nobody is using before a real one, and do not use `force` to test, because it spends the per-host allowance.
- Add each host to `nr-cert-monitor` so a stalled renewal is noticed.

## FAQ

**Why not cert-manager or another existing tool?** Cluster-side controllers such as cert-manager or `openshift-routes` need a cluster admin to install, which app teams normally do not have. If your cluster provides one, prefer it. The namespace-level controller `openshift-acme` is archived, and ACME clients run from GitHub usually answer the challenge through DNS, which most teams here cannot change.

**What if it fails?** The run fails, the code owners get an issue from `workflow-notifier`, the current certificate keeps serving, and the next daily run tries again. Renewal starts at about 15 days left on a 47 day certificate, so there are roughly two weeks of daily tries.

**Is Let's Encrypt allowed for my domain?** That is an organizational decision, not something this action can answer. For Natural Resources the question is tracked in [#159](https://github.com/bcgov/actions-openshift/issues/159).

**Can it use another certificate authority?** Today `ca` accepts `letsencrypt` and `letsencrypt-staging`. Another ACME authority would be a change to the action, and some need extra credentials.

**What happens to my current certificate?** It stays until the new one is installed. the install step saves the old one as a backup Secret first.

**How do I stop it?** Disable the workflow. The current certificate stays on the Route until it expires.

## Common fixes

| Message | Fix |
|---|---|
| `Port 80 on <host> did not answer` | Point the host at the OpenShift router and allow plain HTTP on port 80 |
| `Could not read a certificate for <host> over TLS` | The host does not resolve to the router, or port 443 is blocked |
| `Pod ... cannot start` | The log prints the container state and events; fix the cause they name |
| `challenge Route ... was not admitted` | Another namespace owns the host |
| `lego did not finish within ...s` | DNS for the host must reach this cluster's router; the log prints events |

## Local run

```bash
oc login ... && ACME_HOST=app.example.gov.bc.ca CA=letsencrypt-staging ./issue.sh
RENDER_ONLY=true ACME_HOST=... ./issue.sh   # print the manifests only
```
