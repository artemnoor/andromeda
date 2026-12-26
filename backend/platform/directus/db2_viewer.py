"""Resolve internal Directus bookmarks against the current public DB2 release."""

from __future__ import annotations

import argparse
import getpass
import json
import os
import re

import httpx

ROUTES = ("programs", "study-plans", "directions", "departments", "campaigns")


def page(studio, api, token, route, cursor=None):
    if (
        os.getenv("ANDROMEDA_DATA_MODE") != "db2"
        or route not in ROUTES
        or not token
        or studio is api
    ):
        raise ValueError("Invalid viewer settings")
    permission = studio.get(
        "/items/db2_catalog",
        params={"fields": "route", "filter[route][_eq]": route, "limit": 1},
        headers={"Authorization": f"Bearer {token}"},
        follow_redirects=False,
    )
    permission.raise_for_status()
    if permission.json()["data"] != [{"route": route}]:
        raise PermissionError("Bookmark unavailable")
    query = {"limit": 100}
    if cursor:
        query["cursor"] = cursor
    response = api.get("/api/v1/" + route, params=query, follow_redirects=False)
    response.raise_for_status()
    headers = response.headers
    body = response.json()
    source = headers.get("x-source-id", "")
    release = headers.get("x-release-id")
    if (
        headers.get("x-db-mode") != "db2"
        or not release
        or release != body["page"]["release_key"]
        or not re.fullmatch("[a-f0-9]{64}", source)
        or "no-store" not in headers.get("cache-control", "")
    ):
        raise ValueError("Unverified release")
    return {"source_sha256": source, "page": body["page"], "items": body["items"]}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("route", choices=ROUTES)
    parser.add_argument("--directus-port", type=int, default=8055)
    parser.add_argument("--api-port", type=int, default=8000)
    parser.add_argument("--cursor")
    args = parser.parse_args()
    if args.directus_port == args.api_port or os.getenv("ANDROMEDA_DATA_MODE") != "db2":
        parser.error("Use separate ports and DB2 mode")

    def local(port):
        return httpx.Client(
            base_url=f"http://127.0.0.1:{port}", trust_env=False, timeout=20
        )

    try:
        with local(args.directus_port) as studio, local(args.api_port) as api:
            token = getpass.getpass("Directus viewer access token: ")
            print(json.dumps(page(studio, api, token, args.route, args.cursor)))
    except (httpx.HTTPError, PermissionError, ValueError, KeyError, TypeError):
        parser.exit(1, "Bookmark or current release unavailable.\n")


if __name__ == "__main__":
    main()
