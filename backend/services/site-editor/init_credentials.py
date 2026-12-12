import os
import secrets
from pathlib import Path

from editor import password_hash

if __name__ == "__main__":
    os.umask(0o077)
    directory = Path("/etc/andromeda-studio")
    directory.mkdir(mode=0o700, exist_ok=True)
    password = secrets.token_urlsafe(32)
    salt = secrets.token_bytes(16)
    credentials = {
        "password": password,
        "verifier": f"{salt.hex()}:{password_hash(password, salt).hex()}",
        "session": secrets.token_hex(32),
    }
    for name, value in credentials.items():
        temporary = directory / f".{name}.new"
        with temporary.open("x") as handle:
            handle.write(f"{value}\n")
        temporary.replace(directory / name)
