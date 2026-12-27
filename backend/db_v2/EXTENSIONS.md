# Adding a type to Andromeda DB 2.0

On 0030 and later, [obtain a review for every owner](EVIDENCE_REVIEW.md#registry) after installing the schema and before the first write. This also applies to a new schema version. Offline previews do not write data.

Starting with 0033, a reviewer can publish a vocabulary and approve the type
in that order in one short transaction. Finish that transaction before waiting
for a writer in a different connection. Registry changes can wait for writes
across organizations. A permitted replay can return the original receipt
after a referenced object was merged or split. New commands must reference
active objects. Each replay checks the current owners and the original payload.
[Operational details](INTEGRATION.ru.md#словарь-согласование-и-повторы).

For file-level evidence use [managed delivery](DELIVERY.ru.md) with
[versioned bindings](JOURNAL.ru.md) and [shared ownership](JOINT.ru.md).

For a standalone package see [project setup](PROJECT.ru.md), [declarative rules](RULES.ru.md),
[version comparisons](COMPARE.ru.md) and [guarded partial updates](CHANNEL.ru.md).

A new kind such as `ext_instrument` belongs to a publication channel such as
`equipment`. Its complete declaration lives in a TOML or JSON file. The same
file drives input checks, PostgreSQL DDL, provenance, dependency traversal,
publication policy and the SQLAlchemy table for that schema version. The
declaration contains no SQL expressions.

## Use the SDK outside the checkout

From `backend/db_v2` in a dedicated Python 3.11+ environment, run
`python -m pip install .`. The console command `andromeda-types` accepts
the arguments shown below after `python -m andromeda_db2.extensions`.
To build a local wheel with preinstalled setuptools 68+ and wheel, run
`python -m pip wheel --no-build-isolation --no-deps --no-index . -w dist`.
The development build includes SQL migrations, Alembic scripts and the
built-in identity map. Example data and pinned source files stay with the
source repository. Pass its path as `product_root` when calling the
BMSTU adapter from a separate environment.

## Try it without a database

Use Python 3.11+ with [the DB 2.0 dependencies](pyproject.toml). From
`backend/db_v2` try the [room](examples/typed/room.toml) and
[instrument](examples/typed/instrument.toml) declarations.

```powershell
python -m andromeda_db2.extensions init ext_lab --channel labs
python -m andromeda_db2.extensions targets
python -m andromeda_db2.extensions check --complete examples/typed
python -m andromeda_db2.extensions schema examples/typed/instrument.toml
python -m andromeda_db2.extensions validate examples/typed/instrument.toml examples/typed/instruments.jsonl
python -m andromeda_db2.extensions plan examples/typed/batch.jsonl examples/typed
python -m andromeda_db2.extensions compile --complete --transaction examples/typed
```

The plan reports two rows and no missing contracts. In
[batch.jsonl](examples/typed/batch.jsonl) the instrument comes first and
points to a later room through `{"$ref":"room-a"}`. The loader writes the
room first. The example uses synthetic UUIDs for offline checks. Use real
source observations, decisions and referenced identities in a database.
The [executable integration example](tests/test_0513_bundle.py) replaces
these example identifiers in a disposable database and replays the batch.

* `check` and `compile` take a list of files or schema directories. They
  report or resolve prerequisites in dependency order. Use `--complete` to
  require all versions from a fresh installation with the registry. A partial package may
  require already installed contracts. Directory discovery is nonrecursive.
* `schema` emits JSON Schema for forms. Cross-field, reference and server
  checks remain necessary. `x-after`, `x-target`, `x-evidence` and decimal
  limits describe additional rules. `validate` checks fields alone.
* `plan` checks envelopes, local links and business periods in a mixed file.
  A nonempty line counts as one row. Missing or cyclic local references,
  duplicate keys, unknown fields and invalid values stop the batch before
  any database write. Existing UUIDs are checked on the server.
* Use `-o FILE` with init, schema or compile to create a new file. CLI
  commands need no credentials and never open a database. Review compiled
  DDL as part of a migration. Use `--transaction` only for standalone SQL
  in an isolated marked database under the owner with stop-on-error.

## Draft several related types with one definition

The [herbarium example](examples/herbarium/tables.toml) describes three source
tables in reverse dependency order. From this directory run

```powershell
andromeda-types bundle examples/herbarium/tables.toml --strict -o herbarium
andromeda-types check herbarium/contracts --complete
andromeda-types compile herbarium/contracts --complete --transaction -o herbarium/install.sql
```

The first command calls `scaffold_bundle(definition, output, input_dir=None,
strict=True)`. A single TOML or JSON document supplies a default `channel` and
a nonempty `tables` list. Each table needs a distinct `file`, `kind` and `key`.
A per-table `channel` overrides the default. `key` takes a header or an ordered
list of two or more headers. `key_field` keeps a single key as a text field.
Optional properties include `separator`, `namespace`, `fields` and `metadata`.
List only CSV or TSV filenames. All inputs come from the same trusted directory,
by default the definition's parent. Pass `--input-dir` to select another one.

Each named field uses the regular contract rules, plus `column` and optionally
`source`. Use a single heading for a value and a list for a group of local key
columns. `source` names a table and defaults the rule to `reference`. A link can
reuse a primary key or a previously bound field. A one-element column list
is useful when a regular field already consumes the same heading. `references`
takes a JSON array in a single cell. To build a hierarchy, point `source` at the
same table and make a parent reference optional. Keep a nonempty field for the
root, such as `key_field = "code"`. The usual cycle checks apply.
For UUID references to installed kinds use `type` and `target` directly.
`metadata` maps headers to row attributes, such as `valid_from`.

All local references are checked against the declared types and the actual
input rows. The order of files and rows does not determine the write order.
The strict switch rejects unmapped columns. Without it, review the generated
text fields listed in `generated_fields`. Row values are omitted from this
summary. A validation error occurs before the output folder is created.
Preview does not grant approval or register any observations. SQL is emitted
only by the separate compile command. Install reviewed declarations as a
trusted owner using the existing transaction and role procedure.

Keep the resulting layout and declarations with the adapter. Use `Bundle.plan`
and `Bundle.read_delivery` for later editions. Evolve a field set with `evolve`
and attach a new source with `add`. All three commands `scaffold`, `add` and
`evolve` understand `--link-key NAME TABLE HEADER [HEADER ...]`. For an existing
scalar key, this adds a new link without requiring another copy of the input
column. In the Python API the corresponding binding uses a tuple of headers,
for example `{("Код",): Column.link("specimen", "specimens.csv")}`. A new
relationship on an existing schema is optional, preserving prior versions.
The example [integration test](tests/test_0513_draft_bundle.py) verifies the
typed values, both links and the exact receipt set on PostgreSQL.

## Start from a table you already have

The synthetic library sample uses [shelves.csv](examples/library/shelves.csv)
and [volumes.tsv](examples/library/volumes.tsv) as supplied. Both use codes
such as `001`, both have a column named `Название`, and the two tables
use different separators. There are no observation IDs in the source files.

To start a new type with your own headers, use a fresh destination folder.
The following example works with the shelf file alone.

```powershell
python -m andromeda_db2.extensions scaffold examples/library/shelves.csv --kind ext_shelf --channel library --separator semicolon --key-column "Код" --key-field code -o draft
python -m andromeda_db2.extensions plan examples/library/shelves.csv draft/contracts --layout draft/layout.json --preview
```

`scaffold` reads only the UTF-8 header and produces an editable JSON
contract under `draft/contracts` plus a separate input mapping. By default, the
initial fields are required text. Review their types, names, descriptions, evidence
and optionality. If you rename a field, update its mapping too. The selected
key is used for idempotency. The optional `--key-field code` also preserves
it as a text field without a kind prefix. In a hand-written layout set
`"key_field": "code"` and declare that text field without mapping a second
column to it. Keep the mapping file outside the contracts
directory. Review any source headings before sharing these drafts.

For a linked example, use the [reviewed contracts](examples/library/contracts)
and [layout](examples/library/layout.json) already in the repository.

```powershell
python -m andromeda_db2.extensions plan examples/library/volumes.tsv examples/library/contracts --include examples/library/shelves.csv --layout examples/library/layout.json --preview
```

Expect four rows, four missing observations and four missing decisions.
Preview checks fields, links and periods, including linked rows that come
later. It reports counts only and allows absent evidence. Explicit nulls and
malformed identifiers still fail. Use standard hyphenated UUID strings or
Python UUID objects for metadata and references. Remove `--preview` to require evidence.
A successful offline check cannot establish database permissions, ownership
or the contents of an observation.

* By default each filename in the layout must match an explicitly supplied input.
  Each entry fixes `kind`, `version` and every column, including `key`.
  CSV uses a comma by default and TSV uses a tab. An optional `separator`
  can be `semicolon`, `comma` or `tab`. Use the layout on its own without
  global `--columns` or `--separator`.
* A layout prefixes keys with the kind, for example `ext_shelf:002`.
  List reference field names under `local` to interpret a cell as a raw
  key of the target kind. A list uses a JSON array of strings. Keep leading
  zeros. An initial @ is literal in these fields. An ordinary reference
  outside `local` accepts a UUID or an explicit link like `@ext_shelf:002`.
* Keep command keys stable for an exact retry. With `Writer.write` use a
  fresh input key for a correction and bind it to the entity, prior version
  and new evidence. With `Writer.revise` keep the source keys and choose a
  new `edition` for the next correction. It derives the command key for you.
  Switching from a layout to a generic table changes keys unless you
  supply their full, prefixed form.

An adapter can supply evidence without editing either table. In this example
`evidence_by_key` is a dictionary from each of the four prefixed keys to
its actual pair `(observation_id, decision_id)`. Missing and extra keys,
and attempts to mix the dictionary with inline or default IDs, fail.

```python
from pathlib import Path
from andromeda_db2.extensions import Bundle

folder = Path("examples/library")
bundle = Bundle.load(folder / "contracts")
items = bundle.read(folder / "volumes.tsv", folder / "shelves.csv",
                    layout=folder / "layout.json", evidence=evidence_by_key)
result = writer.write(items)
```

See the [end-to-end test](tests/test_0513_layout.py) for installation,
role connections, distinct evidence per row, reversed replay, publication,
exact decimal reads and verification.

## Add a linked table to a reviewed package

The [reading sessions](examples/library/readings.tsv) have their own codes,
a book code, a date and a seat count. Keep the two original files unchanged.
Starting from the original two-table layout, run

```powershell
andromeda-types add examples/library/readings.tsv examples/library/contracts --layout examples/library/layout.json --kind ext_reading --channel library --key-column "Код" --key-field code --link "Книга" volume volumes.tsv --field "Дата" day date --field "Мест" seats integer -o readings
andromeda-types check readings/contracts --complete
andromeda-types plan examples/library/readings.tsv readings/contracts --include examples/library/volumes.tsv --include examples/library/shelves.csv --layout readings/layout.json --preview
```

This produces a third kind. Preview covers two sessions, two volumes and
two shelves. Specify the target **file label** in `--link`. The draft uses
its reviewed kind and supplier namespace, even when the new table has a
different namespace. `--link-list` accepts a JSON array of source codes.
Use `--reference HEADER FIELD KIND` for a UUID already assigned to a subject,
including any of the built-in kinds listed by `andromeda-types targets`.

`--field HEADER FIELD TYPE` specifies a typed column. Use `--optional HEADER`
for an explicitly named field or link that can be absent. Use
`--metadata HEADER valid_from` and `--metadata HEADER valid_to` to map dates
that govern the whole row. These options also work when drafting the first
sheet with `scaffold`, except for links to other input files. Unspecified
headings become text fields. Each row needs a nonempty field object. When
a key and an optional link are the only two columns, use `--key-field code`
to preserve the original code on rows with an empty link. The lookup key
alone does not become an asserted field. Check the draft before installing it.

The same operation in Python permits a full field definition, including
an exact decimal bound, an enumeration or an ordering constraint.

```python
from andromeda_db2.extensions import Bundle, Column

catalog = Bundle.load("examples/library/contracts")
new_type = catalog.add_table(
    "examples/library/readings.tsv",
    layout="examples/library/layout.json", output="reading-draft",
    kind="ext_reading", channel="library", key_column="Код", key_field="code",
    bindings={
        "Книга": Column.link("volume", "volumes.tsv"),
        "Дата": Column("day", {"type": "date"}),
        "Мест": Column("seats", {"type": "integer", "min": 1}),
    },
)
```

The input bundle stays unchanged. Load the new contracts directory before
using the new layout. Each source label and each kind being added must be
new. Input data is read during preview or import. The draft operation reads
the new header and the reviewed specifications only. Existing customers
can keep their previous typed receipts. Send just the new file with
`partial=True` and `known=prior_receipts`, as illustrated in the
[installation and replay test](tests/test_0513_add_table.py).

To add typed fields or links to an existing sheet, pass the same `bindings`
to `Bundle.evolve` or use `--field`, `--reference`, `--link`, `--link-list`
with `evolve`. New columns in that path are optional. An existing field or
row-level metadata cannot be remapped this way. Preserve all earlier
versions of the supplied package when reviewing changes.

## Use a composite key and a multi-column reference

[These two tables](examples/reading_rooms) use the same room number in two
buildings. Their headers and values remain unchanged. The order of the key
parts is an explicit mapping decision. A consuming table can use different
headers, a different field order and a different supplier namespace.

```python
from pathlib import Path
from andromeda_db2.extensions import Bundle, Column, scaffold

src = Path("examples/reading_rooms")
room_key = ("Корпус", "Аудитория")
scaffold(
    src / "rooms.csv", "ext_room", "reading", room_key, "spaces",
    separator="semicolon",
    bindings={
        "Корпус": Column("building", {"type": "text"}),
        "Аудитория": Column("number", {"type": "text"}),
        "Название": Column("name", {"type": "text"}),
    },
)
base = Bundle.load("spaces/contracts")
base.add_table(
    src / "visits.tsv", layout="spaces/layout.json", output="visits",
    kind="ext_visit", channel="reading", key_column="Код", key_field="code",
    bindings={
        room_key: Column.link("room", "rooms.csv"),
        "Читателей": Column("visitors", {"type": "integer", "min": 0}),
    },
)
package = Bundle.load("visits/contracts")
layout = "visits/layout.json"
preview = package.plan(src / "visits.tsv", src / "rooms.csv",
                       layout=layout, preview=True)
assert preview["versions"] == {"ext_room@1": 3, "ext_visit@1": 2}
```

* For a composite key, `key_columns` pins the ordered headings. Each cell
  must contain text. Leading zeroes, delimiters, case and Unicode survive.
  Identity uses original cell text even when a separate field converts it
  to a date or integer. A one-column key retains the old `kind:value` label.
  A composite label uses `kind#["a","b"]`. Obtain these labels through
  `plan(..., evidence_template=...)` or the writer's receipts.
* A tuple mapped to `Column.link` produces `link_columns`, a single local
  reference. Shared key and link columns work. A heading used only to look
  up a target produces no extra field unless explicitly bound. Set
  `required=False` on the link or use `add --optional-link-key` to allow
  all its cells to be empty. All
  other rows must supply every part.
* For a single cell, `Column.link` and `Column.link(..., many=True)` derive
  `link_widths` from the target. Supply a JSON array of strings for one
  composite key or an array of arrays for multiple keys. Empty, repeated or
  missing key headings fail before writing the draft.
* Review, install and publish as usual. Key composition belongs to the source
  adapter. All resolved links are typed subject UUIDs in PostgreSQL. Reordering
  a key in the mapping requires a reviewed remap of previous bindings.

## Keep overlapping supplier codes distinct

Use `namespace="east"` with `bundle.read` or `bundle.plan` when independent
suppliers share the same layout. Use `--namespace east` with `plan` or
`scaffold` to do the same from the command line. A scaffold saves the name
in the mapping. Choose either a common name at read time or names per table
in the layout. Combining both is rejected even for a partial feed.

A namespace matches `[a-z][a-z0-9_]{0,39}`. Keep it stable. A new prefix
creates different source keys. Keep omitting it for old feeds unless the
adapter has explicitly reconciled the old identifiers. The key field still
stores the original code. A qualified key looks like `east.ext_volume:001`.
Local references use the same namespace by default, both for individual
values and for arrays. Override the target for a local field by adding
`"link_namespaces": {"shelf": "campus"}` to that table's layout. Explicit
`null` selects an unqualified target. This changes neither ownership nor
permissions. The database still resolves and checks the actual target UUID.

After validating the headers, pass `--preview --evidence-template PATH`
to `plan` to create a private JSON file with the exact source keys and
`[null, null]` values. Inputs must be entirely unbound. The option never
overwrites an existing file. Fill the observation and decision IDs for each
key and check the result using `--evidence PATH` without `--preview`.
The SDK equivalents are `bundle.plan(..., preview=True, evidence_template=path)`
and `bundle.read(..., evidence=mapping)`. The template contains source keys,
which may be sensitive. Store it separately from public schema files.

The [two-supplier test](tests/test_0513_source_names.py) covers links,
separate batches, receipt replay, publication and duplicate-code handling.

## Link to earlier files without resubmitting them

With the same layout, explicitly select a subset of files. Bind the links
to the results of a previous write. Only incoming rows need new evidence.
For example, with the folder, bundle and adapter bindings above, send two
separate batches to an empty library.

```python
layout = folder / "layout.json"
shelf_evidence = {k: v for k, v in evidence_by_key.items() if k.startswith("ext_shelf:")}
book_evidence = {k: v for k, v in evidence_by_key.items() if k.startswith("ext_volume:")}
shelves = writer.write(bundle.read(folder / "shelves.csv", layout=layout,
                                   partial=True, evidence=shelf_evidence))
books = writer.write(bundle.read(folder / "volumes.tsv", layout=layout,
                                 partial=True, known=shelves, evidence=book_evidence))
```

`known` maps source keys to matching receipts with kind, schema version,
source key, entity UUID and version UUID. Preserve each vetted association
in your adapter. A link uses the entity UUID. The date and channel of the
release determine which version to include. A key in the incoming table
must be absent from `known`. Supply corrections in `previous`. Local links
to other input rows and links to earlier batches can share a field. For
hand-built items use `prepare(items, known=shelves)` before passing them
to the writer. PostgreSQL still checks the kind, owners and authorization.

For offline preview use `plan --partial --known` with the original layout
and an existing bindings file. The [example](examples/library/shelves.example.json)
has fictitious identifiers for offline use only. The [integration test](tests/test_0513_incremental.py)
loads the two files separately, corrects one book and checks both releases.

### Keep a private binding map across deliveries

`save_bindings(path, written, prior=earlier)` stores only the source key, kind,
schema version, entity UUID and version UUID. The optional prior map retains
keys absent from this delivery. A key cannot silently change kind, lose a
schema version or point to a different subject. `load_bindings(path)` checks
the entire map, including duplicate JSON keys, before use. Protect this
local file and retain the original receipts and source material separately.
Use one map per owner and supplier namespace. Source maps are trusted
adapter data. They cannot establish provenance or the latest committed version.

Use `plan --prior saved.json --preview` for a mixed delivery. Read the
counts in `bindings` before submitting corrections. Matching keys are
candidates for review, even when the new payload looks identical. Use
`read(..., prior=prior)` or `read_delivery(..., prior=prior)` to resolve
only the targets outside the file. The stricter `known=` still rejects
an incoming key from the known set. Choose one argument.

```python
from andromeda_db2.extensions import load_bindings, previous_for, save_bindings

prior = load_bindings("first.json")
items = bundle.read(volumes, layout=layout, partial=True, prior=prior, evidence=proofs)
previous = previous_for(items, prior, additions={"ext_volume:003"})
written = writer.revise(items, previous=previous, edition="release-02")
save_bindings("second.json", written, prior=prior)
```

Only keys explicitly reviewed as new go in `additions`. Omit the argument
when correcting existing subjects only. After an interrupted attempt, retry
with the same previous map and edition. A new complete map is published by a
local hard link, so use a private directory on a filesystem that supports it.
Identical bytes can be retried. A different existing file is never replaced.
For remote storage use the adapter's own durable conditional write instead.

## Add columns and correct existing subjects

The next [library export](examples/library/revised/volumes.tsv) reorders the
original columns, adds a binding description and supplies one extra volume.
To draft an additive change from a reviewed layout, run the following from
`backend/db_v2` with a new destination directory.

```powershell
andromeda-types evolve examples/library/revised/volumes.tsv examples/library/contracts --layout examples/library/layout.json -o library-next
andromeda-types check library-next/contracts --complete
andromeda-types plan examples/library/revised/volumes.tsv library-next/contracts --include examples/library/shelves.csv --layout library-next/layout.json --preview
```

The preview covers two shelves at version 1 and three volumes at version 2.
Only the header is read by `evolve`. It copies the supplied declarations to
JSON, preserves old rules and by default adds optional text fields to one new version.
The new directory contains its own layout. Source names, links, precise
decimal constraints, mapped keys and prior versions are retained. The source
filename identifies a sheet. All sheets of the affected kind must use the
latest supplied version and will advance together. Removed or renamed
columns require explicit review. Check the names, types and evidence for the
new fields before installation. Repeat with the next layout for another
table. To perform the same operation in Python, call
`bundle.evolve(path, layout=layout_path, output=destination)`.

For a reviewed set of corrections, use the actual result of the previous
write. Keep its `source_key` along with the typed IDs. The writer rejects
swapped receipts before sending any correction. For a result saved before 0013,
verify the original key against the adapter records, then supply it as
`source_key` in a working copy of the receipt. Keep the original unchanged.
Never reopen a sealed run to obtain a new SDK representation.
Provide exactly one binding for each input key. A previous receipt
identifies the subject and version being corrected. Explicit `None` at a
key requests the ordinary create operation with its original replay key.
Missing bindings, extra keys and pre-specified targets are rejected. The
example assumes an installed second package, fresh row evidence, a writer
and a prior result from the first package.

```python
next_bundle = Bundle.load("library-next/contracts")
items = next_bundle.read(
    "examples/library/revised/volumes.tsv", "examples/library/shelves.csv",
    layout="library-next/layout.json", evidence=new_evidence,
)
bindings = {**previous_result, "ext_volume:003": None}
updated = writer.revise(items, previous=bindings, edition="release-02")
```

The four carried rows each make a new assertion with their own evidence,
even if a field value stayed the same. The fifth row creates a subject.
No missing row is interpreted as a deletion. When correcting only a subset,
supply that subset with the corresponding bindings and resolve outside
links to their reviewed UUIDs. Check key-to-subject correspondence before
writing. The source label catches mistakes in a handoff. It cannot certify
the contents of a manually altered receipt. A mapping from a source code to its subject is adapter input.
The database checks the supplied identity, parent, period, organization,
access and provenance. Reuse the same edition, bindings and inputs after
an interruption. A change to a completed correction needs a new edition
and the correct parent. The [end-to-end test](tests/test_0513_evolve.py)
shows both releases, a replay in reverse order and a conflicting retry.

## Import a spreadsheet export

Start with a UTF-8 table. The header includes the input key, business
interval, evidence, optional identifiers and a column per declared field.
The second line already names the kind and schema version. Fill in the
remaining columns before importing. A file ending in `.tsv` uses tabs.
Use `--separator semicolon` for semicolon-separated exports.

```powershell
python -m andromeda_db2.extensions template examples/typed/room.toml -o rooms.tsv
python -m andromeda_db2.extensions plan examples/typed/instruments.csv examples/typed --include examples/typed/rooms.csv
```

The [instruments](examples/typed/instruments.csv) file refers to the later
[rooms](examples/typed/rooms.csv) file. The result is identical to
[batch.jsonl](examples/typed/batch.jsonl), including idempotency keys.
The [integration test](tests/test_0513_bundle.py) submits both formats and
compares the database identities, versions, claims and receipts.

* Use one unique input key across files. The key stays text, including
  leading zeros. Use `@room-a` for a local reference or a UUID for an
  existing record. Only reference columns interpret the at sign.
* Use JSON arrays for lists and partners. Within a list of references
  use values like `["@room-a","@room-b"]`. Follow CSV quoting rules.
* Use `true` or `false` for flags and a dot for decimals. Empty cells
  omit optional values. A blank date leaves an unknown bound unless
  the matching open flag is set. Keep identifier and high precision
  columns as text when exporting from spreadsheet software.
* Provide a kind on each line when the package contains multiple kinds.
  Use `fields.key` for an application field called key. Unknown or
  repeated columns and rows of the wrong width are errors.
* For headers in another language, put a JSON object in a separate
  file outside the schema directory. For example, save
  `{"Код":"key","Название":"fields.name"}` as `mapping.json` and add
  `--columns mapping.json` to `plan`. Unmapped columns must already
  use declared names. Each mapping must be used by at least one table.
  Linked JSONL files keep their normal keys. In Python the same mapping is
  `columns=` and the separator is `delimiter=` on `bundle.read`.
  To read linked files pass `bundle.read("instruments.csv", "rooms.csv")`.
  For simple imports you may pass existing `observation_id=` and
  `decision_id=` as defaults. Preserve a row's actual evidence.
* Use the source adapter when the export uses domain-specific terms,
  new units or inferred identifiers. No implicit conversions or
  automatic evidence approvals are performed by the table reader.

## Declare a type

```toml
kind = "ext_reservation"
channel = "labs"
version = 1

[fields.instrument]
type = "reference"
target = "ext_instrument"

[fields.opens_at]
type = "instant"

[fields.closes_at]
type = "instant"
after = "opens_at"

[fields.notes]
type = "texts"
required = false
max_length = 250
```

Add the referenced contract to the package or install it first. A self
reference is possible. Create a root without its optional link first.
A reference targets a **subject ID**. Publication resolves the appropriate
version for the release's day and known evidence. Use `uuid` only for an
opaque value that carries no such dependency.

| Field type | Storage | Input and checks |
| --- | --- | --- |
| `text`, `texts` | text, text[] | Nonblank strings. Nonempty lists. Optional `max_length` per element. |
| `enum` | text | A nonempty `values` array of distinct choices. |
| `integer` | bigint | Signed 64-bit value and bounds. Booleans are distinct. |
| `decimal` | numeric | Prefer a decimal string or Python Decimal. Floating point Python inputs are rejected. |
| `boolean` | boolean | True or false. Zero and one remain numbers. |
| `date` | date | Calendar date in YYYY-MM-DD or Python date. |
| `instant` | timestamptz | ISO timestamp with seconds, at most six fractional digits and a UTC offset or Z. |
| `uuid` | uuid | Canonical hyphenated UUID or Python UUID. |
| `reference`, `references` | uuid, uuid[] | One subject or a nonempty ordered array of distinct subjects of `target`. |

Use `min` and `max` for inclusive numeric bounds. JSON and TOML decimal
constraints retain their exact digits. Supply Python `Decimal` for fractional
constraints. `render_json(contract.json_schema())` preserves their precision
when exporting a schema. Decimal inputs must fit the
[PostgreSQL 16 numeric limits](https://www.postgresql.org/docs/16/datatype-numeric.html).
Use `exact=True` on publication reads when these values matter. It returns
fractions and integral values wider than 19 digits as Decimal. Normal reads
keep the caller's JSON decoder, including its rounding and integer limits.
`after` requires a
strictly greater value of the same numeric, date or instant type. If the
dependent field is present its prerequisite must also be present. The
compiler, writer and generated database constraint check the ordering.
All fields default to required. Omit an optional field to leave it absent.
Explicit JSON null is invalid. If absence and unknown carry different
business meanings, represent that distinction in a typed status field.

The default evidence for every supplied field is `fact`. It generates a
predicate, a typed claim backed by the exact observation and a receipt
bound to this version. Use `evidence = "row"` for reviewed structural
metadata supported by the row observation and decision. It does not create
a separate claim. Keep independent business facts under `fact`. For example
the room's host is a structural link, its capacity an accepted fact. Both
link types contribute dependencies and owners regardless of evidence mode.

## Capture a complete local delivery

For a small UTF-8 CSV, TSV or JSONL export observed as one document, use
[CapturedFile](andromeda_db2/sources.py). This path stores the original bytes
once and reuses the same in-memory copy for parsing. File-level observations
preserve the BOM, line endings and trailing whitespace. Parsing skips a UTF-8
BOM. The recorded locator is `file` with the basename. The supplier is stable
within the organization. The dataset, basename and edition label identify a
document edition under that source. Keep all four labels stable on retry.
Reusing one edition with different content fails. Two suppliers delivering
identical bytes have separate artifacts.

```python
from datetime import datetime, timezone
from andromeda_db2.extensions import Bundle
from andromeda_db2.sources import CapturedFile

library = Bundle.load("examples/library/contracts")
file = CapturedFile.read(
    "examples/library/shelves.csv", supplier="east", dataset="library",
    edition="december", observed_at=datetime(2026, 12, 12, tzinfo=timezone.utc),
)
options = {"layout": "examples/library/layout.json", "partial": True, "namespace": "east"}
assert library.plan(file, preview=True, **options)["rows"] == 2
```

Use the real local acquisition time with an explicit UTC offset. The SDK
records it as the observation time. For an identical artifact, storage keeps
the first acquisition. The source has unknown authority and no inferred
publication date. The adapter independently chooses the key namespace for
rows. Use the same namespace on every retry and correction for these rows.

After reviewing the schema and installing the bundle, the following function
needs an idle importer, an idle editor and the application's explicit review
step. The supplied `review` function should look up or record an authorized,
idempotent decision on the observation and return its ID. It uses a separate
reviewer connection and `run.writer(reviewer, reviewer_token, "decide")`.
If the decision is pending, exit the attempt with an exception and resume it later.
The adapter also supplies `save_receipts`, an idempotent store keyed by the
run and the source keys. It must preserve the original IDs on retry.

```python
from andromeda_db2.extensions import Writer
from andromeda_db2.sources import claim_files

def submit_shelves(org, importer, it, editor, et, run_key, review, save_receipts):
    with claim_files(importer, it, org, run_key, "shelf-layout-v1",
                     {"shelves": file}) as (run, observations):
        if run.result is not None:
            return run.result
        ingest = run.writer(importer, it, "ingest")
        evidence = observations["shelves"]
        decision_id = review(run, file, evidence)
        rows = library.read(file, observation_id=evidence.observation_id,
                            decision_id=decision_id, **options)
        writer = Writer(org, run.writer(editor, et, "edit"), et, ingest, it)
        written = writer.write(rows)
        save_receipts(run_key, written)  # persist idempotently before closing
        return run.finish(editor, et, "succeeded", {"canonical_total": 1})
```

A file checksum (`content_digest`) describes its original bytes. A file's
`input_digest` also includes its supplier, dataset, basename, edition, media
type and observation time in UTC with microsecond precision. `claim_files`
binds the full set of client labels and input digests before any replay. It
derives the artifact IDs directly from the captured bytes and registers
all observations in one transaction. Each result exposes `source_id`,
`artifact_id` and `observation_id`. File order is immaterial.
Two labels may refer to separate documents that have identical bytes. On a
sealed replay `run.result` is present and the observation map is empty.
Change the revision string whenever the mapping or parser changes. Never
reuse a run key with a different revision or a new observation time.

There are two shelves and one observation in this example. The SQL source
and artifact registrations precede the claim. The edition, observation and
writes participate in its effect ledger. Pass the original captured file,
timestamp, bindings and run key again after an interrupted attempt. Use a
fresh key and `Writer.revise` with saved receipts for a corrected edition.
See [concurrent delivery tests](tests/test_0513_files.py) for the exact
bytes, double registration, separate attempts, conflicts and recovery.

Only choose this path when one observation and decision support the entire
file. File storage, fragment text, observation text and the in-memory copy
all take space. For large deliveries or decisions per row, use the
[source adapter pattern](andromeda_db2/adapters/bmstu.py) with individual
locators and the evidence map. The original source, its meaning and the
review remain the adapter's responsibility.

## Apply one reviewed decision per captured file

Use `Bundle.read_delivery` when each file is one observation. The keys
`rooms` and `visits` are delivery labels. Filenames still select the layout.
Use the package from the composite example after installing it as owner.
Supply the actual observation instant, source, edition and reviewed decisions.
In the following adapter `i` and `e` are dedicated idle autocommit connections.

```python
from andromeda_db2.extensions import Writer, save_bindings
from andromeda_db2.sources import CapturedFile, claim_files

def import_visits(i, it, e, et, oid, decisions, observed_at, edition, attempt, map_path):
    files = {
        label: CapturedFile.read(
            src / name, supplier="reading", dataset="visits",
            edition=edition, observed_at=observed_at,
        )
        for label, name in (("rooms", "rooms.csv"), ("visits", "visits.tsv"))
    }
    package.plan(*files.values(), layout=layout, preview=True)
    with claim_files(i, it, oid, attempt, "mapping-v1", files) as (run, evidence):
        if run.result is not None:
            return run.result
        rows = package.read_delivery(files, layout=layout, evidence=evidence,
                                     decisions=decisions)
        writer = Writer(oid, run.writer(e, et, "edit"), et,
                        run.writer(i, it, "ingest"), it)
        bindings = writer.write(rows)
        # Persist bindings in the adapter's own durable input log before finish.
        save_bindings(map_path, bindings)
        return run.finish(e, et, "succeeded", {"canonical_total": len(files)})
```

Choose a fresh private `map_path` for each delivery. A retry of
a closed attempt returns the stored result. It cannot regenerate a lost local
map. Two files here supply two canonical input observations for five versions.
Use per-row evidence when a decision does not apply to a whole document.
The SDK compares the exact batch, labels and run before parsing. It never
infers that a reviewer approved any input. The [delivery tests](tests/test_0513_composite_keys.py)
include mismatched files and prior subject lookup with `partial=True`.

Finish or change roles only after leaving the previous writer's context.
The bound worker rejects nested operations before they can wait on their
own row. Separate workers remain subject to PostgreSQL coordination.
Internal SDK result cursors read tuples even if the application's connection
returns mappings. The connection keeps its original row factory. A regular
psycopg cursor passed to a scalar reader such as `describe` keeps its
existing result and row format. Use dedicated connections for run writers.

## Install, write, correct and publish

First follow the [isolated upgrade instructions](README.md#stage-0513--upgrade-checklist).
Install once under the database owner. The supplied psycopg connection is
already in the authorized role. Each version has a separate typed table.

```python
from andromeda_db2.extensions import Bundle, Writer

bundle = Bundle.load("examples/typed")
digests = bundle.install(owner_connection)
```

An identical reinstall returns the original digests. A failure rolls back
the package including preceding DDL. Keep the migration and its exact
declarations in version control. The Alembic environment builds expected
metadata from the installed registry through `migrations.autogen.metadata_for`.
A changed table remains detectable. A single contract also provides
`table(metadata)` for a caller-owned copy of the metadata.

In a source adapter, prepare traceable observations and effective decisions
using the current roles. Keep identity keys stable across retries. The
declared owner, all partners and every link are checked in their own scope.
No change to the registry authorizes a user. Use independent idle autocommit
connections for the editor and importer roles.

```python
rows = bundle.read(input_file)
writer = Writer(org, editor, editor_token, importer, importer_token)
written = writer.write(rows)
instrument_id = written["analyzer"]["entity_id"]
```

Every item supplies `key`, `kind`, `fields`, `observation_id` and
`decision_id`. Pin `version` in durable files. If omitted it selects the
latest declaration in the local package. Per-row evidence takes precedence
over optional defaults passed to `bundle.read`. Share defaults only when
the same evidence really covers those rows. The SDK also accepts
`Item` and `Ref` objects programmatically. `partners` is a list of
additional owner UUIDs. Use an explicit `entity_id` to extend an existing
subject. A correction also supplies its immediate `supersedes_version_id`.

The batch compares the entire local declaration once per kind and version
with the registry in the first transaction. A different evidence rule,
channel or field constraint rolls back that phase. A second declaration
for the same key within one input fails preflight. Load the reviewed
declaration by calling
`Contract.from_installed(editor, editor_token, org, "ext_room", 1)`.
Omit the last argument to discover the current version. If you call
`put_revision` directly, pass `expected_spec=contract.spec()` to check a
local declaration. With just the name and version the server enforces
the registered rules.

For an audited import use the same prepared rows and two attached writers.
The source adapter supplies the verified artifact set and input digest.

```python
from andromeda_db2.intake import claim_run

def import_rows(org, importer, it, editor, et, key, revision, digest, artifacts, rows):
    with claim_run(importer, it, org, key, revision, digest, artifacts) as run:
        if run.result is not None:
            return run.result
        writer = Writer(org, run.writer(editor, et, "edit"), et,
                        run.writer(importer, it, "ingest"), it)
        writer.write(rows)
        return run.finish(editor, et, "succeeded", {})
```

The example assumes an accepted batch without quarantine. In a source
adapter that quarantines rows, persist the exact queue and finish with its
actual count. The adapter in [bmstu.py](andromeda_db2/adapters/bmstu.py)
shows the source and artifact phase. `receipt.effects` distinguishes changes
from verified reuse. `canonical_total` counts distinct observations that
produced canonical versions. Extra adapter metrics are declarations.

Each of the three phases commits once. A failed phase rolls back its own
rows. Previous phases can be resumed with the identical input and evidence.
Publication checks required receipts independently. A completed key replays
its sealed result. A corrected input needs a new attempt key and new revision
keys. A second attempt can still reuse identical prior records. Keep one
physical importer session until the handoff to the editor. Connection loss
releases ownership. Resume with the same bound input. Retry SQLSTATE 40001
or 55P03 after rollback with bounded backoff.

```python
from datetime import date
from andromeda_db2 import operations_publication as pub

release = pub.publish_release(
    editor, editor_token, reviewer, reviewer_token, org, "equipment",
    "equipment-autumn-2026", valid_on=date(2026, 9, 1),
    policy_key="ext_instrument", policy_version="1",
)
snapshot = pub.read_release(reader, reader_token, release["release_id"], exact=True)
assert pub.verify_release(reader, reader_token, release["release_id"])["valid"]
```

For fractional numbers use `exact=True` with all three release readers
or `value_at` for a single authorized canonical value. The original release
readers retain the connection's JSON codec by default. Persist the release
ID and explicit per-command keys for recovery across publication phases.
The convenience call above starts a new publication workflow each time.

## Storage, history and boundaries

* `ext.domain_type` binds a kind to one channel and current version.
  `ext.contract` freezes its field rules and digest. The owner installs
  additive successors only. Keep earlier fields intact. A new required
  field applies to new writes. Earlier assertions retain their original
  table, meaning and publication digest. A breaking reinterpretation needs
  a new field, a new kind or an explicitly reviewed domain migration.
* `ext.subject` uses `idn.identity`. `ext.revision` stores immutable
  ownership, time, provenance and supersession. `ext.edge` holds normalized
  dependencies. `ext.<kind>_vN` stores the values under native column types.
  `ext.payload` and `pub.domain_catalog` are projections. The latter also
  includes the existing manually coded adapter. Its structural fields
  require explicit classification for new approvals.
* On 0013, the physical table for a revision comes from its own kind
  and schema version. Installing another type keeps the common views
  intact. Reads and verification still evaluate the typed row. For
  owner-side analytics over an entire version of one contract, use
  `contract.table(metadata)` to map that native relation. Scanning
  every row of `ext.payload` performs a typed lookup per version.
  Proof and receipt checks select release keys before evaluating fields.
  Adding schemas does not expand the historical set of payloads to inspect.
  Application readers continue to use their authorized APIs.
* Use half-open [start, end) business periods. A missing bound is unknown
  unless the matching `valid_from_open` or `valid_to_open` is true.
  In direct Python writes, `period=BusinessPeriod(start, end)` represents
  a finite interval. `BusinessPeriod.forever()` opens both bounds.
  Separate roots partition time. A partial correction displaces ancestors
  only within its interval. Sibling corrections must be disjoint.
  A recorded timestamp cannot establish commit order. A long-running
  transaction may commit later. Under [PostgreSQL snapshot isolation](https://www.postgresql.org/docs/16/transaction-iso.html)
  a previously acquired snapshot stays fixed. Mutations of the same
  release or identity graph therefore conflict through a physical row.
  [System columns](https://www.postgresql.org/docs/16/ddl-system-columns.html)
  are used only to avoid redundant writes within a transaction. The validation statement captures the actual selection and evidence.
  Historical `basis-v1` proofs keep their rules. New `basis-v2` proofs
  include typed fields. Verify both snapshot and current validity.
* A full release takes all applicable roots for one organization and
  channel plus reachable dependencies. Each installed policy requires its
  own kind. Use a reviewed policy for a different required set. Bounded
  publication requires the exact declared set and complete closure.
  Unrelated objects from another channel cannot be added incidentally.
  Readers need the publication scope for all involved organizations.
* Split operations reserve IDs. Materialize the targets explicitly with
  [operations_identity](andromeda_db2/operations_identity.py) and fresh
  evidence. The source retains its old versions. A new type gets scoped
  external codes, matching, lineage and split materialization without
  adding another constructor. A typed rename is a versioned field change.
* The declarative path covers finite typed values and subject links.
  Cross-row rules such as room capacity shared by simultaneous bookings,
  complex aggregates, custom units, new temporal resolutions, and cyclic
  mandatory creations still require domain design. Use a reviewed typed
  module and the SQL adapter contract when those rules matter. Input parsing,
  quarantine policy and entity resolution stay with the source adapter.
