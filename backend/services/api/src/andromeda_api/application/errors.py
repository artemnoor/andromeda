"""Safe, immutable responses shared by routing and the final delivery check."""

from typing import NamedTuple


class ApiFailure(NamedTuple):
    status: int
    code: str
    message: str


DB2_INCOMPLETE_MESSAGE = "The DB 2.0 operation was not completed."
INVALID_IDENTITY = ApiFailure(401, "invalid_identity", DB2_INCOMPLETE_MESSAGE)
RESULT_NOT_FOUND = ApiFailure(404, "result_not_found", "The saved result was not found.")
DB2_UNAVAILABLE = ApiFailure(503, "database_unavailable", "DB 2.0 is unavailable.")
