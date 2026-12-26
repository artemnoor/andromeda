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
* Only `db2-publish --input data/bmstu-2026` writes to the isolated v1 compatibility
  store. The lab must supply `ANDROMEDA_DB2_IMPORTER_DSN`. The database verifies both
  digests. The SQL contract requires a new migration to admit a different snapshot.
* Legacy `stage`, `diff`, `review-template`, `review`, `remoderate` and `commit`
  are unavailable in this mode. A directory cannot attest to the active release,
  a vacant bootstrap slot, registered proposals or actor-bound decisions. For
  university card updates use the DB 2.0 catalogue workflow below.

## DB 2.0 catalogue updates through `db2-catalog`

Use the lab loader to create the first release. For an update, set
`ANDROMEDA_DATA_MODE=db2` and use the same installed `$tool` as above.
The input to this workflow is a bound delivery for **one** university.
An offline parse report or a v1 compatibility bundle cannot replace it.
The workflow does not import pending legacy proposals or change the v1 snapshot.

### Prepare one packet

Supply a private UTF-8 JSON file with exactly three keys. Use the actual
organization UUID, a stable delivery UUID and the array of cards prepared by
[`AcademicBinder.bind`](../../db_v2/andromeda_db2/catalog_intake.py)
after attaching the applicable `edition_id` and `curriculum_release`.
Use the same inputs as the lab loader just before `Portal.stage`.
For example, serialize this object in the loader's calling code, using its
existing IDs and bound cards.

```python
packet = {"organization_id": str(o), "delivery_id": str(batch), "cards": cards}
with packet_path.open("x", encoding="utf-8") as output:
    json.dump(packet, output, ensure_ascii=False, allow_nan=False)
```

Retain the packet and receipts in the private lab workspace. Do not mix
credentials into the packet. Configure each role in a separate session.
Supply its sandbox DSN and matching session token through the environment.
The lab has separate logins for each role. Never print the values.

| Action | DSN variable | Token variable | Lab session |
|---|---|---|---|
| stage | `ANDROMEDA_DB2_IMPORTER_DSN` | `ANDROMEDA_DB2_IMPORTER_TOKEN` | importer |
| head, diff and base check for review | `ANDROMEDA_DB2_DSN` | `ANDROMEDA_DB2_PUBLIC_TOKEN` | public with the reader login |
| review decision | `ANDROMEDA_DB2_REVIEWER_DSN` | `ANDROMEDA_DB2_REVIEWER_TOKEN` | reviewer |
| commit | `ANDROMEDA_DB2_EDITOR_DSN` | `ANDROMEDA_DB2_EDITOR_TOKEN` | editor |

### Stage and compare

Set `$packet` to the input path. As importer, run

```powershell
& $tool db2-catalog stage --packet $packet
```

Use the returned delivery `id` and `sha256`. A non-null `issue` means quarantine.
The CLI returns the original receipt with a nonzero exit code. Stop and inspect
the issue. Reuse an ID only for the same packet. The digest covers the ordered
`cards` array as PostgreSQL JSONB, using the exact `cur.hash` convention.
It excludes envelope IDs and file formatting.

As reader, set `$sha` from that receipt and `$expected` to the active catalogue
`release_id` from `GET /api/v2/programs` on this lab. Keep that UUID for all steps.
If a plan changed and the catalogue returns 503, read just the release UUID
under the same reader grants with `& $tool db2-catalog head`. A successful head
check says nothing about availability of any card or list.

```powershell
& $tool db2-catalog diff --packet $packet --sha256 $sha --expected $expected
```

`changed_fields` lists public fields that differ, including admissions, source
locators, editorial corrections and linked plan versions. Equivalent source
timestamps compare equal. `unchanged` applies only to these visible fields.
Private observation and decision IDs remain covered by the packet digest.
`not_visible` (404) can include withdrawn cards and does not establish absence.
When a curriculum has changed, `stale_curriculum` means the current card
cannot be compared. Ask the authorized auditor to verify the historical card
against the source. Publish the new curriculum and include all affected cards
in the reviewed delivery. No stale card is returned by this command.
The comparison alone cannot establish that the database accepted the packet.

### Review and commit

The reviewer must inspect the changes, original evidence and receipt, then
supply `$rationale` without secrets or personal data. This session needs both
reader and reviewer variables. The two logins must be distinct and refer to
the same running database. A reader lock protects the expected release until
the reviewer transaction commits. The server verifies the delivery, digest,
authority and separation of the importer and decision maker.

```powershell
& $tool db2-catalog review --packet $packet --sha256 $sha --expected $expected --rationale $rationale
```

Retain `decision_id`. The returned `release_id` is the checked base. Replaying a
decision can return the existing ID. It does not rebase a previous decision.

The editor supplies `$organization` and `$delivery` from the reviewed packet.
Generate one new `$command` UUID per publication and retain it before sending.

```powershell
& $tool db2-catalog commit --organization $organization --delivery $delivery --expected $expected --command $command
```

Use the returned install receipt to verify the published release. Retry an
interrupted command with the exact original arguments. On `stale_release`
stop, compare again and check whether a fresh delivery and review are needed.
On `digest_mismatch` compare the original receipt and packet. Handle nonzero
exit codes before consuming output. Errors use JSON with a stable `error` code
except for quarantine, which preserves the staging receipt.
