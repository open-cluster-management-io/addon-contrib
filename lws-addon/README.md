# lws-addon

lws-addon is an OCM addon that deploys [LeaderWorkerSet (LWS)](https://lws.sigs.k8s.io/) to managed clusters using the [AddOnTemplate](https://open-cluster-management.io/concepts/addon/#addontemplate) framework. The default `deploy/` path uses the **upstream LWS Helm chart**; on OpenShift, use `deploy-ocp/` to install LWS through OLM.

## Why this addon?

LeaderWorkerSet is the Kubernetes API for deploying a group of pods as a unit of replication, the shape used by multi-host inference (vLLM, SGLang, TensorRT-LLM) and distributed training. Serving stacks and schedulers, including Kueue's MultiKueue, expect the LWS controller and CRD to be present on each worker cluster. Without this addon a platform team has to run `helm install` on every cluster, track the chart version on each one, and repeat the work for every new cluster that joins.

With this addon, LWS is installed and configured **from the hub**:

- A newly joined cluster gets LWS automatically when it matches the `Placement`
- The chart version and any Helm values are set on the hub, and every cluster picks up changes on its own
- Different cluster groups can run different LWS versions, feature gates, gang-scheduling providers or registries

## Overview

The default `deploy/` path installs the official chart (`oci://registry.k8s.io/lws/charts/lws`) unchanged. It does not need OLM and works on any Kubernetes distribution. **The Helm approach works best for non-OCP clusters.**

On OpenShift, use [`deploy-ocp/`](deploy-ocp/) instead. It installs the Red Hat Leader Worker Set operator from the `redhat-operators` catalog through OLM, and the operator manages the LWS controller, CRDs and webhooks. Do not apply both `deploy/` and `deploy-ocp/` on the same hub because they define the same `lws-addon` resources.

**Key features:**

- Installs the upstream Helm chart, so the LWS version, its RBAC and its webhooks match a normal `helm install`
- The `helm uninstall` runs automatically when the addon is removed from a cluster (pre-delete hook)
- Any chart value can be set: base values in a Helm values ConfigMap in the AddOnTemplate, plus per-cluster overrides through one `lwsHelmValues` variable
- Configuration changes rerun `helm upgrade` automatically; no manual step on the managed clusters
- The addon reports `Available` only after Helm has installed LWS successfully
- Label-based automatic deployment via `Placement`

## Prerequisites

- An OCM hub with at least one managed cluster
- The managed clusters must be in a `ManagedClusterSet` bound to the `open-cluster-management` namespace, so that the `Placement` can select them. With the `default` cluster set:

  ```bash
  clusteradm clusterset bind default --namespace open-cluster-management
  ```

- Managed clusters must be able to pull the chart from `registry.k8s.io` and the Helm image from `docker.io`, or from your mirrors (see [Air-gapped](#air-gapped--disconnected-environments))
- The LWS controller requests 1 CPU and 1Gi of memory by default (the chart's `resources`); lower it through Helm values on small clusters
- For OpenShift, see [`deploy-ocp/README.md`](deploy-ocp/README.md) for the OLM prerequisites: a supported OpenShift version, the `leader-worker-set` package in `redhat-operators`, and cert-manager on the managed clusters

## Local Development Environment

`build/setup-env.sh` creates a local OCM environment with kind and installs this addon from the local `deploy/` directory. It needs `kind`, `kubectl`, `clusteradm` and a container runtime.

```bash
cd lws-addon
make setup-env                          # hub + cluster1, then run a sample LeaderWorkerSet
SPOKES="cluster1 cluster2" make setup-env   # more spokes
make setup-env-clean                    # recreate the clusters from scratch
make clean-env                          # delete the clusters
```

The script:

1. Creates the kind clusters `hub` and `cluster1` (override with `HUB` and `SPOKES`). Clusters that already exist are reused.
2. Installs the OCM hub with `clusteradm init`, joins and accepts the spokes, and binds the `default` cluster set to `open-cluster-management`.
3. Applies `deploy/` on the hub and labels every spoke with `addon.open-cluster-management.io/lws=enabled`.
4. Waits for the `ManagedClusterAddOn`, the Helm installer and the `lws-controller-manager` Deployment on every spoke.
5. With `--verify` (used by the make targets), runs `build/smoke-test-lws.yaml` on every spoke and waits for both of its groups to become ready. It then runs `build/smoke-test-ds.yaml` and waits for the DisaggregatedSet to become `Available`.

`make test-e2e` runs the end-to-end test (`test/e2e.sh`) on Kubernetes 1.37 kind clusters, with the Workload-Aware Scheduling APIs enabled on the spokes (`test/kind-config-was.yaml`). It:

1. Recreates the clusters and runs the steps above with `--verify`.
2. Checks that a gang-scheduled LeaderWorkerSet (`test/was-gang-lws.yaml`) is rejected. It then points the first spoke at an `AddOnDeploymentConfig` whose `lwsHelmValues` turns on `WorkloadAwareScheduling` with the `kubernetes` scheduler provider, and checks that Helm reruns on its own and the controller restarts with the new config. Finally it checks that the gang LeaderWorkerSet becomes ready, with one `Workload` and its leader and worker scheduled through one `PodGroup`.
3. Removes the addon from the first spoke and checks that the Helm release was uninstalled and the LeaderWorkerSet CRD was kept.

`make verify` checks that the values checksum is current, runs shellcheck and builds the kustomization. CI runs it from `.github/workflows/lws-addon-e2e.yml` on every pull request that touches `lws-addon/`. When the test fails, `make dump-env` prints the addon state, ManifestWorks and logs.

You can also run it directly: `build/setup-env.sh [--clean] [--verify]`. Set `KIND_NODE_IMAGE` to pick a Kubernetes version, `SPOKE_KIND_CONFIG` to pass a kind config for the spokes, and `TIMEOUT` (seconds, default 300) to change how long each step waits.

## Quick Start

### 1. Install the addon on the Hub cluster

**Option A: Direct from GitHub (no clone needed)**

```bash
kubectl apply -k https://github.com/open-cluster-management-io/addon-contrib/lws-addon/deploy
```

**Option B: Clone and apply**

```bash
git clone https://github.com/open-cluster-management-io/addon-contrib.git
cd addon-contrib/lws-addon
kubectl apply -k deploy/
```

### 2. Enable on a managed cluster

Label the managed cluster:

```bash
kubectl label managedcluster <cluster-name> addon.open-cluster-management.io/lws=enabled
```

The addon-manager then deploys LWS to the labeled cluster.

### 3. Verify deployment

```bash
# On the hub
kubectl get managedclusteraddon lws-addon -n <cluster-name>

# On the managed cluster
kubectl get deployment lws-helm-installer lws-controller-manager -n lws-system
```

The `ManagedClusterAddOn` becomes `Available` once the `lws-helm-installer` Deployment is Available. That happens only after `helm upgrade --install --wait` has succeeded.

### 4. Confirm LWS is working (end-to-end)

On the **managed cluster**, run a small LeaderWorkerSet:

```bash
kubectl apply -f - <<EOF
apiVersion: leaderworkerset.x-k8s.io/v1
kind: LeaderWorkerSet
metadata:
  name: hello
  namespace: default
spec:
  replicas: 2
  leaderWorkerTemplate:
    size: 2
    workerTemplate:
      spec:
        containers:
          - name: hello
            image: busybox:1.36
            command: ["sh", "-c", "echo hello from \$HOSTNAME; sleep 3600"]
EOF

kubectl wait leaderworkerset hello -n default --for=jsonpath='{.status.readyReplicas}'=2 --timeout=180s
```

Expected output:

```
leaderworkerset.leaderworkerset.x-k8s.io/hello condition met
```

This shows that the CRD is installed, the webhooks accept LeaderWorkerSet objects and their pods, and the controller creates and tracks the leader and worker groups. Clean up with `kubectl delete leaderworkerset hello -n default`.

### 5. Run a DisaggregatedSet (optional)

The chart also ships [DisaggregatedSet](https://lws.sigs.k8s.io/docs/concepts/disaggregatedset/), which runs the stages of disaggregated LLM serving, such as prefill and decode, as roles of one object. The controller creates and manages one LeaderWorkerSet per role. Its CRD and controller are always installed, so it works with the default configuration.

On the **managed cluster**:

```bash
kubectl apply -f - <<EOF
apiVersion: disaggregatedset.x-k8s.io/v1
kind: DisaggregatedSet
metadata:
  name: hello-ds
  namespace: default
spec:
  roles:
    - name: prefill
      spec:
        replicas: 1
        leaderWorkerTemplate:
          size: 2
          workerTemplate:
            spec:
              containers:
                - name: prefill
                  image: busybox:1.36
                  command: ["sh", "-c", "echo prefill \$HOSTNAME; sleep 3600"]
    - name: decode
      spec:
        replicas: 2
        leaderWorkerTemplate:
          size: 2
          workerTemplate:
            spec:
              containers:
                - name: decode
                  image: busybox:1.36
                  command: ["sh", "-c", "echo decode \$HOSTNAME; sleep 3600"]
EOF

kubectl wait disaggregatedset hello-ds -n default --for=condition=Available --timeout=180s
kubectl get leaderworkerset -n default -l disaggregatedset.x-k8s.io/name=hello-ds
```

The DisaggregatedSet becomes `Available` once every role has all its groups ready: one prefill group and two decode groups, each with a leader and a worker. `status.roleStatuses` shows the counts per role. Clean up with `kubectl delete disaggregatedset hello-ds -n default`; the child LeaderWorkerSets are deleted with it.

By default the chart leaves out the DisaggregatedSet validating webhook and the DisaggregatedSet editor/viewer/admin ClusterRoles. Without the webhook, the API server accepts an invalid spec and the error only shows up when the controller reconciles it. To install both, set `enableDisaggregatedSet: true` in `values.yaml` for every cluster, or in `lwsHelmValues` for selected clusters (see [Configuration](#configuration)).

## OpenShift (OLM)

On OpenShift, use the OLM-based manifests in `deploy-ocp/` instead of `deploy/`. **The Helm-based `deploy/` path works best for non-OCP clusters.**

`deploy-ocp/` installs the Red Hat Leader Worker Set operator with an OLM Subscription, then creates the operator's `LeaderWorkerSetOperator` CR. The operator installs and manages `lws-controller-manager`, the LWS CRDs and the webhooks in `openshift-lws-operator`. The operator requires cert-manager, so install the Red Hat cert-manager Operator or the cert-manager addon first.

```bash
# On the hub. Verify the OLM package and cert-manager prerequisites first.
oc apply -k deploy-ocp/
oc label managedcluster <cluster-name> addon.open-cluster-management.io/lws=enabled
```

See [`deploy-ocp/README.md`](deploy-ocp/README.md) for prerequisites, configuration, verification and cleanup. Do not apply both `deploy/` and `deploy-ocp/` on the same hub.

## Architecture

The CRDs in the upstream chart are large (LeaderWorkerSet about 1.4MB, DisaggregatedSet about 1.6MB). That is more than a ManifestWork can hold, so the chart cannot be rendered into the AddOnTemplate. Instead the addon ships a small set of manifests that run Helm on the managed cluster:

1. **Namespace** `lws-system`, with the Pod Security Standard `restricted` enforced
2. **Installer RBAC**: a ServiceAccount, a ClusterRole for the chart's cluster-scoped objects (CRDs, ClusterRoles/Bindings, webhook configurations) and a Role for its namespaced objects in `lws-system`
3. **Helm values** ConfigMap `lws-helm-values`: `values.yaml` (base) and `cluster-values.yaml` (from `lwsHelmValues`), passed to the chart
4. **Installer Deployment** `lws-helm-installer`: an init container runs `helm upgrade --install lws <chart> --version <version> --values values.yaml --values cluster-values.yaml --wait`, then a `sleep` container keeps the pod running so the Deployment stays Available
5. **Uninstall Job** `lws-helm-uninstall`: marked with the `addon.open-cluster-management.io/addon-pre-delete` annotation. The addon-manager only creates it when the addon is being removed. It runs `helm uninstall` before the namespace and RBAC are deleted.

The base `values.yaml` sets a `RuntimeDefault` seccomp profile on the controller pod. The chart doesn't set one by default, and the `restricted` Pod Security Standard on `lws-system` requires it.

## Files

```
lws-addon/
├── README.md
├── Makefile                          # setup-env, test-e2e, update, verify, clean-env, dump-env
├── build/
│   ├── setup-env.sh                  # kind hub + spokes, OCM, lws-addon
│   ├── smoke-test-lws.yaml           # sample LeaderWorkerSet used by --verify
│   └── smoke-test-ds.yaml            # sample DisaggregatedSet used by --verify
├── test/
│   ├── e2e.sh                        # install, feature-gate reconfigure, uninstall checks
│   ├── kind-config-was.yaml          # spoke config with Workload-Aware Scheduling APIs
│   └── was-gang-lws.yaml             # gang-scheduled LeaderWorkerSet for the feature-gate test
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

Any key from the [chart's values.yaml](https://github.com/kubernetes-sigs/lws/blob/main/charts/lws/values.yaml) can be set. There are two layers, passed to Helm as two `--values` files, with the second on top:

1. **`values.yaml`**: base values for every cluster that uses the AddOnTemplate. Edit it in the `lws-helm-values` ConfigMap in `deploy/addontemplate.yaml`, then run `make update`.
2. **`cluster-values.yaml`**: per-cluster overrides, taken from the `lwsHelmValues` variable of the cluster's `AddOnDeploymentConfig`.

The `AddOnDeploymentConfig` variables:

| Variable          | Default                                  | Used for                                                            |
| ----------------- | ---------------------------------------- | ------------------------------------------------------------------- |
| `lwsChart`        | `oci://registry.k8s.io/lws/charts/lws`   | OCI reference of the LWS Helm chart                                 |
| `lwsChartVersion` | `1.0.0`                                  | Chart version; the chart's values pin the matching image tag        |
| `helmImage`       | `docker.io/alpine/helm:3.22.1`           | Image for the installer and uninstall Job (mirror for disconnected) |
| `lwsHelmValues`   | `{}`                                     | Per-cluster Helm values, as a single-line YAML flow map             |

`lwsHelmValues` examples:

```yaml
# Two controller replicas (a PodDisruptionBudget is added) with smaller requests
value: "{replicaCount: 2, resources: {requests: {cpu: 500m, memory: 512Mi}}}"
# Native gang scheduling (Kubernetes 1.37+ with the WAS APIs, see below)
value: "{featureGates: {WorkloadAwareScheduling: true}, gangSchedulingManagement: {schedulerProvider: kubernetes}}"
# Pull the controller image from a mirror
value: "{image: {manager: {repository: my-registry.example.com/lws/lws}}}"
# DisaggregatedSet validating webhook and editor/viewer/admin ClusterRoles
value: "{enableDisaggregatedSet: true}"
```

> **`lwsHelmValues` format:** OCM pastes variable values as raw text into the rendered manifest, and ADC values are limited to 1024 characters. Write the value on one line as a YAML flow map. Don't use double quotes or backslashes; use single quotes if a string needs quoting, e.g. `{nodeSelector: {'kubernetes.io/os': linux}}`. Anything longer or more structured belongs in `values.yaml`.

> **Namespace:** `AddOnDeploymentConfig` sets `agentInstallNamespace: ""` so everything deploys to the `lws-system` namespace defined in the AddOnTemplate. Without this, OCM defaults to `open-cluster-management-agent-addon`.

### How changes are applied

Managed clusters rerun `helm upgrade` by themselves whenever the configuration changes. You never need to touch the managed cluster.

OCM renders AddOnTemplates with plain `{{variable}}` substitution, which can't compute a hash. So the installer Deployment's pod template carries two annotations:

- `values-checksum`: the sha256 of the values files as written in the template. It is generated by `make update` and checked by `make verify` in CI.
- `values-variables`: the variables the values files use (`lwsHelmValues`). OCM fills them in per cluster.

A change to `values.yaml`, to `lwsHelmValues`, or to the chart, version or Helm image changes the pod template. The Deployment then rolls out a new pod, and its init container runs `helm upgrade`. The installer also passes its `pod-template-hash` to the chart as a controller pod annotation. As a result the LWS controller restarts and loads its new configuration. The chart doesn't do this itself when only its `lws-manager-config` ConfigMap changes, for example for feature gates.

**After editing `values.yaml`, run `make update`** and commit the result. Without it, CI fails, and clusters that pick up the template keep running with the old values.

### Custom configuration per cluster

A cluster can use its own `AddOnDeploymentConfig`, referenced from its `ManagedClusterAddOn`. The per-cluster config replaces the default one, so it must set every variable. This example turns on [native gang scheduling](https://lws.sigs.k8s.io/docs/installation/#enable-native-gang-scheduling) (Workload-Aware Scheduling) for one cluster. That cluster must run Kubernetes 1.37+ with the `GenericWorkload` feature gate and the `scheduling.k8s.io/v1beta1` API enabled. With the `kubernetes` scheduler provider set, the LWS controller exits at startup if those APIs are not served, so only enable it on clusters that have them:

```yaml
apiVersion: addon.open-cluster-management.io/v1alpha1
kind: AddOnDeploymentConfig
metadata:
  name: lws-addon-config-was
  namespace: open-cluster-management
spec:
  agentInstallNamespace: ""
  customizedVariables:
    - name: lwsChart
      value: "oci://registry.k8s.io/lws/charts/lws"
    - name: lwsChartVersion
      value: "1.0.0"
    - name: helmImage
      value: "docker.io/alpine/helm:3.22.1"
    - name: lwsHelmValues
      value: "{featureGates: {WorkloadAwareScheduling: true}, gangSchedulingManagement: {schedulerProvider: kubernetes}}"
---
apiVersion: addon.open-cluster-management.io/v1alpha1
kind: ManagedClusterAddOn
metadata:
  name: lws-addon
  namespace: gpu-cluster
spec:
  configs:
    - group: addon.open-cluster-management.io
      resource: addondeploymentconfigs
      name: lws-addon-config-was
      namespace: open-cluster-management
```

Shortly after, the cluster reruns Helm and the controller restarts with the gate on. LeaderWorkerSets can then set `spec.scheduling` (see `test/was-gang-lws.yaml`). LWS creates a `Workload` and one `PodGroup` per replica, so each leader and its workers are scheduled together or not at all.

If cluster groups need different base values, too many to fit in `lwsHelmValues`, create a second AddOnTemplate with its own `values.yaml`, e.g. `lws-addon-ha`. Then reference it from those clusters' `ManagedClusterAddOn` configs.

### Air-gapped / Disconnected environments

**Step 1:** Mirror the chart to an internal OCI registry:

```bash
helm pull oci://registry.k8s.io/lws/charts/lws --version 1.0.0
helm push lws-1.0.0.tgz oci://my-registry.example.com/charts
```

**Step 2:** Mirror the container images:

- `registry.k8s.io/lws/lws:v1.0.0`
- `docker.io/alpine/helm:3.22.1`

**Step 3:** Point the addon at the mirrors:

```yaml
apiVersion: addon.open-cluster-management.io/v1alpha1
kind: AddOnDeploymentConfig
metadata:
  name: lws-addon-config-disconnected
  namespace: open-cluster-management
spec:
  agentInstallNamespace: ""
  customizedVariables:
    - name: lwsChart
      value: "oci://my-registry.example.com/charts/lws"
    - name: lwsChartVersion
      value: "1.0.0"
    - name: helmImage
      value: "my-registry.example.com/alpine/helm:3.22.1"
    - name: lwsHelmValues
      value: "{image: {manager: {repository: my-registry.example.com/lws/lws}}}"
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
     name: lws-addon
     namespace: <cluster-name>
   spec: {}
   EOF
   ```

## Uninstalling

Remove the label (or delete the `ManagedClusterAddOn`):

```bash
kubectl label managedcluster <cluster-name> addon.open-cluster-management.io/lws-
```

The addon-manager runs the `lws-helm-uninstall` Job, which removes the Helm release (controller, RBAC, webhooks). It then removes the `lws-system` namespace and the installer RBAC.

The CRDs (`leaderworkersets.leaderworkerset.x-k8s.io`, `disaggregatedsets.disaggregatedset.x-k8s.io`, `disaggregatedsetrolescalers.disaggregatedset.x-k8s.io`) are **kept**, because Helm never deletes CRDs installed from a chart's `crds/` directory. This keeps existing LeaderWorkerSet objects from being deleted. To remove them as well:

```bash
kubectl delete crd leaderworkersets.leaderworkerset.x-k8s.io \
  disaggregatedsets.disaggregatedset.x-k8s.io \
  disaggregatedsetrolescalers.disaggregatedset.x-k8s.io --context <cluster>
```

## Upgrading LWS

Update `lwsChartVersion` in `addondeploymentconfig.yaml` (and in any per-cluster configs) and re-apply:

```bash
kubectl apply -k deploy/
```

Each cluster reruns `helm upgrade` with the new version.

> **Note:** `helm upgrade` does not update CRDs from the chart's `crds/` directory, and does not install CRDs added by a newer chart. If a new LWS release changes or adds CRDs, apply them yourself on each cluster before upgrading, as the [chart README](https://github.com/kubernetes-sigs/lws/tree/main/charts/lws#upgrading-the-chart) describes (`kubectl apply --server-side --force-conflicts -f charts/lws/crds`).

## Troubleshooting

```bash
# Addon status on hub
kubectl get managedclusteraddon lws-addon -n <cluster-name> -o yaml

# ManifestWorks on hub
kubectl get manifestwork -n <cluster-name> | grep lws

# Helm logs on managed cluster
kubectl logs -n lws-system deployment/lws-helm-installer -c helm-install
```

For OpenShift OLM troubleshooting, see [`deploy-ocp/README.md`](deploy-ocp/README.md#troubleshooting).

| Symptom                                   | Cause                                               | Solution                                                        |
| ----------------------------------------- | --------------------------------------------------- | --------------------------------------------------------------- |
| No `ManagedClusterAddOn` after labeling   | No `ManagedClusterSetBinding` in `open-cluster-management` | `clusteradm clusterset bind default --namespace open-cluster-management` |
| Installer stuck in `Init:CrashLoopBackOff` pulling the chart | No access to `registry.k8s.io` | Mirror the chart and set `lwsChart` |
| Installer fails with `forbidden`          | Chart options create objects outside the installer RBAC (e.g. `enableCertManager`, `enablePrometheus`) | Extend the installer Role/ClusterRole in `addontemplate.yaml` |
| `lws-controller-manager` pod rejected with `violates PodSecurity "restricted"` | `podSecurityContext` override in `lwsHelmValues` dropped the seccomp profile | Keep `seccompProfile: {type: RuntimeDefault}` in any `podSecurityContext` override |
| `lws-controller-manager` crash-loops after enabling gang scheduling | `schedulerProvider: kubernetes` set on a cluster without the `scheduling.k8s.io/v1beta1` Workload and PodGroup APIs | Enable the APIs on the cluster, or remove `gangSchedulingManagement` from `lwsHelmValues` |
| Controller pod stays `Pending`            | The default request of 1 CPU / 1Gi does not fit | Lower `resources` in `lwsHelmValues` |
| `values.yaml` edit has no effect          | `make update` was not run, so the pod template did not change | Run `make update`, re-apply `deploy/` |
| `ManifestWork` apply error after changing `lwsHelmValues` | The value broke the rendered JSON (double quote, backslash or newline) | Use a single-line YAML flow map; single quotes only |

## Related Links

- [LeaderWorkerSet documentation](https://lws.sigs.k8s.io/)
- [LWS Helm chart](https://github.com/kubernetes-sigs/lws/tree/main/charts/lws)
- [Red Hat Leader Worker Set operator](https://github.com/openshift/lws-operator)
- [OCM AddOnTemplate documentation](https://open-cluster-management.io/concepts/addon/#addontemplate)
- [LWS releases](https://github.com/kubernetes-sigs/lws/releases)
