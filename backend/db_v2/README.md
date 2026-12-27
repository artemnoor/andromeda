# Andromeda DB 2.0 — isolated physical implementation

## Integration RC · 0.4.0rc14 · 0041_delivery_deadline

[Install the application, run acceptance and restore a local backup](INTEGRATION.ru.md).
The SDK and seventeen migrations after 0024 provide the reviewed university catalogue,
its [offer keys](INTEGRATION.ru.md#offer-keys), evidence, and application compatibility projection. The opt-in mode also changes API
and frontend consumers. The sections below document historical stages and their
respective heads. For new typed datasets see the [extension guide](EXTENSIONS.md)
and [table import walkthrough](QUICKSTART.ru.md).

## Stage 05.2.4 · 0019_adm_contract

The current head includes the [ADM 1.0 service and integration guide](ADM.md).
The prior acceptance records below describe their respective historical heads.
Do not use the isolated development deployment for real applications.

This directory is the isolated DB 2.0 contour of the product. It does not modify
the existing DB 1.0 schema, migrations, backend, frontend or running databases.
It implements the first physical academic core slice (Stage 05.1) on PostgreSQL 16.12.

## Stage 05.1.3 acceptance · 0017_temporal_basis

[Start with the typed domain guide](EXTENSIONS.md) for a runnable equipment
example, module boundaries, import retries, ownership, history, rules for
upgrading a schema and publication of a new type. The current head is
`0017_temporal_basis`. See [the upgrade checklist](#stage-0513--upgrade-checklist)
before applying it to an isolated database with existing rows.

For existing CSV or TSV files, [draft a type from the headers and preview
linked tables](EXTENSIONS.md#start-from-a-table-you-already-have) offline.
Use [`add`](EXTENSIONS.md#add-a-linked-table-to-a-reviewed-package) to extend
a package with an additional source and typed links to previous tables.

Для нового источника данных см. [пошаговый пример на русском](QUICKSTART.ru.md).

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

### Retrying an interrupted upgrade

Use the standard `alembic upgrade` command above. Each attempt rechecks the
isolated target, assumes the owner role for one transaction, and acquires a
database-local transaction advisory lock before reading installed extensions
or the Alembic revision. A second runner waits, then sees the committed head at
READ COMMITTED. A failed upgrade rolls back all revisions in that invocation.
Historical migration scripts and stored evidence remain unchanged.

On PostgreSQL [transaction aborts](https://www.postgresql.org/docs/16/mvcc-serialization-failure-handling.html)
`40P01` or `40001` the CLI retries the complete operation on a fresh connection,
at most three attempts in total. The log records the SQLSTATE and attempt.
If contention persists, stop concurrent schema work, inspect the cause, then
run the same command again. Data errors, an unverified target, disconnects
and an uncertain commit result require inspection. Read the actual revision
before deciding how to proceed. Custom commands and programmatic calls
without the CLI upgrade command do not automatically retry. Keep external
effects outside the transaction and schedule time for PostgreSQL DDL locks.
See the [concurrent upgrade tests](tests/test_0513_migration_retry.py).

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

## Stage 05.1.3 · upgrade checklist

Apply through `0017_temporal_basis` with the guarded upgrade command above. Keep the
original clone, deployment timezone, DateStyle, a verified backup and the
original writer settings for old releases. Test restoration separately. All
new migrations are forward-only. Stop writers during upgrade. Check that the
Alembic version is 0017_temporal_basis, rerun upgrade, then run `python -m pytest tests`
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
  A replacement masks its ancestors only during its own applicable interval.
  Earlier 0010 and 0011 reports retain their original selection evidence. Store adjacent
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

### Draft a new domain from linked source tables

SDK `0.2.0.dev20` uses the same `0017_temporal_basis` database.
Use [managed file delivery](DELIVERY.ru.md) to track identity maps and resume
after interruption. See [local backups](JOURNAL.ru.md) and
[joint ownership](JOINT.ru.md) for scope and deployment requirements.
Start a [standalone project](PROJECT.ru.md), define [cross-row rules](RULES.ru.md),
[preview schema and release changes](COMPARE.ru.md) and
[edit an active channel](CHANNEL.ru.md).
The [Russian quickstart](QUICKSTART.ru.md) and [input definition](examples/herbarium/tables.toml)
show how to prepare multiple linked types in one offline operation.
Run `andromeda-types bundle examples/herbarium/tables.toml --strict -o herbarium`
in a directory with the sample files. Review all proposed field and evidence
rules before following the [installation and delivery procedure](EXTENSIONS.md).

### Register a local export

Use [CapturedFile](EXTENSIONS.md#capture-a-complete-local-delivery) for UTF-8
CSV, TSV and JSONL deliveries supported by a single whole-file observation.
It uses the existing SQL endpoints in 0015. Keep the original label, time,
bytes and row keys for retries. No additional database migration is needed.

### 0017 time and evidence

Use this revision with the [composite key example](EXTENSIONS.md#use-a-composite-key-and-a-multi-column-reference)
and [delivery adapter](EXTENSIONS.md#apply-one-reviewed-decision-per-captured-file).
The package keeps scalar source keys and prior bindings unchanged.

* New linked recodes and organizational relations cannot precede their
  predecessor's recording time. Equal instants are allowed. A warning about
  pre-existing order requires reviewing the source and correction together.
  The migration keeps their original timestamps. Record a new supported
  assertion if the data owner authorizes a correction.
* For organization relations and accepted facts a withdrawal must occur
  after the recording instant. Use business dates for a scheduled change.
  If a future recording time was supplied, withdrawal must wait until it
  has passed. An inverted or empty legacy interval has no observable state.
  It cannot displace another assertion by itself. Earlier timestamps and
  withdrawals remain unchanged. Review any warning about
  `org_relation_retraction_order` or `accepted_fact_retraction_order`
  with the data owner. A constraint marked `NOT VALID` still checks new
  writes. Do not repair earlier evidence by inventing a time.
* A replacement displaces its ancestors for its own business interval.
  Unrelated roots are independent. If two successors of the same root apply
  concurrently, publication requires review. Withdrawing a correction ends
  its applicability without reviving an assertion already displaced in that
  interval. Reassert it explicitly if justified. Administrative cycles require
  an overlapping date interval and an overlapping knowledge interval. A stale
  repeatable-read writer retries the complete operation.
* The same validation statement checks manifest membership and receipt
  eligibility. A receipt must refer to the issued version and field value.
  An updated revision keeps the earlier version's evidence intact.
  Corrections to receipts of the same version follow their own valid
  dates. The older version is selected only when the canonical timeline
  or a previously frozen manifest calls for it.
  Its recorded time and the recorded time of the claims must be within
  the cutoff. Known business bounds on receipts and claims must include
  the release date. All links must pass the existing support checks.
  Unknown bounds may support publication as uncertain under the existing
  policy. Inspect `coverage_report.receipt_snapshot.unknown_periods` and
  `unknown_claim_periods` before using it as evidence of applicability.
* `pub.release_validation.receipt_ids` holds the private membership of the
  check. Only a summary and digest enter the portable report. Additional
  late receipts cannot retroactively enter this set. A later withdrawal can
  fail current provenance checks while the original receipt proof and the
  manifest remain verifiable. Check `valid`, `snapshot_verified` and
  `receipt_snapshot_verified` separately. For validations before 0017 the
  array stays NULL and receipt-set verification stays false. Audit old
  releases under current evidence rules before reuse. Reissue an affected
  release with fresh evidence and a new decision. Never fill gaps by guessing.

[Tests of both temporal axes and the 0016 upgrade](tests/test_0513_temporal_basis.py)
and [adapter regressions](tests/test_0513_operational_edges.py) cover these contracts.

### 0016 dependency resolution

The upgrade replaces query functions only. It leaves stored versions,
manifests, references, decisions and receipts in place. A full academic
selection groups direct version IDs by kind and reads typed references in
one call per group. Only the missing subjects seed the recursive traversal.
Point lookups use the same rules with a one-element array. The internal
`pub._academic_edge_batch` accepts a set of version IDs of one kind and
returns the source version on each edge. Its generic plan setting is local
to these lookups. Recheck plans after a major change in fan-out or volume.

The dispatch wrappers bind names when the SQL is installed. Additional
domains keep their strict typed projection and continue to declare links
in their own schemas. They require no edit to the academic resolver.
Old agreement edges still use the original signer cutoff. The rules for
frozen release verification and for current participants remain separate.
The [upgrade comparison](tests/test_0513_dependency_batch.py) runs on
all 21 academic component kinds from 0015. It compares old point reads,
new point reads, batches, three business dates, and a published release.

### 0015 receipts and lineage

Apply after 0014. This migration changes functions and the trigger for
primary claims. It preserves all existing keys, sealed results and releases.
New commands pin the exact selected claim and evidence link even when both
already existed. A later equivalent link cannot redirect a repeat. An
unbound repeat of an old key still returns its original result. Attributing
an old receipt with no link key and several matching links to a new run raises
`ambiguous_primary_evidence`. Review the original sources and start a fresh
claim command with its own key if a new selection is warranted.

Both direct registration and recoding use the same interval classifier.
Known overlap remains a conflict without the required separate resolution.
Unknown periods require review. Reuse by another entity takes precedence over
a disjoint period on the same entity. Recoding still requires its own decision
and rejects an exact duplicate. Previous assignments are retained.

`canonical_identity_checked` follows the latest applied merge pointers.
Use `resolve_identity_at_checked` for an effective instant and
`resolve_identity_targets_at_checked` for a possible split. An unmerge dated
in the future immediately removes the applied pointer. A historical query
before that boundary still follows the merge. A scalar historical read
rejects a split even if all branches later converge. The set operation
deduplicates converging paths. An acyclic chain can exceed 64 edges.
Run the [identity](tests/test_0513_identifier_consistency.py) and
[receipt](tests/test_0513_receipt_keys.py) regressions after upgrading.

### 0014 manifest lookup paths

Allow a maintenance window and temporary space for a second unique index
on `pub.release_manifest_entry`. The forward migration creates it in one
transaction before replacing the old index. The unique triple is unchanged.
The new index starts with the subject. A partial index serves pre-0012
entries with no recorded subject. No historical release is rewritten.

Three invoker-only SQL expressions for scope matching, missing context
and the import transaction key now use SQL-standard bodies. They bind
built-ins at definition time. Every authorization and run check still
executes. [Regression tests](tests/test_0513_manifest_paths.py) compare
the previous truth table, replay a mixed draft and measure tuple reads
before autovacuum can observe the inserts.

### 0013 registry upgrade

The migration replaces internal projections once, in the upgrade
transaction. It checks that every existing typed revision has a physical
row. On `missing_typed_payload`, keep the 0012 state and verify the source
backup and the completeness of its restore. Re-run the upgrade only after
the missing source data has been recovered. Preserve the load evidence.

The catalog and native tables remain authoritative. New installs no longer
rebuild a shared view and a point read takes a relation lock only on the
target's payload table. Regular DDL still takes PostgreSQL locks, including
the locks required for a foreign key. Test a new module with representative
traffic before scheduling installation. The
[registry tests](tests/test_0513_registry.py) cover an existing reader, a
separate install, an incomplete load, a second upgrade and a version change.

Receipt verification and the evidence proof use `pub._release_basis`.
It joins the recorded release keys to the evidence sources before decoding
typed fields. In a release of M typed entries, each pass needs M typed
lookups, even when newer types or versions exist. Full academic snapshots
evaluate entire histories for the subjects in scope. If references leave
that set, recursive selection resolves them across the catalog. See the
same [tests](tests/test_0513_registry.py) for per-transaction read counts
and comparison with 0012 on dated joint programs.

### Scope of an academic release after 0013

* Independent participation still has its own identity and period. An
  implementation role copied from a signer now has an immutable foreign key
  to that signer. It is included only when the implementation uses that
  agreement and the signer is in scope. Two disjoint windows and a direct
  assignment can coexist. Each independent role remains unique. The
  application still checks authority over the full history of the object.
* On an upgrade, 0006–0012 used deterministic IDs for copied roles. For
  those legacy keys, selection requires a matching role and access scope on
  a current signer. No signer ID is fabricated. A later exact reference
  takes precedence. Untagged older IDs cannot prove the method of creation
  and retain their prior treatment. Review the original records before
  relying on them as evidence of independent participation. Old canonical
  entries and ingestion digests omit the new nullable field. The
  [upgrade test](tests/test_0513_agreement_scope.py) compares both.
* A correction also displaces earlier ancestors through an intermediate
  version that does not apply on the business date. The rule covers
  implementation and campus ownership, designations and taxonomy editions.
  Inclusion can therefore differ from 0012 on these histories. Earlier
  validations still refer to the original manifests and evidence.
* Ordinary field names including `x`, `v`, `t` and SQL keywords are valid.
  [The import tests](tests/test_0513_names.py) cover typed normalization,
  receipts on replay, publication and readback. Retry a failed operation
  with its original keys and unchanged input after the upgrade.

### 0012 application contracts

* Migrations 0001–0012 remain immutable. Use a dedicated test clone, verify
  the environment marker, run the guarded upgrade twice and check a single
  head. Keep the pre-upgrade backup and test a restore under the same roles.
  Roll back by restoring to a separate marked cluster. Downgrade is unsupported.
* From 0030 on, [register the type for each owner](EVIDENCE_REVIEW.md#registry)
  after schema installation and before any data is written.
* New typed modules use `ext.install` under the owner and `extensions.Writer`
  under ordinary application roles. An installed kind needs no new SQL API,
  Academic changes or global view edits. The reviewed SQL adapter below
  remains available for models outside the declarative vocabulary.
* Use `intake.claim_run` and writers attached to that run. Receipt effects
  come from actual row keys and digests, including explicitly verified reuse.
  Unattached writes have no proven causal attachment. Adapter metrics are
  reported separately. Use the same key for interrupted work, a new key and
  traceable evidence for corrections. Never repurpose a completed attempt.
* `operations_identity.split_writers` lists the native constructors. A
  registered kind uses `materialize_split` with that kind's fields and proof.
  Codes and matches use the subject's own channel. Old code records retain
  their meaning and a recode creates a linked successor. Recode the latest
  record again to extend the chain. For a typed name change, write a new
  typed assertion. Reserve Academic designations for Academic entities.
* Pass a release UUID as the sole target of the publication decision. Bind
  it after planning and uploading. A unique human-readable release key still
  resolves within one organization. Ambiguous targets cannot authorize
  publication. Renew the decision when membership, coverage or owners change.
  Re-run the entire transaction after serialization conflicts. Validate live
  evidence and historical proof separately. A verified proof describes the
  original selection, even after subsequent corrections.
* A previously issued decision with no proof cannot authorize a new release.
  Re-issue decisions for pending drafts. Never backfill approval or
  transaction history. Old sealed releases and old nullable manifest
  subjects stay untouched. The subject index only accelerates new inserts.
* Check `tests/test_0513_*.py` and the full suite. The independent clean-clone
  runner, migration and restore checks and the evidence matrix are in
  `andromeda-db-research/db-v2/stage-05/05-01-academic-core/acceptance-03`.

### Handwritten adapters from 0010 and 0011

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

### 0011 hardening and upgrade checks

* Drain older workers before migration. Inspect legacy running attempts,
  unbound quarantine and any warning from validation of activation intervals.
  Preserve inconsistent historical intervals for review. An empty attempt
  needs no source. New quarantine requires a bound artifact and observation.
  Legacy terminal results remain replayable. Unbound historical queues can
  be retired as failed. Use a new key and source for corrections.
* A resumable importer owns a dedicated physical session. Use
  ing.claim_bound_run with the original input, revision and key. Retry 40001
  or 55P03 after rollback with bounded backoff. Never infer worker death from
  elapsed time. The editor locks the row with ing.prepare_finish in its own
  transaction before importer unlock and editor finish. Follow the BMSTU
  adapter for cleanup, deterministic evidence and replay. No transaction pooling.
* On 0012 the pinned adapter commits at most 64 commands in one role before
  starting another window. Observations precede component writes. Claims
  and evidence links precede acceptance. A failure rolls back the open
  window. Replay the same input and key to resume. Quarantine keeps its
  single-row commit boundary. The original source adapter version identifies
  the mapping, which is unchanged. The effect receipt records the new
  transaction boundaries. An individual window is atomic. The full import
  is resumable and finalization verifies its effects across all windows.
* Identity splits reserve IDs. Materialize organization and non-joint program
  targets using core.materialize_split_organization or prg.materialize_split_program
  with the exact change and source IDs, new evidence and explicit typed data.
  With 0012 the remaining native and registered types also have checked constructors.
* Inclusion uses the business interval and recorded cutoff of each affiliation.
  Unknown bounds may contribute a candidate without establishing active status.
  A signed agreement preserves its version's participant list. A newly added
  role may affect scope without rewriting this document. Exiting a program
  never grants access or waives historical custodians' rights. Record a new
  version or independent relationship for a genuinely new fact.
* Inspect coverage_report.evidence for counts and the digest of bindings
  between entry content, observation and decision. Register each new canonical
  field as a predicate or document its inclusion in pub._row_fields. Structural
  rows rely on the typed adapter and row evidence. A row receipt cannot attest
  independent scalar acceptance. Version the verifier before changing this
  policy. verify_in_writer_zone tests an externally supplied zone for legacy
  releases and returns the ordinary verification result. A match proves neither
  a unique writer zone nor past commit order.
* On PostgreSQL 16.12 run tests/test_remediation_orm_contract.py after DDL
  changes. Update ORM constraints, check the audited pg16-contract.json diff
  and review migrations manually. Preserve all published migrations.
