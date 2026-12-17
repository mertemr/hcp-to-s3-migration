# HCP Terraform to S3 backend migration demo. Runs against the Floci emulator on 127.0.0.1:4576.

SHELL := /usr/bin/env bash
.SHELLFLAGS := -euo pipefail -c
.DEFAULT_GOAL := help

.PHONY: help up down test lint probe terraform lock mirror bootstrap plan apply destroy simulate-hcp path-a path-b state-rollback generate-config generate-config-clean audit

# Terraform binary: ./.bin/terraform (from `make terraform`) when present, else the one on PATH.
TF ?= $(shell if [ -x $(CURDIR)/.bin/terraform ]; then echo $(CURDIR)/.bin/terraform; else echo terraform; fi)
# Keep in sync with PLATFORMS in scripts/check-lockfiles.sh.
LOCK_PLATFORMS := linux_amd64 linux_arm64 darwin_amd64 darwin_arm64 windows_amd64

help: ## List targets
	@grep -hE '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  %-16s %s\n", $$1, $$2}'

up: ## Start Floci (pinned) and wait until healthy
	docker compose up -d --wait

down: ## Stop Floci and remove its containers and volumes
	docker compose down -v

probe: ## Probe Floci for conditional PUT, locking, bucket-policy and IAM behaviour (needs make up)
	bash scripts/probe-emulator.sh

test: ## Run every tests/*.sh in order; stop at the first failure
	@shopt -s nullglob; files=(tests/*.sh); if [ $${#files[@]} -eq 0 ]; then echo "no tests yet (tests/*.sh)"; exit 0; fi; for t in "$${files[@]}"; do echo "== $$t"; bash "$$t" || { echo "FAIL: $$t" >&2; exit 1; }; done

lint: ## Same checks as the CI lint job: fmt, init -lockfile=readonly, validate, tflint, lock platforms, action pins
	bash scripts/lint.sh

terraform: ## Install the Terraform version in .terraform-version into ./.bin (checksum + GPG verified)
	bash scripts/install-terraform.sh

lock: ## Write .terraform.lock.hcl with hashes for all five platforms, per root module (needs registry access)
	@roots="$$(bash scripts/check-lockfiles.sh --list)"; if [ -z "$$roots" ]; then echo "lock: no root modules yet, nothing to lock"; exit 0; fi; for d in $$roots; do echo "== lock $$d"; $(TF) -chdir="$$d" providers lock $(foreach p,$(LOCK_PLATFORMS),-platform=$(p)) || exit 1; done

mirror: ## Build ./.mirror (host + linux_amd64 providers per root module) and .mirror/terraformrc (needs registry access once)
	TERRAFORM=$(TF) bash scripts/build-mirror.sh

bootstrap: ## Apply bootstrap/ (KMS key, state bucket) and migrate its state into that bucket (needs make up)
	TERRAFORM=$(TF) bash scripts/bootstrap.sh local

STACK ?= network
ENV ?= dev
# local (Floci) unless given on the command line: `make plan TARGET=aws`. A plain assignment, not ?=,
# so a TARGET exported in the shell does not silently switch make to real AWS.
TARGET = local
TARGET_WARN = @if [ "$(TARGET)" = aws ]; then echo "WARNING: TARGET=aws: real AWS with your current credentials, not Floci" >&2; fi

plan apply destroy: ## Run terraform <target> for STACK (default network) and ENV (default dev) via scripts/tf.sh; TARGET=aws for real AWS
	$(TARGET_WARN)
	TARGET=$(TARGET) TERRAFORM=$(TF) bash scripts/tf.sh $(STACK) $(ENV) init -reconfigure >/dev/null
	TARGET=$(TARGET) TERRAFORM=$(TF) bash scripts/tf.sh $(STACK) $(ENV) $@

simulate-hcp: ## Apply STACK/ENV with a local state under .hcp-sim/, standing in for an HCP workspace
	TERRAFORM=$(TF) bash scripts/simulate-hcp.sh $(STACK) $(ENV)

# Path A source state: the simulated workspace by default; set STATE_FILE for a real HCP download.
STATE_FILE ?= .hcp-sim/$(STACK)-$(ENV).tfstate

path-a: ## Path A: check lineage, push STATE_FILE to the S3 key of STACK/ENV, stop on drift (re-runnable)
	$(TARGET_WARN)
	TARGET=$(TARGET) TERRAFORM=$(TF) bash scripts/path-a.sh $(STACK) $(ENV) $(STATE_FILE)

path-b: ## Path B: rebuild the state of STACK/ENV by importing its resources (discover IDs, import-only apply; re-runnable)
	$(TARGET_WARN)
	TARGET=$(TARGET) TERRAFORM=$(TF) bash scripts/path-b.sh $(STACK) $(ENV)

state-rollback: ## Restore the previous S3 version of STACK/ENV state (VERSION_ID=<id> picks one, LIST=1 lists versions)
	$(TARGET_WARN)
	TARGET=$(TARGET) TERRAFORM=$(TF) bash scripts/state-rollback.sh $(STACK) $(ENV) $(if $(LIST),--list)

generate-config: ## Run examples/generate-config: plan -generate-config-out, keep, import, plan must be clean (needs make up)
	TERRAFORM=$(TF) bash scripts/generate-config.sh

generate-config-clean: ## Delete the example's SSM parameter, local state and generated.tf
	TERRAFORM=$(TF) bash scripts/generate-config.sh --clean

audit: ## List declared state keys without a state object and state objects without a root (needs make up)
	bash scripts/audit-local.sh
