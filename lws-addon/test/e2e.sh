#!/bin/bash
#
# End-to-end test for lws-addon.
#   1. Install: build/setup-env.sh --clean --verify creates the hub and spokes
#      (Kubernetes 1.37 with the Workload-Aware Scheduling APIs), installs the
#      addon and runs a sample LeaderWorkerSet on every spoke.
#   2. Reconfigure: a gang-scheduled LeaderWorkerSet is rejected while the
#      WorkloadAwareScheduling gate is off. The test then points the first
#      spoke at an AddOnDeploymentConfig whose lwsHelmValues turns the gate on
#      and selects the kubernetes scheduler provider, and checks that Helm
#      reruns by itself (no manual step), the controller restarts with the new
#      config, and the gang LeaderWorkerSet's pods are scheduled through one
#      PodGroup.
#   3. Uninstall: removes the addon from the first spoke and checks that the
#      pre-delete hook uninstalled the Helm release and that the CRD was kept.
#
# Uses the same HUB, SPOKES, TIMEOUT variables as build/setup-env.sh.
# KIND_NODE_IMAGE defaults to kindest/node:v1.37.0 and SPOKE_KIND_CONFIG to
# test/kind-config-was.yaml.

cd "$(dirname "${BASH_SOURCE[0]}")/.."

set -euo pipefail

hub=${HUB:-hub}
read -r -a spokes <<< "${SPOKES:-cluster1}"
timeout=${TIMEOUT:-300}
hubctx="kind-${hub}"
export KIND_NODE_IMAGE=${KIND_NODE_IMAGE:-kindest/node:v1.37.0}
export SPOKE_KIND_CONFIG=${SPOKE_KIND_CONFIG:-test/kind-config-was.yaml}

cluster=${spokes[0]}
ctx="kind-${cluster}"
gate="WorkloadAwareScheduling"
was_config="lws-addon-config-was"
was_values="{featureGates: {${gate}: true}, gangSchedulingManagement: {schedulerProvider: kubernetes}}"

fail() {
  echo "FAIL: $*"
  exit 1
}

# wait_for <description> <command...>: wait until the command succeeds.
wait_for() {
  local desc=$1
  shift
  local start
  start=$(date +%s)
  until "$@" >/dev/null 2>&1; do
    (( $(date +%s) - start < timeout )) || fail "timed out after ${timeout}s waiting for ${desc}"
    sleep 5
  done
}

# absent <kubectl get args...>: succeed only if the API server confirmed the
# object does not exist. A failed read (e.g. a transient connection error) is
# not treated as absence.
absent() {
  local out
  out=$(kubectl get "$@" --ignore-not-found -o name 2>/dev/null) || return 1
  [[ -z "$out" ]]
}

# wait_gone <description> <kubectl get args...>: wait until absent succeeds.
wait_gone() {
  local desc=$1
  shift
  local start
  start=$(date +%s)
  until absent "$@"; do
    (( $(date +%s) - start < timeout )) || fail "${desc} still exists after ${timeout}s"
    sleep 5
  done
}

installer_has_gate() {
  kubectl get deployment lws-helm-installer -n lws-system --context "$ctx" \
    -o jsonpath='{.spec.template.metadata.annotations}' | grep -q "${gate}: true"
}

echo "=== 1. Install lws-addon and run a sample LeaderWorkerSet"
build/setup-env.sh --clean --verify

echo "=== 2. Enable ${gate} on ${cluster} through an AddOnDeploymentConfig"
if out=$(kubectl apply -f test/was-gang-lws.yaml --context "$ctx" 2>&1); then
  fail "a LeaderWorkerSet with spec.scheduling was accepted while ${gate} is off"
fi
grep -q "requires the ${gate} feature gate" <<< "$out" \
  || fail "gang LeaderWorkerSet was rejected for an unexpected reason: ${out}"
echo "Gang LeaderWorkerSet is rejected while the gate is off, as expected"

installer_rs_before=$(kubectl get replicaset -n lws-system --context "$ctx" \
  -l app.kubernetes.io/name=lws-helm-installer -o name | sort)

# Copy the default config and turn the gate on through the generic
# lwsHelmValues variable. A per-cluster config replaces the default one, so it
# has to carry every variable.
kubectl get addondeploymentconfig lws-addon-config -n open-cluster-management \
  --context "${hubctx}" -o json \
  | jq --arg name "$was_config" --arg values "$was_values" '
      {apiVersion, kind,
       metadata: {name: $name, namespace: .metadata.namespace},
       spec: (.spec | .customizedVariables |= map(
         if .name == "lwsHelmValues" then .value = $values else . end))}' \
  | kubectl apply --context "${hubctx}" -f -
kubectl patch managedclusteraddon lws-addon -n "$cluster" --context "${hubctx}" --type merge \
  -p "{\"spec\":{\"configs\":[{\"group\":\"addon.open-cluster-management.io\",\"resource\":\"addondeploymentconfigs\",\"name\":\"${was_config}\",\"namespace\":\"open-cluster-management\"}]}}"

echo "Waiting for the new configuration to reach ${cluster}"
wait_for "the installer Deployment on ${cluster} to carry the ${gate} config" installer_has_gate
kubectl rollout status deployment/lws-helm-installer -n lws-system \
  --timeout="${timeout}s" --context "$ctx"
installer_rs_after=$(kubectl get replicaset -n lws-system --context "$ctx" \
  -l app.kubernetes.io/name=lws-helm-installer -o name | sort)
[[ "$installer_rs_after" != "$installer_rs_before" ]] || fail "the installer did not roll out a new revision"

manager_config=$(kubectl get configmap lws-manager-config -n lws-system --context "$ctx" \
  -o jsonpath='{.data.controller_manager_config\.yaml}')
grep -q "${gate}: true" <<< "$manager_config" \
  || fail "Helm did not write ${gate} into the LWS controller config"
grep -q "schedulerProvider: kubernetes" <<< "$manager_config" \
  || fail "Helm did not write the kubernetes scheduler provider into the LWS controller config"
kubectl rollout status deployment/lws-controller-manager -n lws-system \
  --timeout="${timeout}s" --context "$ctx"
echo "Helm reran and the controller restarted with ${gate} enabled"

# The webhook can refuse requests briefly while the new controller pod loads
# its serving certificate.
wait_for "the gang LeaderWorkerSet to be accepted on ${cluster}" \
  kubectl apply -f test/was-gang-lws.yaml --context "$ctx"
kubectl wait leaderworkerset lws-addon-was-test -n default \
  --for=jsonpath='{.status.readyReplicas}'=1 --timeout="${timeout}s" --context "$ctx"

# LWS keeps the Workload and PodGroup while the LeaderWorkerSet exists, and
# every gang member (leader and worker) must be scheduled through the same
# PodGroup.
selector="leaderworkerset.sigs.k8s.io/name=lws-addon-was-test"
kubectl get workloads.scheduling.k8s.io,podgroups.scheduling.k8s.io -n default \
  -l "$selector" --context "$ctx"
[[ $(kubectl get workloads.scheduling.k8s.io -n default -l "$selector" --context "$ctx" -o name | wc -l) -eq 1 ]] \
  || fail "expected LWS to create 1 Workload"
pod_groups=$(kubectl get pods -n default -l "$selector" --context "$ctx" \
  -o jsonpath='{range .items[*]}{.spec.schedulingGroup.podGroupName}{"\n"}{end}')
echo "PodGroups used by the gang pods:"
echo "$pod_groups"
[[ $(grep -c . <<< "$pod_groups") -eq 2 ]] || fail "expected 2 gang pods with a PodGroup, got: ${pod_groups:-none}"
[[ $(sort -u <<< "$pod_groups" | wc -l) -eq 1 ]] || fail "gang pods were not scheduled through one PodGroup"
kubectl delete leaderworkerset lws-addon-was-test -n default --wait --context "$ctx"

echo "=== 3. Remove lws-addon from ${cluster}"
kubectl label managedcluster "$cluster" addon.open-cluster-management.io/lws- --context "${hubctx}"

wait_gone "ManagedClusterAddOn lws-addon in ${cluster}" \
  managedclusteraddon lws-addon -n "$cluster" --context "${hubctx}"
wait_gone "namespace lws-system on ${cluster}" \
  namespace lws-system --context "$ctx"

# Deleting the namespace alone would leave the chart's cluster-scoped objects
# behind, so their absence shows that `helm uninstall` ran.
for obj in clusterrole/lws-manager-role \
           validatingwebhookconfiguration/lws-validating-webhook-configuration \
           mutatingwebhookconfiguration/lws-mutating-webhook-configuration; do
  absent "$obj" --context "$ctx" ||
    fail "${obj} still exists on ${cluster}; the Helm release was not uninstalled"
done

kubectl get crd leaderworkersets.leaderworkerset.x-k8s.io --context "$ctx" >/dev/null 2>&1 \
  || fail "the LeaderWorkerSet CRD was removed from ${cluster}; it should be kept on uninstall"

echo "=== PASS"
