from __future__ import annotations

import argparse
import logging
import sqlite3
import sys
from dataclasses import dataclass
from typing import Any

import requests

API_URL = "https://jsonplaceholder.typicode.com/todos"
DEFAULT_DB = "todos.db"
LOG_FILE = "todo_sync.log"
DEFAULT_TIMEOUT = 10.0

logger = logging.getLogger("todo_sync")


def setup_logging(log_file: str = LOG_FILE) -> None:
    if not logger.handlers:
        handler = logging.FileHandler(log_file, encoding="utf-8")
        formatter = logging.Formatter("%(asctime)s [%(levelname)s] %(message)s")
        handler.setFormatter(formatter)
        logger.addHandler(handler)
        logger.setLevel(logging.INFO)


@dataclass(frozen=True)
class Todo:
    id: int
    user_id: int
    title: str
    completed: bool

    @classmethod
    def from_api(cls, data: dict[str, Any]) -> Todo:
        return cls(
            id=int(data["id"]),
            user_id=int(data["userId"]),
            title=str(data["title"]),
            completed=bool(data["completed"]),
        )

    @classmethod
    def from_row(cls, row: tuple[Any, ...]) -> Todo:
        return cls(
            id=int(row[0]),
            user_id=int(row[1]),
            title=str(row[2]),
            completed=bool(row[3]),
        )


class TodoDatabase:
    def __init__(self, db_path: str = DEFAULT_DB) -> None:
        self.db_path = db_path
        self.conn = sqlite3.connect(self.db_path)
        self._init_db()

    def __enter__(self) -> TodoDatabase:
        return self

    def __exit__(self, exc_type: Any, exc_val: Any, exc_tb: Any) -> None:
        self.close()

    def close(self) -> None:
        self.conn.close()

    def _init_db(self) -> None:
        with self.conn:
            self.conn.execute(
                """
                CREATE TABLE IF NOT EXISTS todos (
                    id INTEGER PRIMARY KEY,
                    user_id INTEGER NOT NULL,
                    title TEXT NOT NULL,
                    completed INTEGER NOT NULL
                )
                """
            )

    def save_todos(self, todos: list[Todo]) -> int:
        before = self.conn.total_changes
        rows = [(t.id, t.user_id, t.title, int(t.completed)) for t in todos]
        with self.conn:
            self.conn.executemany(
                """
                INSERT OR IGNORE INTO todos (id, user_id, title, completed)
                VALUES (?, ?, ?, ?)
                """,
                rows,
            )
        inserted = self.conn.total_changes - before
        skipped = len(todos) - inserted
        logger.info("Saved %d new todos (skipped %d duplicates).", inserted, skipped)
        return inserted

    def list_todos(self, completed: bool | None = None) -> list[Todo]:
        if completed is None:
            cursor = self.conn.execute(
                "SELECT id, user_id, title, completed FROM todos ORDER BY id"
            )
        else:
            cursor = self.conn.execute(
                """
                SELECT id, user_id, title, completed
                FROM todos
                WHERE completed = ?
                ORDER BY id
                """,
                (int(completed),),
            )
        return [Todo.from_row(row) for row in cursor.fetchall()]

    def search_todos(self, keyword: str) -> list[Todo]:
        cursor = self.conn.execute(
            """
            SELECT id, user_id, title, completed
            FROM todos
            WHERE LOWER(title) LIKE LOWER(?)
            ORDER BY id
            """,
            (f"%{keyword}%",),
        )
        return [Todo.from_row(row) for row in cursor.fetchall()]

    def get_stats(self) -> dict[str, int]:
        cursor = self.conn.execute(
            "SELECT completed, COUNT(*) FROM todos GROUP BY completed"
        )
        counts = {bool(status): count for status, count in cursor.fetchall()}
        done = counts.get(True, 0)
        pending = counts.get(False, 0)
        return {"done": done, "pending": pending, "total": done + pending}


def fetch_todos(url: str = API_URL, timeout: float = DEFAULT_TIMEOUT) -> list[Todo]:
    logger.info("Fetching todos from %s", url)
    try:
        response = requests.get(url, timeout=timeout)
        response.raise_for_status()
        payload = response.json()
    except requests.exceptions.Timeout as exc:
        logger.error("Request timed out after %ss: %s", timeout, exc)
        raise RuntimeError(f"Request timed out after {timeout}s.") from exc
    except requests.exceptions.RequestException as exc:
        logger.error("HTTP request failed: %s", exc)
        raise RuntimeError(f"Failed to fetch todos: {exc}") from exc
    except ValueError as exc:
        logger.error("Invalid JSON response: %s", exc)
        raise RuntimeError("API returned invalid JSON.") from exc

    return [Todo.from_api(item) for item in payload]


def format_table(todos: list[Todo]) -> str:
    if not todos:
        return "No matching todos found."

    max_title = max(len("Title"), *(min(len(t.title), 50) for t in todos))
    header = f"{'ID':>4} | {'User':>4} | {'Status':<7} | {'Title':<{max_title}}"
    separator = f"{'-' * 4}-+-{'-' * 4}-+-{'-' * 7}-+-{'-' * max_title}"

    lines = [header, separator]
    for todo in todos:
        status = "Done" if todo.completed else "Pending"
        title = todo.title if len(todo.title) <= 50 else todo.title[:47] + "..."
        lines.append(
            f"{todo.id:>4} | {todo.user_id:>4} | {status:<7} | {title:<{max_title}}"
        )
    return "\n".join(lines)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="todo-sync",
        description="Fetch todos from a public API, store in SQLite, and query them.",
    )
    parser.add_argument(
        "--db",
        default=DEFAULT_DB,
        help=f"SQLite database path (default: {DEFAULT_DB})",
    )
    subparsers = parser.add_subparsers(dest="command", required=True)

    subparsers.add_parser("fetch", help="Fetch todos from API and save to SQLite.")

    list_parser = subparsers.add_parser("list", help="List todos in a table.")
    group = list_parser.add_mutually_exclusive_group()
    group.add_argument("--done", action="store_true", help="Show completed todos.")
    group.add_argument("--pending", action="store_true", help="Show pending todos.")

    search_parser = subparsers.add_parser("search", help="Case-insensitive title search.")
    search_parser.add_argument("keyword", help="Keyword to search in todo titles.")

    subparsers.add_parser("stats", help="Count done and pending todos.")
    return parser


def main(argv: list[str] | None = None) -> int:
    setup_logging()
    args = build_parser().parse_args(argv)

    with TodoDatabase(args.db) as db:
        if args.command == "fetch":
            try:
                todos = fetch_todos()
            except RuntimeError as exc:
                print(f"Error: {exc}", file=sys.stderr)
                return 1
            inserted = db.save_todos(todos)
            skipped = len(todos) - inserted
            print(f"Fetched {len(todos)} todos: {inserted} added, {skipped} skipped.")

        elif args.command == "list":
            completed = True if args.done else (False if args.pending else None)
            rows = db.list_todos(completed=completed)
            logger.info("Listed %d todos (completed=%s).", len(rows), completed)
            print(format_table(rows))

        elif args.command == "search":
            rows = db.search_todos(args.keyword)
            logger.info("Search '%s' returned %d todos.", args.keyword, len(rows))
            print(format_table(rows))

        elif args.command == "stats":
            stats = db.get_stats()
            logger.info("Stats queried: %s", stats)
            print(f"Done:    {stats['done']}")
            print(f"Pending: {stats['pending']}")
            print(f"Total:   {stats['total']}")

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
