# OpenShift Helm Deployer (Experimental)

> [!WARNING]
> **Experimental:** not covered by the v1.0.0 stability promise. Intended for support, but may change or be removed without a major version bump.

Package and deploy a Helm chart to OpenShift via [`oc-runner`](../oc-runner/README.md). Replaces the legacy `bcgov/quickstart-openshift-helpers/.github/workflows/.deployer.yml` reusable workflow and vendored local copies.

Database deployment (`crunchy`), image promotion (`image-tracker`), and image tag re-tagging stay outside this action so caller workflows compose them explicitly.

## Usage

### Pull request (`pr-open.yml`)

```yaml
- id: deploy
  uses: bcgov/actions-openshift/deployer-helm@vX.Y.Z
  with:
    oc_namespace: ${{ vars.OC_NAMESPACE }}
    oc_server: ${{ vars.OC_SERVER }}
    oc_token: ${{ secrets.OC_TOKEN }}
    directory: charts/app
    triggers: |
      backend/
      frontend/
      migrations/
      charts/
    params: --set global.secrets.persist=false
```

### Merge / environment deploy (`merge.yml`)

```yaml
- uses: bcgov/actions-openshift/deployer-helm@vX.Y.Z
  with:
    oc_namespace: ${{ vars.OC_NAMESPACE }}
    oc_server: ${{ vars.OC_SERVER }}
    oc_token: ${{ secrets.OC_TOKEN }}
    environment: prod
    tag: ${{ needs.vars.outputs.tag }}
    params: |
      --set backend.deploymentStrategy=RollingUpdate
      --set frontend.deploymentStrategy=RollingUpdate
      --set global.autoscaling=true
```

## Inputs

| Input | Default | Description |
| --- | --- | --- |
| `oc_namespace` | required | OpenShift namespace (`abc123-dev`, `abc123-test`, `abc123-prod`). |
| `oc_server` | required | OpenShift server URL with `:6443`. |
| `oc_token` | required | OpenShift token secret. |
| `directory` | `charts/app` | Helm chart directory. |
| `values` | `values.yaml` | Values file relative to `directory`. |
| `environment` | `""` | Environment name; omit for PR deployments. |
| `tag` | `""` | Image tag to deploy. Defaults to PR number on `pull_request`; required otherwise. |
| `release` | `""` | Helm release name; defaults to `<repo>-<environment\|tag>`. |
| `params` | `""` | Extra args passed to `helm upgrade` (parsed quote-safely with Python `shlex.split`, no `eval` or globbing). |
| `atomic` | `"true"` | Pass `--atomic` to `helm upgrade`. |
| `timeout` | `"10m"` | Deployment timeout (`30s`, `10m`, `1h`). |
| `triggers` | `""` | Path triggers, one path per line. Omit to always deploy. |
| `rollback_pending` | `true` on PRs | Roll back or uninstall a `pending-*` release before upgrading. |
| `cleanup_succeeded_pods` | `"true"` | Run `oc delete po --field-selector=status.phase==Succeeded \|\| true` after deploy. |
| `set_chart_name` | `"true"` | Rewrite `Chart.yaml` `name:` to the repository name before packaging. |
| `debug` | `"false"` | Enable debug logging (also enabled when re-run with debug logging). |
| `base` | default branch | Base ref to diff `triggers` against. |
| `oc_version` | `""` | Override `oc` version (leave unset to match the cluster). |
| `repository` | `""` | Optional different repo to clone. |
| `ref` | `""` | Branch, tag, or SHA to check out. |
| `token` | `github.token` | Token used for checkout. |

## Outputs

| Output | Description |
| --- | --- |
| `triggered` | `true` or `false` — whether deployment ran. |
| `release` | Helm release name used. |
| `tag` | Image tag deployed. |

## Migrating from `.deployer.yml`

- Replace `uses: .../.deployer.yml` with a step calling `bcgov/actions-openshift/deployer-helm@vX.Y.Z` (pin a release SHA, not `@main`).
- Convert bash-array `triggers: ('backend/' 'frontend/')` to multiline format (one path per line).
- Rename `timeout-minutes: 10` to `timeout: "10m"`.
- On `push` / `merge` workflows, pass `tag:` explicitly (for example from `bcgov/actions/image-tracker`).
- Move any `crunchy` or image promotion steps into separate steps/jobs in your workflow.
