#!/usr/bin/env python3
# Copyright © 2026 Mochisoft OÜ
# SPDX-License-Identifier: Apache-2.0

"""Interleavings of attachments.star no request can be timed to reach: the
library's source is run as Python, which its syntax allows (check.py parses it
so), against a scripted mochi that records every call."""
import sqlite3
import unittest
from pathlib import Path

SOURCE = Path(__file__).resolve().parent.parent / "attachments.star"


class Mochi:
    """A mochi whose handlers are scripted by path; every other call is
    recorded and answers None."""

    def __init__(self, handlers):
        self.handlers = handlers
        self.calls = []

    def namespace(self, path):
        fake = self

        class Namespace:
            def __getattr__(self, name):
                return fake.namespace(path + "." + name)

            def __call__(self, *args, **kwargs):
                fake.calls.append(path)
                handler = fake.handlers.get(path)
                return handler(*args) if handler else None

        return Namespace()


def library(mochi):
    scope = {"mochi": mochi.namespace("mochi")}
    exec(compile(SOURCE.read_text(encoding="utf-8"), str(SOURCE), "exec"), scope)
    return scope


class Store:
    """One user's attachment row and cache, as two requests share them."""

    def __init__(self, cached, copied=632):
        self.row = {"id": "a1", "object": "post/1", "entity": "remote", "name": "photo.jpg",
                    "content_type": "image/jpeg", "size": 632, "created": 1}
        self.cache = set()
        self.reads = 0
        self.adopted = None
        handlers = {
            "mochi.db.row": self.read,
            "mochi.cache.path": lambda name: name if name in self.cache else None,
            # Nothing else is transferring: the wait answers what is there.
            "mochi.cache.wait": lambda name, partial, limit: name in self.cache,
            # copied is what the copy answers for a cached entry: its size, or
            # False where the quota or the disk refuses it.
            "mochi.cache.copy": lambda name, filename: copied if name in self.cache else None,
            "mochi.cache.delete": self.cache.discard,
            "mochi.file.clean": lambda name, room: name,
            "mochi.file.maximum": lambda: 1 << 30,
            "mochi.file.type": lambda name: "image/jpeg",
            "mochi.uid": lambda: "b" * 32,
        }
        self.mochi = Mochi(handlers)
        self.scope = library(self.mochi)
        if cached:
            self.cache.add(self.scope["attachment_cache_name"]("a1"))

    def read(self, sql, *args):
        self.reads += 1
        answer = dict(self.row)
        if self.reads == self.adopted:
            # Another request's adoption finishes just after this read: it
            # flips the row, then drops the cached copy.
            self.row["entity"] = ""
            self.cache.clear()
        return answer


class TestAdopt(unittest.TestCase):

    def test_a_copy_dropped_after_the_row_is_read_is_not_fetched_again(self):
        # The second of two adopters wakes as the first's transfer ends, reads
        # the row still remote, and the first then flips it and drops the copy.
        store = Store(cached=True)
        store.adopted = 2
        self.assertTrue(store.scope["attachment_adopt"]("a1", "requester"))
        self.assertNotIn("mochi.stream", store.mochi.calls, "the original was fetched a second time")

    def test_a_copy_held_with_no_other_adopter_is_moved_into_storage(self):
        store = Store(cached=True)
        self.assertTrue(store.scope["attachment_adopt"]("a1", "requester"))
        self.assertNotIn("mochi.stream", store.mochi.calls)
        self.assertIn("mochi.db.execute", store.mochi.calls, "the row is flipped")

    def test_with_no_copy_the_original_is_fetched(self):
        store = Store(cached=False)
        store.scope["attachment_adopt"]("a1", "requester")
        self.assertIn("mochi.stream", store.mochi.calls)

    def test_a_copy_the_quota_refuses_leaves_the_row_remote(self):
        # The serve then falls through to the cached copy, and the submission
        # adopting it carries on to its notification and fan-out.
        store = Store(cached=True, copied=False)
        self.assertFalse(store.scope["attachment_adopt"]("a1", "requester"))
        self.assertNotIn("mochi.db.execute", store.mochi.calls, "THE POINT: a refused copy flipped the row to own")
        self.assertIn(store.scope["attachment_cache_name"]("a1"), store.cache, "the cached copy is still served")


class TestCopy(unittest.TestCase):

    def test_a_copy_the_quota_refuses_records_no_row(self):
        store = Store(cached=True, copied=False)
        self.assertIsNone(store.scope["attachment_copy"]("a1", "post/2", "requester"))
        self.assertNotIn("mochi.db.execute", store.mochi.calls, "a refused copy was recorded as an attachment")

    def test_a_copy_that_fits_is_recorded(self):
        store = Store(cached=True)
        store.scope["attachment_copy"]("a1", "post/2", "requester")
        self.assertIn("mochi.db.execute", store.mochi.calls)


class Table:
    """One user's attachments, in SQLite, as attachment_clear meets them: two
    rows of the object listing/1, one of its comments, one of another object,
    and a row another request saves to listing/1 just after the clear reads
    it, as an upload or a copy lands while the object is being deleted."""

    def __init__(self):
        self.database = sqlite3.connect(":memory:")
        self.database.row_factory = sqlite3.Row
        self.database.execute("create table attachments ( id text not null primary key, object text not null, kind text not null, entity text not null default '', name text not null )")
        self.database.executemany("insert into attachments ( id, object, kind, name ) values ( ?, ?, ?, ? )", [
            ("a1", "listing/1", "object", "photo.png"), ("a2", "listing/1", "object", "manual.pdf"),
            ("c1", "listing/1", "comment", "note.png"), ("o1", "listing/2", "object", "other.png")])
        self.saved = False
        self.deletes = []   # (sql, args) of each delete from attachments
        self.files = []     # each file deleted
        self.mochi = Mochi({
            "mochi.db.rows": self.rows,
            "mochi.db.execute": self.execute,
            "mochi.file.clean": lambda name, room: name,
            "mochi.file.delete": self.files.append,
        })
        self.scope = library(self.mochi)

    def rows(self, sql, *args):
        answer = [dict(row) for row in self.database.execute(sql, args)]
        if not self.saved:
            self.saved = True
            self.database.execute("insert into attachments ( id, object, kind, name ) values ( 'late', 'listing/1', 'object', 'late.png' )")
        return answer

    def execute(self, sql, *args):
        if sql.startswith("delete from attachments"):
            self.deletes.append((sql, args))
        self.database.execute(sql, args)

    def ids(self):
        return [row["id"] for row in self.database.execute("select id from attachments order by id")]


class TestClear(unittest.TestCase):

    def setUp(self):
        self.table = Table()
        self.table.scope["attachment_clear"]("listing/1")

    def test_a_row_saved_while_it_runs_goes_too(self):
        self.assertNotIn("late", self.table.ids(), "THE POINT: a row saved between the clear's read and its delete outlived its object")

    def test_its_delete_is_one_statement_scoped_to_the_object_and_kind(self):
        self.assertEqual(self.table.deletes, [("delete from attachments where object=? and kind=?", ("listing/1", "object"))])

    def test_no_row_of_another_object_or_kind_is_touched(self):
        self.assertIn("o1", self.table.ids())
        self.assertIn("c1", self.table.ids())

    def test_the_files_deleted_are_those_of_the_rows_read(self):
        self.assertEqual(sorted(self.table.files), ["a1_photo.png", "a2_manual.pdf"])


if __name__ == "__main__":
    unittest.main()
