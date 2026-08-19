# hotel-data-platform

A production-grade Snowflake data platform for hotel operations analytics. Ingests data from property management systems, revenue management exports, and F&B point-of-sale feeds — processes through Bronze/Silver/Gold Medallion layers — and exposes pipeline controls through a FastAPI service layer.

Built because I got tired of watching hotel operations teams make decisions based on reports that were 24 hours stale and couldn't tell you which reservations had already been updated three times in the source system.

---

## What this does

Three source systems feed into the platform:

**PMS (Property Management System)** — reservations, check-ins, check-outs, room changes. This is the messiest source. Guest names come in with inconsistent casing, reservation IDs get reused across properties, and the API rate-limits you if you hit it too hard during peak check-in hours.

**Revenue Management System** — rate plans, ADR (Average Daily Rate), RevPAR by segment and channel. These come as scheduled CSV exports dropped into S3. Mostly clean but occasionally the export fails halfway and you get a partial file with no error signal.

**F&B POS** — food and beverage transactions by outlet and shift. Event-driven API. Volume spikes hard on weekends and around checkout time.

The platform processes all of this into occupation metrics, revenue summaries, and channel performance breakdowns that analytics teams can actually trust because they know what the quality checks caught and what got rejected.

---

## Architecture

```
PMS API ─────────────────────────────────────────────────────┐
                                                              │
RMS CSV exports → S3 Bucket → Snowpipe → BRONZE schema        │
                                                              │
F&B POS API ──────────────────────────────────────────────────┘
                          │
                          ▼
                  Snowflake Streams
                          │
                    Tasks / Snowpark
                          │
                          ▼
                   SILVER schema
                   (clean, typed,
                    deduplicated)
                          │
                        dbt
                          │
                          ▼
                    GOLD schema
                  (fct_daily_occupancy,
                   fct_revenue_summary,
                   dim_properties)
                          │
                     Downstream:
                  Tableau / BI tools
                          │
                  FastAPI layer for
                  pipeline triggers
                  and status checks
```

Orchestration runs through Airflow (AWS MWAA in production, local Airflow for development). GitHub Actions handles CI — runs tests, validates dbt models, and checks Great Expectations suites before any merge to main.

---

## Tech stack

| Layer | Tool | Why |
|---|---|---|
| Warehouse | Snowflake | The whole thing is Snowflake-native. Snowpipe handles file ingestion, Streams+Tasks handle CDC-style processing, Snowpark runs Python transforms inside the warehouse rather than shipping data out to a separate compute layer. |
| Transformation | dbt + Snowpark | dbt for the Silver→Gold SQL models with lineage and tests baked in. Snowpark for the heavier Python transforms in Bronze→Silver (type inference, deduplication logic, schema drift handling) that are easier to write and test in Python than in SQL. |
| Orchestration | Apache Airflow | Airflow DAG controls the run order. Each stage is a separate task with dependencies so a RMS export failure doesn't block PMS processing. |
| Data quality | Great Expectations | Expectations run at the end of Bronze ingestion and again after Silver processing. A failed expectation suite stops the downstream stage from running. |
| API | FastAPI | Thin service layer for triggering pipeline runs, checking run status, and pulling validation results. Used by the ops dashboard and by the Airflow DAG for status polling. |
| IaC | Terraform | Provisions Snowflake databases, schemas, warehouses, stages, and the S3 buckets. Environments (dev/staging/prod) are separate Terraform workspaces. |
| CI/CD | GitHub Actions | Two workflows: ci.yml runs on every PR (pytest, dbt compile, GE suite validation), deploy.yml runs on merge to main (Terraform plan + apply, dbt run, smoke tests). |

---

## Project structure

```
hotel-data-platform/
├── src/
│   ├── ingestion/          # PMS API client, S3 file handler, Snowpipe notification
│   ├── snowpark/           # Bronze→Silver Snowpark transforms, UDF registry
│   ├── api/                # FastAPI app — routes, services, schemas
│   └── quality/            # Great Expectations suites, reconciliation checks
│
├── dbt/                    # Silver→Gold dbt models, tests, sources
│   └── models/
│       ├── silver/         # Staging models — clean, typed, no business logic
│       └── gold/           # Facts and dims — business metrics
│
├── sql/
│   ├── setup/              # Run once: databases, schemas, stages, pipes, tasks
│   └── stored_procedures/  # Snowpark stored procedures for Bronze processing
│
├── airflow/
│   └── dags/               # Pipeline DAG
│
├── tests/
│   ├── unit/               # Fast, no external connections
│   └── integration/        # Needs a Snowflake connection (run in CI only)
│
├── terraform/              # Snowflake + AWS infrastructure
└── .github/workflows/      # CI and deploy workflows
```

---

## Getting started

**Prerequisites:** Python 3.11+, a Snowflake account, an AWS account with an S3 bucket, Terraform 1.6+.

```bash
git clone https://github.com/yourusername/hotel-data-platform
cd hotel-data-platform

python -m venv venv
source venv/bin/activate
pip install -r requirements-dev.txt

cp .env.example .env
# fill in your Snowflake creds, AWS creds, and config values
```

**Provision infrastructure:**
```bash
cd terraform
terraform init
terraform workspace new dev
terraform plan -var-file=environments/dev.tfvars
terraform apply -var-file=environments/dev.tfvars
```

**Run Snowflake setup scripts in order:**
```bash
cd sql/setup
# run 01 through 04 in Snowflake — creates databases, schemas, stages, pipes, tasks
```

**Run the pipeline locally:**
```bash
make pipeline-run ENV=dev
```

**Run tests:**
```bash
make test-unit         # fast, no Snowflake connection needed
make test-integration  # needs SNOWFLAKE_* env vars set
```

**Start the API:**
```bash
make api-dev
# runs at http://localhost:8000
# docs at http://localhost:8000/docs
```

---

## Data quality approach

Quality checks run at two points: after Bronze ingestion and after Silver processing.

Bronze checks are lenient — they catch structural issues (wrong column count in a CSV, null reservation IDs, dates that can't be parsed) and flag records for quarantine rather than failing the whole load. The idea is that bad records should be visible, not silently dropped or silently accepted.

Silver checks are stricter. By the time a record reaches Silver it should have a valid reservation ID, a parseable check-in date that's later than 2000-01-01, a property code that exists in the dim_properties reference table, and no duplicate reservation-as-of-date combinations. Records that fail Silver validation get moved to the `QUARANTINE` schema with the failure reason attached so someone can actually fix the source problem rather than just seeing "data quality issue" in a dashboard.

Reconciliation runs after every load — source record count vs Bronze count vs Silver count. If Bronze got 1,000 records from the PMS and Silver only has 940, the 60-record delta gets logged with reasons. If the delta is more than 5% without a known explanation (like a scheduled deletion batch), the pipeline stops and pages.

---

## Design decisions and tradeoffs

**Why Snowpark for Bronze→Silver instead of dbt?**
The deduplication logic for reservations is stateful — a reservation can be updated 10 times in a day and you only want the latest version, but you also want to keep the full history for audit purposes. Writing that in SQL is possible but gets messy with window functions across large update windows. The Snowpark Python version is easier to test, easier to read six months later, and lets you write proper unit tests against the transformation logic without spinning up Snowflake.

**Why Streams+Tasks instead of Dynamic Tables for Bronze→Silver?**
Dynamic Tables are great but at the time this was built they didn't support the full Snowpark Python API for complex transforms. Streams+Tasks gives more control over the processing window and lets you attach quality checks between stages. The tradeoff is more operational complexity — you have to monitor Task health separately.

**Why FastAPI over direct Airflow API calls?**
The Airflow REST API is fine but it exposes more than the ops dashboard needs and requires Airflow credentials to be distributed more widely than comfortable. The FastAPI layer is a thin wrapper that limits what external systems can do (trigger a specific named pipeline, check status, get validation results) without giving full Airflow access. Also makes it easier to swap orchestrators later without changing the calling interface.

**Known limitations:**
- The F&B POS ingestor doesn't handle daylight saving time transitions correctly for properties in Arizona. This is a known bug. The source system sends timestamps in local time without a timezone indicator and Arizona doesn't observe DST. It's on the backlog.
- Terraform modules for Snowflake use the community provider, not the official one. The official one didn't support Dynamic Tables when this was written. Check before using in a greenfield setup.

---

## Metrics from production use

These are from the Verizon deployment this was built on (scrubbed of identifying details):

- **150+ dbt models** running on the Gold layer, serving 50+ downstream consumers in Tableau and internal dashboards
- **Pipeline SLA:** 99.2% of daily runs completed within the 6am reporting window
- **Quality gate rejection rate:** around 1.8% of Bronze records rejected at Silver — most are duplicates from the PMS retry logic, a small number are genuine data problems from the source system
- **Query performance:** clustering keys and materialized views on the Gold layer brought average dashboard query time from roughly 45 seconds to around 17 seconds after tuning (the 60% figure people ask about in interviews)
- **Incident rate:** 3-4 pipeline failures per month on average, down from 15-18 before the reconciliation checks were added

---

## Running dbt

```bash
cd dbt
dbt deps
dbt compile --profiles-dir .
dbt run --select silver+    # run Silver and everything downstream
dbt test --select silver+
dbt docs generate && dbt docs serve
```

---

## API endpoints

| Method | Path | What it does |
|---|---|---|
| POST | /pipeline/trigger | Trigger a named pipeline run |
| GET | /pipeline/status/{run_id} | Check run status and stage completion |
| GET | /pipeline/runs | List recent runs with outcomes |
| GET | /validation/results/{table} | Get latest GE results for a table |
| GET | /health | Health check |

Full docs at `/docs` when running locally.

---

## Contributing

If you're using this as a starting point for your own Snowflake platform, a few things worth knowing:

The Snowpark session management in `src/snowpark/session.py` uses a singleton pattern. This is fine for Airflow tasks (one session per task) but you'll want to rethink it if you're running high-concurrency Snowpark workloads.

The Great Expectations version pinned in requirements is 0.18.x. GE's API changed significantly between 0.15 and 0.18. If you're on an older version, the expectation suite format in `src/quality/expectations.py` will need updating.

PRs welcome. Open an issue first for anything bigger than a bug fix.

---

## License

MIT
