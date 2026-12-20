"""Offline tools for authoring typed PostgreSQL contracts and testing inputs."""

from __future__ import annotations

import argparse
import json
import sys
from dataclasses import replace
from pathlib import Path

from .bundle import Bundle
from .codec import render_json
from .columns import Column
from .compare import compare_releases, compare_schemas, read_release_json
from .contract import Contract, ContractError, builtin_kinds, parse_json
from .draft import scaffold_bundle
from .journal import Journal
from .layout import SEPARATORS, default_separator, scaffold
from .project import init_project
from .tabular import template


def _output(path, content):
    if path is None:
        sys.stdout.write(content)
    else:
        with path.open("x", encoding="utf-8", newline="\n") as out:
            out.write(content)


def _mapping(path, label):
    if path is None:
        return None
    data = parse_json(path.read_text(encoding="utf-8-sig"))
    if not isinstance(data, dict):
        raise ContractError(f"expected an object of {label}")
    return data


def _records(path: Path, contract: Contract) -> int:
    bad = checked = 0
    with path.open(encoding="utf-8-sig") as src:
        for index, line in enumerate(src, 1):
            if not line.strip():
                continue
            checked += 1
            try:
                errors = contract.errors(parse_json(line))
            except ValueError as exc:
                errors = [str(exc)]
            if errors:
                bad += 1
            for error in errors:
                print(f"{path.name}:{index}: {error}", file=sys.stderr)
    print(f"{contract.kind} v{contract.version}: {checked} rows, {bad} invalid")
    return int(bool(bad) or checked == 0)


def _draft_commands(commands):
    draft = commands.add_parser(
        "scaffold", help="Draft a contract and mapping from a CSV or TSV header"
    )
    add = commands.add_parser(
        "add", help="Add a linked source and type to a reviewed package"
    )
    change = commands.add_parser(
        "evolve",
        help="Draft the next schema from extra columns without rewriting earlier versions",
    )
    for command in (draft, add, change):
        command.add_argument("table", type=Path)
        command.add_argument(
            "-o", "--output", type=Path, required=True, help="New package directory"
        )
        command.add_argument(
            "--field",
            nargs=3,
            action="append",
            metavar=("HEADER", "NAME", "TYPE"),
            help="Declare a typed source column, e.g. --field Count copies integer",
        )
        command.add_argument(
            "--reference",
            nargs=3,
            action="append",
            metavar=("HEADER", "NAME", "KIND"),
            help="Reference an existing subject by UUID",
        )
    for command in (add, change):
        command.add_argument("paths", nargs="+", type=Path)
        command.add_argument("--layout", type=Path, required=True)
    for command in (draft, add, change):
        command.add_argument(
            "--link-key",
            nargs="+",
            action="append",
            metavar="PART",
            help="Link by existing columns in order: NAME TABLE HEADER [HEADER ...]",
        )
        for option, description in (
            ("--link", "Link a source key to another row by table name"),
            ("--link-list", "Link a JSON array of keys by table name"),
        ):
            command.add_argument(
                option,
                nargs=3,
                action="append",
                metavar=("HEADER", "NAME", "TABLE"),
                help=description,
            )
    for command in (draft, add):
        command.add_argument(
            "--optional-link-key",
            nargs="+",
            action="append",
            metavar="PART",
            help="Like --link-key but allow all parts to be absent",
        )
        command.add_argument("--kind", required=True)
        command.add_argument("--channel", required=True)
        command.add_argument(
            "--key-column",
            required=True,
            action="append",
            help="Repeat in key order for a composite identity",
        )
        command.add_argument(
            "--key-field", help="Keep a separate text field with the source key"
        )
        command.add_argument("--separator", choices=SEPARATORS)
        command.add_argument(
            "--namespace", help="Stable source name for keys and links"
        )
        command.add_argument(
            "--metadata",
            nargs=2,
            action="append",
            metavar=("HEADER", "ATTRIBUTE"),
            help="Map metadata, e.g. --metadata Start valid_from",
        )
        command.add_argument(
            "--optional",
            action="append",
            metavar="HEADER",
            help="Allow an explicitly mapped field or link to be absent",
        )


def _bindings(args):
    values = {}
    optional = set(getattr(args, "optional", None) or ())

    def bind(header, value):
        if header in values:
            raise ContractError(f"duplicate mapping of {header!r}")
        if header in optional and isinstance(value, Column):
            value = replace(value, rule={**value.rule, "required": False})
            optional.remove(header)
        values[header] = value

    for header, name, typ in args.field or ():
        bind(header, Column(name, {"type": typ}))
    for header, name, target in args.reference or ():
        bind(header, Column(name, {"type": "reference", "target": target}))
    for flag in ("link", "link_list"):
        for header, name, table in getattr(args, flag, None) or ():
            bind(header, Column.link(name, table, many=flag == "link_list"))
    for flag in ("link_key", "optional_link_key"):
        for group in getattr(args, flag, None) or ():
            if len(group) < 3:
                raise ContractError(
                    "a key link requires NAME TABLE and at least one header"
                )
            name, table, *headings = group
            options = {"required": False} if flag == "optional_link_key" else {}
            bind(tuple(headings), Column.link(name, table, **options))
    for header, attribute in getattr(args, "metadata", None) or ():
        bind(header, attribute)
    if optional:
        raise ContractError(
            f"--optional needs an explicit field or link for {sorted(optional)}"
        )
    return values


def _draft(args):
    options = {"output": args.output, "bindings": _bindings(args)}
    if args.action == "evolve":
        contract = Bundle.load(*args.paths).evolve(
            args.table, layout=args.layout, **options
        )
        print(
            f"{contract.kind} v{contract.version} drafted. Review the new optional fields."
        )
        return

    options.update(
        kind=args.kind,
        channel=args.channel,
        key_column=args.key_column[0]
        if len(args.key_column) == 1
        else tuple(args.key_column),
        separator=args.separator,
        key_field=args.key_field,
        namespace=args.namespace,
    )
    if args.action == "scaffold":
        scaffold(args.table, **options)
    else:
        contract = Bundle.load(*args.paths).add_table(
            args.table, layout=args.layout, **options
        )
        print(
            f"{contract.kind} v{contract.version} added to draft. Review fields and links."
        )


def main(argv=None):
    cli = argparse.ArgumentParser(description=__doc__)
    commands = cli.add_subparsers(dest="action", required=True)
    status = commands.add_parser(
        "journal-status",
        help="Show the local pending phase without keys or source data",
    )
    status.add_argument("journal", type=Path)
    status.add_argument("--namespace", required=True)
    status.add_argument("--organization", required=True)
    status.add_argument("--channel", required=True)
    backup = commands.add_parser(
        "journal-backup", help="Back up the entire journal, including every namespace"
    )
    backup.add_argument("journal", type=Path)
    backup.add_argument("-o", "--output", type=Path, required=True)
    project = commands.add_parser(
        "new-project", help="Generate a domain package, validation command and tests"
    )
    project.add_argument("definition", type=Path)
    project.add_argument("-o", "--output", type=Path, required=True)
    project.add_argument("--rules", type=Path)
    project.add_argument("--input-dir", type=Path)
    project.add_argument(
        "--copy-inputs",
        action="store_true",
        help="Include private source files in the local workspace",
    )
    for mode, desc in (
        ("diff-schema", "Explain a proposed change to the set of contracts"),
        ("diff-release", "Compare two exact publication payloads"),
    ):
        diff = commands.add_parser(mode, help=desc)
        diff.add_argument("before", type=Path)
        diff.add_argument("after", type=Path)
        diff.add_argument("-o", "--output", type=Path)
    commands.add_parser("targets", help="List built-in kinds for reference fields")
    plan = commands.add_parser(
        "plan", help="Check JSONL and delimited tables, including references and dates"
    )
    plan.add_argument("records", type=Path)
    plan.add_argument("paths", nargs="+", type=Path)
    plan.add_argument(
        "--include",
        type=Path,
        action="append",
        default=[],
        help="Additional linked input",
    )
    plan.add_argument("--separator", choices=SEPARATORS)
    plan.add_argument(
        "--columns", type=Path, help="JSON mapping of source to canonical column names"
    )
    plan.add_argument(
        "--layout", type=Path, help="JSON file describing each source table"
    )
    plan.add_argument(
        "--partial",
        action="store_true",
        help="Use only the named inputs from the layout",
    )
    plan.add_argument(
        "--known", type=Path, help="JSON object of typed receipts for existing links"
    )
    plan.add_argument(
        "--prior",
        type=Path,
        help="Compare source keys and resolve earlier links from a saved bindings map",
    )
    bindings = plan.add_mutually_exclusive_group()
    bindings.add_argument(
        "--evidence-template",
        type=Path,
        help="With --preview, write unbound source keys to a new private JSON file",
    )
    bindings.add_argument(
        "--evidence",
        type=Path,
        help="Check observation and decision IDs by source key",
    )
    plan.add_argument(
        "--preview",
        action="store_true",
        help="Report missing observations and decisions without supplying IDs",
    )
    _draft_commands(commands)
    batch = commands.add_parser(
        "bundle",
        help="Draft and preview several linked types from one TOML or JSON file",
    )
    batch.add_argument("definition", type=Path)
    batch.add_argument(
        "--input-dir", type=Path, help="Defaults to the definition directory"
    )
    batch.add_argument(
        "-o", "--output", type=Path, required=True, help="New package directory"
    )
    batch.add_argument(
        "--strict",
        action="store_true",
        help="Require a mapping for every source column",
    )
    plan.add_argument(
        "--namespace", help="Stable source name for keys and links in a table layout"
    )
    sheet = commands.add_parser(
        "template", help="Create a flat CSV or TSV input from a declaration"
    )
    sheet.add_argument("path", type=Path)
    sheet.add_argument("--separator", choices=SEPARATORS)
    sheet.add_argument("-o", "--output", type=Path)
    init = commands.add_parser("init", help="Write a starter TOML file for a new type")
    init.add_argument("kind")
    init.add_argument("--channel", required=True)
    init.add_argument("-o", "--output", type=Path)
    for name, help_text in (
        (
            "check",
            "Check one or more declarations, including local version transitions",
        ),
        ("compile", "Render ordered SQL for a trusted migration"),
    ):
        cmd = commands.add_parser(name, help=help_text)
        cmd.add_argument("paths", nargs="+", type=Path)
        cmd.add_argument(
            "--complete",
            action="store_true",
            help="Require a self-contained bundle on a fresh installation",
        )
        if name == "compile":
            cmd.add_argument(
                "--transaction",
                action="store_true",
                help="Wrap standalone SQL in BEGIN/COMMIT",
            )
            cmd.add_argument("-o", "--output", type=Path)
    schema = commands.add_parser(
        "schema", help="Export JSON Schema for data entry or tooling"
    )
    schema.add_argument("path", type=Path)
    schema.add_argument("-o", "--output", type=Path)
    records = commands.add_parser(
        "validate", help="Check all input rows in a JSON Lines file without a database"
    )
    records.add_argument("path", type=Path)
    records.add_argument("records", type=Path)
    args = cli.parse_args(argv)
    try:
        if args.action == "journal-status":
            journal = Journal(args.journal, namespace=args.namespace, create=False)
            pending = journal.pending(args.organization, args.channel)
            print(
                render_json(
                    {
                        "pending": pending is not None,
                        "phase": pending.phase if pending else None,
                    }
                )
            )
        elif args.action == "journal-backup":
            Journal(args.journal, namespace="backup", create=False).backup(args.output)
            print(render_json({"backup": True}))
        elif args.action == "new-project":
            report = init_project(
                args.definition,
                args.output,
                input_dir=args.input_dir,
                rules=args.rules,
                copy_inputs=args.copy_inputs,
            )
            print(render_json(report))
        elif args.action in ("diff-schema", "diff-release"):
            if args.action == "diff-schema":
                report = compare_schemas(
                    Bundle.load(args.before), Bundle.load(args.after)
                )
            else:
                report = compare_releases(
                    read_release_json(args.before), read_release_json(args.after)
                )
            _output(args.output, render_json(report) + "\n")
            return int(bool(report["conflicts"]))
        elif args.action == "targets":
            print("\n".join(builtin_kinds()))
        elif args.action == "plan":
            result = Bundle.load(*args.paths).plan(
                args.records,
                *args.include,
                delimiter=SEPARATORS.get(args.separator),
                columns=_mapping(args.columns, "column names"),
                layout=args.layout,
                preview=args.preview,
                partial=args.partial,
                namespace=args.namespace,
                known=_mapping(args.known, "known receipts"),
                prior=_mapping(args.prior, "previous bindings"),
                evidence=_mapping(args.evidence, "evidence bindings"),
                evidence_template=args.evidence_template,
            )
            print(json.dumps(result, indent=2))
        elif args.action == "bundle":
            result = scaffold_bundle(
                args.definition,
                args.output,
                input_dir=args.input_dir,
                strict=args.strict,
            )
            print(json.dumps(result, indent=2))
        elif args.action in ("scaffold", "add", "evolve"):
            _draft(args)
        elif args.action == "template":
            default = default_separator(args.output)
            _output(
                args.output,
                template(
                    Contract.load(args.path), SEPARATORS[args.separator or default]
                ),
            )
        elif args.action == "init":
            contract = Contract(
                {
                    "kind": args.kind,
                    "channel": args.channel,
                    "version": 1,
                    "fields": {"title": {"type": "text", "max_length": 240}},
                }
            )
            text = (
                f'kind = "{contract.kind}"\nchannel = "{contract.channel}"\nversion = 1\n\n'
                '[fields.title]\ntype = "text"\nmax_length = 240\n'
            )
            _output(args.output, text)
        elif args.action == "schema":
            data = Contract.load(args.path).json_schema()
            _output(args.output, render_json(data) + "\n")
        elif args.action == "validate":
            return _records(args.records, Contract.load(args.path))
        else:
            bundle = Bundle.load(*args.paths)
            contracts = bundle.contracts
            dependencies = bundle.prerequisites()
            if dependencies and args.complete:
                raise ContractError(f"missing prerequisites {dependencies}")
            if args.action == "compile":
                ddl = "\n".join(c.sql() for c in contracts)
                if args.transaction:
                    ddl = "BEGIN;\n" + ddl + "COMMIT;\n"
                _output(args.output, ddl)
            else:
                if dependencies:
                    print(f"Requires installed contracts {dependencies}")
                for c in contracts:
                    print(
                        f"{c.kind} v{c.version} ({c.channel}), {len(c.spec()['fields'])} fields"
                    )
        return 0
    except (OSError, ContractError, ValueError) as exc:
        cli.error(str(exc))


if __name__ == "__main__":
    sys.exit(main())
