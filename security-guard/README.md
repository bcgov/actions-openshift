# security-guard

> **Experimental:** This action is outside the v1.0.0 stability promise. It is intended to become a supported offering, but may change or be removed without a major version bump until it graduates.

Fail-closed OpenShift pre-flight security guard. Runs before deploy jobs to verify secrets, `oc whoami` service-account identity, namespace reachability, `oc auth can-i` capabilities, and template deny-lists (`RoleBinding`, `ClusterRoleBinding`, `Role`, `ClusterRole`, `ServiceAccount`, and non-target `Secret` names).

## Example (`bcgov/quickstart-openshift` `reusable-deploy.yml`)

```yaml
  oc-guard:
    name: OpenShift Security Guard
    environment: ${{ inputs.environment }}
    runs-on: ubuntu-26.04
    permissions:
      contents: read
    steps:
      - uses: bcgov/actions-openshift/security-guard@vX.Y.Z # Replace with latest release tag
        with:
          oc_namespace: ${{ vars.OC_NAMESPACE }}
          oc_server: ${{ vars.OC_SERVER }}
          oc_token: ${{ secrets.oc_token }}
          db_password: ${{ secrets.db_password }}
          target: ${{ inputs.target }}
          parameters: -p ZONE=${{ inputs.target }}
          files: |
            common/openshift.init.yml
            common/openshift.database.yml
            backend/openshift.deploy.yml
            frontend/openshift.deploy.yml
```
