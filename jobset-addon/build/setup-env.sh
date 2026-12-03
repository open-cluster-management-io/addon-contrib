#!/bin/bash
#
# Bootstrap a local OCM environment with kind and install jobset-addon:
#   1. Create a hub cluster and one or more spoke clusters
#   2. Install the OCM hub and join the spokes to it
#   3. Install jobset-addon on the hub and enable it on every spoke
#   4. Wait until the JobSet controller is running on every spoke
#
# Requirements: kind, kubectl, clusteradm and a container runtime for kind.
#
# Usage: build/setup-env.sh [--clean] [--verify]
#   --clean   delete existing clusters with the same names first
#   --verify  run a sample JobSet on each spoke after the install
#
# Environment variables:
#   HUB              hub cluster name (default: hub)
#   SPOKES           space-separated spoke cluster names (default: "cluster1")
#   KIND_NODE_IMAGE    kind node image (default: kind's default image)
#   SPOKE_KIND_CONFIG  kind config file for the spoke clusters (default: none),
#                      e.g. test/kind-config-was.yaml to enable Workload-Aware
#                      Scheduling APIs
#   TIMEOUT            seconds to wait for each step (default: 300)

set -euo pipefail

# Resolve before changing directory, so relative paths work from the caller.
spoke_kind_config=""
if [[ -n "${SPOKE_KIND_CONFIG:-}" ]]; then
  spoke_kind_config=$(realpath "${SPOKE_KIND_CONFIG}")
fi

cd "$(dirname "${BASH_SOURCE[0]}")"

CLEAN=false
VERIFY=false
while [[ $# -gt 0 ]]; do
  case $1 in
    --clean)
      CLEAN=true
      shift
      ;;
    --verify)
      VERIFY=true
      shift
      ;;
    *)
      echo "Unknown option: $1"
      echo "Usage: $0 [--clean] [--verify]"
      exit 1
      ;;
  esac
done

hub=${HUB:-hub}
read -r -a spokes <<< "${SPOKES:-cluster1}"
timeout=${TIMEOUT:-300}
hubctx="kind-${hub}"
addon_label="addon.open-cluster-management.io/jobset"

kind_args=()
if [[ -n "${KIND_NODE_IMAGE:-}" ]]; then
  kind_args+=(--image "${KIND_NODE_IMAGE}")
fi

# retry <description> <command...>: run the command until it succeeds or the
# timeout passes. Used for objects that do not exist yet, where `kubectl wait`
# would fail immediately.
retry() {
  local desc=$1
  shift
  local start
  start=$(date +%s)
  until "$@" >/dev/null 2>&1; do
    if (( $(date +%s) - start >= timeout )); then
      echo "ERROR: timed out after ${timeout}s waiting for ${desc}"
      return 1
    fi
    sleep 5
  done
}

check_tools() {
  local missing=()
  for tool in kind kubectl clusteradm; do
    command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
  done
  if (( ${#missing[@]} > 0 )); then
    echo "ERROR: missing required tools: ${missing[*]}"
    exit 1
  fi
}

create_clusters() {
  if [[ "$CLEAN" == "true" ]]; then
    echo "Deleting existing clusters due to --clean flag..."
    for cluster in "${hub}" "${spokes[@]}"; do
      kind delete cluster --name "$cluster" || true
    done
  fi

  for cluster in "${hub}" "${spokes[@]}"; do
    if kind get clusters 2>/dev/null | grep -qx "$cluster"; then
      echo "kind cluster ${cluster} already exists, reusing it"
      continue
    fi
    local args=("${kind_args[@]}")
    if [[ "$cluster" != "$hub" && -n "$spoke_kind_config" ]]; then
      args+=(--config "$spoke_kind_config")
    fi
    echo "Create kind cluster ${cluster}"
    kind create cluster --name "$cluster" "${args[@]}" --wait 120s
  done
}

setup_ocm() {
  echo "Initialize the OCM hub on ${hub}"
  clusteradm init --wait --context "${hubctx}"

  local joincmd
  joincmd=$(clusteradm get token --context "${hubctx}" | grep clusteradm)

  for cluster in "${spokes[@]}"; do
    if kubectl get managedcluster "$cluster" --context "${hubctx}" >/dev/null 2>&1; then
      echo "Spoke ${cluster} is already registered with the hub"
      continue
    fi
    echo "Join spoke ${cluster} to the hub"
    eval "${joincmd//<cluster_name>/${cluster}} --force-internal-endpoint-lookup --wait --context kind-${cluster}"
  done

  local cluster_list
  cluster_list=$(IFS=,; echo "${spokes[*]}")
  echo "Accept spokes: ${cluster_list}"
  clusteradm accept --clusters "${cluster_list}" --wait --context "${hubctx}"

  for cluster in "${spokes[@]}"; do
    kubectl wait managedcluster "$cluster" --for=condition=ManagedClusterConditionAvailable \
      --timeout="${timeout}s" --context "${hubctx}"
  done

  # The addon's Placement lives in open-cluster-management, so the cluster set
  # the spokes belong to must be bound to that namespace.
  echo "Bind the default cluster set to open-cluster-management"
  retry "the default ManagedClusterSet" kubectl get managedclusterset default --context "${hubctx}"
  clusteradm clusterset bind default --namespace open-cluster-management --context "${hubctx}"

  kubectl get managedclusters --context "${hubctx}"
}

install_jobset_addon() {
  echo "Install jobset-addon on the hub"
  kubectl apply -k ../deploy --context "${hubctx}"

  for cluster in "${spokes[@]}"; do
    echo "Enable jobset-addon on ${cluster}"
    kubectl label managedcluster "$cluster" "${addon_label}=enabled" --overwrite --context "${hubctx}"
  done
}

wait_for_jobset() {
  for cluster in "${spokes[@]}"; do
    local ctx="kind-${cluster}"

    echo "Waiting for ManagedClusterAddOn jobset-addon in ${cluster}"
    retry "ManagedClusterAddOn jobset-addon in ${cluster}" \
      kubectl get managedclusteraddon jobset-addon -n "$cluster" --context "${hubctx}"
    kubectl wait managedclusteraddon jobset-addon -n "$cluster" --for=condition=Available \
      --timeout="${timeout}s" --context "${hubctx}"

    # The addon reports Available only once the installer Deployment is
    # Available, i.e. after `helm upgrade --install --wait` succeeded.
    echo "Waiting for the Helm installer on ${cluster}"
    if ! kubectl rollout status deployment/jobset-helm-installer -n jobset-system \
        --timeout="${timeout}s" --context "$ctx"; then
      echo "ERROR: Helm installer did not finish on ${cluster}. Logs:"
      kubectl logs deployment/jobset-helm-installer -c helm-install -n jobset-system --context "$ctx" || true
      exit 1
    fi

    echo "Waiting for the JobSet controller on ${cluster}"
    kubectl wait deployment jobset-controller -n jobset-system --for=condition=Available \
      --timeout="${timeout}s" --context "$ctx"
  done
}

verify_jobset() {
  for cluster in "${spokes[@]}"; do
    local ctx="kind-${cluster}"
    echo "Run a sample JobSet on ${cluster}"
    kubectl delete jobset jobset-addon-smoke-test -n default --ignore-not-found --wait --context "$ctx"
    # The webhook can reject requests for a few seconds after the controller
    # reports Available, while its serving certificate is being loaded.
    retry "the JobSet webhook on ${cluster}" \
      kubectl apply -f smoke-test-jobset.yaml --context "$ctx"
    kubectl wait jobset jobset-addon-smoke-test -n default --for=condition=Completed \
      --timeout="${timeout}s" --context "$ctx"
    kubectl delete jobset jobset-addon-smoke-test -n default --context "$ctx"
  done
}

check_tools
create_clusters
setup_ocm
install_jobset_addon
wait_for_jobset
if [[ "$VERIFY" == "true" ]]; then
  verify_jobset
fi

echo ""
echo "JobSet is installed on: ${spokes[*]}"
echo "  Hub context:    ${hubctx}"
echo "  Addon status:   kubectl get managedclusteraddon -A --context ${hubctx}"
echo "  Controller:     kubectl get deploy -n jobset-system --context kind-${spokes[0]}"
