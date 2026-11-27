SWIFT ?= swift
PREFIX ?= $(HOME)/.local
UNIT_DIR ?= $(HOME)/.config/systemd/user

.PHONY: build test check format drift release release-local install grammars licenses

# lnxbenchd's own code; what's copied from upstream (Sources/BenchCore,
# Sources/BenchServer/Upstream and their tests) stays as it was copied.
OWN = $(wildcard Sources/BenchServer/*.swift Sources/lnxbenchd/*.swift Tests/BenchServerTests/*.swift) \
  $(filter-out Sources/BenchSyntax/Queries.swift,$(wildcard Sources/BenchSyntax/*.swift))
VERSION = $(shell sed -n 's/.*static let string = "\(.*\)"/\1/p' Sources/BenchServer/Server.swift)
ARCHS ?= x86_64 aarch64
OBJCOPY ?= $(dir $(realpath $(shell command -v $(SWIFT))))llvm-objcopy

# The tree-sitter grammars for code colors (D-008): fetched at pinned commits,
# checksums checked, into Sources/Grammars/ (not in git). Every build needs them.
grammars:
	python3 -I scripts/grammars.py

build: grammars
	$(SWIFT) build

test: grammars
	$(SWIFT) test

# Formatting (.swift-format) and a build with warnings as errors.
check: grammars
	$(SWIFT) format lint --strict $(OWN)
	$(SWIFT) build --build-tests -Xswiftc -warnings-as-errors

format:
	$(SWIFT) format format -i $(OWN)

# Every package's LICENSE and NOTICE into Licenses/packages/ (after a
# dependency change; commit the result). README → Licences lists the rest.
licenses:
	$(SWIFT) package resolve
	python3 -I scripts/licenses.py

# What upstream Workbench changed since BenchCore was copied.
# UPSTREAM_DIR=<checkout> to point elsewhere than ../workbench.
drift:
	scripts/drift.sh

# Fully static binaries for x86_64 and aarch64 Linux, stripped, in dist/, with
# their checksums. Needs Swift's Static Linux SDK for this Swift version
# (swift sdk install, see README).
release: grammars
	rm -rf dist && mkdir -p dist
	set -e; for arch in $(ARCHS); do \
	  $(SWIFT) build -c release --swift-sdk $$arch-swift-linux-musl --product lnxbenchd; \
	  $(OBJCOPY) --strip-all .build/out/Products/Release-staticlinux-$$arch/lnxbenchd dist/lnxbenchd-$(VERSION)-linux-$$arch; \
	done
	cd dist && sha256sum lnxbenchd-* > SHA256SUMS && cat SHA256SUMS

# An optimised build for this machine, with the Swift runtime linked in so it
# doesn't depend on the toolchain folder.
release-local: grammars
	$(SWIFT) build -c release --static-swift-stdlib

# Installs the binary and the systemd user unit; restarts lnxbenchd if it runs.
install: release-local
	install -d $(PREFIX)/bin $(UNIT_DIR)
	install -m 755 .build/release/lnxbenchd $(PREFIX)/bin/lnxbenchd.new
	mv -f $(PREFIX)/bin/lnxbenchd.new $(PREFIX)/bin/lnxbenchd
	install -m 644 contrib/lnxbenchd.service $(UNIT_DIR)/lnxbenchd.service
	systemctl --user daemon-reload
	systemctl --user try-restart lnxbenchd.service
