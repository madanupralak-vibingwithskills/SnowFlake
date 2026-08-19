# Hotel Data Platform — Developer Makefile
# Run `make help` to see available commands.

.PHONY: help install install-dev test test-unit test-integration test-cov \
        lint format type-check pre-commit-install api-dev pipeline-run \
        dbt-run dbt-test dbt-docs terraform-plan terraform-apply clean

# Read environment from .env if it exists
-include .env

PYTHON := python3
PIP := pip3
PYTEST := pytest
DBT := dbt
ENV ?= dev

help:   ## Show this help message
	@grep -E '^[a-zA-Z_-]+:.*?## .*$$' $(MAKEFILE_LIST) | sort | \
	awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%-25s\033[0m %s\n", $$1, $$2}'

install:   ## Install production dependencies
	$(PIP) install -r requirements.txt

install-dev:   ## Install dev and test dependencies
	$(PIP) install -r requirements-dev.txt
	pre-commit install

# ---------------------------------------------------------------------------
# Testing
# ---------------------------------------------------------------------------

test-unit:   ## Run unit tests (fast, no Snowflake connection)
	$(PYTEST) tests/unit/ -v --tb=short --cov=src --cov-report=term-missing

test-integration:   ## Run integration tests (needs SNOWFLAKE_* env vars)
	$(PYTEST) tests/integration/ -v --tb=short -m integration --timeout=300

test:   ## Run all tests
	$(PYTEST) tests/ -v --tb=short --ignore=tests/integration --cov=src

test-cov:   ## Run tests with HTML coverage report
	$(PYTEST) tests/unit/ -v --cov=src --cov-report=html
	@echo "Coverage report at htmlcov/index.html"

# ---------------------------------------------------------------------------
# Code quality
# ---------------------------------------------------------------------------

lint:   ## Run ruff linter
	ruff check src/ tests/

format:   ## Format code with black
	black src/ tests/

type-check:   ## Run mypy type checker
	mypy src/ --ignore-missing-imports

pre-commit-install:   ## Install pre-commit hooks
	pre-commit install

pre-commit:   ## Run pre-commit on all files
	pre-commit run --all-files

# ---------------------------------------------------------------------------
# Local development
# ---------------------------------------------------------------------------

api-dev:   ## Start the FastAPI development server
	uvicorn src.api.main:app --reload --port 8000 --log-level debug

api-prod:   ## Start the FastAPI server (production mode, 4 workers)
	uvicorn src.api.main:app --host 0.0.0.0 --port 8000 --workers 4

pipeline-run:   ## Trigger a pipeline run (requires SNOWFLAKE_* env vars)
	$(PYTHON) -c "
	from src.ingestion.pms_ingestor import PMSIngestor
	import os, json
	config = {
	    'pms_api_url': os.environ['PMS_API_URL'],
	    'pms_api_key': os.environ['PMS_API_KEY'],
	    's3_staging_bucket': os.environ['S3_STAGING_BUCKET'],
	    'property_codes': os.environ.get('PROPERTY_CODES', '').split(','),
	}
	ingestor = PMSIngestor(config)
	result = ingestor.run()
	print(json.dumps(result.to_dict(), indent=2, default=str))
	"

# ---------------------------------------------------------------------------
# dbt
# ---------------------------------------------------------------------------

dbt-run:   ## Run dbt models (silver and gold)
	cd dbt && $(DBT) run --profiles-dir . --select silver+ --target $(ENV)

dbt-test:   ## Run dbt tests
	cd dbt && $(DBT) test --profiles-dir . --select silver+ --target $(ENV)

dbt-docs:   ## Generate and serve dbt docs
	cd dbt && $(DBT) docs generate --profiles-dir . && $(DBT) docs serve

dbt-compile:   ## Compile dbt (syntax check, no Snowflake connection needed for most)
	cd dbt && $(DBT) compile --profiles-dir . --target $(ENV)

# ---------------------------------------------------------------------------
# Terraform
# ---------------------------------------------------------------------------

terraform-plan:   ## Plan Terraform changes for ENV workspace
	cd terraform && \
	terraform workspace select $(ENV) 2>/dev/null || terraform workspace new $(ENV) && \
	terraform plan -var-file=environments/$(ENV).tfvars

terraform-apply:   ## Apply Terraform changes for ENV workspace
	cd terraform && \
	terraform workspace select $(ENV) && \
	terraform apply -var-file=environments/$(ENV).tfvars

terraform-fmt:   ## Format Terraform files
	cd terraform && terraform fmt -recursive

# ---------------------------------------------------------------------------
# Housekeeping
# ---------------------------------------------------------------------------

clean:   ## Remove build artifacts and caches
	find . -type d -name __pycache__ -exec rm -rf {} + 2>/dev/null || true
	find . -type d -name .pytest_cache -exec rm -rf {} + 2>/dev/null || true
	find . -type d -name htmlcov -exec rm -rf {} + 2>/dev/null || true
	find . -name "*.pyc" -delete 2>/dev/null || true
	rm -rf .coverage coverage.xml build/ dist/ *.egg-info/ 2>/dev/null || true
	@echo "Cleaned up build artifacts"
