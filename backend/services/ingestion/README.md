# Ingestion service

This service owns the existing `andromeda.ingestion.universities.bmstu.*`
capture, parser, normalizer and source-contract namespaces. The
`andromeda_parser` namespace owns CLI orchestration, candidate bundles, exact-key
diffs and reviewer materialization. Both are installed from
`services/ingestion/src`; there is no second parser source tree.

With the default `db1` mode the operator flow remains capture → parse → stage → diff → review → validate →
dry-run → commit. The parser/ingestion package has no API or database runtime
dependency and writes only capture, candidate, and reviewed-bundle artifacts.
The separate `services/ingestion-cli` composition package owns the operator
entry point and calls API application use cases for durable proposal state,
release status/export, and canonical publication.

The existing operator command remains available as `andromeda-bmstu`:

```powershell
uv run --package andromeda-ingestion-cli andromeda-bmstu list
uv run --package andromeda-ingestion-cli andromeda-bmstu ingest --help
```

Review uses exact external keys. Similarity is only a reviewer hint; ingestion
does not merge records or publish canonical data by itself.


## DB 2.0 compatibility workflow

In a separate PowerShell session, start from `backend` after the
[DB 2.0 lab installation](../../db_v2/INTEGRATION.ru.md). These commands
work offline. The last two read the reviewed BMSTU bundle from this checkout.

```powershell
$env:ANDROMEDA_DATA_MODE = 'db2'
$tool = '.venv/Scripts/andromeda-bmstu.exe'
& $tool list
& $tool ingest --help
& $tool parse catalog-html --input tests/fixtures/bmstu/ingestion/catalog.html
& $tool ingest validate --input data/bmstu-2026
if ($LASTEXITCODE) { throw 'Bundle validation failed' }
& $tool ingest dry-run --input data/bmstu-2026
if ($LASTEXITCODE) { throw 'Projection failed' }
```

For frozen inputs use `ingest capture --mode fixture --fixture-dir DIR --output COPY`
and `ingest parse --input COPY --output REPORT`. For a local 2026 Appendix 8.1 PDF use
`ingest parse-admission-plan --input PDF --output REPORT`. Use new private output
paths. Live capture and `probe` are disabled. An unknown data mode exits with code 2.

* `validate` reports structural errors and exits with code 2 for an invalid
  bundle. Both checks reject staged candidates.
* `dry-run` maps the reviewed input and computes the compatibility projection in
  memory. The checked-in bundle gives 17,936 DTOs. Compare `input_digest` and
  `dto_sha256` with the two values pinned by
  [compat.install](../../db_v2/andromeda_db2/sql/0026_compat.sql).
  No active release is consulted and a preview grants no publication rights.
* Only `db2-publish --input data/bmstu-2026` writes to the isolated compatibility
  store. The lab must supply `ANDROMEDA_DB2_IMPORTER_DSN`. The database verifies both
  digests. The SQL contract requires a new migration to admit a different snapshot.
* Legacy `stage`, `diff`, `review-template`, `review`, `remoderate` and `commit`
  are unavailable in this mode. A directory cannot attest to the active release,
  a vacant bootstrap slot, registered proposals or actor-bound decisions. For
  university card updates use the separate DB 2.0 ingestion, review and publication
  workflow in the lab guide. It does not import pending legacy proposals.
