import os
import sys

from .cli import main

if __name__ == "__main__":
    mode = os.getenv("ANDROMEDA_DATA_MODE", "db1")
    if mode == "db1":
        raise SystemExit(main())
    if mode != "db2":
        print("Invalid data mode.", file=sys.stderr)
        raise SystemExit(2)
    raise SystemExit(
        main(
            local_only=True,
            epilog="DB 2.0: local files only. Use andromeda-bmstu for dry-run and publication.",
        )
    )
