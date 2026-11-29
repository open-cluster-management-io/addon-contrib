# lws-addon on OpenShift (OLM)

This directory deploys [LeaderWorkerSet (LWS)](https://lws.sigs.k8s.io/) to OpenShift managed clusters through OLM, using the [AddOnTemplate](https://open-cluster-management.io/concepts/addon/#addontemplate) framework.

Use this directory instead of [`../deploy/`](../deploy/) on OpenShift. The Helm-based `../deploy/` path still works on any Kubernetes distribution and **works best for non-OCP clusters**.

The two directories define the same `lws-addon` resources. Apply only one of them on a hub.

## How it works

The addon deploys these resources to each matching managed cluster:

1. An aggregating ClusterRole that gives the OCM work agent permission to create the OLM resources, the operator CR, and the `LeaderWorkerSet`/`DisaggregatedSet` workload objects. The OLM-installed workload CRDs do not aggregate to the built-in `admin`/`edit` roles, so the addon grants them explicitly; without this, a `ManifestWork` that contains a `LeaderWorkerSet` fails with `forbidden`.
2. The `openshift-lws-operator` namespace.
3. An OLM `OperatorGroup` scoped to that namespace.
4. An OLM `Subscription` for the Red Hat `leader-worker-set` operator from the `redhat-operators` catalog.
5. A cluster-scoped `LeaderWorkerSetOperator` CR named `cluster`.

OLM installs the operator and its CRD. The operator then deploys and manages `lws-controller-manager`, the LWS CRDs and the LWS webhooks in `openshift-lws-operator`. OLM resolves the InstallPlan and CSV asynchronously, so the `ManagedClusterAddOn` can become `Available` before LWS is fully ready. Check the Subscription and CSV as described below.

## Prerequisites

- An OCM hub with at least one managed cluster.
- OpenShift Container Platform on the managed clusters, with the `leader-worker-set` package available in the `redhat-operators` catalog. The current productized channel is `stable-v1.0`; newer OCP releases may add other channels.
- cert-manager installed on the managed clusters. The Leader Worker Set operator uses cert-manager for its webhook certificates and reports `Degraded` with `please make sure that cert-manager is installed on your cluster` until the `cert-manager.io/v1` `Issuer` API is available. Install the Red Hat cert-manager Operator from OperatorHub, or use the cert-manager addon in this repository.
- The managed clusters must be in a `ManagedClusterSet` bound to the `open-cluster-management` namespace:

  ```bash
  clusteradm clusterset bind default --namespace open-cluster-management
  ```

Check the operator package and channels on a managed cluster:

```bash
oc --context=<managed-cluster-context> get packagemanifest leader-worker-set -n openshift-marketplace
oc --context=<managed-cluster-context> get packagemanifest leader-worker-set -n openshift-marketplace \
  -o jsonpath='{.status.channels[*].name}{"\n"}'
```

The channel must match `lwsOperatorChannel`. If your cluster provides a different channel, update `deploy-ocp/addondeploymentconfig.yaml` before applying it.

## Install

On the hub:

```bash
oc apply -k deploy-ocp/
```

Label the managed clusters that should receive LWS:

```bash
oc label managedcluster <cluster-name> addon.open-cluster-management.io/lws=enabled
```

The same label is used by the Helm-based addon. Choose one deployment path per hub.

## Verify

On the hub:

```bash
# ManagedClusterAddOn exists. Available=True only confirms the ManifestWork
# was applied, not that OLM and LWS are ready.
oc get managedclusteraddon -A | grep lws-addon

# Check the Subscription feedback in the ManifestWork
oc get manifestwork -n <cluster-name> | grep lws
```

On the managed cluster:

```bash
# OLM should report AtLatestKnown and an installed CSV
oc get subscription -n openshift-lws-operator leader-worker-set \
  -o jsonpath='state={.status.state}  installedCSV={.status.installedCSV}{"\n"}'

# The CSV should be Succeeded
oc get csv -n openshift-lws-operator \
  -l operators.coreos.com/leader-worker-set.openshift-lws-operator

# The operator CR should be Available
oc get leaderworkersetoperator cluster -o yaml

# The LWS operand and CRDs should exist
oc get deployment -n openshift-lws-operator lws-controller-manager
oc get crd leaderworkersets.leaderworkerset.x-k8s.io \
  disaggregatedsets.disaggregatedset.x-k8s.io \
  disaggregatedsetrolescalers.disaggregatedset.x-k8s.io
```

LWS is ready when the Subscription reports `AtLatestKnown`, the CSV is `Succeeded`, and the `lws-controller-manager` Deployment is available. The same LeaderWorkerSet and DisaggregatedSet smoke tests used by the Helm path also work here; see [`../README.md`](../README.md#4-confirm-lws-is-working-end-to-end).

## Configuration

The `AddOnDeploymentConfig` variables:

| Variable                      | Default                 | Used for                                                   |
| ----------------------------- | ----------------------- | ---------------------------------------------------------- |
| `lwsOperatorChannel`          | `stable-v1.0`           | OLM channel for the `leader-worker-set` package            |
| `lwsOperatorSource`           | `redhat-operators`      | CatalogSource that provides the operator                   |
| `lwsOperatorSourceNamespace`  | `openshift-marketplace` | Namespace of the CatalogSource                             |
| `lwsOperatorManagementState`  | `Managed`               | `LeaderWorkerSetOperator` managementState                  |
| `lwsOperatorLogLevel`         | `Normal`                | Operator `logLevel` and `operatorLogLevel`                 |

For a per-cluster configuration, create another `AddOnDeploymentConfig` in `open-cluster-management` and reference it from that cluster's `ManagedClusterAddOn`. A per-cluster config replaces the default one, so it must set every variable:

```yaml
apiVersion: addon.open-cluster-management.io/v1alpha1
kind: AddOnDeploymentConfig
metadata:
  name: lws-addon-config-debug
  namespace: open-cluster-management
spec:
  agentInstallNamespace: ""
  customizedVariables:
    - name: lwsOperatorChannel
      value: "stable-v1.0"
    - name: lwsOperatorSource
      value: "redhat-operators"
    - name: lwsOperatorSourceNamespace
      value: "openshift-marketplace"
    - name: lwsOperatorManagementState
      value: "Managed"
    - name: lwsOperatorLogLevel
      value: "Debug"
---
apiVersion: addon.open-cluster-management.io/v1alpha1
kind: ManagedClusterAddOn
metadata:
  name: lws-addon
  namespace: <cluster-name>
spec:
  configs:
    - group: addon.open-cluster-management.io
      resource: addondeploymentconfigs
      name: lws-addon-config-debug
      namespace: open-cluster-management
```

To upgrade LWS, update `lwsOperatorChannel` in the `AddOnDeploymentConfig` and re-apply `deploy-ocp/`. OLM handles the upgrade according to `installPlanApproval: Automatic`.

### Disconnected environments

Mirror the `redhat-operators` catalog and its images into the cluster's disconnected registry, then point the Subscription at the mirrored catalog:

```yaml
spec:
  customizedVariables:
    - name: lwsOperatorChannel
      value: "stable-v1.0"
    - name: lwsOperatorSource
      value: "my-redhat-operators"
    - name: lwsOperatorSourceNamespace
      value: "openshift-marketplace"
    - name: lwsOperatorManagementState
      value: "Managed"
    - name: lwsOperatorLogLevel
      value: "Normal"
```

cert-manager must also be installed in the disconnected environment.

## Uninstall

Remove the label (or delete the `ManagedClusterAddOn`):

```bash
oc label managedcluster <cluster-name> addon.open-cluster-management.io/lws-
```

The addon-manager deletes the ManifestWork, which removes the `LeaderWorkerSetOperator` CR, the Subscription, the OperatorGroup and the `openshift-lws-operator` namespace. OLM does not always remove a CSV and its CRDs when a Subscription is deleted, so check for leftovers:

```bash
oc get csv -A | grep leader-worker-set
oc get crd | grep -E 'leaderworkerset|disaggregatedset'
```

If they remain and you want to remove LWS completely:

```bash
oc delete leaderworkersetoperator cluster --ignore-not-found
oc delete subscription leader-worker-set -n openshift-lws-operator --ignore-not-found
oc delete csv -n openshift-lws-operator \
  -l operators.coreos.com/leader-worker-set.openshift-lws-operator --ignore-not-found
oc delete operatorgroup leader-worker-set -n openshift-lws-operator --ignore-not-found
oc delete namespace openshift-lws-operator --ignore-not-found

oc delete crd leaderworkersets.leaderworkerset.x-k8s.io \
  disaggregatedsets.disaggregatedset.x-k8s.io \
  disaggregatedsetrolescalers.disaggregatedset.x-k8s.io --ignore-not-found
```

Deleting the CRDs also deletes all LeaderWorkerSet and DisaggregatedSet objects in the cluster.

## Troubleshooting

```bash
# Addon status and ManifestWork
oc get managedclusteraddon -n <cluster-name> lws-addon -o yaml
oc get manifestwork -n <cluster-name> | grep lws

# OLM state
oc get subscription -n openshift-lws-operator leader-worker-set -o yaml
oc get installplan -n openshift-lws-operator
oc get csv -n openshift-lws-operator
oc get pods -n openshift-lws-operator

# Operator state
oc get leaderworkersetoperator cluster -o yaml
oc get deployment -n openshift-lws-operator lws-controller-manager
oc logs -n openshift-lws-operator deployment/openshift-lws-operator
```

| Symptom | Cause | Solution |
| ------- | ----- | -------- |
| No `ManagedClusterAddOn` after labeling | No `ManagedClusterSetBinding` in `open-cluster-management` | `clusteradm clusterset bind default --namespace open-cluster-management` |
| Subscription stays `UpgradePending` or CSV never installs | Channel or package is not in the catalog | Check `oc get packagemanifest leader-worker-set -n openshift-marketplace` and set `lwsOperatorChannel` to an available channel |
| ManifestWork fails with `no matches for kind "LeaderWorkerSetOperator"` | OLM has not installed the operator CRD yet | Wait for the CSV to reach `Succeeded`; the work agent retries the CR |
| ManifestWork containing a `LeaderWorkerSet` fails with `forbidden` | The addon on the hub predates the workload RBAC rule, so the work agent cannot create LWS objects | Re-apply `deploy-ocp/` on the hub and wait for `open-cluster-management:lws-addon:agent` to include `leaderworkersets` |
| Operator reports `Degraded` with `please make sure that cert-manager is installed` | cert-manager is missing | Install the Red Hat cert-manager Operator or the cert-manager addon, then wait for the operator to reconcile |
| `lws-controller-manager` is missing | The `LeaderWorkerSetOperator` CR is missing or not `Managed` | Check `oc get leaderworkersetoperator cluster` and `lwsOperatorManagementState` |
| Operator pod is `Pending` | No nodes match the operator's scheduling constraints, or the OCP version/architecture is unsupported | Check the CSV's install modes and the pod events in `openshift-lws-operator` |

## Related

- [LeaderWorkerSet documentation](https://lws.sigs.k8s.io/)
- [Red Hat Leader Worker Set operator](https://github.com/openshift/lws-operator)
- [OCM AddOnTemplate documentation](https://open-cluster-management.io/concepts/addon/#addontemplate)
- [Helm-based deployment for non-OCP clusters](../README.md)
