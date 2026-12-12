"""Generate or rotate SQLAdmin credentials as root, then restart its systemd unit."""

import os
import secrets
from pathlib import Path

from app import password_digest

if __name__ == "__main__":
    os.umask(0o077)
    directory = Path("/etc/andromeda-sqladmin")
    directory.mkdir(mode=0o700, exist_ok=True)
    password = secrets.token_urlsafe(32)
    salt = secrets.token_bytes(16)
    values = {
        "password": password,
        "password-verifier": f"{salt.hex()}:{password_digest(password, salt).hex()}",
        "session-key": secrets.token_hex(32),
    }
    for name, value in values.items():
        temporary = directory / f".{name}.new"
        with temporary.open("x") as handle:
            handle.write(f"{value}\n")
        temporary.replace(directory / name)
