SHELL := /bin/bash

HUB ?= hub
SPOKES ?= cluster1
export HUB SPOKES

# Refresh the installer's rerun annotations after editing the Helm values files
# in deploy/addontemplate.yaml.
update:
	python3 -I hack/update-values-checksum.py
.PHONY: update

# Check the rerun annotations are current and the scripts and manifests are valid.
verify:
	python3 -I hack/update-values-checksum.py --check
	shellcheck build/setup-env.sh test/e2e.sh
	kubectl kustomize deploy >/dev/null
	kubectl kustomize deploy-ocp >/dev/null
.PHONY: verify

# Create kind hub + spoke clusters, install OCM and lws-addon, and run a
# sample LeaderWorkerSet on every spoke.
setup-env:
	build/setup-env.sh --verify
.PHONY: setup-env

# Same as setup-env, but deletes existing clusters with the same names first.
setup-env-clean:
	build/setup-env.sh --clean --verify
.PHONY: setup-env-clean

# Delete the kind clusters created by setup-env.
clean-env:
	@for cluster in $(HUB) $(SPOKES); do kind delete cluster --name $$cluster; done
.PHONY: clean-env

# No Go code or chart of its own: the unit test checks the scripts, manifests
# and rerun annotations (same as verify).
test-unit: verify
.PHONY: test-unit

test-integration:
	@echo "No integration tests for lws-addon"
.PHONY: test-integration

test-chart:
	@echo "No Helm chart in lws-addon; the upstream chart is covered by test-e2e"
.PHONY: test-chart

# End-to-end test: fresh clusters, install + sample LeaderWorkerSet, enable the
# WorkloadAwareScheduling gate through an AddOnDeploymentConfig, then
# uninstall checks.
test-e2e:
	test/e2e.sh
.PHONY: test-e2e

# Print state from the hub and spokes; used by CI when the e2e test fails.
dump-env:
	-kubectl get managedclusters,managedclusteraddons -A --context kind-$(HUB)
	-kubectl get manifestworks -A -o yaml --context kind-$(HUB)
	-@for cluster in $(SPOKES); do \
		echo "=== $$cluster"; \
		kubectl get all -n lws-system --context kind-$$cluster; \
		kubectl logs deployment/lws-helm-installer -c helm-install -n lws-system --context kind-$$cluster; \
		kubectl logs deployment/lws-controller-manager -n lws-system --context kind-$$cluster; \
		kubectl get events -n lws-system --sort-by=.lastTimestamp --context kind-$$cluster; \
	done
.PHONY: dump-env
