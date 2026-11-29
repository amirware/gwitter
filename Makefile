# =============================================================================
# Go project Makefile
# Run `make` or `make help` to list all targets.
# Config comes from .env (see .env.example); defaults below apply if unset.
# =============================================================================

# -----------------------------------------------------------------------------
# Project settings
# -----------------------------------------------------------------------------
APP_NAME ?= gwitter
MAIN_PKG ?= ./cmd/$(APP_NAME)
BIN_DIR  ?= bin
BINARY   := $(BIN_DIR)/$(APP_NAME)
GO       ?= go

VERSION    ?= $(shell git describe --tags --always --dirty 2>/dev/null || echo dev)
COMMIT     ?= $(shell git rev-parse --short HEAD 2>/dev/null || echo unknown)
BUILD_TIME := $(shell date -u +%Y-%m-%dT%H:%M:%SZ)
LDFLAGS    := -s -w \
	-X main.version=$(VERSION) \
	-X main.commit=$(COMMIT) \
	-X main.buildTime=$(BUILD_TIME)

# Load .env if present (plain KEY=value lines; see notes about $ and # in values).
# It is loaded first, so its values win over the ?= defaults below.
ifneq (,$(wildcard .env))
include .env
export
endif

# -----------------------------------------------------------------------------
# Postgres settings (variable names match .env)
# -----------------------------------------------------------------------------
DB_HOST     ?= localhost
DB_PORT     ?= 5432
DB_NAME     ?= $(APP_NAME)
DB_USER     ?= $(APP_NAME)
DB_PASSWORD ?=

POSTGRES_CONTAINER ?= $(APP_NAME)-postgres
POSTGRES_IMAGE     ?= postgres:16-alpine

# -----------------------------------------------------------------------------
# Redis settings (variable names match .env)
# -----------------------------------------------------------------------------
REDIS_HOST     ?= localhost
REDIS_PORT     ?= 6379
REDIS_PASSWORD ?=

REDIS_CONTAINER ?= $(APP_NAME)-redis
REDIS_IMAGE     ?= redis:7-alpine

# Only add auth flags when a Redis password is set
REDIS_SERVER_ARGS = --appendonly yes $(if $(REDIS_PASSWORD),--requirepass $(REDIS_PASSWORD))
REDIS_EXEC_ENV    = $(if $(REDIS_PASSWORD),-e REDISCLI_AUTH=$(REDIS_PASSWORD))

# -----------------------------------------------------------------------------
# Connection strings (built from the values above, override in .env if needed)
# Passwords with special characters must be URL-encoded here.
# -----------------------------------------------------------------------------
DATABASE_URL ?= postgres://$(DB_USER):$(DB_PASSWORD)@$(DB_HOST):$(DB_PORT)/$(DB_NAME)?sslmode=disable
REDIS_URL    ?= redis://$(if $(REDIS_PASSWORD),:$(REDIS_PASSWORD)@)$(REDIS_HOST):$(REDIS_PORT)/0

# Pass everything to the app when running via make (even if there is no .env)
export DB_HOST DB_PORT DB_NAME DB_USER DB_PASSWORD
export REDIS_HOST REDIS_PORT REDIS_PASSWORD
export DATABASE_URL REDIS_URL

# -----------------------------------------------------------------------------
# Migrations (golang-migrate)
# -----------------------------------------------------------------------------
MIGRATIONS_DIR ?= db/migrations
MIGRATE        ?= migrate
MIGRATE_CMD     = $(MIGRATE) -path $(MIGRATIONS_DIR) -database "$(DATABASE_URL)"

.DEFAULT_GOAL := help

.PHONY: help build run dev test test-short test-integration cover bench \
	fmt vet lint tidy check clean install-tools \
	up down infra-up infra-down \
	db-up db-down db-wait db-shell db-reset db-logs \
	redis-up redis-down redis-wait redis-cli redis-flush redis-logs \
	migrate-create migrate-up migrate-down migrate-down-all migrate-version migrate-force

##@ General

help: ## Show this help
	@awk 'BEGIN {FS = ":.*##"; printf "Usage: make \033[36m<target>\033[0m\n"} \
		/^##@/ { printf "\n\033[1m%s\033[0m\n", substr($$0, 5) } \
		/^[a-zA-Z0-9_-]+:.*##/ { printf "  \033[36m%-20s\033[0m %s\n", $$1, $$2 }' $(MAKEFILE_LIST)

##@ Build & Run

build: ## Build the binary into ./bin
	@mkdir -p $(BIN_DIR)
	CGO_ENABLED=0 $(GO) build -trimpath -ldflags "$(LDFLAGS)" -o $(BINARY) $(MAIN_PKG)

run: ## Run the app (DB_* and REDIS_* are passed as env vars)
	$(GO) run $(MAIN_PKG)

dev: ## Run with live reload (requires air)
	air --build.cmd "$(GO) build -o $(BINARY) $(MAIN_PKG)" --build.bin "./$(BINARY)"

clean: ## Remove build artifacts
	rm -rf $(BIN_DIR) coverage.out coverage.html

##@ Quality

fmt: ## Format code
	$(GO) fmt ./...

vet: ## Run go vet
	$(GO) vet ./...

lint: ## Run golangci-lint
	golangci-lint run ./...

tidy: ## Tidy go.mod / go.sum
	$(GO) mod tidy

check: fmt vet lint test ## Run fmt, vet, lint and tests

##@ Testing

test: ## Run unit tests with the race detector
	$(GO) test -race -count=1 ./...

test-short: ## Run tests in -short mode
	$(GO) test -short -count=1 ./...

test-integration: infra-up db-wait redis-wait migrate-up ## Run integration tests against local Postgres + Redis
	$(GO) test -race -count=1 -tags=integration ./...

cover: ## Generate an HTML coverage report
	$(GO) test -race -coverprofile=coverage.out ./...
	$(GO) tool cover -html=coverage.out -o coverage.html
	@echo "Coverage report: coverage.html"

bench: ## Run benchmarks
	$(GO) test -run=^$$ -bench=. -benchmem ./...

##@ Local infrastructure

up: infra-up db-wait redis-wait migrate-up ## Start Postgres + Redis and apply migrations

down: infra-down ## Stop Postgres + Redis

infra-up: db-up redis-up ## Start Postgres and Redis containers

infra-down: db-down redis-down ## Stop Postgres and Redis containers

##@ Postgres

db-up: ## Start the Postgres container (creates it on first run)
	@test -n "$(DB_PASSWORD)" || (echo "DB_PASSWORD must be set in .env (the Postgres image refuses an empty password)" && exit 1)
	@if docker inspect $(POSTGRES_CONTAINER) >/dev/null 2>&1; then \
		docker start $(POSTGRES_CONTAINER) >/dev/null; \
	else \
		docker run -d --name $(POSTGRES_CONTAINER) \
			-e POSTGRES_USER=$(DB_USER) \
			-e POSTGRES_PASSWORD=$(DB_PASSWORD) \
			-e POSTGRES_DB=$(DB_NAME) \
			-p $(DB_PORT):5432 \
			-v $(POSTGRES_CONTAINER)-data:/var/lib/postgresql/data \
			$(POSTGRES_IMAGE) >/dev/null; \
	fi
	@echo "Postgres is starting on localhost:$(DB_PORT)"

db-down: ## Stop the Postgres container (data is kept)
	-@docker stop $(POSTGRES_CONTAINER) >/dev/null 2>&1

db-wait: ## Wait until Postgres accepts connections
	@echo "Waiting for Postgres..."
	@until docker exec $(POSTGRES_CONTAINER) pg_isready -U $(DB_USER) -d $(DB_NAME) >/dev/null 2>&1; do sleep 1; done
	@echo "Postgres is ready"

db-shell: ## Open a psql shell
	docker exec -it $(POSTGRES_CONTAINER) psql -U $(DB_USER) -d $(DB_NAME)

db-logs: ## Tail Postgres logs
	docker logs -f $(POSTGRES_CONTAINER)

db-reset: ## DESTROY the Postgres container and volume, then recreate and migrate
	-@docker rm -f $(POSTGRES_CONTAINER) >/dev/null 2>&1
	-@docker volume rm $(POSTGRES_CONTAINER)-data >/dev/null 2>&1
	@$(MAKE) --no-print-directory db-up db-wait migrate-up

##@ Redis

redis-up: ## Start the Redis container (creates it on first run)
	@if docker inspect $(REDIS_CONTAINER) >/dev/null 2>&1; then \
		docker start $(REDIS_CONTAINER) >/dev/null; \
	else \
		docker run -d --name $(REDIS_CONTAINER) \
			-p $(REDIS_PORT):6379 \
			-v $(REDIS_CONTAINER)-data:/data \
			$(REDIS_IMAGE) redis-server $(REDIS_SERVER_ARGS) >/dev/null; \
	fi
	@echo "Redis is starting on localhost:$(REDIS_PORT)"

redis-down: ## Stop the Redis container (data is kept)
	-@docker stop $(REDIS_CONTAINER) >/dev/null 2>&1

redis-wait: ## Wait until Redis responds to PING
	@echo "Waiting for Redis..."
	@until docker exec $(REDIS_EXEC_ENV) $(REDIS_CONTAINER) redis-cli ping 2>/dev/null | grep -q PONG; do sleep 1; done
	@echo "Redis is ready"

redis-cli: ## Open a redis-cli shell
	docker exec -it $(REDIS_EXEC_ENV) $(REDIS_CONTAINER) redis-cli

redis-flush: ## Delete ALL keys in Redis (local dev only)
	docker exec $(REDIS_EXEC_ENV) $(REDIS_CONTAINER) redis-cli FLUSHALL

redis-logs: ## Tail Redis logs
	docker logs -f $(REDIS_CONTAINER)

##@ Migrations

migrate-create: ## Create a new migration: make migrate-create name=add_users
	@test -n "$(name)" || (echo "usage: make migrate-create name=add_users_table" && exit 1)
	$(MIGRATE) create -ext sql -dir $(MIGRATIONS_DIR) -seq $(name)

migrate-up: ## Apply all pending migrations
	$(MIGRATE_CMD) up

migrate-down: ## Roll back the last migration
	$(MIGRATE_CMD) down 1

migrate-down-all: ## Roll back ALL migrations
	$(MIGRATE_CMD) down -all

migrate-version: ## Show the current migration version
	$(MIGRATE_CMD) version

migrate-force: ## Force a version (fixes dirty state): make migrate-force version=3
	@test -n "$(version)" || (echo "usage: make migrate-force version=N" && exit 1)
	$(MIGRATE_CMD) force $(version)

##@ Tooling

install-tools: ## Install migrate, golangci-lint and air
	$(GO) install -tags 'postgres' github.com/golang-migrate/migrate/v4/cmd/migrate@latest
	$(GO) install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@latest
	$(GO) install github.com/air-verse/air@latest