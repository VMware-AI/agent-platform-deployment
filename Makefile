# agent-platform-deployment — top-level Makefile
#
# Builds a single release tarball containing:
#   - manifest.yaml             (metadata + checksums)
#   - images/images.tar.gz      (offline image bundle, `docker load -i` compatible)
#   - manifests/<flavor>.tar    (templated manifests per flavor)
#   - common/                   (env template, litellm config, scripts)
#   - scripts/{install,uninstall,verify}.sh
#
# See README.md for the full picture and target-environment usage.

SHELL           := /bin/bash
VERSION         ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
ARCH            ?= linux/amd64

DIST_DIR        := dist
RELEASE_DIR     := $(DIST_DIR)/agent-platform-$(VERSION)
RELEASE_TARBALL := $(DIST_DIR)/agent-platform-$(VERSION).tar.gz

IMAGES_OUT      := $(RELEASE_DIR)/images/images.tar
IMAGES_OUT_GZ   := $(RELEASE_DIR)/images/images.tar.gz
IMAGES_SHA      := $(RELEASE_DIR)/images/SHA256SUMS

SCRIPTS_DIR     := release/scripts
COMMON_SCRIPTS  := common/scripts

FLAVORS         := dc-standalone dc-distribution k8s-standalone k8s-ha
MANIFESTS_OUT   := $(foreach f,$(FLAVORS),$(RELEASE_DIR)/manifests/$(f).tar)

.PHONY: help package package-images package-manifests verify lint lint-yaml lint-helm \
        clean tree render-standalone render-ha test

# ---------- default ----------
help:           ## Show this help
	@awk 'BEGIN {FS = ":.*?## "; printf "Usage:\n  make \033[36m<target>\033[0m\n\nTargets:\n"} \
		/^[a-zA-Z_-]+:.*?## / {printf "  \033[36m%-22s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# ---------- top-level build ----------
package: package-images package-manifests ## Build the full release tarball
	@echo ">>> assembling release tree at $(RELEASE_DIR)"
	@mkdir -p $(RELEASE_DIR)
	@cp -R release/manifest.yaml $(RELEASE_DIR)/manifest.yaml
	@cp -R $(SCRIPTS_DIR) $(RELEASE_DIR)/scripts
	@cp -R common $(RELEASE_DIR)/common
	@chmod +x $(RELEASE_DIR)/scripts/*.sh $(RELEASE_DIR)/common/scripts/*.sh $(RELEASE_DIR)/common/scripts/*.rb
	@echo ">>> writing release tarball"
	@cd $(DIST_DIR) && tar -czf agent-platform-$(VERSION).tar.gz agent-platform-$(VERSION)
	@echo ">>> done: $(RELEASE_TARBALL)"

package-images: ## Build the offline image bundle (docker save -o ... | gzip)
	@echo ">>> building offline image bundle (arch=$(ARCH))"
	@mkdir -p $(RELEASE_DIR)/images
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
		echo "    saving to $(IMAGES_OUT)"; \
		docker save -o $(IMAGES_OUT) "$${IMAGES[@]}"; \
		gzip -f $(IMAGES_OUT); \
		(cd $(RELEASE_DIR)/images && sha256sum images.tar.gz > SHA256SUMS); \
		echo ">>> image bundle: $(IMAGES_OUT_GZ)"'

package-manifests: ## Tar up each flavor's manifests into the release tree
	@echo ">>> packaging manifests for: $(FLAVORS)"
	@mkdir -p $(RELEASE_DIR)/manifests
	@for f in $(FLAVORS); do \
		case $$f in \
			dc-*)         src=docker-compose/$${f#dc-} ;; \
			k8s-*)        src=k8s/$${f#k8s-}/raw    ;; \
		esac; \
		if [[ -d "$$src" ]]; then \
			echo "    $$f <- $$src"; \
			tar -C $$src \
				--exclude='.env' --exclude='.env.*' --exclude='__pycache__' \
				-cf $(RELEASE_DIR)/manifests/$$f.tar .; \
		else \
			echo "    WARN: $$src not present (skeleton)"; \
			tar -cf $(RELEASE_DIR)/manifests/$$f.tar --files-from /dev/null; \
		fi; \
	done
	@echo ">>> manifests: $(MANIFESTS_OUT)"

# ---------- render to dist/ for local testing (no release packaging) ----------
render-standalone: ## Render k8s/standalone/raw -> /tmp/render/standalone for inspection
	@mkdir -p /tmp/render/standalone
	@bash $(COMMON_SCRIPTS)/render-templates.sh \
		--src=k8s/standalone/raw --dst=/tmp/render/standalone --env-file=common/env.example

render-ha: ## Render k8s/ha/raw -> /tmp/render/ha for inspection
	@mkdir -p /tmp/render/ha
	@bash $(COMMON_SCRIPTS)/render-templates.sh \
		--src=k8s/ha/raw --dst=/tmp/render/ha --env-file=common/env.example

# ---------- lint ----------
lint: lint-yaml lint-helm ## Run all client-side linters

lint-yaml: ## Validate raw k8s manifests with the bundled ruby checker
	@command -v ruby >/dev/null || { echo "ERROR: ruby required (system ruby is fine)"; exit 1; }
	@echo ">>> k8s/standalone/raw:"
	@ruby $(COMMON_SCRIPTS)/validate-yaml.rb k8s/standalone/raw/*.yaml
	@echo ">>> k8s/ha/raw:"
	@ruby $(COMMON_SCRIPTS)/validate-yaml.rb k8s/ha/raw/*.yaml
	@echo ">>> docker-compose/standalone:"
	@ruby $(COMMON_SCRIPTS)/validate-yaml.rb docker-compose/standalone/*.yml 2>/dev/null \
		|| ruby $(COMMON_SCRIPTS)/validate-yaml.rb docker-compose/standalone/docker-compose.yml
	@echo ">>> docker-compose/distribution + litellm:"
	@ruby $(COMMON_SCRIPTS)/validate-yaml.rb docker-compose/distribution/*.yml \
		docker-compose/distribution/litellm/*.yml

lint-helm: ## Validate helm templates with the bundled ruby checker
	@command -v ruby >/dev/null || { echo "ERROR: ruby required"; exit 1; }
	@echo ">>> k8s/helm/agent-platform/templates:"
	@ruby $(COMMON_SCRIPTS)/validate-helm.rb k8s/helm/agent-platform/templates/*.yaml \
		k8s/helm/agent-platform/templates/*.tpl

lint-shell: ## Shellcheck all shell scripts (skipped silently if not installed)
	@command -v shellcheck >/dev/null || { echo "shellcheck not installed — skipping"; exit 0; }
	@shellcheck $(COMMON_SCRIPTS)/*.sh $(SCRIPTS_DIR)/*.sh

# ---------- verification ----------
verify: ## Run preflight + lint
	@bash $(COMMON_SCRIPTS)/preflight.sh --arch=$(ARCH) || true
	@$(MAKE) lint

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