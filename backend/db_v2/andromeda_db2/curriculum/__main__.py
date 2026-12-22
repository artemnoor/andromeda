"""Read the same pinned curriculum releases through the command line."""

import argparse
import json
import os

import psycopg

from . import CurriculumClient


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--organization", required=True)
    direction = parser.add_mutually_exclusive_group(required=True)
    direction.add_argument("--plan")
    direction.add_argument("--role")
    parser.add_argument("--release")
    parser.add_argument("--selection", type=argparse.FileType(encoding="utf-8"))
    args = parser.parse_args()
    selection = json.load(args.selection) if args.selection else None
    with psycopg.connect(os.environ["ANDROMEDA_DB2_CURRICULUM_DSN"]) as connection:
        client = CurriculumClient(
            connection, os.environ["ANDROMEDA_DB2_CURRICULUM_TOKEN"], args.organization
        )
        response = client.answer(
            plan=args.plan, role=args.role, request=selection, release=args.release
        )
    print(json.dumps(response, ensure_ascii=False, sort_keys=True))


if __name__ == "__main__":
    main()
