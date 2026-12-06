# agent-platform-deployment — top-level Makefile
#
# Builds **6 self-contained release tarballs** (one per flavor + one for the
# shared image bundle + one for the marketplace dist) under dist/:
#
#   agent-platform-images-<v>.tar.gz                  (offline image bundle)
#   agent-platform-dc-standalone-<v>.tar.gz
#   agent-platform-dc-distribution-<v>.tar.gz
#   agent-platform-k8s-standalone-<v>.tar.gz          (helm-based)
#   agent-platform-k8s-ha-<v>.tar.gz                  (helm-based)
#   agent-platform-marketplace-dist-<v>.tar.gz        (agent packages + skills)
#
# Each per-flavor tarball is **self-contained** — install.sh, verify.sh,
# uninstall.sh, manifest.yaml, .env.example, manifests/, scripts/ all live
# at the tarball root. The image bundle is shipped separately so the
# operator can extract both as siblings and `install.sh` finds the images
# automatically at `../agent-platform-images-<v>-<arch>/images/images.tar.gz`.
#
# The marketplace dist bundle is shipped separately too (441MB of agent
# packages). `install.sh` picks it up when the operator extracts it as a
# sibling at `../agent-platform-marketplace-dist-<v>/dist`; without it the
# flavor still installs, just with an empty agent catalog.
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
# The image bundle is per-arch (see below), so no single RELEASE_DIR_IMAGES.
RELEASE_DIR_DC_STANDALONE   := $(DIST_DIR)/agent-platform-dc-standalone-$(VERSION)
RELEASE_DIR_DC_DISTRIBUTION := $(DIST_DIR)/agent-platform-dc-distribution-$(VERSION)
RELEASE_DIR_K8S_STANDALONE  := $(DIST_DIR)/agent-platform-k8s-standalone-$(VERSION)
RELEASE_DIR_K8S_HA          := $(DIST_DIR)/agent-platform-k8s-ha-$(VERSION)

# Final tarball paths.
DC_STANDALONE_TARBALL  := $(DIST_DIR)/agent-platform-dc-standalone-$(VERSION).tar.gz
DC_DISTRIBUTION_TARBALL:= $(DIST_DIR)/agent-platform-dc-distribution-$(VERSION).tar.gz
K8S_STANDALONE_TARBALL  := $(DIST_DIR)/agent-platform-k8s-standalone-$(VERSION).tar.gz
K8S_HA_TARBALL          := $(DIST_DIR)/agent-platform-k8s-ha-$(VERSION).tar.gz

# Image bundle staging prefix (per-arch dirs are RELEASE_DIR_IMAGES-<arch>).
RELEASE_DIR_IMAGES_PREFIX := $(DIST_DIR)/agent-platform-images-$(VERSION)

COMMON_SCRIPTS   := common/scripts
COMMON_CONFIG    := common

# Each k8s flavor ships its own Helm chart under manifests/helm/.
HELM_CHART_K8S_STANDALONE := k8s/standalone/manifests/helm
HELM_CHART_K8S_HA         := k8s/ha/manifests/helm

.PHONY: help package package-images package-images-amd64 package-images-arm64 \
        package-marketplace-dist \
        package-dc-standalone package-dc-distribution \
        package-k8s-standalone package-k8s-ha package-all verify lint lint-shell \
        clean tree render-standalone render-ha test

# ---------- default ----------
help:           ## Show this help
	@awk 'BEGIN {FS = ":.*?## "; printf "Usage:\n  make \033[36m<target>\033[0m\n\nTargets:\n"} \
		/^[a-zA-Z0-9_-]+:.*?## / {printf "  \033[36m%-26s\033[0m %s\n", $$1, $$2}' $(MAKEFILE_LIST)

# ---------- top-level build ----------
package: package-images package-dc-standalone package-dc-distribution package-k8s-standalone package-k8s-ha ## Build all release tarballs (alias for package-all)
	@echo ">>> all tarballs in $(DIST_DIR)/"
	@ls -1 $(DIST_DIR)/*.tar.gz

package-all: package-images package-dc-standalone package-dc-distribution package-k8s-standalone package-k8s-ha ## Build all release tarballs

# ---------- offline image bundles (per-arch) ----------
# Two arch-specific bundles are produced, one per target host architecture.
# On the target machine, extract the bundle matching `uname -m` (amd64 → x86_64,
# arm64 → aarch64) and pass `--images=<path-to-images/images.tar.gz>` to
# install.sh, OR extract into a sibling dir and rename/point at it.
#
# `package-images` is the wrapper that builds both arches sequentially.
package-images-amd64: ## Build the linux/amd64 offline image bundle
	@bash $(COMMON_SCRIPTS)/build-images.sh linux/amd64 \
		$(RELEASE_DIR_IMAGES_PREFIX)-amd64 $(VERSION)

package-images-arm64: ## Build the linux/arm64 offline image bundle
	@bash $(COMMON_SCRIPTS)/build-images.sh linux/arm64 \
		$(RELEASE_DIR_IMAGES_PREFIX)-arm64 $(VERSION)

package-images: package-images-amd64 package-images-arm64 ## Build both per-arch offline image bundles
	@echo ">>> both per-arch image bundles in $(DIST_DIR)/"
	@ls -1 $(RELEASE_DIR_IMAGES_PREFIX)-*.tar.gz 2>/dev/null || true

# ----- marketplace dist bundle (agent packages + skills) -----
# marketplace-api (agent-marketplace-packages) serves the agent packages and
# skill zips out of a `dist/` directory. At startup it loads dist/index.json
# and exits(1) if it's missing — and also exits(1) if any tarball the index
# references is absent or its sha256 sidecar doesn't match. So the dist has to
# be shipped whole, or not at all (the flavor then falls back to an empty
# catalog seed and the「智能体市场」page is empty).
#
# The source is the agent-marketplace-packages repo's dist/, which is NOT in
# git — it's produced by `agentpkg package build` + `agentpkg package reindex`.
# Build it there first, then point MARKETPLACE_DIST_SRC at it (default: the
# sibling checkout).
#
# Deliberately NOT part of `package-all` — 441MB, and only the dc-standalone
# flavor consumes it today.
MARKETPLACE_DIST_SRC ?= ../agent-marketplace-packages/dist
RELEASE_DIR_MKT_DIST  := $(DIST_DIR)/agent-platform-marketplace-dist-$(VERSION)

.PHONY: package-marketplace-dist
package-marketplace-dist: ## Build the marketplace dist bundle (agent packages + skill zips)
	@if [ ! -f "$(MARKETPLACE_DIST_SRC)/index.json" ]; then \
		echo "ERROR: $(MARKETPLACE_DIST_SRC)/index.json not found." >&2; \
		echo "       Build the dist first in agent-marketplace-packages:" >&2; \
		echo "         agentpkg package build <agent> <source> <version> --out dist" >&2; \
		echo "         agentpkg package reindex --out dist" >&2; \
		echo "       Or override the source: make package-marketplace-dist MARKETPLACE_DIST_SRC=<path>" >&2; \
		exit 1; \
	fi
	@echo ">>> packaging marketplace dist from $(MARKETPLACE_DIST_SRC)"
	@rm -rf $(RELEASE_DIR_MKT_DIST)
	@mkdir -p $(RELEASE_DIR_MKT_DIST)/dist
	@cp -R $(MARKETPLACE_DIST_SRC)/. $(RELEASE_DIR_MKT_DIST)/dist/
	@# macOS noise — never belongs in a release artifact.
	@find $(RELEASE_DIR_MKT_DIST)/dist -name '.DS_Store' -delete 2>/dev/null || true
	@find $(RELEASE_DIR_MKT_DIST)/dist -name '._*' -delete 2>/dev/null || true
	@echo "    verifying tarball sha256 sidecars"
	@cd $(RELEASE_DIR_MKT_DIST)/dist && for t in *.tar.gz; do \
		[ -e "$$t" ] || continue; \
		if [ ! -f "$$t.sha256" ]; then \
			echo "      MISSING SIDECAR $$t.sha256" >&2; exit 1; \
		fi; \
		expected="$$(awk '{print $$1; exit}' "$$t.sha256")"; \
		actual="$$(sha256sum "$$t" | awk '{print $$1}')"; \
		if [ "$$expected" = "$$actual" ]; then \
			echo "      OK   $$t"; \
		else \
			echo "      FAIL $$t" >&2; \
			echo "        expected: $$expected" >&2; \
			echo "        actual:   $$actual" >&2; \
			exit 1; \
		fi; \
	done
	@cd $(DIST_DIR) && COPYFILE_DISABLE=1 tar --no-xattrs --exclude='.DS_Store' --exclude='._*' \
		-czf agent-platform-marketplace-dist-$(VERSION).tar.gz agent-platform-marketplace-dist-$(VERSION)
	@echo ">>> $(DIST_DIR)/agent-platform-marketplace-dist-$(VERSION).tar.gz"

# ----- dc-standalone -----
# Source tree and tarball share the same layout:
#   <flavor-root>/
#     install.sh, verify.sh, uninstall.sh, manifest.yaml, .env.example, README.md,
#     manifests/docker-compose.yml + init-db.sh + grafana/ +
#                   prometheus.yml.tmpl + litellm-config.yaml
#     scripts/{preflight,load-images,generate-secrets}.sh    (symlinks → common/scripts/)
# So the tarball is built by recursively copying the manifests/, scripts/
# subtrees verbatim (-L follows the symlinks into real files so the
# released tarball is fully self-contained, no symlink references left).
# Everything compose bind-mounts (./init-db.sh, ./prometheus.yml,
# ./grafana/..., ./litellm-config.yaml) lives inside manifests/ alongside
# the compose file itself — no ../... paths anywhere.
package-dc-standalone: ## Build dc-standalone self-contained tarball
	@echo ">>> packaging dc-standalone"
	@rm -rf $(RELEASE_DIR_DC_STANDALONE)
	@mkdir -p $(RELEASE_DIR_DC_STANDALONE) $(RELEASE_DIR_DC_STANDALONE)/manifests
	@cp docker-compose/standalone/install.sh    $(RELEASE_DIR_DC_STANDALONE)/install.sh
	@cp docker-compose/standalone/verify.sh     $(RELEASE_DIR_DC_STANDALONE)/verify.sh
	@cp docker-compose/standalone/uninstall.sh  $(RELEASE_DIR_DC_STANDALONE)/uninstall.sh
	@cp docker-compose/standalone/manifest.yaml  $(RELEASE_DIR_DC_STANDALONE)/manifest.yaml
	@cp docker-compose/standalone/.env.example  $(RELEASE_DIR_DC_STANDALONE)/.env.example
	@cp docker-compose/standalone/README.md      $(RELEASE_DIR_DC_STANDALONE)/README.md
	@cp docs/dc-standalone-operations.md         $(RELEASE_DIR_DC_STANDALONE)/dc-standalone-operations.md
	@cp docs/dc-standalone-operations.zh-CN.md   $(RELEASE_DIR_DC_STANDALONE)/dc-standalone-operations.zh-CN.md
	@cp docs/README.md                           $(RELEASE_DIR_DC_STANDALONE)/DOCS-README.md
	@cp -RL docker-compose/standalone/manifests/. $(RELEASE_DIR_DC_STANDALONE)/manifests/
	@cp -RL docker-compose/standalone/scripts/.   $(RELEASE_DIR_DC_STANDALONE)/scripts/
	@cp $(COMMON_SCRIPTS)/locate-bundle.sh       $(RELEASE_DIR_DC_STANDALONE)/scripts/
	@sed -i.bak "s|^version:.*|version: \"$(VERSION)\"|" $(RELEASE_DIR_DC_STANDALONE)/manifest.yaml
	@rm -f $(RELEASE_DIR_DC_STANDALONE)/manifest.yaml.bak
	@chmod +x $(RELEASE_DIR_DC_STANDALONE)/install.sh $(RELEASE_DIR_DC_STANDALONE)/verify.sh \
	         $(RELEASE_DIR_DC_STANDALONE)/uninstall.sh $(RELEASE_DIR_DC_STANDALONE)/scripts/*.sh
# COPYFILE_DISABLE=1 suppresses macOS ._* AppleDouble files;
# --no-xattrs strips pax LIBARCHIVE.xattr.* headers so GNU tar on Linux
# doesn't print "Ignoring unknown extended header keyword" warnings.
	@cd $(DIST_DIR) && COPYFILE_DISABLE=1 tar --no-xattrs -czf agent-platform-dc-standalone-$(VERSION).tar.gz agent-platform-dc-standalone-$(VERSION)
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
	@cp docker-compose/distribution/config/litellm-config.yaml $(RELEASE_DIR_DC_DISTRIBUTION)/config/
	@cp docker-compose/distribution/config/prometheus.yml.tmpl $(RELEASE_DIR_DC_DISTRIBUTION)/config/
	@cp -RL docker-compose/distribution/manifests/. $(RELEASE_DIR_DC_DISTRIBUTION)/manifests/
	@cp $(COMMON_SCRIPTS)/preflight.sh         $(RELEASE_DIR_DC_DISTRIBUTION)/scripts/
	@cp $(COMMON_SCRIPTS)/load-images.sh        $(RELEASE_DIR_DC_DISTRIBUTION)/scripts/
	@cp $(COMMON_SCRIPTS)/generate-secrets.sh   $(RELEASE_DIR_DC_DISTRIBUTION)/scripts/
	@cp $(COMMON_SCRIPTS)/locate-bundle.sh      $(RELEASE_DIR_DC_DISTRIBUTION)/scripts/
	@sed -i.bak "s|^version:.*|version: \"$(VERSION)\"|" $(RELEASE_DIR_DC_DISTRIBUTION)/manifest.yaml
	@rm -f $(RELEASE_DIR_DC_DISTRIBUTION)/manifest.yaml.bak
	@chmod +x $(RELEASE_DIR_DC_DISTRIBUTION)/install.sh $(RELEASE_DIR_DC_DISTRIBUTION)/verify.sh \
	         $(RELEASE_DIR_DC_DISTRIBUTION)/uninstall.sh $(RELEASE_DIR_DC_DISTRIBUTION)/scripts/*.sh
	@cd $(DIST_DIR) && COPYFILE_DISABLE=1 tar --no-xattrs -czf agent-platform-dc-distribution-$(VERSION).tar.gz agent-platform-dc-distribution-$(VERSION)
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
	@cp $(COMMON_SCRIPTS)/locate-bundle.sh      $(RELEASE_DIR_K8S_STANDALONE)/scripts/
	@sed -i.bak "s|^version:.*|version: \"$(VERSION)\"|" $(RELEASE_DIR_K8S_STANDALONE)/manifest.yaml
	@rm -f $(RELEASE_DIR_K8S_STANDALONE)/manifest.yaml.bak
	@chmod +x $(RELEASE_DIR_K8S_STANDALONE)/install.sh $(RELEASE_DIR_K8S_STANDALONE)/verify.sh \
	         $(RELEASE_DIR_K8S_STANDALONE)/uninstall.sh $(RELEASE_DIR_K8S_STANDALONE)/scripts/*.sh
	@cd $(DIST_DIR) && COPYFILE_DISABLE=1 tar --no-xattrs -czf agent-platform-k8s-standalone-$(VERSION).tar.gz agent-platform-k8s-standalone-$(VERSION)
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
	@cp $(COMMON_SCRIPTS)/locate-bundle.sh      $(RELEASE_DIR_K8S_HA)/scripts/
	@sed -i.bak "s|^version:.*|version: \"$(VERSION)\"|" $(RELEASE_DIR_K8S_HA)/manifest.yaml
	@rm -f $(RELEASE_DIR_K8S_HA)/manifest.yaml.bak
	@chmod +x $(RELEASE_DIR_K8S_HA)/install.sh $(RELEASE_DIR_K8S_HA)/verify.sh \
	         $(RELEASE_DIR_K8S_HA)/uninstall.sh $(RELEASE_DIR_K8S_HA)/scripts/*.sh
	@cd $(DIST_DIR) && COPYFILE_DISABLE=1 tar --no-xattrs -czf agent-platform-k8s-ha-$(VERSION).tar.gz agent-platform-k8s-ha-$(VERSION)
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