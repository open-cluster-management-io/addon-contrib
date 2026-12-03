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

# Create kind hub + spoke clusters, install OCM and jobset-addon, and run a
# sample JobSet on every spoke.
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

# End-to-end test: fresh clusters, install + sample JobSet, enable the
# JobSetWorkloadAwareSchedulingAPI gate through an AddOnDeploymentConfig, then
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
		kubectl get all -n jobset-system --context kind-$$cluster; \
		kubectl logs deployment/jobset-helm-installer -c helm-install -n jobset-system --context kind-$$cluster; \
		kubectl logs deployment/jobset-controller -n jobset-system --context kind-$$cluster; \
		kubectl get events -n jobset-system --sort-by=.lastTimestamp --context kind-$$cluster; \
	done
.PHONY: dump-env
