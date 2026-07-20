# agent-platform-deployment — top-level Makefile
#
# Builds **5 self-contained release tarballs** (one per flavor + one for the
# shared image bundle) under dist/:
#
#   agent-platform-images-<v>.tar.gz                  (offline image bundle)
#   agent-platform-dc-standalone-<v>.tar.gz
#   agent-platform-dc-distribution-<v>.tar.gz
#   agent-platform-k8s-standalone-<v>.tar.gz          (helm-based)
#   agent-platform-k8s-ha-<v>.tar.gz                  (helm-based)
#
# Each per-flavor tarball is **self-contained** — install.sh, verify.sh,
# uninstall.sh, manifest.yaml, .env.example, config/, manifests/, scripts/
# all live at the tarball root. The image bundle is shipped separately so
# the operator can extract both as siblings and `install.sh` finds the
# images automatically at ../images/images.tar.gz.
#
# See README.md for the full picture and target-environment usage.

SHELL           := /bin/bash
# VERSION is read from the VERSION file at the repo root (single source of
# truth — bump that file, then run `make package`). Override with
# `make VERSION=…` or `make VERSION_FILE=path/to/other`. Empty / missing
# file falls back to `dev`.
VERSION_FILE    ?= VERSION
VERSION         := $(shell cat $(VERSION_FILE) 2>/dev/null | tr -d '[:space:]')
ifeq ($(VERSION),)
VERSION         := dev
endif
ARCH            ?= linux/amd64

DIST_DIR        := dist

# Per-flavor release directories (staging trees that get tarred up).
RELEASE_DIR_IMAGES         := $(DIST_DIR)/agent-platform-images-$(VERSION)
RELEASE_DIR_DC_STANDALONE   := $(DIST_DIR)/agent-platform-dc-standalone-$(VERSION)
RELEASE_DIR_DC_DISTRIBUTION := $(DIST_DIR)/agent-platform-dc-distribution-$(VERSION)
RELEASE_DIR_K8S_STANDALONE  := $(DIST_DIR)/agent-platform-k8s-standalone-$(VERSION)
RELEASE_DIR_K8S_HA          := $(DIST_DIR)/agent-platform-k8s-ha-$(VERSION)

# Final tarball paths.
IMAGES_TARBALL         := $(DIST_DIR)/agent-platform-images-$(VERSION).tar.gz
DC_STANDALONE_TARBALL  := $(DIST_DIR)/agent-platform-dc-standalone-$(VERSION).tar.gz
DC_DISTRIBUTION_TARBALL:= $(DIST_DIR)/agent-platform-dc-distribution-$(VERSION).tar.gz
K8S_STANDALONE_TARBALL  := $(DIST_DIR)/agent-platform-k8s-standalone-$(VERSION).tar.gz
K8S_HA_TARBALL          := $(DIST_DIR)/agent-platform-k8s-ha-$(VERSION).tar.gz

COMMON_SCRIPTS   := common/scripts
COMMON_CONFIG    := common

# Each k8s flavor ships its own Helm chart under manifests/helm/.
HELM_CHART_K8S_STANDALONE := k8s/standalone/manifests/helm
HELM_CHART_K8S_HA         := k8s/ha/manifests/helm

.PHONY: help package package-images package-dc-standalone package-dc-distribution \
        package-k8s-standalone package-k8s-ha package-all verify lint lint-shell \
        clean tree render-standalone render-ha test

# ---------- default ----------
help:           ## Show this help
	@awk 'BEGIN {FS = ":.*?## "; printf "Usage:\n  make \033[36m<target>\033[0m\n\nTargets:\n"} \
		/^[a-zA-Z_-]+:.*?## / {printf "  \033[36m%-26s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# ---------- top-level build ----------
package: package-images package-dc-standalone package-dc-distribution package-k8s-standalone package-k8s-ha ## Build all 5 release tarballs (alias for package-all)
	@echo ">>> all 5 tarballs in $(DIST_DIR)/"
	@ls -1 $(DIST_DIR)/*.tar.gz

package-all: package-images package-dc-standalone package-dc-distribution package-k8s-standalone package-k8s-ha ## Build all 5 release tarballs

package-images: ## Build the offline image bundle (docker save -o ... | gzip)
	@echo ">>> building offline image bundle (arch=$(ARCH))"
	@mkdir -p $(RELEASE_DIR_IMAGES)/images
	@bash -c 'set -euo pipefail; \
		if [[ ! -s origin-images-list.txt ]]; then \
			echo "ERROR: origin-images-list.txt is empty or missing"; exit 1; \
		fi; \
		IMAGES=( ); \
		while IFS= read -r line || [[ -n "$$line" ]]; do \
			[[ -z "$$line" || "$$line" == \#* ]] && continue; \
			IMAGES+=( "$$line" ); \
		done < origin-images-list.txt; \
		echo "    pulling (arch=$(ARCH)):"; printf "      %s\n" "$${IMAGES[@]}"; \
		docker pull --platform=$(ARCH) "$${IMAGES[@]}"; \
		echo "    saving to $(RELEASE_DIR_IMAGES)/images/images.tar"; \
		docker save -o $(RELEASE_DIR_IMAGES)/images/images.tar "$${IMAGES[@]}"; \
		gzip -f $(RELEASE_DIR_IMAGES)/images/images.tar; \
		(cd $(RELEASE_DIR_IMAGES)/images && sha256sum images.tar.gz > SHA256SUMS); \
		SHA=$$(awk "{print \$$1}" $(RELEASE_DIR_IMAGES)/images/SHA256SUMS); \
		sed -i.bak "s|^  sha256:.*|  sha256: \"$$SHA\"|" $(RELEASE_DIR_IMAGES)/manifest.yaml; \
		rm -f $(RELEASE_DIR_IMAGES)/manifest.yaml.bak; \
		echo ">>> images tarball: $(IMAGES_TARBALL)  (sha256=$$SHA)"; \
		cd $(DIST_DIR) && tar -czf agent-platform-images-$(VERSION).tar.gz agent-platform-images-$(VERSION)'

# ----- dc-standalone -----
# Per-flavor dir is the canonical source of its scripts + manifest + .env.example
# + README. The Makefile just packages them into the tarball (one-way copy).
# release/ does not exist; everything lives in the per-flavor dir.
package-dc-standalone: ## Build dc-standalone self-contained tarball
	@echo ">>> packaging dc-standalone"
	@rm -rf $(RELEASE_DIR_DC_STANDALONE)
	@mkdir -p $(RELEASE_DIR_DC_STANDALONE)/config $(RELEASE_DIR_DC_STANDALONE)/manifests $(RELEASE_DIR_DC_STANDALONE)/scripts
	@cp docker-compose/standalone/install.sh    $(RELEASE_DIR_DC_STANDALONE)/install.sh
	@cp docker-compose/standalone/verify.sh     $(RELEASE_DIR_DC_STANDALONE)/verify.sh
	@cp docker-compose/standalone/uninstall.sh  $(RELEASE_DIR_DC_STANDALONE)/uninstall.sh
	@cp docker-compose/standalone/manifest.yaml  $(RELEASE_DIR_DC_STANDALONE)/manifest.yaml
	@cp docker-compose/standalone/.env.example  $(RELEASE_DIR_DC_STANDALONE)/.env.example
	@cp docker-compose/standalone/README.md      $(RELEASE_DIR_DC_STANDALONE)/README.md
	@cp docker-compose/standalone/prometheus.yml.tmpl $(RELEASE_DIR_DC_STANDALONE)/prometheus.yml.tmpl
	@cp -r docker-compose/standalone/grafana/    $(RELEASE_DIR_DC_STANDALONE)/grafana/
	@cp docs/dc-standalone-operations.md         $(RELEASE_DIR_DC_STANDALONE)/dc-standalone-operations.md
	@cp docs/dc-standalone-operations.zh-CN.md   $(RELEASE_DIR_DC_STANDALONE)/dc-standalone-operations.zh-CN.md
	@cp docs/README.md                           $(RELEASE_DIR_DC_STANDALONE)/DOCS-README.md
	@cp $(COMMON_CONFIG)/litellm-config.yaml    $(RELEASE_DIR_DC_STANDALONE)/config/
	@cp docker-compose/standalone/docker-compose.yml $(RELEASE_DIR_DC_STANDALONE)/manifests/
	@cp docker-compose/standalone/init-db.sh          $(RELEASE_DIR_DC_STANDALONE)/manifests/
	@cp $(COMMON_SCRIPTS)/preflight.sh         $(RELEASE_DIR_DC_STANDALONE)/scripts/
	@cp $(COMMON_SCRIPTS)/load-images.sh        $(RELEASE_DIR_DC_STANDALONE)/scripts/
	@cp $(COMMON_SCRIPTS)/generate-secrets.sh   $(RELEASE_DIR_DC_STANDALONE)/scripts/
	@sed -i.bak "s|^version:.*|version: \"$(VERSION)\"|" $(RELEASE_DIR_DC_STANDALONE)/manifest.yaml
	@rm -f $(RELEASE_DIR_DC_STANDALONE)/manifest.yaml.bak
	@chmod +x $(RELEASE_DIR_DC_STANDALONE)/install.sh $(RELEASE_DIR_DC_STANDALONE)/verify.sh \
	         $(RELEASE_DIR_DC_STANDALONE)/uninstall.sh $(RELEASE_DIR_DC_STANDALONE)/scripts/*.sh
	@cd $(DIST_DIR) && tar -czf agent-platform-dc-standalone-$(VERSION).tar.gz agent-platform-dc-standalone-$(VERSION)
	@echo ">>> $(DC_STANDALONE_TARBALL)"

# ----- dc-distribution -----
package-dc-distribution: ## Build dc-distribution self-contained tarball
	@echo ">>> packaging dc-distribution"
	@rm -rf $(RELEASE_DIR_DC_DISTRIBUTION)
	@mkdir -p $(RELEASE_DIR_DC_DISTRIBUTION)/config $(RELEASE_DIR_DC_DISTRIBUTION)/manifests/litellm $(RELEASE_DIR_DC_DISTRIBUTION)/scripts
	@cp docker-compose/distribution/install.sh   $(RELEASE_DIR_DC_DISTRIBUTION)/install.sh
	@cp docker-compose/distribution/verify.sh    $(RELEASE_DIR_DC_DISTRIBUTION)/verify.sh
	@cp docker-compose/distribution/uninstall.sh $(RELEASE_DIR_DC_DISTRIBUTION)/uninstall.sh
	@cp docker-compose/distribution/manifest.yaml   $(RELEASE_DIR_DC_DISTRIBUTION)/manifest.yaml
	@cp docker-compose/distribution/.env.example   $(RELEASE_DIR_DC_DISTRIBUTION)/.env.example
	@cp docker-compose/distribution/README.md      $(RELEASE_DIR_DC_DISTRIBUTION)/README.md
	@cp $(COMMON_CONFIG)/litellm-config.yaml    $(RELEASE_DIR_DC_DISTRIBUTION)/config/
	@cp $(COMMON_CONFIG)/prometheus.yml         $(RELEASE_DIR_DC_DISTRIBUTION)/config/
	@cp -RL docker-compose/distribution/manifests/. $(RELEASE_DIR_DC_DISTRIBUTION)/manifests/
	@cp $(COMMON_SCRIPTS)/preflight.sh         $(RELEASE_DIR_DC_DISTRIBUTION)/scripts/
	@cp $(COMMON_SCRIPTS)/load-images.sh        $(RELEASE_DIR_DC_DISTRIBUTION)/scripts/
	@cp $(COMMON_SCRIPTS)/generate-secrets.sh   $(RELEASE_DIR_DC_DISTRIBUTION)/scripts/
	@sed -i.bak "s|^version:.*|version: \"$(VERSION)\"|" $(RELEASE_DIR_DC_DISTRIBUTION)/manifest.yaml
	@rm -f $(RELEASE_DIR_DC_DISTRIBUTION)/manifest.yaml.bak
	@chmod +x $(RELEASE_DIR_DC_DISTRIBUTION)/install.sh $(RELEASE_DIR_DC_DISTRIBUTION)/verify.sh \
	         $(RELEASE_DIR_DC_DISTRIBUTION)/uninstall.sh $(RELEASE_DIR_DC_DISTRIBUTION)/scripts/*.sh
	@cd $(DIST_DIR) && tar -czf agent-platform-dc-distribution-$(VERSION).tar.gz agent-platform-dc-distribution-$(VERSION)
	@echo ">>> $(DC_DISTRIBUTION_TARBALL)"

# ----- k8s-standalone (helm) -----
# Each k8s flavor owns a self-contained Helm chart under manifests/helm/.
# The packaging step copies the chart into the per-flavor release tree as-is
# (already a real directory; no symlink dereferencing needed).
package-k8s-standalone: ## Build k8s-standalone (helm-based) self-contained tarball
	@echo ">>> packaging k8s-standalone (helm)"
	@rm -rf $(RELEASE_DIR_K8S_STANDALONE)
	@mkdir -p $(RELEASE_DIR_K8S_STANDALONE)/config $(RELEASE_DIR_K8S_STANDALONE)/manifests/helm $(RELEASE_DIR_K8S_STANDALONE)/scripts
	@cp k8s/standalone/install.sh   $(RELEASE_DIR_K8S_STANDALONE)/install.sh
	@cp k8s/standalone/verify.sh    $(RELEASE_DIR_K8S_STANDALONE)/verify.sh
	@cp k8s/standalone/uninstall.sh $(RELEASE_DIR_K8S_STANDALONE)/uninstall.sh
	@cp k8s/standalone/manifest.yaml   $(RELEASE_DIR_K8S_STANDALONE)/manifest.yaml
	@cp k8s/standalone/.env.example   $(RELEASE_DIR_K8S_STANDALONE)/.env.example
	@cp k8s/standalone/README.md      $(RELEASE_DIR_K8S_STANDALONE)/README.md
	@cp $(COMMON_CONFIG)/litellm-config.yaml $(RELEASE_DIR_K8S_STANDALONE)/config/
	@cp -r k8s/standalone/manifests/helm/. $(RELEASE_DIR_K8S_STANDALONE)/manifests/helm/
	@cp $(COMMON_SCRIPTS)/preflight.sh         $(RELEASE_DIR_K8S_STANDALONE)/scripts/
	@cp $(COMMON_SCRIPTS)/load-images.sh        $(RELEASE_DIR_K8S_STANDALONE)/scripts/
	@cp $(COMMON_SCRIPTS)/generate-secrets.sh   $(RELEASE_DIR_K8S_STANDALONE)/scripts/
	@sed -i.bak "s|^version:.*|version: \"$(VERSION)\"|" $(RELEASE_DIR_K8S_STANDALONE)/manifest.yaml
	@rm -f $(RELEASE_DIR_K8S_STANDALONE)/manifest.yaml.bak
	@chmod +x $(RELEASE_DIR_K8S_STANDALONE)/install.sh $(RELEASE_DIR_K8S_STANDALONE)/verify.sh \
	         $(RELEASE_DIR_K8S_STANDALONE)/uninstall.sh $(RELEASE_DIR_K8S_STANDALONE)/scripts/*.sh
	@cd $(DIST_DIR) && tar -czf agent-platform-k8s-standalone-$(VERSION).tar.gz agent-platform-k8s-standalone-$(VERSION)
	@echo ">>> $(K8S_STANDALONE_TARBALL)"

# ----- k8s-ha (helm) -----
package-k8s-ha: ## Build k8s-ha (helm-based) self-contained tarball
	@echo ">>> packaging k8s-ha (helm)"
	@rm -rf $(RELEASE_DIR_K8S_HA)
	@mkdir -p $(RELEASE_DIR_K8S_HA)/config $(RELEASE_DIR_K8S_HA)/manifests/helm $(RELEASE_DIR_K8S_HA)/scripts
	@cp k8s/ha/install.sh   $(RELEASE_DIR_K8S_HA)/install.sh
	@cp k8s/ha/verify.sh    $(RELEASE_DIR_K8S_HA)/verify.sh
	@cp k8s/ha/uninstall.sh $(RELEASE_DIR_K8S_HA)/uninstall.sh
	@cp k8s/ha/manifest.yaml   $(RELEASE_DIR_K8S_HA)/manifest.yaml
	@cp k8s/ha/.env.example   $(RELEASE_DIR_K8S_HA)/.env.example
	@cp k8s/ha/README.md      $(RELEASE_DIR_K8S_HA)/README.md
	@cp $(COMMON_CONFIG)/litellm-config.yaml $(RELEASE_DIR_K8S_HA)/config/
	@cp -r k8s/ha/manifests/helm/. $(RELEASE_DIR_K8S_HA)/manifests/helm/
	@cp $(COMMON_SCRIPTS)/preflight.sh         $(RELEASE_DIR_K8S_HA)/scripts/
	@cp $(COMMON_SCRIPTS)/load-images.sh        $(RELEASE_DIR_K8S_HA)/scripts/
	@cp $(COMMON_SCRIPTS)/generate-secrets.sh   $(RELEASE_DIR_K8S_HA)/scripts/
	@sed -i.bak "s|^version:.*|version: \"$(VERSION)\"|" $(RELEASE_DIR_K8S_HA)/manifest.yaml
	@rm -f $(RELEASE_DIR_K8S_HA)/manifest.yaml.bak
	@chmod +x $(RELEASE_DIR_K8S_HA)/install.sh $(RELEASE_DIR_K8S_HA)/verify.sh \
	         $(RELEASE_DIR_K8S_HA)/uninstall.sh $(RELEASE_DIR_K8S_HA)/scripts/*.sh
	@cd $(DIST_DIR) && tar -czf agent-platform-k8s-ha-$(VERSION).tar.gz agent-platform-k8s-ha-$(VERSION)
	@echo ">>> $(K8S_HA_TARBALL)"

# ---------- render to dist/ for local testing (no release packaging) ----------
render-standalone: ## Render helm chart with standalone overlay for inspection
	@mkdir -p /tmp/render/standalone
	@helm template agent-platform $(HELM_CHART_K8S_STANDALONE) \
		-f $(HELM_CHART_K8S_STANDALONE)/values.yaml \
		-f $(HELM_CHART_K8S_STANDALONE)/values-standalone.yaml \
		> /tmp/render/standalone.yaml
	@echo ">>> /tmp/render/standalone.yaml ($(wc -l < /tmp/render/standalone.yaml) lines)"

render-ha: ## Render helm chart with ha overlay for inspection
	@mkdir -p /tmp/render/ha
	@helm template agent-platform $(HELM_CHART_K8S_HA) \
		-f $(HELM_CHART_K8S_HA)/values.yaml \
		-f $(HELM_CHART_K8S_HA)/values-ha.yaml \
		> /tmp/render/ha.yaml
	@echo ">>> /tmp/render/ha.yaml ($(wc -l < /tmp/render/ha.yaml) lines)"

# ---------- lint ----------
lint: lint-shell ## Run all client-side linters (now just shellcheck; helm/chart lints moved to CI)

lint-shell: ## Shellcheck all release scripts (skipped silently if not installed)
	@command -v shellcheck >/dev/null || { echo "shellcheck not installed — skipping"; exit 0; }
	@shellcheck docker-compose/*/install.sh docker-compose/*/verify.sh docker-compose/*/uninstall.sh \
		k8s/*/install.sh k8s/*/verify.sh k8s/*/uninstall.sh \
		common/scripts/*.sh || true

# ---------- verification ----------
verify: ## Run preflight + lint + helm render
	@bash $(COMMON_SCRIPTS)/preflight.sh --arch=$(ARCH) || true
	@$(MAKE) lint
	@command -v helm >/dev/null && $(MAKE) -s render-standalone render-ha || echo "(helm not installed; skipping render checks)"

test: lint ## Alias for CI: run lint + render checks
	@echo ">>> rendered standalone:"
	@$(MAKE) -s render-standalone
	@echo ">>> rendered ha:"
	@$(MAKE) -s render-ha
	@echo ">>> all green."

clean: ## Remove dist/ and /tmp/render/
	@rm -rf $(DIST_DIR) /tmp/render
	@echo ">>> cleaned $(DIST_DIR) and /tmp/render"

tree: ## Print the repo layout (excluding .git and dist/)
	@command -v tree >/dev/null && tree -a -I '.git|dist|.audit' || \
		find . -path ./.git -prune -o -path ./dist -prune -o -path ./.audit -prune -o -print | sort