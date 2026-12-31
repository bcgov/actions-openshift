# actions-openshift
Consolidated repo for bcgov-specific openshift actions. Please feel free to contribute!

## Support levels

**Supported** actions are wired into [QuickStart for OpenShift](https://github.com/bcgov/quickstart-openshift) and covered by the v1.0.0 stability promise: breaking changes require a major version bump. sysdig-monitor is supported.

**Experimental** actions — crunchy, deployer-helm, image-import, pg-upgrade, pr-env-cleanup — are outside that promise. Intended for support, but may change or be removed without a major version bump. Experimental actions emit a warning annotation at runtime.

## Unknown inputs

Every action fails at its first step when a caller passes an input it does not declare (GitHub on its own only warns), naming the key and listing the declared inputs. The check is the [bcgov/actions input-enforcer](https://github.com/bcgov/actions/tree/main/input-enforcer) action, pinned by SHA like `diff-triggers`.


## Workflows and Actions

### 1. [PR Cleanup](./cleanup-pr) (Composite Action)
Cleans up Helm releases, labeled resources, and PVCs in a target OpenShift namespace on pull request close or merge.
* See [cleanup-pr/README.md](./cleanup-pr/README.md) for detailed inputs and usage.

### 2. [PR Environment Cleanup](./pr-env-cleanup) (Composite Action)
Scheduled sweep that cleans up closed or inactive PR OpenShift deployments (by `app` label) and/or `app-<pr>` users/databases in a shared Crunchy `PostgresCluster`.
* See [pr-env-cleanup/README.md](./pr-env-cleanup/README.md) for detailed inputs and usage.

### 3. [cert-keeper](./cert-keeper) (Composite Action)
Keeps a host's SSL/TLS certificate valid on an OpenShift Route: gets a free Let's Encrypt certificate when the host has none or is running low (or installs a pre-supplied certificate from `tls_certificate` / `tls_private_key` / `tls_ca_certificate`), installs it on the Route, and cleans up.
* See [cert-keeper/README.md](./cert-keeper/README.md) for the daily workflow, pre-supplied certificate inputs, how it decides, and rate limits.


### 4. [Image Import](./image-import) (Composite Action)
Imports one GHCR image into a namespace ImageStream (`referencePolicy: Local`, `importMode: PreserveOriginal`) and checks the imported digest against GHCR.
* See [image-import/README.md](./image-import/README.md) for the reference format and pull spec.

```yaml
- uses: bcgov/actions-openshift/image-import@vX.Y.Z
  with:
    image: ${{ steps.build.outputs.registry_host }}${{ steps.build.outputs.image_path }}
    oc_namespace: ${{ secrets.OC_NAMESPACE }}
    oc_server: ${{ vars.OC_SERVER }}
    oc_token: ${{ secrets.OC_TOKEN }}
```

### 5. [oc-runner](./oc-runner) (Composite Action)
Login and run `oc` commands (and optional cronjobs) on OpenShift.
* See [oc-runner/README.md](./oc-runner/README.md) for inputs and usage.

```yaml
- uses: bcgov/actions-openshift/oc-runner@vX.Y.Z
  with:
    oc_namespace: ${{ vars.oc_namespace }}
    oc_server: ${{ vars.oc_server }}
    oc_token: ${{ secrets.OC_TOKEN }}
    commands: oc whoami
```


### 6. [deployer](./deployer) (Composite Action)
Deploy to OpenShift using templates. Verification or penetration tests.
* See [deployer/README.md](./deployer/README.md).

```yaml
- uses: bcgov/actions-openshift/deployer@vX.Y.Z
```

### 6b. [deployer-helm](./deployer-helm) (Composite Action, Experimental)
Package and deploy a Helm chart to OpenShift via `oc-runner`. Replaces the legacy `bcgov/quickstart-openshift-helpers/.github/workflows/.deployer.yml` workflow.
* See [deployer-helm/README.md](./deployer-helm/README.md) for inputs and migration notes.

```yaml
- uses: bcgov/actions-openshift/deployer-helm@vX.Y.Z
```

### 7. [sysdig-monitor](./sysdig-monitor/) (Composite Action)
Create/update Sysdig email alerts for an OpenShift app on PROD deploy.
* See [sysdig-monitor/README.md](./sysdig-monitor/README.md) for inputs and usage.

```yaml
- uses: bcgov/actions-openshift/sysdig-monitor@vX.Y.Z
  with:
    sysdig_api_token: ${{ secrets.SYSDIG_API_TOKEN }}
    oc_namespace: ${{ secrets.OC_NAMESPACE }}
    app: my-app
```

### 8. SchemaSpy (`.github/workflows/.schema-spy.yml`)
A reusable workflow that spins up a Postgres/PostGIS service, runs migrations using Flyway, generates interactive database documentation with SchemaSpy, and automatically publishes the results to GitHub Pages.

#### Example Usage:
```yaml
jobs:
  document-db:
    uses: bcgov/actions-openshift/.github/workflows/.schema-spy.yml@vX.Y.Z
    permissions:
      contents: write
    with:
      db_name: app_database
      deploy_dir: docs/schema
```

### 9. Runner reachability records (`.github/workflows/probe-runner-*.yml`)
Internal records of whether GitHub-hosted runner IPs can reach the OpenShift APIs (background: #49). Nothing alerts on blocked runners; the runs stay green.
* `probe-runner-reachability.yml` runs every 6 hours, probes the gold and silver APIs (:6443) and the silver router (:443) from 20 runners, writes a table to the run summary and uploads a `probe-results` JSON artifact (kept 14 days). A blocked runner is a warning; the run fails only when samples are missing, and then skips the upload so an earlier, complete record is kept.
* `probe-runner-report.yml` runs weekly and summarizes the past 14 days of `probe-results`: this week vs last week, block rate per /24 runner IP range (always, sometimes or never blocked), and the gold vs silver split.

## Operational Scripts

Standalone CLI utilities that a person runs with their own login (certificate management, deployment renames, Postgres transfers and comparisons, rights reports) now live in [bcgov/devops-scripts](https://github.com/bcgov/devops-scripts):

* Certificate management: [`cert/`](https://github.com/bcgov/devops-scripts/tree/main/cert)
* OpenShift & database operations, including the Postgres migration walkthrough: [`oc/`](https://github.com/bcgov/devops-scripts/tree/main/oc)



