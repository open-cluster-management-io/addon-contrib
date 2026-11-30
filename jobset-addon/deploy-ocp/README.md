# jobset-addon on OpenShift (OLM)

This directory deploys [JobSet](https://jobset.sigs.k8s.io/) to OpenShift managed clusters through OLM, using the [AddOnTemplate](https://open-cluster-management.io/concepts/addon/#addontemplate) framework.

Use this directory instead of [`../deploy/`](../deploy/) on OpenShift. The Helm-based `../deploy/` path still works on any Kubernetes distribution and **works best for non-OCP clusters**.

The two directories define the same `jobset-addon` resources. Apply only one of them on a hub.

## How it works

The addon deploys these resources to each matching managed cluster:

1. An aggregating ClusterRole that gives the OCM work agent permission to create the OLM resources, the operator CR and `JobSet` resources delivered by ManifestWork. JobSet's generated editor/viewer ClusterRoles do not aggregate into the built-in `admin` ClusterRole that the work agent is bound to, so the addon grants `jobset.x-k8s.io` explicitly.
2. The `openshift-jobset-operator` namespace.
3. An OLM `OperatorGroup` scoped to that namespace.
4. An OLM `Subscription` for the Red Hat `job-set` operator from the `redhat-operators` catalog.
5. A cluster-scoped `JobSetOperator` CR named `cluster`.

OLM installs the operator and its CRD. The operator then deploys and manages `jobset-controller-manager`, the JobSet CRDs and the JobSet webhooks in `openshift-jobset-operator`. OLM resolves the InstallPlan and CSV asynchronously, so the `ManagedClusterAddOn` can become `Available` before JobSet is fully ready. Check the Subscription and CSV as described below.

## Prerequisites

- An OCM hub with at least one managed cluster.
- OpenShift Container Platform 4.18 or later on the managed clusters, with the `job-set` package available in the `redhat-operators` catalog. The package is named `job-set`, not `jobset-operator`. The current productized channel is `stable-v1.0`; newer OCP releases may add other channels.
- cert-manager installed on the managed clusters. The JobSet operator uses cert-manager for its webhook and metrics certificates and reports `Degraded` with `please make sure that cert-manager is installed on your cluster` until the `cert-manager.io/v1` `Issuer` API is available. Install the Red Hat cert-manager Operator from OperatorHub, or use the cert-manager addon in this repository.
- The managed clusters must be in a `ManagedClusterSet` bound to the `open-cluster-management` namespace:

  ```bash
  clusteradm clusterset bind default --namespace open-cluster-management
  ```

Check the operator package and channels on a managed cluster:

```bash
oc --context=<managed-cluster-context> get packagemanifest job-set -n openshift-marketplace
oc --context=<managed-cluster-context> get packagemanifest job-set -n openshift-marketplace \
  -o jsonpath='{.status.channels[*].name}{"\n"}'
```

The channel must match `jobsetOperatorChannel`. If your cluster provides a different channel, update `deploy-ocp/addondeploymentconfig.yaml` before applying it.

## Install

On the hub:

```bash
oc apply -k deploy-ocp/
```

Label the managed clusters that should receive JobSet:

```bash
oc label managedcluster <cluster-name> addon.open-cluster-management.io/jobset=enabled
```

The same label is used by the Helm-based addon. Choose one deployment path per hub.

## Verify

On the hub:

```bash
# ManagedClusterAddOn exists. Available=True only confirms the ManifestWork
# was applied, not that OLM and JobSet are ready.
oc get managedclusteraddon -A | grep jobset-addon

# Check the Subscription feedback in the ManifestWork
oc get manifestwork -n <cluster-name> | grep jobset
```

On the managed cluster:

```bash
# OLM should report AtLatestKnown and an installed CSV
oc get subscription -n openshift-jobset-operator job-set \
  -o jsonpath='state={.status.state}  installedCSV={.status.installedCSV}{"\n"}'

# The CSV should be Succeeded
oc get csv -n openshift-jobset-operator \
  -l operators.coreos.com/job-set.openshift-jobset-operator

# The operator CR should be Available
oc get jobsetoperator cluster -o yaml

# The JobSet operand and CRDs should exist
oc get deployment -n openshift-jobset-operator jobset-controller-manager
oc get crd jobsets.jobset.x-k8s.io
```

JobSet is ready when the Subscription reports `AtLatestKnown`, the CSV is `Succeeded`, and the `jobset-controller-manager` Deployment is available. The JobSet smoke test used by the Helm path also works here; see [`../README.md`](../README.md#4-confirm-jobset-is-working-end-to-end).

Once JobSet is ready, the work agent can create `JobSet` objects on the managed cluster through a `ManifestWork`, a `Placement`, or a `ManifestWorkReplicaSet`, without extra RBAC. For example, from the hub:

```yaml
apiVersion: work.open-cluster-management.io/v1
kind: ManifestWork
metadata:
  name: my-jobset
  namespace: <cluster-name>
spec:
  workload:
    manifests:
      - apiVersion: jobset.x-k8s.io/v1alpha2
        kind: JobSet
        metadata:
          name: my-jobset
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
                          command: ["sh", "-c", "echo hello from $HOSTNAME"]
```

If the `JobSet` manifest fails because the CRD is not established yet, wait for the CSV to reach `Succeeded`; the work agent retries.

## Configuration

The `AddOnDeploymentConfig` variables:

| Variable                       | Default                 | Used for                                                   |
| ------------------------------ | ----------------------- | ---------------------------------------------------------- |
| `jobsetOperatorChannel`        | `stable-v1.0`           | OLM channel for the `job-set` package                      |
| `jobsetOperatorSource`         | `redhat-operators`      | CatalogSource that provides the operator                   |
| `jobsetOperatorSourceNamespace`| `openshift-marketplace` | Namespace of the CatalogSource                             |
| `jobsetOperatorManagementState`| `Managed`               | `JobSetOperator` managementState                           |
| `jobsetOperatorLogLevel`       | `Normal`                | Operator `logLevel` and `operatorLogLevel`                 |

For a per-cluster configuration, create another `AddOnDeploymentConfig` in `open-cluster-management` and reference it from that cluster's `ManagedClusterAddOn`. A per-cluster config replaces the default one, so it must set every variable:

```yaml
apiVersion: addon.open-cluster-management.io/v1alpha1
kind: AddOnDeploymentConfig
metadata:
  name: jobset-addon-config-debug
  namespace: open-cluster-management
spec:
  agentInstallNamespace: ""
  customizedVariables:
    - name: jobsetOperatorChannel
      value: "stable-v1.0"
    - name: jobsetOperatorSource
      value: "redhat-operators"
    - name: jobsetOperatorSourceNamespace
      value: "openshift-marketplace"
    - name: jobsetOperatorManagementState
      value: "Managed"
    - name: jobsetOperatorLogLevel
      value: "Debug"
---
apiVersion: addon.open-cluster-management.io/v1alpha1
kind: ManagedClusterAddOn
metadata:
  name: jobset-addon
  namespace: <cluster-name>
spec:
  configs:
    - group: addon.open-cluster-management.io
      resource: addondeploymentconfigs
      name: jobset-addon-config-debug
      namespace: open-cluster-management
```

To upgrade JobSet on OpenShift, update `jobsetOperatorChannel` in the `AddOnDeploymentConfig` and re-apply `deploy-ocp/`. OLM handles the upgrade according to `installPlanApproval: Automatic`.

The Red Hat operator packages a specific JobSet release. It can be older than the upstream chart version used by `../deploy/`, so features such as newer JobSet API fields or feature gates may not be available on the OLM path until the operator updates.

### Disconnected environments

Mirror the `redhat-operators` catalog and its images into the cluster's disconnected registry, then point the Subscription at the mirrored catalog:

```yaml
spec:
  customizedVariables:
    - name: jobsetOperatorChannel
      value: "stable-v1.0"
    - name: jobsetOperatorSource
      value: "my-redhat-operators"
    - name: jobsetOperatorSourceNamespace
      value: "openshift-marketplace"
    - name: jobsetOperatorManagementState
      value: "Managed"
    - name: jobsetOperatorLogLevel
      value: "Normal"
```

cert-manager must also be installed in the disconnected environment.

## Uninstall

Remove the label (or delete the `ManagedClusterAddOn`):

```bash
oc label managedcluster <cluster-name> addon.open-cluster-management.io/jobset-
```

The addon-manager deletes the ManifestWork, which removes the `JobSetOperator` CR, the Subscription, the OperatorGroup and the `openshift-jobset-operator` namespace. OLM does not always remove a CSV and its CRDs when a Subscription is deleted, so check for leftovers:

```bash
oc get csv -A | grep jobset
oc get crd | grep jobset
```

If they remain and you want to remove JobSet completely:

```bash
oc delete jobsetoperator cluster --ignore-not-found
oc delete subscription job-set -n openshift-jobset-operator --ignore-not-found
oc delete csv -n openshift-jobset-operator \
  -l operators.coreos.com/job-set.openshift-jobset-operator --ignore-not-found
oc delete operatorgroup job-set -n openshift-jobset-operator --ignore-not-found
oc delete namespace openshift-jobset-operator --ignore-not-found

oc delete crd jobsets.jobset.x-k8s.io --ignore-not-found
```

Deleting the CRD also deletes all JobSet objects in the cluster.

## Troubleshooting

```bash
# Addon status and ManifestWork
oc get managedclusteraddon -n <cluster-name> jobset-addon -o yaml
oc get manifestwork -n <cluster-name> | grep jobset

# OLM state
oc get subscription -n openshift-jobset-operator job-set -o yaml
oc get installplan -n openshift-jobset-operator
oc get csv -n openshift-jobset-operator
oc get pods -n openshift-jobset-operator

# Operator state
oc get jobsetoperator cluster -o yaml
oc get deployment -n openshift-jobset-operator jobset-controller-manager
oc logs -n openshift-jobset-operator deployment/jobset-operator
```

| Symptom | Cause | Solution |
| ------- | ----- | -------- |
| No `ManagedClusterAddOn` after labeling | No `ManagedClusterSetBinding` in `open-cluster-management` | `clusteradm clusterset bind default --namespace open-cluster-management` |
| Subscription stays `UpgradePending` or CSV never installs | Channel or package is not in the catalog | Check `oc get packagemanifest job-set -n openshift-marketplace` and set `jobsetOperatorChannel` to an available channel |
| ManifestWork fails with `no matches for kind "JobSetOperator"` | OLM has not installed the operator CRD yet | Wait for the CSV to reach `Succeeded`; the work agent retries the CR |
| Operator reports `Degraded` with `please make sure that cert-manager is installed` | cert-manager is missing | Install the Red Hat cert-manager Operator or the cert-manager addon, then wait for the operator to reconcile |
| `jobset-controller-manager` is missing | The `JobSetOperator` CR is missing or not `Managed` | Check `oc get jobsetoperator cluster` and `jobsetOperatorManagementState` |
| Operator pod is `Pending` | No nodes match the operator's scheduling constraints, or the OCP version/architecture is unsupported | Check the CSV's install modes and the pod events in `openshift-jobset-operator` |

## Related

- [JobSet documentation](https://jobset.sigs.k8s.io/)
- [Red Hat JobSet operator](https://github.com/openshift/jobset-operator)
- [OCM AddOnTemplate documentation](https://open-cluster-management.io/concepts/addon/#addontemplate)
- [Helm-based deployment for non-OCP clusters](../README.md)
