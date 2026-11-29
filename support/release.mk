# SPDX-License-Identifier: MIT
#
# Release the package, cf: support/release.sh --help
#   make release VERSION=13.3.1-r20
RELEASEFLAGS ?=
VERSION ?=

.PHONY: release
release: ## release the package (VERSION=x.y.z-rN)
	support/release.sh $(RELEASEFLAGS) $(VERSION)
