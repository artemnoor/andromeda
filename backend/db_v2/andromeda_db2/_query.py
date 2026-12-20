"""Preserve the caller's row factory while reading positional SDK results."""

from psycopg import Connection, Cursor
from psycopg.rows import tuple_row


def query_rows(endpoint, statement, params=None):
    """Return a cursor with tuples without changing any connection setting.

    A real connection can select the result shape before executing even a
    side-effecting SELECT. Writers and instrumented connections must still
    execute through the adapter so its transaction hooks are preserved.
    """
    if isinstance(endpoint, Cursor):
        # A caller can keep iterating its original result, with its own factory.
        if endpoint.closed:
            raise ValueError("expected an open cursor")
        return endpoint.connection.cursor(row_factory=tuple_row).execute(
            statement, params
        )
    if isinstance(endpoint, Connection) and endpoint.row_factory is not tuple_row:
        return endpoint.cursor(row_factory=tuple_row).execute(statement, params)
    cursor = endpoint.execute(statement, params)
    if isinstance(cursor, Cursor) and cursor.row_factory is not tuple_row:
        cursor.row_factory = tuple_row
    return cursor
