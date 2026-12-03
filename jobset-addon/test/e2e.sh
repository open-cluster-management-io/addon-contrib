#!/bin/bash
#
# End-to-end test for jobset-addon.
#   1. Install: build/setup-env.sh --clean --verify creates the hub and spokes
#      (Kubernetes 1.37 with the Workload-Aware Scheduling APIs), installs the
#      addon and runs a sample JobSet on every spoke.
#   2. Reconfigure: a gang-scheduled JobSet is rejected while the
#      JobSetWorkloadAwareSchedulingAPI gate is off. The test then points the
#      first spoke at an AddOnDeploymentConfig whose jobsetHelmValues turns the
#      gate on (controller.featureGates) and checks
#      that Helm reruns by itself (no manual step), the controller restarts with
#      the gate, and the gang JobSet's pods are scheduled through one PodGroup.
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
gate="JobSetWorkloadAwareSchedulingAPI"
was_config="jobset-addon-config-was"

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
  kubectl get deployment jobset-helm-installer -n jobset-system --context "$ctx" \
    -o jsonpath='{.spec.template.metadata.annotations}' | grep -q "${gate}: true"
}

echo "=== 1. Install jobset-addon and run a sample JobSet"
build/setup-env.sh --clean --verify

echo "=== 2. Enable ${gate} on ${cluster} through an AddOnDeploymentConfig"
# Require the gate-specific validation error, so a connection failure or an
# unrelated error is not mistaken for the gate rejecting the JobSet.
if apply_err=$(kubectl apply -f test/was-gang-jobset.yaml --context "$ctx" 2>&1); then
  fail "a JobSet with spec.scheduling was accepted while ${gate} is off"
fi
grep -q "${gate} feature gate is disabled" <<<"$apply_err" \
  || fail "applying the gang JobSet failed for an unexpected reason: ${apply_err}"
echo "Gang JobSet is rejected while the gate is off, as expected"

installer_rs_before=$(kubectl get replicaset -n jobset-system --context "$ctx" \
  -l app.kubernetes.io/name=jobset-helm-installer -o name | sort)

# Copy the default config and turn the gate on through the generic
# jobsetHelmValues variable. A per-cluster config replaces the default one, so
# it has to carry every variable.
kubectl get addondeploymentconfig jobset-addon-config -n open-cluster-management \
  --context "${hubctx}" -o json \
  | jq --arg name "$was_config" --arg values "{controller: {featureGates: {${gate}: true}}}" '
      {apiVersion, kind,
       metadata: {name: $name, namespace: .metadata.namespace},
       spec: (.spec | .customizedVariables |= map(
         if .name == "jobsetHelmValues" then .value = $values else . end))}' \
  | kubectl apply --context "${hubctx}" -f -
kubectl patch managedclusteraddon jobset-addon -n "$cluster" --context "${hubctx}" --type merge \
  -p "{\"spec\":{\"configs\":[{\"group\":\"addon.open-cluster-management.io\",\"resource\":\"addondeploymentconfigs\",\"name\":\"${was_config}\",\"namespace\":\"open-cluster-management\"}]}}"

echo "Waiting for the new configuration to reach ${cluster}"
wait_for "the installer Deployment on ${cluster} to carry the ${gate} config" installer_has_gate
kubectl rollout status deployment/jobset-helm-installer -n jobset-system \
  --timeout="${timeout}s" --context "$ctx"
installer_rs_after=$(kubectl get replicaset -n jobset-system --context "$ctx" \
  -l app.kubernetes.io/name=jobset-helm-installer -o name | sort)
[[ "$installer_rs_after" != "$installer_rs_before" ]] || fail "the installer did not roll out a new revision"

kubectl get configmap jobset-controller-config -n jobset-system --context "$ctx" \
  -o jsonpath='{.data.controller_manager_config\.yaml}' | grep -q "${gate}: true" \
  || fail "Helm did not write ${gate} into the JobSet controller config"
kubectl rollout status deployment/jobset-controller -n jobset-system \
  --timeout="${timeout}s" --context "$ctx"
echo "Helm reran and the controller restarted with ${gate} enabled"

# The webhook can refuse requests briefly while the new controller pod loads
# its serving certificate.
wait_for "the gang JobSet to be accepted on ${cluster}" \
  kubectl apply -f test/was-gang-jobset.yaml --context "$ctx"
kubectl wait jobset jobset-addon-was-test -n default --for=condition=Completed \
  --timeout="${timeout}s" --context "$ctx"
# JobSet deletes the Workload and PodGroup once the JobSet finishes, so check
# the pods instead: every gang member must have been scheduled through the
# same PodGroup.
selector="jobset.sigs.k8s.io/jobset-name=jobset-addon-was-test"
pod_groups=$(kubectl get pods -n default -l "$selector" --context "$ctx" \
  -o jsonpath='{range .items[*]}{.spec.schedulingGroup.podGroupName}{"\n"}{end}')
echo "PodGroups used by the gang pods:"
echo "$pod_groups"
[[ $(grep -c . <<< "$pod_groups") -eq 2 ]] || fail "expected 2 gang pods with a PodGroup, got: ${pod_groups:-none}"
[[ $(sort -u <<< "$pod_groups" | wc -l) -eq 1 ]] || fail "gang pods were not scheduled through one PodGroup"
kubectl delete jobset jobset-addon-was-test -n default --context "$ctx"

echo "=== 3. Remove jobset-addon from ${cluster}"
kubectl label managedcluster "$cluster" addon.open-cluster-management.io/jobset- --context "${hubctx}"

wait_gone "ManagedClusterAddOn jobset-addon in ${cluster}" \
  managedclusteraddon jobset-addon -n "$cluster" --context "${hubctx}"
wait_gone "namespace jobset-system on ${cluster}" \
  namespace jobset-system --context "$ctx"

# Deleting the namespace alone would leave the chart's cluster-scoped objects
# behind, so their absence shows that `helm uninstall` ran.
for obj in clusterrole/jobset-controller \
           validatingwebhookconfiguration/jobset-validating-webhook-configuration \
           mutatingwebhookconfiguration/jobset-mutating-webhook-configuration; do
  absent "$obj" --context "$ctx" ||
    fail "${obj} still exists on ${cluster}; the Helm release was not uninstalled"
done

kubectl get crd jobsets.jobset.x-k8s.io --context "$ctx" >/dev/null 2>&1 \
  || fail "the JobSet CRD was removed from ${cluster}; it should be kept on uninstall"

echo "=== PASS"
