# Andromeda DB 2.0 — Stage 05.1 isolated physical implementation

This directory is the isolated DB 2.0 contour of the product. It does not modify
the existing DB 1.0 schema, migrations, backend, frontend or running databases.
It implements the first physical academic core slice (Stage 05.1) on PostgreSQL 16.12.

## Layout

- `andromeda_db2/config.py` — isolated target guard. Migrations require:
  `ANDROMEDA_DB2_ENVIRONMENT` in `{test, ci}`, exact `ANDROMEDA_DB2_EXPECTED_DATABASE`
  (pattern `andromeda_db2_(test|ci)_...`), loopback host, `server_version_num=160012`,
  matching `db2_meta.environment` marker and a migration role that may assume
  `andromeda_db2_owner`. Database-name "test" alone is never sufficient.
- `andromeda_db2/bootstrap.py` — trusted deployment/test bootstrap: owner,
  migrator and application group roles, marked database, optional test logins.
- `andromeda_db2/migrations/` + `andromeda_db2/sql/` — isolated Alembic chain:
  - `0001_foundation` — schemas `gov`, `ing`, `idn`, `prv`; roles, server sessions,
    fail-closed grants/epochs/emit gate, temporal/provenance primitives, idempotency,
    ingestion runs/quarantine.
  - `0002_org_core` — `core`: organizations, external organizations, units, campuses,
    historical designations, typed org relations, joint agreements; temporal
    administrative-cycle guard with advisory-xact-lock serialization.
  - `0003_academic` — `cls`/`prg`: two separate taxonomies (16/22), classifier entries,
    education standards, directions, programs, profiles, implementations, relations,
    joint program/implementation invariant, program relation cycles.
  - `0004_identity_provenance` — `idn`: scoped external identifiers with overlap
    classification, proposed/confirmed matches, reversible merge/split/unmerge,
    rename/recode, redirects and historical resolution; `prv.version_catalog` view over
    canonical owners, temporal queries, `prv.accepted_fact` receipts (no stored
    `accepted_value`; digest recomputed from stored canonical data).
  - `0005_publication` — `pub`: trusted versioned policy (`academic-core-05.1` v1),
    immutable release manifest with server-derived digests/references, validation,
    atomic concurrent activation, rollback/retraction, historical reads and outbox.
- `andromeda_db2/models/` — SQLAlchemy 2.0 declarative models for all physical tables.
- `andromeda_db2/adapters/bmstu.py` — reproducible BMSTU public academic-slice importer
  pinned to product commit `70d780f3d0c59f3ca2b6b8428136d039af93cfd7` with SHA-256
  verification, provenance/observations, explicit unknowns and quarantine.
- `andromeda_db2/operations_publication.py` — transaction-level publication operations.
- `tests/` — permanent PostgreSQL 16.12 regression/integration/concurrency tests.

## Security model (Stage 05.1)

- Objects are owned by `andromeda_db2_owner`; migrations run as a separate
  `andromeda_db2_migrator` that may assume the owner role.
- Application roles (`andromeda_db2_importer`, `editor`, `reviewer`, `reader`,
  `service`) have **no direct table DML/SELECT** privileges; RLS is enabled on every
  base table (default deny) and all writes/reads go through `SECURITY DEFINER`
  functions with explicit `search_path = pg_catalog, pg_temp`.
- Server sessions are resolved only from an opaque server-issued token hash bound to
  the database-authenticated `session_user`; client-claimed actor/organization values
  are ignored. Access decisions are fail-closed over all six scope dimensions and
  half-open `valid_period` against server time. Revocation bumps the global
  authorization epoch and is coordinated with an emit gate advisory lock.
- Known limitations: the database owner/superuser can alter objects/triggers;
  network delivery has a residual window after the final emit gate; full commit-time
  visibility reconstruction is not implemented (see `db-v2/stage-05/05-01-academic-core/remaining-limitations.md`
  in the research repository).

## Reproducible deployment (isolated PostgreSQL 16.12)

Use a disposable/local cluster only (loopback). The script refuses non-loopback hosts.

```powershell
$env:ANDROMEDA_DB2_ADMIN_DSN = 'postgresql://postgres:<local-password>@127.0.0.1:55432/postgres'
python backend/db_v2/scripts/deploy_isolated.py --database andromeda_db2_test_local --environment test
```

Or run Alembic directly against a bootstrapped marked database:

```powershell
$env:ANDROMEDA_DB2_ENVIRONMENT='test'
$env:ANDROMEDA_DB2_EXPECTED_DATABASE='andromeda_db2_test_local'
$env:ANDROMEDA_DB2_URL='postgresql+psycopg://andromeda_db2_migrator:<pw>@127.0.0.1:55432/andromeda_db2_test_local'
cd backend/db_v2
python -m alembic -c alembic.ini upgrade head
```

## Tests

The test suite creates a disposable PostgreSQL 16.12 cluster per session and checks
`server_version_num = 160012`.

```powershell
$env:PYTHONPATH = (Resolve-Path backend/db_v2).Path
$env:PYTHONUTF8 = '1'
$env:ANDROMEDA_DB2_PG_BIN = '<postgresql-16.12-bin>'
$env:ANDROMEDA_DB2_TMP = '<ascii-scratch-directory>'
python -m pytest backend/db_v2/tests -q
```

No production resources or private dumps are used by tests.
