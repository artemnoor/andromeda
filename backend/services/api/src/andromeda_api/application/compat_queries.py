"""One immutable v1 publication per request, including cursor and link validation."""

from __future__ import annotations

import base64
import binascii
import hashlib
from typing import Any

from andromeda_contracts.api.v1.models import ReleaseMetadataRecord
from andromeda_ontology.ports import InvalidCursorError

from andromeda_api.application.queries import ApiReadError


class CompatQueries:
    """Read the typed v1 response projections produced by compat_import."""

    def __init__(self, reader: Any):
        self.reader = reader

    def release(self) -> ReleaseMetadataRecord:
        return ReleaseMetadataRecord.model_validate(self.reader.metadata)

    def _get(self, kind, key):
        found = self.reader.get(kind, key)
        if found is None:
            raise ApiReadError(
                404, "record_not_found", "The requested record was not found."
            )
        return found

    def _page(self, kind, limit, cursor, **filters):
        criteria = {key: value for key, value in filters.items() if value is not None}
        for field, collection in (
            ("direction_key", "directions"),
            ("program_key", "programs"),
            ("study_plan_key", "plans"),
            ("campaign_key", "campaigns"),
        ):
            if field in criteria:
                self._get(collection, criteria[field])
        release_key = self.reader.metadata["release_key"]
        scope = hashlib.sha256(
            repr((release_key, kind, sorted(criteria.items()))).encode()
        ).hexdigest()
        after = None
        if cursor:
            try:
                raw = base64.b64decode(
                    cursor + "=" * (-len(cursor) % 4), altchars=b"-_", validate=True
                )
                given, after = raw.decode().split(":", 1)
                if given != scope or not after or "\0" in after or len(after) > 512:
                    raise ValueError
            except (ValueError, UnicodeError, binascii.Error) as error:
                raise InvalidCursorError(
                    "cursor does not match the query and release"
                ) from error
        data = self.reader.read(kind, criteria, None, after, limit)
        items = data["items"][:limit]
        following = None
        if len(data["items"]) > limit:
            last = f"{scope}:{items[-1]['external_key']}".encode()
            following = base64.urlsafe_b64encode(last).decode().rstrip("=")
        return {
            "items": items,
            "page": {
                "limit": limit,
                "next_cursor": following,
                "total_count": data["total"],
                "release_key": release_key,
            },
        }

    def direction(self, key):
        return self._get("directions", key)

    def directions(self, limit, cursor):
        return self._page("directions", limit, cursor)

    def department(self, key):
        return self._get("departments", key)

    def departments(self, limit, cursor):
        return self._page("departments", limit, cursor)

    def program(self, key):
        return self._get("programs", key)

    def programs(self, limit, cursor, direction_key=None):
        return self._page("programs", limit, cursor, direction_key=direction_key)

    def study_plan(self, key):
        return self._get("plans", key)

    def study_plans(self, limit, cursor, program_key=None):
        return self._page("plans", limit, cursor, program_key=program_key)

    def curriculum_items(self, plan_key, limit, cursor, semester=None):
        return self._page(
            "items", limit, cursor, study_plan_key=plan_key, semester=semester
        )

    def campaign(self, key):
        return self._get("campaigns", key)

    def campaigns(self, limit, cursor, year=None, education_level=None):
        return self._page(
            "campaigns", limit, cursor, year=year, education_level=education_level
        )

    def campaign_offerings(self, key, limit, cursor):
        return self._page("offerings", limit, cursor, campaign_key=key)

    def campaign_calendar(self, key, limit, cursor):
        return self._page("calendar", limit, cursor, campaign_key=key)

    def requirement(self, key):
        return self._get("requirements", key)

    def requirements(self, limit, cursor, campaign_key=None, direction_key=None):
        return self._page(
            "requirements",
            limit,
            cursor,
            campaign_key=campaign_key,
            direction_key=direction_key,
        )

    def tuition(self, limit, cursor, direction_code=None):
        return self._page("tuition", limit, cursor, direction_code=direction_code)

    def statistics(self, kind, limit, cursor, year=None, direction_code=None):
        return self._page(kind, limit, cursor, year=year, direction_code=direction_code)

    def exams(self, limit, cursor):
        return self._page("exams", limit, cursor)

    def exam(self, key):
        return self._get("exams", key)

    def achievements(self, limit, cursor, campaign_key=None):
        return self._page("achievements", limit, cursor, campaign_key=campaign_key)

    def subject_taxonomy(self, taxonomy_key, taxonomy_version):
        taxonomy = self._get("taxonomy", "current")
        if (taxonomy_key, taxonomy_version) != (
            taxonomy["taxonomy_key"],
            taxonomy["taxonomy_version"],
        ):
            raise ApiReadError(
                404, "taxonomy_not_found", "The subject taxonomy was not found."
            )
        return taxonomy

    def competition_pools(self, limit, cursor, campaign_key=None, direction_code=None):
        return self._page(
            "pools",
            limit,
            cursor,
            campaign_key=campaign_key,
            direction_code=direction_code,
        )

    def place_quotas(self, limit, cursor, campaign_key=None):
        return self._page("quotas", limit, cursor, campaign_key=campaign_key)

    def manual_reviews(self, limit, cursor, status=None):
        return self._page("reviews", limit, cursor, status=status)
