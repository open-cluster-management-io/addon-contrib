# jobset-addon

jobset-addon is an OCM addon that deploys [JobSet](https://jobset.sigs.k8s.io/) to managed clusters using the [AddOnTemplate](https://open-cluster-management.io/concepts/addon/#addontemplate) framework. The default `deploy/` path uses the **upstream JobSet Helm chart**; on OpenShift, use `deploy-ocp/` to install JobSet through OLM.

## Why this addon?

JobSet is the Kubernetes API for running distributed batch workloads (ML training, HPC) as a group of Jobs. Training frameworks and schedulers, including Kueue's MultiKueue, expect the JobSet controller and CRD to be present on each worker cluster. Without this addon a platform team has to run `helm install` on every cluster, track the chart version on each one, and repeat the work for every new cluster that joins.

With this addon, JobSet is installed and configured **from the hub**:

- A newly joined cluster gets JobSet automatically when it matches the `Placement`
- The chart version and any Helm values are set on the hub, and every cluster picks up changes on its own
- Different cluster groups can run different JobSet versions, feature gates or registries

## Overview

The default `deploy/` path installs the official chart (`oci://registry.k8s.io/jobset/charts/jobset`) unchanged. It does not need OLM and works on any Kubernetes distribution. **The Helm approach works best for non-OCP clusters.**

On OpenShift, use [`deploy-ocp/`](deploy-ocp/) instead. It installs the Red Hat JobSet operator from the `redhat-operators` catalog through OLM, and the operator manages the JobSet controller, CRDs and webhooks. Do not apply both `deploy/` and `deploy-ocp/` on the same hub because they define the same `jobset-addon` resources.

**Key features:**

- Installs the upstream Helm chart, so the JobSet version, its RBAC and its webhooks match a normal `helm install`
- The `helm uninstall` runs automatically when the addon is removed from a cluster (pre-delete hook)
- Any chart value can be set: base values in a Helm values ConfigMap in the AddOnTemplate, plus per-cluster overrides through one `jobsetHelmValues` variable
- Configuration changes rerun `helm upgrade` automatically; no manual step on the managed clusters
- The addon reports `Available` only after Helm has installed JobSet successfully
- Label-based automatic deployment via `Placement`

## Prerequisites

- An OCM hub with at least one managed cluster
- The managed clusters must be in a `ManagedClusterSet` bound to the `open-cluster-management` namespace, so that the `Placement` can select them. With the `default` cluster set:

  ```bash
  clusteradm clusterset bind default --namespace open-cluster-management
  ```

- Managed clusters must be able to pull the chart from `registry.k8s.io` and the Helm image from `docker.io`, or from your mirrors (see [Air-gapped](#air-gapped--disconnected-environments))
- For OpenShift, see [`deploy-ocp/README.md`](deploy-ocp/README.md) for the OLM prerequisites: a supported OpenShift version, the `job-set` package in `redhat-operators`, and cert-manager on the managed clusters

## Local Development Environment

`build/setup-env.sh` creates a local OCM environment with kind and installs this addon from the local `deploy/` directory. It needs `kind`, `kubectl`, `clusteradm` and a container runtime.

```bash
cd jobset-addon
make setup-env                          # hub + cluster1, then run a sample JobSet
SPOKES="cluster1 cluster2" make setup-env   # more spokes
make setup-env-clean                    # recreate the clusters from scratch
make clean-env                          # delete the clusters
```

The script:

1. Creates the kind clusters `hub` and `cluster1` (override with `HUB` and `SPOKES`). Clusters that already exist are reused.
2. Installs the OCM hub with `clusteradm init`, joins and accepts the spokes, and binds the `default` cluster set to `open-cluster-management`.
3. Applies `deploy/` on the hub and labels every spoke with `addon.open-cluster-management.io/jobset=enabled`.
4. Waits for the `ManagedClusterAddOn`, the Helm installer and the `jobset-controller` Deployment on every spoke.
5. With `--verify` (used by the make targets), runs `build/smoke-test-jobset.yaml` on every spoke and waits for it to complete.

`make test-e2e` runs the end-to-end test (`test/e2e.sh`) on Kubernetes 1.37 kind clusters, with the Workload-Aware Scheduling APIs enabled on the spokes (`test/kind-config-was.yaml`). It:

1. Recreates the clusters and runs the steps above with `--verify`.
2. Checks that a gang-scheduled JobSet (`test/was-gang-jobset.yaml`) is rejected. It then points the first spoke at an `AddOnDeploymentConfig` whose `jobsetHelmValues` turns on `JobSetWorkloadAwareSchedulingAPI`, and checks that Helm reruns on its own and the controller restarts with the gate. Finally it checks that the gang JobSet completes with both pods scheduled through one `PodGroup`.
3. Removes the addon from the first spoke and checks that the Helm release was uninstalled and the JobSet CRD was kept.

`make verify` checks that the values checksum is current, runs shellcheck and builds both kustomizations. CI runs it from `.github/workflows/jobset-addon-e2e.yml` on every pull request that touches `jobset-addon/`. When the test fails, `make dump-env` prints the addon state, ManifestWorks and logs.

You can also run it directly: `build/setup-env.sh [--clean] [--verify]`. Set `KIND_NODE_IMAGE` to pick a Kubernetes version, `SPOKE_KIND_CONFIG` to pass a kind config for the spokes, and `TIMEOUT` (seconds, default 300) to change how long each step waits.

## Quick Start

### 1. Install the addon on the Hub cluster

**Option A: Direct from GitHub (no clone needed)**

```bash
kubectl apply -k https://github.com/open-cluster-management-io/addon-contrib/jobset-addon/deploy
```

**Option B: Clone and apply**

```bash
git clone https://github.com/open-cluster-management-io/addon-contrib.git
cd addon-contrib/jobset-addon
kubectl apply -k deploy/
```

### 2. Enable on a managed cluster

Label the managed cluster:

```bash
kubectl label managedcluster <cluster-name> addon.open-cluster-management.io/jobset=enabled
```

The addon-manager then deploys JobSet to the labeled cluster.

### 3. Verify deployment

```bash
# On the hub
kubectl get managedclusteraddon jobset-addon -n <cluster-name>

# On the managed cluster
kubectl get deployment jobset-helm-installer jobset-controller -n jobset-system
```

The `ManagedClusterAddOn` becomes `Available` once the `jobset-helm-installer` Deployment is Available. That happens only after `helm upgrade --install --wait` has succeeded.

### 4. Confirm JobSet is working (end-to-end)

On the **managed cluster**, run a small JobSet:

```bash
kubectl apply -f - <<EOF
apiVersion: jobset.x-k8s.io/v1alpha2
kind: JobSet
metadata:
  name: hello
  namespace: default
spec:
  replicatedJobs:
    - name: workers
      replicas: 2
      template:
        spec:
          parallelism: 1
          completions: 1
          backoffLimit: 0
          template:
            spec:
              restartPolicy: Never
              containers:
                - name: hello
                  image: busybox:1.36
                  command: ["sh", "-c", "echo hello from \$HOSTNAME"]
EOF

kubectl wait jobset hello -n default --for=condition=Completed --timeout=180s
```

Expected output:

```
jobset.jobset.x-k8s.io/hello condition met
```

This shows that the CRD is installed, the webhook accepts JobSet objects, and the controller creates and tracks the child Jobs. Clean up with `kubectl delete jobset hello -n default`.

## OpenShift (OLM)

On OpenShift, use the OLM-based manifests in `deploy-ocp/` instead of `deploy/`. **The Helm-based `deploy/` path works best for non-OCP clusters.**

`deploy-ocp/` installs the Red Hat JobSet operator with an OLM Subscription, then creates the operator's `JobSetOperator` CR. The operator installs and manages `jobset-controller-manager`, the JobSet CRDs and the webhooks in `openshift-jobset-operator`. The operator requires cert-manager, so install the Red Hat cert-manager Operator or the cert-manager addon first. The OLM package is named `job-set`, not `jobset-operator`.

```bash
# On the hub. Verify the OLM package and cert-manager prerequisites first.
oc apply -k deploy-ocp/
oc label managedcluster <cluster-name> addon.open-cluster-management.io/jobset=enabled
```

See [`deploy-ocp/README.md`](deploy-ocp/README.md) for prerequisites, configuration, verification and cleanup. Do not apply both `deploy/` and `deploy-ocp/` on the same hub.

## Architecture

The JobSet CRD in the upstream chart is about 890KB. That is larger than a single ManifestWork can hold, so the chart cannot be rendered into the AddOnTemplate. Instead the addon ships a small set of manifests that run Helm on the managed cluster:

1. **Namespace** `jobset-system`, with the Pod Security Standard `restricted` enforced
2. **Installer RBAC**: a ServiceAccount, a ClusterRole for the chart's cluster-scoped objects (CRDs, ClusterRoles/Bindings, webhook configurations) and a Role for its namespaced objects in `jobset-system`
3. **Helm values** ConfigMap `jobset-helm-values`: `values.yaml` (base) and `cluster-values.yaml` (from `jobsetHelmValues`), passed to the chart
4. **Installer Deployment** `jobset-helm-installer`: an init container runs `helm upgrade --install jobset <chart> --version <version> --values values.yaml --values cluster-values.yaml --wait`, then a `sleep` container keeps the pod running so the Deployment stays Available
5. **Uninstall Job** `jobset-helm-uninstall`: marked with the `addon.open-cluster-management.io/addon-pre-delete` annotation. The addon-manager only creates it when the addon is being removed. It runs `helm uninstall` before the namespace and RBAC are deleted.

## Files

```
jobset-addon/
├── README.md
├── Makefile                          # setup-env, test-e2e, update, verify, clean-env, dump-env
├── build/
│   ├── setup-env.sh                  # kind hub + spokes, OCM, jobset-addon
│   └── smoke-test-jobset.yaml        # sample JobSet used by --verify
├── test/
│   ├── e2e.sh                        # install, feature-gate reconfigure, uninstall checks
│   ├── kind-config-was.yaml          # spoke config with Workload-Aware Scheduling APIs
│   └── was-gang-jobset.yaml          # gang-scheduled JobSet for the feature-gate test
├── hack/
│   └── update-values-checksum.py     # `make update` / `make verify`
├── deploy/
│   ├── kustomization.yaml            # Enables kubectl apply -k
│   ├── clustermanagementaddon.yaml   # Registers addon with addon-manager
│   ├── addontemplate.yaml            # Namespace, installer RBAC, Helm values, installer, uninstall Job
│   ├── addondeploymentconfig.yaml    # Default configuration values
│   └── placement.yaml                # Auto-deploy to labeled clusters
└── deploy-ocp/
    ├── README.md                     # OpenShift OLM prerequisites, configuration and cleanup
    ├── kustomization.yaml            # Enables oc apply -k deploy-ocp/
    ├── clustermanagementaddon.yaml   # Registers the OLM-based addon with addon-manager
    ├── addontemplate.yaml            # OLM namespace, RBAC, OperatorGroup, Subscription, operator CR
    ├── addondeploymentconfig.yaml    # OLM channel/catalog and operator CR defaults
    └── placement.yaml                # Auto-deploy to labeled clusters
```

## Configuration

> This section describes the Helm-based `deploy/` path. For the OpenShift OLM variables, see [`deploy-ocp/README.md`](deploy-ocp/README.md#configuration).

Any key from the [chart's values.yaml](https://github.com/kubernetes-sigs/jobset/blob/main/charts/jobset/values.yaml) can be set. There are two layers, passed to Helm as two `--values` files, with the second on top:

1. **`values.yaml`**: base values for every cluster that uses the AddOnTemplate. Edit it in the `jobset-helm-values` ConfigMap in `deploy/addontemplate.yaml`, then run `make update`.
2. **`cluster-values.yaml`**: per-cluster overrides, taken from the `jobsetHelmValues` variable of the cluster's `AddOnDeploymentConfig`.

The `AddOnDeploymentConfig` variables:

| Variable             | Default                                       | Used for                                                            |
| -------------------- | --------------------------------------------- | ------------------------------------------------------------------- |
| `jobsetChart`        | `oci://registry.k8s.io/jobset/charts/jobset`  | OCI reference of the JobSet Helm chart                              |
| `jobsetChartVersion` | `0.13.1`                                      | Chart version; the chart's appVersion sets the image tag             |
| `helmImage`          | `docker.io/alpine/helm:3.22.1`                | Image for the installer and uninstall Job (mirror for disconnected) |
| `jobsetHelmValues`   | `{}`                                          | Per-cluster Helm values, as a single-line YAML flow map             |

`jobsetHelmValues` examples:

```yaml
# Two controller replicas and a feature gate
value: "{controller: {replicas: 2, featureGates: {JobSetWorkloadAwareSchedulingAPI: true}}}"
# Pull the controller image from a mirror
value: "{image: {repository: my-registry.example.com/jobset/jobset}}"
```

> **`jobsetHelmValues` format:** OCM pastes variable values as raw text into the rendered manifest, and ADC values are limited to 1024 characters. Write the value on one line as a YAML flow map. Don't use double quotes or backslashes; use single quotes if a string needs quoting, e.g. `{controller: {nodeSelector: {'kubernetes.io/os': linux}}}`. Anything longer or more structured belongs in `values.yaml`.

> **Namespace:** `AddOnDeploymentConfig` sets `agentInstallNamespace: ""` so everything deploys to the `jobset-system` namespace defined in the AddOnTemplate. Without this, OCM defaults to `open-cluster-management-agent-addon`.

### How changes are applied

Managed clusters rerun `helm upgrade` by themselves whenever the configuration changes. You never need to touch the managed cluster.

OCM renders AddOnTemplates with plain `{{variable}}` substitution, which can't compute a hash. So the installer Deployment's pod template carries two annotations:

- `values-checksum`: the sha256 of the values files as written in the template. It is generated by `make update` and checked by `make verify` in CI.
- `values-variables`: the variables the values files use (`jobsetHelmValues`). OCM fills them in per cluster.

A change to `values.yaml`, to `jobsetHelmValues`, or to the chart, version or Helm image changes the pod template. The Deployment then rolls out a new pod, and its init container runs `helm upgrade`. The installer also passes its `pod-template-hash` to the chart as a controller pod annotation. As a result the JobSet controller restarts and loads its new configuration. The chart doesn't do this itself when only its config changes, for example for feature gates.

**After editing `values.yaml`, run `make update`** and commit the result. Without it, CI fails, and clusters that pick up the template keep running with the old values.

### Custom configuration per cluster

A cluster can use its own `AddOnDeploymentConfig`, referenced from its `ManagedClusterAddOn`. The per-cluster config replaces the default one, so it must set every variable. This example turns on [Workload-Aware Scheduling](https://github.com/kubernetes-sigs/jobset/tree/main/keps/969-WAS-integration) for one cluster. That cluster must run Kubernetes 1.37+ with the `GenericWorkload` feature gate and the `scheduling.k8s.io/v1beta1` API enabled:

```yaml
apiVersion: addon.open-cluster-management.io/v1alpha1
kind: AddOnDeploymentConfig
metadata:
  name: jobset-addon-config-was
  namespace: open-cluster-management
spec:
  agentInstallNamespace: ""
  customizedVariables:
    - name: jobsetChart
      value: "oci://registry.k8s.io/jobset/charts/jobset"
    - name: jobsetChartVersion
      value: "0.13.1"
    - name: helmImage
      value: "docker.io/alpine/helm:3.22.1"
    - name: jobsetHelmValues
      value: "{controller: {featureGates: {JobSetWorkloadAwareSchedulingAPI: true}}}"
---
apiVersion: addon.open-cluster-management.io/v1alpha1
kind: ManagedClusterAddOn
metadata:
  name: jobset-addon
  namespace: gpu-cluster
spec:
  configs:
    - group: addon.open-cluster-management.io
      resource: addondeploymentconfigs
      name: jobset-addon-config-was
      namespace: open-cluster-management
```

Shortly after, the cluster reruns Helm and the controller restarts with the gate on. JobSets can then use `spec.scheduling` (see `test/was-gang-jobset.yaml`), and JobSet creates `Workload` and `PodGroup` objects for them while they run (it deletes them when the JobSet finishes).

If cluster groups need different base values, too many to fit in `jobsetHelmValues`, create a second AddOnTemplate with its own `values.yaml`, e.g. `jobset-addon-ha`. Then reference it from those clusters' `ManagedClusterAddOn` configs.

### Air-gapped / Disconnected environments

**Step 1:** Mirror the chart to an internal OCI registry:

```bash
helm pull oci://registry.k8s.io/jobset/charts/jobset --version 0.13.1
helm push jobset-0.13.1.tgz oci://my-registry.example.com/charts
```

**Step 2:** Mirror the container images:

- `registry.k8s.io/jobset/jobset:v0.13.1`
- `docker.io/alpine/helm:3.22.1`

**Step 3:** Point the addon at the mirrors:

```yaml
apiVersion: addon.open-cluster-management.io/v1alpha1
kind: AddOnDeploymentConfig
metadata:
  name: jobset-addon-config-disconnected
  namespace: open-cluster-management
spec:
  agentInstallNamespace: ""
  customizedVariables:
    - name: jobsetChart
      value: "oci://my-registry.example.com/charts/jobset"
    - name: jobsetChartVersion
      value: "0.13.1"
    - name: helmImage
      value: "my-registry.example.com/alpine/helm:3.22.1"
    - name: jobsetHelmValues
      value: "{image: {repository: my-registry.example.com/jobset/jobset}}"
```

Then reference it from the `ManagedClusterAddOn` as shown above. The installer does not log in to the chart registry, so the mirror must allow anonymous pulls.

## Manual Enablement (Alternative to Placement)

1. Edit `clustermanagementaddon.yaml` to use `type: Manual`:

   ```yaml
   installStrategy:
     type: Manual
   ```

2. Create a `ManagedClusterAddOn` per cluster:

   ```bash
   kubectl apply -f - <<EOF
   apiVersion: addon.open-cluster-management.io/v1alpha1
   kind: ManagedClusterAddOn
   metadata:
     name: jobset-addon
     namespace: <cluster-name>
   spec: {}
   EOF
   ```

## Uninstalling

Remove the label (or delete the `ManagedClusterAddOn`):

```bash
kubectl label managedcluster <cluster-name> addon.open-cluster-management.io/jobset-
```

The addon-manager runs the `jobset-helm-uninstall` Job, which removes the Helm release (controller, RBAC, webhooks). It then removes the `jobset-system` namespace and the installer RBAC.

The `jobsets.jobset.x-k8s.io` CRD is **kept**, because Helm never deletes CRDs installed from a chart's `crds/` directory. This keeps existing JobSet objects from being deleted. To remove it as well:

```bash
kubectl delete crd jobsets.jobset.x-k8s.io --context <cluster>
```

## Upgrading JobSet

Update `jobsetChartVersion` in `addondeploymentconfig.yaml` (and in any per-cluster configs) and re-apply:

```bash
kubectl apply -k deploy/
```

Each cluster reruns `helm upgrade` with the new version.

> **Note:** `helm upgrade` does not update CRDs from the chart's `crds/` directory. If a new JobSet release changes the CRD, apply it yourself on each cluster, for example from the release manifests at `https://github.com/kubernetes-sigs/jobset/releases`.

## Troubleshooting

```bash
# Addon status on hub
kubectl get managedclusteraddon jobset-addon -n <cluster-name> -o yaml

# ManifestWorks on hub
kubectl get manifestwork -n <cluster-name> | grep jobset

# Helm logs on managed cluster
kubectl logs -n jobset-system deployment/jobset-helm-installer -c helm-install
```

For OpenShift OLM troubleshooting, see [`deploy-ocp/README.md`](deploy-ocp/README.md#troubleshooting).

| Symptom                                   | Cause                                               | Solution                                                        |
| ----------------------------------------- | --------------------------------------------------- | --------------------------------------------------------------- |
| No `ManagedClusterAddOn` after labeling   | No `ManagedClusterSetBinding` in `open-cluster-management` | `clusteradm clusterset bind default --namespace open-cluster-management` |
| Installer stuck in `Init:CrashLoopBackOff` pulling the chart | No access to `registry.k8s.io` | Mirror the chart and set `jobsetChart` |
| Installer fails with `forbidden`          | Chart options create objects outside the installer RBAC (e.g. `certManager.enable`, `prometheus.enable`) | Extend the installer Role/ClusterRole in `addontemplate.yaml` |
| Installer logs `Recovering abandoned pending ... release` | Helm was hard-killed mid-operation (OOM kill or node loss) | None: the installer rolls back an interrupted upgrade, or uninstalls an interrupted first install (CRD and JobSets are kept), then installs again |
| `values.yaml` edit has no effect          | `make update` was not run, so the pod template did not change | Run `make update`, re-apply `deploy/` |
| `ManifestWork` apply error after changing `jobsetHelmValues` | The value broke the rendered JSON (double quote, backslash or newline) | Use a single-line YAML flow map; single quotes only |

## Related Links

- [JobSet documentation](https://jobset.sigs.k8s.io/)
- [JobSet Helm chart](https://github.com/kubernetes-sigs/jobset/tree/main/charts/jobset)
- [Red Hat JobSet operator](https://github.com/openshift/jobset-operator)
- [OCM AddOnTemplate documentation](https://open-cluster-management.io/concepts/addon/#addontemplate)
- [JobSet releases](https://github.com/kubernetes-sigs/jobset/releases)
