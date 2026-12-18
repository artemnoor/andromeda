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
  - `0006_remediation` (Stage 05.1.1, forward-only) — fixes independent audit
    findings F-01…F-19: deterministic canonical UUIDs from idempotency keys; provenance
    `organization_id` columns with migration backfill report; unified canonical owner
    organization resolution and cross-organization/joint authorization; provenance
    claims/evidence/accepted-fact receipt enforcement for real imports; complete
    release required-org scope across validation/activation/read/verify/emit routes;
    full vs explicitly bounded release coverage, set-based completeness/temporal checks
    and manifest duplicate-version rejection; publish/validate/revoke concurrency and
    idempotency hardening; unmerge `effective_at` redirects; split/recode/check read
    API hardening; `read_joint_implementation` full agreement scope; ORM/DDL authority
    contract and performance indexes.
- `andromeda_db2/models/` — SQLAlchemy 2.0 declarative models for all physical tables.
  SQL migrations remain the normative DDL source (`models/schema-contract.json`,
  `migrations/autogen.py`); ORM metadata covers tables/columns and selected
  constraints and must not be used for `create_all` deployment.
- `andromeda_db2/adapters/bmstu.py` — reproducible BMSTU public academic-slice importer
  (`bmstu-academic-core-05.1.1-v1`) pinned to commit
  `70d780f3d0c59f3ca2b6b8428136d039af93cfd7` with canonical LF git-blob SHA-256
  verification (CRLF working copies normalized; lone CR/tampering rejected),
  observation-bound claims/evidence/accepted-fact receipts for supported predicates,
  explicit unknowns and quarantine.
- `andromeda_db2/operations_publication.py` — transaction-level publication operations.
- `tests/` — permanent PostgreSQL 16.12 regression/integration/concurrency tests
  (25 original tests plus 18 Stage 05.1.1 remediation tests covering findings,
  migration upgrade, ORM contract and >10k-entry performance scaling).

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

## Remediation contract (0006)

- Release coverage is explicit: new releases default to `full`; a bounded slice must
  declare `coverage_kind='bounded'` with `coverage_criteria` (`criteria`,
  `scope_org_ids`, optional `as_of`). Pre-0006 releases are marked
  `legacy_undeclared` and require explicit re-declaration/revalidation.
- Validation requires complete canonical owner scope, closed references, no duplicate
  entity versions, temporal/version consistency, and accepted-fact receipts for every
  non-null supported predicate of version entries. Required organizations are computed
  from all manifest entries and enforced on validate/activate/retract/read/verify/emit.
- Real BMSTU imports create claims, evidence links and accepted-fact receipts through
  the same public APIs as editorial writes; manifest digests are reproducible across
  fresh imports of the pinned source.
- Known limitations remain documented in the research repository
  (`db-v2/stage-05/05-01-academic-core/remaining-limitations.md` and
  `remediation/remaining-limitations.md`): commit-time visibility window, owner/DBA
  bypass, residual network window, production parity/PITR/RPO/RTO and external data
  (T45/taxonomy-22 history) are out of scope and not declared closed.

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

## Stage 05.1.2 · 0007_integrity (historical)

The descriptions of 0006 above are historical. Run migrations from a full clone.
The four legacy states with validation retain their original manifest digest.
Read integrity_verified separately from coverage_verified and valid. For a draft
containing v1 entries or a sealed predecessor use pub.create_successor(token,
source_id, new_release_key, idempotency_key), then complete the draft, supply
genuine missing evidence and validate before activation. Entry canonicalization
v1 includes recorded_at, v2 excludes it. The canonical field in entry reads now
matches the hashed document. Never retry a mismatch with the other algorithm.

Full coverage uses the owned roots plus their dependency closure. Only an empty
object is accepted as full criteria. For bounded coverage pass the result of
operations_publication.exact_coverage(org_ids, refs) to set_release_coverage.
The selection identifies every (kind, row version) pair. Include dependencies,
all required categories and all affected organizations. Free text and as_of
are rejected. Use a new validation key after changing membership or criteria.
An old 0006 validation key may conflict on first use after upgrading.

Grants must cover linked subjects, standards, editions, joint partners and
contributors. A supporting evidence link must be available and traceable.
Use prv.resolve_legacy_claim to associate a newly supported replacement and a
targeted decision with a quarantined claim. Originals remain unassigned.
Splitting reserves fresh typed identity IDs only. No domain records are invented.

0008_quarantine completed Stage 05.1.2. Quarantine rows may omit an observation.
If supplied, it must belong to the run organization. A repeat with another
external key, observation or JSONB payload raises quarantine_conflict.

## Stage 05.1.3 · current contract

Apply through `0010_snapshot` with the guarded upgrade command above. Keep the
original clone, deployment timezone, DateStyle, a verified backup and the
original writer settings for old releases. Test restoration separately. Both
new migrations are forward-only. Stop writers during upgrade. Check that the
Alembic version is 0010_snapshot, rerun upgrade, then run `python -m pytest tests`
from this directory with PostgreSQL 16.12 binaries and a full Git history.
Tests create disposable databases. Each concurrent suite needs its own cluster
and temporary directory. Never use shared application roles as test logins.

* 0009_contracts adds intake_version and input_artifacts on ingestion runs.
  Call ing.begin_ingestion_run with the same scope, key, revision and digest on retry.
  Bind the artifact UUID set with ing.bind_run_artifacts before adding quarantine
  rows. Check the returned attempt. A concurrent unfinished attempt returns
  40001. Persist the real quarantine count when finishing. Only exact replays
  are accepted after finish, including failed attempts. Use a new key for
  corrections or reprocessing. Retain the source and issue new domain versions.
* 0010_snapshot defines full as scoped roots and reachable dependencies for
  one business day. Pass valid_on as a Python date to publish_release, or call
  declare_coverage before uploading. Default is release creation day in UTC.
  Use plan_full_release(token, release_id) on an authorized draft to inspect
  candidate version IDs and period states. A preview grants no right to publish.
  The server recomputes membership at validation. Periods are half-open.
  Unknown bounds remain unknown. Competing versions block acceptance.
  A superseding correction replaces its predecessor as a whole. Store adjacent
  periods as independent versions. For a subset use exact_coverage with the same
  day and send bounded=criteria. Upload batches are atomic. Persist the release
  ID and use explicit per-command keys for retries of multi-step workflows.
* Inspect release_validation.coverage_report for the selected date, unknown
  count, membership hash, server evaluation cutoff and seal. The proof describes
  a single visible validation statement. recorded_at cannot establish commit
  order. verify_release reports snapshot_verified separately. Old rows with no
  proof cannot establish historical completeness. Keep original IDs and bytes.
  Use create_successor for legacy drafts, then revalidate. New manifests use
  UTC and freeze the two mutable projections org_relation and joint_agreement.
  Current authorization and evidence checks still apply to historical reads.

### Adding a domain

Use a trusted migration and typed, append-only tables with guarded writes.
Extend pub.domain_revision via UNION ALL using the column order and types in
0010_domain.sql. Reserve a unique ext_ kind, immutable version UUID and stable
subject UUID. Project the root organization and all owners, period flags,
recorded time, replacement ID, traceable observation and effective decision,
deterministic fields and dependencies as objects with kind and subject id.
Use an explicit channel and sealed policy. Protect base tables with RLS and
restrict view access. A structural projection does not add scalar predicates,
identity merge or edit APIs. Add those separately where required. Test missing
dependencies, duplicate candidates, ungranted partners, retraction, missing
evidence and replay on a clean database. The Campus demonstration lives only
in the research repository under evolution-03/campus.
