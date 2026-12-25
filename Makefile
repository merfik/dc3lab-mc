SHELL := /usr/bin/env bash

.PHONY: check lint test

check: lint test

lint:
	bash -n lab-manager.sh fault.sh config.sh lib/*.sh profiles/*/*.sh tests/run.sh
	@command -v shellcheck >/dev/null 2>&1 || { echo "shellcheck not installed: sudo apt-get install -y shellcheck" >&2; exit 1; }
	shellcheck -x lab-manager.sh fault.sh config.sh lib/*.sh profiles/*/*.sh tests/run.sh

test:
	./tests/run.sh
