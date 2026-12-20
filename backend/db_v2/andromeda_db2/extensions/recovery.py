"""Optional private input snapshots. No credentials, adapter code or archive extraction."""

from __future__ import annotations

import os
from datetime import datetime
from pathlib import Path
from tempfile import NamedTemporaryFile
from zipfile import BadZipFile, ZipFile

from andromeda_db2.sources import CapturedFile

from .codec import ContractError, parse_json, render_json


def _path(directory, fingerprint):
    root = Path(directory)
    if not root.is_dir() or root.is_symlink():
        raise ContractError("choose an existing private recovery directory")
    if len(fingerprint) != 64 or any(c not in "0123456789abcdef" for c in fingerprint):
        raise ContractError("invalid input snapshot identifier")
    return root / (fingerprint + ".zip")


def save_inputs(directory, fingerprint, request):
    """Seal the exact approved captures under their request fingerprint."""
    target = _path(directory, fingerprint)
    index = []
    with NamedTemporaryFile(dir=target.parent, delete=False) as handle:
        temp = Path(handle.name)
    try:
        with temp.open("wb") as stream:
            with ZipFile(stream, "w") as archive:
                for number, (label, item) in enumerate(request.files.items()):
                    archive.writestr(str(number), item.payload)
                    index.append(
                        [
                            label,
                            item.name,
                            item.supplier,
                            item.dataset,
                            item.edition,
                            item.observed_at.isoformat(),
                        ]
                    )
                archive.writestr(
                    "request.json",
                    render_json(
                        {
                            "index": index,
                            "decisions": request.decisions,
                            "partners": request.partners,
                            "additions": request.additions,
                        }
                    ),
                )
            stream.flush()
            os.fsync(stream.fileno())
        try:
            os.link(temp, target)
        except FileExistsError:
            if read_inputs(directory, fingerprint) != {
                "files": request.files,
                "decisions": request.decisions,
                "partners": request.partners,
                "additions": request.additions,
            }:
                raise ContractError("conflicting input snapshot")
    finally:
        temp.unlink(missing_ok=True)


def read_inputs(directory, fingerprint):
    """Read the fixed format. Delivery also checks the entire request against the journal."""
    path = _path(directory, fingerprint)
    try:
        if path.is_symlink():
            raise ContractError("expected a regular input snapshot")
        with ZipFile(path) as archive:
            data = parse_json(archive.read("request.json").decode("utf-8"))
            files = {}
            for number, (
                label,
                name,
                supplier,
                dataset,
                edition,
                observed,
            ) in enumerate(data.pop("index")):
                files[label] = CapturedFile(
                    name=name,
                    payload=archive.read(str(number)),
                    supplier=supplier,
                    dataset=dataset,
                    edition=edition,
                    observed_at=datetime.fromisoformat(observed),
                )
            if set(data) != {"decisions", "partners", "additions"}:
                raise ContractError("unexpected recovery metadata")
            return {"files": files, **data}
    except (
        OSError,
        BadZipFile,
        KeyError,
        ValueError,
        TypeError,
        RuntimeError,
        AttributeError,
    ) as error:
        raise ContractError(
            "restore the original input snapshot or call deliver with the original files"
        ) from error
