# Mochi shared Starlark library: Attachments
# Copyright © 2026 Mochisoft OÜ
# SPDX-License-Identifier: Apache-2.0
#
# App-owned file attachments: each app vendors this file (a symlink into
# apps/<app>/lib/, listed first in app.json "execute") and owns its attachments
# table. Every definition is prefixed attachment_; the library runs before the
# app's own files, so it references no app global.
#
# Original bytes live in the app's file storage as "<id>_<name>"; image variants
# and remote copies live in cache space and may be evicted.

# ---------------------------------------------------------------------------
# Schema
# ---------------------------------------------------------------------------

# attachment_schema_create() creates the attachments table and its object index
# in the app's own database. Call from database_create, and from the
# database_upgrade step that introduces attachments. Idempotent.
def attachment_schema_create():
    mochi.db.execute("""create table if not exists attachments (
        id text not null primary key,
        object text not null,
        entity text not null default '',
        name text not null,
        size integer not null,
        content_type text not null default '',
        creator text not null default '',
        caption text not null default '',
        description text not null default '',
        rank integer not null default 0,
        created integer not null
    )""")
    mochi.db.execute("create index if not exists attachments_object on attachments( object )")

# The kinds of thing an attachment row may belong to. A row's owner is the pair
# (object, kind), never the object id alone: an app's posts, pages or objects
# and its comments are separate tables whose ids could meet, and an id a peer
# chose to equal another kind's id made that thing's attachments its own -
# listed, served and deleted with it.
attachment_kinds = ["object", "comment"]

# attachment_schema_kind() gives the attachments table its kind column and the
# (object, kind) index every owner query reads, retiring the object-only index
# it covers. Every existing row is an object's until the app's own step marks
# its comments' rows, since only the app knows which ids are comments. Call
# from database_create after attachment_schema_create, and from the
# database_upgrade step that introduces the column. Idempotent.
# attachment_schema_create keeps the shape released steps laid, which is why
# the column is added here rather than there.
def attachment_schema_kind():
    columns = [column["name"] for column in (mochi.db.table("attachments") or [])]
    if "kind" not in columns:
        mochi.db.execute("alter table attachments add column kind text not null default 'object'")
    mochi.db.execute("create index if not exists attachments_owner on attachments( object, kind )")
    mochi.db.execute("drop index if exists attachments_object")

# attachment_kind(kind) returns kind when it is one of attachment_kinds, and
# fails the handler otherwise. The kind is always the calling code's, never a
# peer's, so anything else is a bug that must not file rows under no owner.
def attachment_kind(kind):
    if kind not in attachment_kinds:
        fail("attachment kind %s is not one of %s" % (kind, attachment_kinds))
    return kind

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

# The longest filename most filesystems accept for one path component. The id
# and its separator spend 33 bytes of it, and attachment_variant_room reserves
# the rest of what a name may not use.
attachment_component_maximum = 255

# Room for the longest variant infix and suffix, "_thumbnail" and a converted
# variant's ".jpg". A variant's cache entry is the file name with the kind
# spliced in, so a name budgeted to the component limit exactly produced
# variant names past it - rendering a long-named image's thumbnail aborted the
# serve, and dropping one aborted the delete.
attachment_variant_room = len("_thumbnail.jpg")

# Ranks are database integers, and Starlark's are arbitrary precision, so the
# ceiling matters as much as the floor: core bounded both through sl.AsInt32 and
# a value beyond that cannot be bound as a parameter at all.
attachment_position_maximum = 2147483647

# The bounds the reduce helpers hold peer text and numbers to.
attachment_name_maximum = 255
attachment_text_maximum = 1000

# The largest integer the database binds.
attachment_number_maximum = 9223372036854775807

# The most rows one attachment_store call files. One event may claim any
# number, each an insert; a bulk import stays far under this, and a peer
# spending our disk row by row does not. The truncation is logged, never
# silent.
attachment_store_maximum = 1000

# The most rows one object may carry. attachment_store_maximum bounds a single
# call; without this a peer repeating post/create and comment/create adds
# another batch every time, and attachment_list returns every one of them into a
# page-enrichment loop with a pull behind each remote row.
attachment_object_maximum = 250

# The most rows one attachment_accept adopts. Each adoption opens a synchronous
# P2P stream inside the calling event handler, so this is a far tighter bound
# than the row cap: a submission carrying more keeps its extra rows remote, and
# they are pulled on demand when they are first served.
attachment_adopt_maximum = 32

# attachment_backoff_seconds is how long a failed pull suppresses retries. Not a
# tombstone: after it elapses the next access tries again, so a peer that comes
# back (or a lagging host that upgrades) heals without intervention.
attachment_backoff_seconds = 300

# How long a request waits for another transfer of the same original by the same
# user - a second tab, a lightbox over its own tile, a retry - before answering
# that it is still on its way.
attachment_wait_seconds = 30

# How often one user's orphan sweep runs for an app, and the cache marker whose
# age keeps the count. The sweep lists the whole file root and queries every
# row, a cost that scales with the store, and it used to be paid on every
# upload for orphans that almost never exist.
attachment_sweep_seconds = 3600
attachment_sweep_marker = "sweep"

# The largest image variant a pull accepts. A variant declares no size, so
# nothing else bounds it: without a ceiling the source could stream core's
# 10 GB object maximum and it would be kept and served as the thumbnail.
attachment_variant_maximum = 16 * 1024 * 1024

# The image variants the library serves, smallest first: thumbnail for chips
# and lists, medium for card and gallery tiles, preview for full-width views.
attachment_variant_kinds = ["thumbnail", "medium", "preview"]

# The bytes of a stored file read back to learn its type from its signature:
# all attachment_sniff looks at.
attachment_sniff_length = 4096

# A core without mochi.file.head reads the whole file to look at its start, up
# to its own ceiling for a file read whole into a handler; an image past it
# keeps the type it was declared with.
attachment_sniff_maximum = 32 * 1024 * 1024

# attachment_relay_maximum bounds one relayed original (attachment_relay) whose
# source states no size, as a source whose library predates the statement does.
# Kept for one release.
attachment_relay_maximum = 100 * 1024 * 1024

# attachment_room is the name length a filename can hold once the id and its
# separator are taken out. Both helpers below derive from it, so they cannot
# drift: attachment_name runs before the id exists and assumes the id length
# attachment_identifier pins, while attachment_filename measures the real one.
# The floor matters because mochi.file.clean SILENTLY RESETS a maximum below 16
# to 255, which would put the path component past the filesystem limit.
attachment_identifier_length = 32

def attachment_room(length):
    room = attachment_component_maximum - length - 1 - attachment_variant_room
    return room if room >= 16 else 16

# Storage filename: the id, a separator, and the cleaned name. Cleaning is
# core's mochi.file.clean, which shares its implementation with the validator
# every file API applies - a hand-rolled sanitiser cannot predict what it takes.
def attachment_filename(id, name):
    return id + "_" + mochi.file.clean(name, attachment_room(len(id)))

# attachment_name is the canonical form of a client-supplied name, applied once
# where a name enters the library, so the column, the response dicts, the P2P
# rows and the disk suffix all hold the same string.
def attachment_name(name):
    if type(name) != "string":
        name = str(name)
    return mochi.file.clean(name, attachment_room(attachment_identifier_length))

def attachment_is_image(name):
    lower = name.lower()
    for ext in [".gif", ".jpeg", ".jpg", ".png", ".webp"]:
        if lower.endswith(ext):
            return True
    return False

# attachment_sniff(data) -> string: The image type the bytes carry in their own
# signature, or "" for bytes that carry none of the image formats below. A
# browser's declared type is whatever its platform guessed, often from the
# file name, and an extension is a guess too: JPEG bytes uploaded as image/png
# were stored and federated as PNG. Only the leading bytes are read.
def attachment_sniff(data):
    if type(data) == "string":
        data = bytes(data)
    if type(data) != "bytes":
        return ""
    head = data[:64]
    if head[:8] == b"\x89PNG\r\n\x1a\n":
        return "image/png"
    if head[:3] == b"\xff\xd8\xff":
        return "image/jpeg"
    if head[:6] == b"GIF87a" or head[:6] == b"GIF89a":
        return "image/gif"
    if head[:4] == b"RIFF" and head[8:12] == b"WEBP":
        return "image/webp"
    if head[4:8] == b"ftyp":
        return attachment_sniff_brand(head)
    if head[:4] == b"\x00\x00\x01\x00" and len(head) >= 6 and head[4:6] != b"\x00\x00":
        return "image/x-icon"
    if attachment_sniff_svg(data[:4096]):
        return "image/svg+xml"
    return ""

# The ISO media file a ftyp box opens: AVIF, or HEIF, by its major or any
# compatible brand. Anything else in that container (a video) is not an image.
def attachment_sniff_brand(head):
    values = list(head.elems())
    size = values[0] * 16777216 + values[1] * 65536 + values[2] * 256 + values[3]
    end = size if size >= 16 and size <= len(values) else len(values)
    brands = [head[8:12]]
    for offset in range(16, end - 3, 4):
        brands.append(head[offset:offset + 4])
    if b"avif" in brands or b"avis" in brands:
        return "image/avif"
    for brand in [b"heic", b"heix", b"heim", b"heis", b"hevc", b"hevx", b"mif1", b"msf1"]:
        if brand in brands:
            return "image/heif"
    return ""

# Whether text opens an SVG document: an svg element first, after the
# whitespace, XML declaration, comments and doctype a document may lead with.
def attachment_sniff_svg(data):
    text = str(data)
    if text.startswith("\ufeff"):
        text = text[len("\ufeff"):]
    for _ in range(16):
        text = text.lstrip()
        if text.startswith("<?"):
            end = text.find("?>")
            end = end + 2 if end >= 0 else -1
        elif text.startswith("<!--"):
            end = text.find("-->")
            end = end + 3 if end >= 0 else -1
        elif text[:9].lower() == "<!doctype":
            end = attachment_sniff_doctype(text)
        else:
            break
        if end < 0:
            return False
        text = text[end:]
    if not text.startswith("<svg"):
        return False
    return len(text) == 4 or text[4] in " \t\r\n>/"

# The length of the doctype text opens with. Its internal subset, between [
# and ], holds a > of its own in every entity or comment it declares, as an
# illustration program's export carries them; quoted values may hold any of
# the three. -1 for a doctype left open.
def attachment_sniff_doctype(text):
    quote = ""
    subset = False
    comment = False
    for i in range(9, len(text)):
        c = text[i]
        if comment:
            if c == ">" and text[i - 2:i] == "--":
                comment = False
        elif quote:
            if c == quote:
                quote = ""
        elif c == "\"" or c == "'":
            quote = c
        elif subset and text[i:i + 4] == "<!--":
            comment = True
        elif c == "[":
            subset = True
        elif c == "]":
            subset = False
        elif c == ">" and not subset:
            return i + 1
    return -1

# attachment_type(name, declared, file="", data=None) -> string: The content
# type to record for an attachment: the type its bytes carry where they carry
# an image signature, otherwise the declared type, otherwise the name's. Only an
# attachment declared or named as an image is read: the bytes are in data where
# the caller holds them, or read back from file storage. The name's type is
# core's, the same map every serve path types the bytes by, so a row's type
# agrees with what its route serves.
def attachment_type(name, declared, file="", data=None):
    if type(declared) != "string":
        declared = ""
    named = mochi.file.type(name)
    fallback = declared or named
    if not declared.lower().startswith("image/") and not named.startswith("image/"):
        return fallback
    if data == None and file and mochi.file.age(file) != None:
        if hasattr(mochi.file, "head"):
            data = mochi.file.head(file, attachment_sniff_length)
        else:
            data = mochi.file.read(file, attachment_sniff_maximum)
    return attachment_sniff(data) or fallback

# Writes a row at the end of object's order, choosing the rank inside the
# insert: handlers are not serialised per user, so a read-then-write pair races
# with a concurrent save and both claim the same rank.
def attachment_row_append(id, object, kind, name, size, content_type, creator, caption, description, created, entity):
    mochi.db.execute(
        """insert into attachments ( id, object, kind, entity, name, size, content_type, creator, caption, description, rank, created )
           values ( ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ( select coalesce( max( rank ), 0 ) + 1 from attachments where object=? and kind=? ), ? )""",
        id, object, kind, entity, name, size, content_type, creator, caption, description, object, kind, created)

# attachment_url reproduces the URL shapes core built, so the response shape
# apps' web and Android clients consume is unchanged. With an entity: the public
# entity-scoped route /<app>/<entity>/-/attachments/<id>. Without: the
# class-level /<app>/attachments/<id>.
# No app declares a class-level attachments/:id action - every one declares
# only :<entity>/-/attachments/:id - so the entity-less form fell through to the
# SPA catch-all and returned index.html. An absent URL is honest; a caller that
# needs one passes the entity, as attachment_list and attachment_get do.
def attachment_url(prefix, entity, id):
    if not entity:
        return ""
    return "/" + prefix + "/" + entity + "/-/attachments/" + id

# attachment_map converts a database row to the response dict, byte-for-byte
# compatible with core's Attachment.to_map: the same keys, and url /
# thumbnail_url / preview_url only when a prefix is supplied.
def attachment_map(row, prefix, entity):
    image = attachment_is_image(row["name"])
    result = {
        "id": row["id"],
        "object": row["object"],
        "kind": row.get("kind", "object"),
        "entity": row.get("entity", ""),
        "name": row["name"],
        "size": row["size"],
        "content_type": row.get("content_type", ""),
        "type": row.get("content_type", ""),
        "creator": row.get("creator", ""),
        "caption": row.get("caption", ""),
        "description": row.get("description", ""),
        "rank": row.get("rank", 0),
        "created": row["created"],
        "image": image,
    }
    url = attachment_url(prefix, entity, row["id"]) if prefix else ""
    if url:
        result["url"] = url
        if image:
            result["thumbnail_url"] = url + "/thumbnail"
            result["preview_url"] = url + "/preview"
    return result

def attachment_row(id):
    return mochi.db.row("select * from attachments where id=?", id)

# Reports whether id already exists bound to a different owner. Receive paths
# write peer-chosen ids, and repointing one detaches an attachment from the
# message it belongs to. The same owner - object and kind - is an ordinary
# annotation update.
def attachment_conflict(id, object, kind):
    row = mochi.db.row("select object, kind from attachments where id=?", id)
    if not row:
        return False
    return row["object"] != object or row["kind"] != kind

# attachment_row_write writes a metadata row. entity is provenance: "" for our own
# (bytes local), an entity id for a remote copy (bytes pulled on demand).
def attachment_row_write(id, object, kind, name, size, content_type, creator, caption, description, rank, created, entity):
    mochi.db.execute(
        "insert into attachments ( id, object, kind, entity, name, size, content_type, creator, caption, description, rank, created ) values ( ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ? )",
        id, object, attachment_kind(kind), entity, name, size, content_type, creator, caption, description, rank, created)

# ---------------------------------------------------------------------------
# Local operations (app's own uploads and reads)
# ---------------------------------------------------------------------------

# attachment_save(a, object, field="files", captions=[], descriptions=[],
# kind="object") reads a multipart file field and stores every file as an
# attachment of object, a thing of that kind. Returns the list of response
# dicts. Bytes stream to disk one file at a time (a.upload by index), so no
# upload is held whole in memory.
def attachment_save(a, object, field="files", captions=[], descriptions=[], kind="object"):
    kind = attachment_kind(kind)
    prefix = mochi.app.url()
    creator = ""
    if a.user and a.user.identity:
        creator = a.user.identity.id

    # Every file before any row. A builtin error mid-upload aborts the handler
    # with no cleanup, so per-file rows leave rows on an object never written;
    # files first orphans bytes instead, and the sweep collects them.
    files = a.files(field)
    stored = []
    for i in range(len(files)):
        meta = files[i]
        # Canonical at the boundary: the browser sends whatever the user's own
        # filesystem allowed, and this is the one name everything downstream -
        # column, disk, responses, P2P rows - will carry.
        name = attachment_name(meta["name"])
        id = mochi.uid()
        # Bounded against core's own figure rather than a copy of it. An
        # attachment above what a transfer carries is kept whole by its owner
        # and received as a prefix by every subscriber, silently.
        size = a.upload(field, attachment_filename(id, name), index=i, maximum=mochi.file.maximum())
        # Bounded like the P2P path's: the browser chooses this string and it
        # reaches the column, the response dicts and the fan-out. An image's
        # own bytes overrule it.
        content_type = attachment_type(name, attachment_text(meta.get("content_type", ""), attachment_name_maximum), attachment_filename(id, name))
        # The same ceiling the wire path applies on the way in: a longer local
        # caption was stored whole here and cut to attachment_text_maximum by
        # every replica, so the owner and its replicas held different text.
        stored.append({
            "id": id, "name": name, "size": size, "content_type": content_type,
            "caption": attachment_text(captions[i] if i < len(captions) else "", attachment_text_maximum),
            "description": attachment_text(descriptions[i] if i < len(descriptions) else "", attachment_text_maximum),
        })

    if not stored:
        return []

    # One transaction for the whole set. The rank subquery sees the rows this
    # transaction already inserted, so the set lands in upload order, and no
    # concurrent save can interleave its ranks into ours.
    created = mochi.time.now()
    handle = mochi.db.transaction()
    for attachment in stored:
        handle.execute(
            """insert into attachments ( id, object, kind, entity, name, size, content_type, creator, caption, description, rank, created )
               values ( ?, ?, ?, '', ?, ?, ?, ?, ?, ?, ( select coalesce( max( rank ), 0 ) + 1 from attachments where object=? and kind=? ), ? )""",
            attachment["id"], object, kind, attachment["name"], attachment["size"], attachment["content_type"],
            creator, attachment["caption"], attachment["description"], object, kind, created)
    handle.commit()

    results = [attachment_map(attachment_row(attachment["id"]), prefix, "") for attachment in stored]
    attachment_sweep_due()
    return results

# attachment_fits(a, field="files") -> whether the request's files fit: each
# within the size one attachment may be, and all within the storage left.
# Asked before work that saves them, whose a.upload raises for one that does
# not and ends the handler part way, with nothing it began undone.
def attachment_fits(a, field="files"):
    files = a.files(field)
    if not files:
        return True
    return attachment_within([file.get("size", 0) for file in files], mochi.file.maximum(), mochi.file.remaining())

# attachment_within(sizes, maximum, remaining) -> whether files of these sizes
# fit: none larger than maximum, all together no more than remaining.
def attachment_within(sizes, maximum, remaining):
    total = 0
    for size in sizes:
        if size > maximum:
            return False
        total += size
    return total <= remaining

# attachment_create(object, name, data, content_type="", caption="",
# description="", kind="object") stores an attachment from bytes already in
# hand (a copy, a decoded payload) as an own row under a fresh id. A federated
# id arrives through attachment_receive or attachment_push_receive, and a
# remote row through attachment_store.
def attachment_create(object, name, data, content_type="", caption="", description="", kind="object"):
    kind = attachment_kind(kind)
    name = attachment_name(name)
    # Same ceiling as the upload path: bytes already in hand are no different
    # from bytes arriving over HTTP once they are an attachment.
    if len(data) > mochi.file.maximum():
        mochi.log.debug("attachment_create refusing %s: %d bytes exceeds the object limit", name, len(data))
        return None
    id = mochi.uid()
    content_type = attachment_type(name, content_type, data=data)
    mochi.file.write(attachment_filename(id, name), data)
    attachment_row_append(id, object, kind, name, len(data), content_type, "",
                          attachment_text(caption, attachment_text_maximum),
                          attachment_text(description, attachment_text_maximum),
                          mochi.time.now(), "")
    return attachment_map(attachment_row(id), mochi.app.url(), "")

# attachment_receive(object, name, stream, ..., declared=None) stores an
# attachment whose bytes arrive on an open stream, straight to file storage
# with no whole-file buffering, as an own row (entity ""). Pass id to preserve
# a federated one, and declared - the size the sender's metadata claims - when
# the wire carries one: the transfer is then bounded to it and held to it
# exactly. Core clamps a stream read to the receiver's remaining quota and
# reports no truncation, so without a declaration a transfer cut short there
# is recorded, at its truncated length, as a whole attachment. kind is what
# object is, as for attachment_save.
def attachment_receive(object, name, stream, content_type="", id="", creator="", caption="", description="", declared=None, kind="object"):
    kind = attachment_kind(kind)
    name = attachment_name(name)
    # Same rule as attachment_create: a federated id is validated, never
    # substituted. wikis passes one straight off a P2P event.
    if id and not attachment_identifier(id):
        mochi.log.debug("attachment_receive refusing %s: malformed identifier", name)
        return None
    if not id:
        id = mochi.uid()
    filename = attachment_filename(id, name)
    size = attachment_receive_bytes(filename, stream, declared)
    if size == None:
        return None
    content_type = attachment_type(name, content_type, filename)
    attachment_row_append(id, object, kind, name, size, content_type, creator,
                          attachment_text(caption, attachment_text_maximum),
                          attachment_text(description, attachment_text_maximum),
                          mochi.time.now(), "")
    return attachment_map(attachment_row(id), mochi.app.url(), "")

# attachment_receive_bytes(filename, stream, declared) -> int or None: Writes the
# bytes arriving on stream to filename and answers their length, or None, with
# the file removed, for a transfer past the object limit or other than the
# declared size. Zero bytes is an empty file, a legitimate attachment, not a
# failure. The ceiling is the upload path's, tightened to the declaration when
# there is one so a sender cannot write the receiver's whole remaining quota
# before the size check; core cuts one byte past the bound either way, so an
# oversized transfer is detectable here rather than truncated into a
# whole-looking file.
def attachment_receive_bytes(filename, stream, declared):
    limit = mochi.file.maximum()
    if declared != None and attachment_transfer(declared) < limit:
        limit = attachment_transfer(declared)
    size = stream.read.file(filename, maximum=limit)
    if size > mochi.file.maximum():
        mochi.log.debug("attachment_receive refusing %s: transfer exceeds the object limit", filename)
        mochi.file.delete(filename)
        return None
    if declared != None and not attachment_complete(size, declared):
        mochi.log.debug("attachment_receive refusing %s: received %d of a declared %d", filename, size, declared)
        mochi.file.delete(filename)
        return None
    return size

# attachment_list(object, entity="", kind="object") returns the attachments of
# object, a thing of that kind, ordered by rank, as response dicts. Pass the
# route entity to get public entity-scoped URLs. The entity argument is URL
# data, not an access filter (rows may legitimately carry different entities);
# authorization is the caller's.
def attachment_list(object, entity="", kind="object"):
    prefix = mochi.app.url()
    rows = mochi.db.rows("select * from attachments where object=? and kind=? order by rank", object, attachment_kind(kind))
    return [attachment_map(row, prefix, entity) for row in rows]

# attachment_list_many(objects, entity, kind) returns {object: [mapped
# attachments]} for every id in objects, all of one kind, in one query, so a
# caller listing attachments across many rows (a comment tree, a message page)
# pays one query instead of N. Ids absent from the result map to an empty list.
# Ordering within each object matches attachment_list (by rank).
def attachment_list_many(objects, entity="", kind="object"):
    kind = attachment_kind(kind)
    result = {}
    unique = []
    for o in objects:
        if o != None and o != "" and o not in result:
            result[o] = []
            unique.append(o)
    if not unique:
        return result
    prefix = mochi.app.url()
    places = ",".join(["?"] * len(unique))
    rows = mochi.db.rows("select * from attachments where kind=? and object in (" + places + ") order by object, rank", kind, *unique)
    for row in rows:
        result[row["object"]].append(attachment_map(row, prefix, entity))
    return result

def attachment_get(id, entity=""):
    row = attachment_row(id)
    if not row:
        return None
    return attachment_map(row, mochi.app.url(), entity)

# attachment_get_many(ids, entity) returns {id: mapped attachment} for every id
# in ids, in one query - the batched form of attachment_get, so a caller
# resolving many attachment ids (a comment tree's anchors) pays one query
# instead of N. Ids with no row are simply absent from the map.
def attachment_get_many(ids, entity=""):
    unique = []
    seen = {}
    for i in ids:
        if i != None and i != "" and i not in seen:
            seen[i] = True
            unique.append(i)
    if not unique:
        return {}
    prefix = mochi.app.url()
    places = ",".join(["?"] * len(unique))
    rows = mochi.db.rows("select * from attachments where id in (" + places + ")", *unique)
    out = {}
    for row in rows:
        out[row["id"]] = attachment_map(row, prefix, entity)
    return out

def attachment_exists(id):
    return mochi.db.exists("select 1 from attachments where id=?", id)

# attachment_delete(id) removes an attachment: row first, then file, so the
# benign failure leaves an orphan file rather than a live row with no bytes.
# Shifts the remaining ranks down. Returns True if a row was removed.
def attachment_delete(id):
    row = attachment_row(id)
    if not row:
        return False
    return attachment_remove(row)

# attachment_remove(row) is the write half of attachment_delete, taking the
# row the read half found - which may be stale by the time the delete runs,
# as it is for the losing side of two deletes racing on one id. Remove and
# shift as one unit, for the same reason move does: interleaved with a move,
# a bare pair leaves the order decided by whichever statement landed last.
# The delete reports the rank it removed - one statement, so the shift uses
# the rank the row holds at that moment, not the one the read saw - and the
# shift runs only when a row was removed: the loser used to find no row and
# shift the object's ranks a second time, opening a gap in the order for the
# next append to fall into.
def attachment_remove(row):
    handle = mochi.db.transaction()
    removed = handle.row("delete from attachments where id=? returning object, kind, rank", row["id"])
    if not removed:
        handle.rollback()
        return False
    handle.execute("update attachments set rank = rank - 1 where object=? and kind=? and rank > ?", removed["object"], removed["kind"], removed["rank"])
    handle.commit()
    if not row.get("entity"):
        mochi.file.delete(attachment_filename(row["id"], row["name"]))
    attachment_forget(row)
    return True

# attachment_clear(object, kind="object") deletes every attachment of object, a
# thing of that kind: rows, own files and cached copies. Every row of the object
# goes, one saved while the clear runs among them: a cleared object is being
# deleted or replaced, and a row kept would outlive it. The files deleted are
# those of the rows read: a file whose row was saved after the read is not
# deleted here, and is the orphan sweep's to collect (attachment_sweep).
def attachment_clear(object, kind="object"):
    kind = attachment_kind(kind)
    rows = mochi.db.rows("select * from attachments where object=? and kind=?", object, kind) or []
    mochi.db.execute("delete from attachments where object=? and kind=?", object, kind)
    for row in rows:
        if not row.get("entity"):
            mochi.file.delete(attachment_filename(row["id"], row["name"]))
        attachment_forget(row)

def attachment_move(id, position):
    if not attachment_position(position):
        return None
    row = attachment_row(id)
    if not row:
        return None
    # A move past the end means last. A move does not grow the list, so the
    # ceiling is the count itself, and the row being moved guarantees it is at
    # least one.
    count = mochi.db.row("select count(*) as total from attachments where object=? and kind=?", row["object"], row["kind"])["total"]
    if position > count:
        position = count
    old = row["rank"]
    new = position
    if old != new:
        # Shift and set as one unit, for the same reason the insert above is:
        # two moves interleaving shift each other's ranges and leave the order
        # decided by whichever statement landed last.
        handle = mochi.db.transaction()
        if new < old:
            handle.execute("update attachments set rank = rank + 1 where object=? and kind=? and rank >= ? and rank < ?", row["object"], row["kind"], new, old)
        else:
            handle.execute("update attachments set rank = rank - 1 where object=? and kind=? and rank > ? and rank <= ?", row["object"], row["kind"], old, new)
        handle.execute("update attachments set rank=? where id=?", new, id)
        handle.commit()
    return attachment_map(attachment_row(id), mochi.app.url(), "")

# Reports whether a position is a usable rank shape: an integer from 1. A zero
# or negative one puts a row below the floor every ordering query assumes. A
# position past the end is attachment_move's to clamp against its own list.
def attachment_position(position):
    if type(position) != "int" or position < 1 or position > attachment_position_maximum:
        mochi.log.debug("attachment position %s is not a rank", str(position))
        return False
    return True

def attachment_update(id, caption, description):
    if not attachment_exists(id):
        return None
    mochi.db.execute("update attachments set caption=?, description=? where id=?",
                     attachment_text(caption, attachment_text_maximum),
                     attachment_text(description, attachment_text_maximum), id)
    return attachment_map(attachment_row(id), mochi.app.url(), "")

# attachment_copy(id, object, requester, caption, description, kind) duplicates
# an attachment onto object, a thing of that kind, streaming file to file rather
# than through memory. The copy is always ours (entity ""); a remote source is
# pulled first.
def attachment_copy(id, object, requester="", caption="", description="", kind="object"):
    kind = attachment_kind(kind)
    row = attachment_row(id)
    if not row:
        return None

    new = mochi.uid()
    name = row["name"]
    destination = attachment_filename(new, name)

    if row.get("entity"):
        if not attachment_pull(id, row, requester):
            return None
        size = mochi.cache.copy(attachment_cache_name(id), destination)
    else:
        # The copy primitive raises on a missing source, and Starlark cannot
        # catch that: a row whose file is gone should degrade, not abort.
        source = attachment_filename(id, name)
        if not mochi.file.exists(source):
            return None
        size = mochi.file.copy(source, destination)
    # mochi.cache.copy answers False where the quota or the disk refuses the
    # copy. An empty file's 0 is not False in Starlark.
    if size == None or size == False:
        return None

    attachment_row_append(new, object, kind, name, size, row.get("content_type", ""), "",
                          attachment_text(caption, attachment_text_maximum),
                          attachment_text(description, attachment_text_maximum),
                          mochi.time.now(), "")
    return attachment_map(attachment_row(new), mochi.app.url(), "")

# attachment_fetch(id, requester="") makes sure a remote attachment's bytes are
# in cache, returning whether they are available.
def attachment_fetch(id, requester=""):
    row = attachment_row(id)
    if not row:
        return False
    if not row.get("entity"):
        return True
    return attachment_pull(id, row, requester)

# attachment_entry(id, name, requester="") returns a mochi.archive.write entry
# naming this attachment's bytes, so an export streams them off disk. Pair with
# attachment_extract. A remote copy is referenced in cache, never adopted.
def attachment_entry(id, name, requester=""):
    row = attachment_row(id)
    if not row:
        return None
    if row.get("entity"):
        if not attachment_pull(id, row, requester):
            return None
        return {"name": name, "cache": attachment_cache_name(id)}
    return {"name": name, "file": attachment_filename(id, row["name"])}

# attachment_extract(archive, entry, object, name, ..., kind, size) stores one
# archive entry as an attachment of object, a thing of that kind, streaming
# from the container without reading the bytes. Returns the response dict, or
# None if the entry is absent or is not the size given.
def attachment_extract(archive, entry, object, name, content_type="", caption="", description="", kind="object", size=None):
    staged = attachment_unpack(archive, entry, name, content_type, size)
    if not staged:
        return None
    attachment_insert(None, object, staged, caption, description, kind)
    return attachment_map(attachment_row(staged["id"]), mochi.app.url(), "")

# attachment_unpack(archive, entry, name, content_type="", size=None) -> dict
# or None: Writes one archive entry to the file an attachment of that name
# lives in, under a fresh id, and records no row: attachment_insert records it.
# A caller writing many rows at once (an import) puts every file down first and
# then the rows in one transaction, so a refusal part-way leaves no rows; a
# file whose row never lands is the orphan sweep's to collect. size is the
# length the archive's own manifest names for the entry: one written at any
# other length - cut short, or another entry's bytes - is removed and None
# answered, so it is never recorded as whole; a size that is not a length
# equals no written count and is refused the same way. Answers id, name, size
# and content_type.
def attachment_unpack(archive, entry, name, content_type="", size=None):
    # The name comes out of a user-supplied import archive, so it is canonical
    # here for the same reason it is on every other entry point - and because a
    # non-string would otherwise abort the whole import inside mochi.file.clean.
    name = attachment_name(name)
    id = mochi.uid()
    file = attachment_filename(id, name)
    written = mochi.archive.extract(archive, entry, file)
    if written == None:
        return None
    if size != None and written != size:
        mochi.log.debug("attachment_unpack refusing %s: %d bytes where the manifest names %s", str(entry), written, str(size))
        mochi.file.delete(file)
        return None
    return {"id": id, "name": name, "size": written,
            "content_type": attachment_type(name, attachment_text(content_type, attachment_name_maximum), file)}

# attachment_stage(name, data, content_type="") -> dict or None: The same as
# attachment_unpack for bytes already in hand (an import's inline data): the
# file is written and no row recorded. None for bytes past the object limit.
def attachment_stage(name, data, content_type=""):
    name = attachment_name(name)
    if type(data) != "bytes" and type(data) != "string":
        return None
    if len(data) > mochi.file.maximum():
        mochi.log.debug("attachment_stage refusing %s: %d bytes exceeds the object limit", name, len(data))
        return None
    id = mochi.uid()
    mochi.file.write(attachment_filename(id, name), data)
    return {"id": id, "name": name, "size": len(data),
            "content_type": attachment_type(name, attachment_text(content_type, attachment_name_maximum), data=data)}

# attachment_insert(handle, object, staged, caption="", description="",
# kind="object") records the row for a file attachment_unpack or
# attachment_stage put down, at the end of object's order. handle is an open
# mochi.db.transaction(), so the row commits or rolls back with the caller's
# other writes, or None to write it on its own. A transaction holds the write
# lock, so inside one every write must go through its handle: a second
# connection's write would wait on the lock until the busy timeout.
def attachment_insert(handle, object, staged, caption="", description="", kind="object"):
    kind = attachment_kind(kind)
    run = handle.execute if handle else mochi.db.execute
    run("""insert into attachments ( id, object, kind, entity, name, size, content_type, creator, caption, description, rank, created )
           values ( ?, ?, ?, '', ?, ?, ?, '', ?, ?, ( select coalesce( max( rank ), 0 ) + 1 from attachments where object=? and kind=? ), ? )""",
        staged["id"], object, kind, staged["name"], staged["size"], staged["content_type"],
        attachment_text(caption, attachment_text_maximum),
        attachment_text(description, attachment_text_maximum),
        object, kind, mochi.time.now())

# ---------------------------------------------------------------------------
# Variants and cache naming
# ---------------------------------------------------------------------------

# The cache entry name for a remote copy: the original when variant is empty, or
# a per-variant entry (thumbnail, medium, preview). Ids are unique, so entries
# never collide across attachments.
def attachment_cache_name(id, variant=""):
    if variant:
        return "remote/" + id + "_" + variant
    return "remote/" + id

# attachment_forget drops an attachment's cache entries: a remote copy's
# original and variants with their pull bookkeeping, and an own image's
# rendered variants.
def attachment_forget(row):
    if row.get("entity"):
        for variant in [""] + attachment_variant_kinds:
            mochi.cache.delete(attachment_cache_name(row["id"], variant))
            # A backoff marker left behind handed its verdict to any row
            # re-filed under this id inside the window, and a leftover
            # partial would resume a transfer the new row never started.
            mochi.cache.delete(attachment_backoff_name(row["id"], variant))
        mochi.cache.delete(attachment_partial_name(row["id"]))
        return
    # An own image's variants live in cache under a name derived from the
    # file's, mirroring core's variant naming. The test suite holds the
    # derivation equal to what mochi.image.variant returns, so a rename there
    # fails loudly.
    if attachment_is_image(row["name"]):
        filename = attachment_filename(row["id"], row["name"])
        for kind in attachment_variant_kinds:
            for name in attachment_variant_names(filename, kind):
                mochi.cache.delete("variants/" + name)

# The cache entry names core's variant renderer may keep a variant under: the
# file name with the kind spliced in ahead of its extension, followed by ".jpg"
# where the variant is a JPEG of another format - a WebP's always, an opaque
# PNG's where that is clearly smaller.
def attachment_variant_names(filename, kind):
    extension = ""
    index = filename.rfind(".")
    if index >= 0:
        extension = filename[index:]
        filename = filename[:index]
    stem = filename + "_" + kind
    if extension.lower() == ".webp":
        return [stem + extension + ".jpg"]
    if extension.lower() == ".png":
        return [stem + extension, stem + extension + ".jpg"]
    return [stem + extension]

# attachment_variant_answered(name, kind, rendered) -> string: The name a
# responder gives the variant it sends: the attachment's name with the kind
# spliced in, under the extension of the entry core rendered, which a relay
# types the bytes by.
def attachment_variant_answered(name, kind, rendered):
    index = name.rfind(".")
    stem = name[:index] if index >= 0 else name
    dot = rendered.rfind(".")
    return stem + "_" + kind + (rendered[dot:] if dot >= 0 else "")

# attachment_variant_kind(kind) -> string: The kind to ask mochi.image.variant
# for. A core from before mochi.image.kinds renders thumbnails and previews
# only, and raises for any other kind, so a medium is asked of it as a preview.
def attachment_variant_kind(kind):
    if kind == "thumbnail" or kind == "preview":
        return kind
    if hasattr(mochi.image, "kinds") and kind in mochi.image.kinds():
        return kind
    return "preview"

# The content type of a variant pulled from an attachment's source. A variant
# is encoded in its original's format except a WebP's, which is JPEG where the
# source rendered one and the WebP itself where the source served the original
# instead, and a PNG's, which may be either PNG or JPEG; only those look at
# the bytes, and only at their start where core can read just that.
def attachment_pulled_type(row, entry):
    names = attachment_variant_names(row["name"], "variant")
    named = mochi.file.type(names[0])
    if len(names) == 1 and named == mochi.file.type(row["name"]):
        return named
    if hasattr(mochi.cache, "head"):
        data = mochi.cache.head(entry, attachment_sniff_length)
    else:
        data = mochi.cache.read(entry, maximum=attachment_variant_maximum)
    return attachment_sniff(data) or named

# ---------------------------------------------------------------------------
# HTTP serving (the action is the gate)
# ---------------------------------------------------------------------------

# attachment_serve(a, id, container, variant="", member=None) serves an
# attachment's bytes or an image variant. THE CALLING ACTION IS THE GATE:
# authorize the requester against container before calling
# (check-attachment-access.py enforces a visible gate). The attachment must be
# bound to container, directly or via member(object, kind).
def attachment_serve(a, id, container, variant="", member=None, adopt=False):
    row = attachment_row(id)
    if not row:
        a.error.label(404, "attachment.errors.not_found")
        return
    if not attachment_bound(row, container, member):
        a.error.label(404, "attachment.errors.not_found")
        return

    # Remote row: pull the requested representation into cache on demand,
    # falling back to the original when a variant cannot be produced. The
    # content type derives from the attachment's NAME on every branch, never
    # from the row's content_type column - for a remote row that column is the
    # peer's claim - and a variant's from the variant's own name.
    kind = mochi.file.type(row["name"])
    if variant and variant not in attachment_variant_kinds:
        variant = ""
    if row.get("entity"):
        requester = a.user.identity.id if (a.user and a.user.identity) else container
        # Only the container's canonical holder adopts, taking the bytes in on
        # first serve; a subscriber pulls to cache instead. The adopt pull opens
        # as the container entity - that is what the uploader's responder knows.
        # A tile asked for is not held up waiting on its original, and an
        # original already waited for here is not waited for again below.
        if adopt and attachment_adopt(id, container, 0 if variant else attachment_wait_seconds):
            row = attachment_row(id)
        else:
            # a.write.cache answers False on a miss, and the cache is evictable
            # at any moment - an eviction between the pull and the serve would
            # otherwise be an empty 200 with a cacheable ETag. Fall through to
            # the original, then to the error, exactly as the own-row branch
            # falls through from a variant that could not be rendered. A medium
            # a source refuses falls back to the preview first: a source whose
            # library predates mediums refuses the kind.
            wants = []
            if variant and attachment_is_image(row["name"]):
                wants = [variant, "preview"] if variant == "medium" else [variant]
            for want in wants:
                got = attachment_pull(id, row, requester, want)
                if got:
                    entry = attachment_cache_name(id, want)
                    if a.write.cache(entry, content_type=attachment_pulled_type(row, entry)):
                        return
                if got == None:
                    break
            pulled = attachment_pull(id, row, requester, "", 0 if adopt else attachment_wait_seconds)
            if pulled:
                if a.write.cache(attachment_cache_name(id, ""), content_type=kind):
                    return
                a.error.label(503, "attachment.errors.unavailable")
                return
            # Told apart by the pull's failure class: a source that answered
            # negatively means the bytes are gone (404), while one that could
            # not be reached says nothing about them (503, retryable).
            if pulled == None:
                a.error.label(503, "attachment.errors.unavailable")
            else:
                a.error.label(404, "attachment.errors.not_found")
            return

    # Own row: serve the original from file storage, or an image variant which
    # mochi.image.variant renders into cache on demand, typed by its own name:
    # a WebP's variants are JPEG.
    if variant and attachment_is_image(row["name"]):
        name = mochi.image.variant(attachment_filename(id, row["name"]), attachment_variant_kind(variant))
        if name and a.write.cache(name, content_type=mochi.file.type(name)):
            return
    # a.write.file reads the route entity OWNER's storage, while the row above
    # came from mochi.db and the variant above from mochi.image.variant, both of
    # which read the CALLER's. Those differ whenever a non-owner serves an
    # attachment they uploaded themselves, whose bytes are in the uploader's
    # storage. The owner usually holds a copy too, from the push or the fan-out,
    # so ask for the caller's own storage only once the caller is shown to hold
    # the file, leaving the owner's copy as the fallback.
    file = attachment_filename(id, row["name"])
    a.write.file(file, storage=(a.user != None and mochi.file.age(file) != None))

# attachment_bound reports whether an attachment belongs to container, either
# directly (an object's row whose object is the container) or via the caller's
# member(object, kind) predicate, which must answer for that kind of owner: a
# comment's row is a comment of the container only if a comment of the
# container has that id, whatever else might. member defaults to no extra
# membership.
def attachment_bound(row, container, member=None):
    kind = row.get("kind", "object")
    if kind == "object" and row["object"] == container:
        return True
    if member:
        return member(row["object"], kind)
    return False

# ---------------------------------------------------------------------------
# Receive side (store metadata from the app's own event handlers)
# ---------------------------------------------------------------------------

# attachment_store(rows, entity, object, kind="object") records remote
# attachment metadata from the app's own event handler; sender authorization
# is the handler's, this only writes rows. entity is the provenance of the
# bytes; object and kind are required and the caller's, since a row's own claim
# would let a peer file against any owner in the database. Returns the list of
# ids accepted - len() for the count, and the only safe input to anything that
# then acts on the sender's ids.
def attachment_store(rows, entity, object, kind="object"):
    kind = attachment_kind(kind)
    # Both sequence shapes are legitimate: a local caller builds a list, core
    # decodes every wire array to a tuple. A peer sending a scalar would abort
    # the domain handler on iteration itself, losing the comment, not just rows.
    if type(rows) not in ["list", "tuple"]:
        return []
    if type(object) != "string" or not object:
        return []
    # The entity is the rows' provenance and the source every later pull
    # dials; without one the rows landed as OWN rows (entity ''), bytes-less
    # and served from a file that does not exist. An event with no from
    # header reaches attachment_accept with exactly that.
    if type(entity) != "string" or not entity:
        return []
    if len(rows) > attachment_store_maximum:
        mochi.log.debug("attachment_store truncating %d rows to %d", len(rows), attachment_store_maximum)
        rows = rows[:attachment_store_maximum]
    # attachment_store_maximum bounds one call; this bounds the object across
    # all of them, so a peer repeating create and edit cannot keep adding a
    # batch every time. Counted once: object is the same for every row.
    filed = mochi.db.row("select count(*) as total from attachments where object=? and kind=?", object, kind)["total"]
    accepted = []
    for attachment in rows:
        if type(attachment) != "dict":
            continue
        id = attachment.get("id")
        if not attachment_identifier(id):
            continue
        # The owner is the CALLER's, never the row's: taking it from the row
        # would let a peer file rows against any object id in the database.
        if attachment_conflict(id, object, kind):
            continue

        # A peer's name is a claim like the rest of its row: the same canonical
        # form the local paths apply, so nothing peer-shaped reaches the disk
        # name or a Content-Disposition header.
        name = attachment_name(attachment_text(attachment.get("name", ""), attachment_name_maximum))
        size = attachment_number(attachment.get("size", 0))
        content_type = attachment_text(attachment.get("content_type", ""), attachment_name_maximum)
        caption = attachment_text(attachment.get("caption", ""), attachment_text_maximum)
        description = attachment_text(attachment.get("description", ""), attachment_text_maximum)
        # Zero is what attachment_number reduces anything unusable to, and
        # doubles as the sentinel for "no usable position" - such a row appends
        # rather than landing below the floor every ordering query assumes.
        rank = attachment_number(attachment.get("rank", 0))
        if rank > attachment_position_maximum:
            rank = 0

        # An id already held under this object is an annotation update: only
        # caption, description and rank are the sender's to restate. name in
        # particular is the address - the bytes live at attachment_filename(id,
        # name), so changing it moves the path without moving the file.
        existing = attachment_row(id)
        if existing:
            # A restatement may only annotate a row whose provenance matches the
            # sender: a peer quoting an id could otherwise rewrite our caption,
            # description and order. Adoption sets entity '' while keeping the
            # creator, so the uploader keeps annotating a row whose bytes the
            # owner has since taken in - without that second arm, every caption
            # edit made after an adoption was silently discarded.
            if existing.get("entity", "") != entity:
                if existing.get("entity", "") or existing.get("creator", "") != entity:
                    continue
            attachment_annotate(existing, caption, description, rank)
            accepted.append(id)
            continue

        if filed >= attachment_object_maximum:
            mochi.log.debug("attachment_store refusing %s: object %s holds %d rows", id, object, filed)
            continue

        # A row without a usable rank appends, choosing the position inside
        # the insert for the same reason attachment_row_append does: two
        # events landing rows on one object race on any read-then-write.
        mochi.db.execute(
            """insert into attachments ( id, object, kind, entity, name, size, content_type, creator, caption, description, rank, created )
               values ( ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, coalesce( nullif( ?, 0 ), ( select coalesce( max( rank ), 0 ) + 1 from attachments where object=? and kind=? ) ), ? )""",
            id, object, kind, entity, name, size, content_type,
            attachment_text(attachment.get("creator", ""), attachment_name_maximum),
            caption, description, rank, object, kind,
            attachment_number(attachment.get("created", 0)) or mochi.time.now())
        filed = filed + 1
        accepted.append(id)
    return accepted

# The annotation half of attachment_store: caption, description and rank are
# the only fields a restating sender owns. A rank change shifts its siblings,
# for the reason attachment_move does - without it two rows on one object end
# up sharing a rank and the order is whichever statement landed last.
def attachment_annotate(existing, caption, description, rank):
    if not rank or rank == existing.get("rank", 0):
        mochi.db.execute(
            "update attachments set caption=?, description=? where id=?",
            caption, description, existing["id"])
        return
    count = mochi.db.row("select count(*) as total from attachments where object=? and kind=?", existing["object"], existing["kind"])["total"]
    new = rank if rank <= count else count
    old = existing.get("rank", 0)
    handle = mochi.db.transaction()
    if new < old:
        handle.execute("update attachments set rank = rank + 1 where object=? and kind=? and rank >= ? and rank < ?", existing["object"], existing["kind"], new, old)
    else:
        handle.execute("update attachments set rank = rank - 1 where object=? and kind=? and rank > ? and rank <= ?", existing["object"], existing["kind"], old, new)
    handle.execute("update attachments set caption=?, description=?, rank=? where id=?", caption, description, new, existing["id"])
    handle.commit()

# A peer's row is data, not a promise about its shape: the helpers below reduce
# each field to the type the rest of the library assumes. A wrong type is not
# inert - a name that is a number aborts the handler at name.lower().

# attachment_identifier reports whether id is a well formed attachment id: 32
# lowercase hex characters, which is what mochi.uid() mints and what the sweep's
# attachment_hex admits. Anything else can never address bytes.
def attachment_identifier(id):
    return type(id) == "string" and len(id) == 32 and attachment_hex(id)

# attachment_text reduces a field to a string of at most maximum characters.
# Anything that is not a string reads as absent rather than rejecting the row,
# so one malformed field costs a caption and not the attachment. So does text
# that is not UTF-8: every receiver's decoder refuses it, so a row carrying it
# lost the whole frame it rode in - the post, the edit or the sync page - for
# every subscriber the owner fanned it out to.
def attachment_text(value, maximum):
    if type(value) != "string":
        return ""
    text = attachment_cut(value, maximum) if len(value) > maximum else value
    # codepoints() reads each byte that is not UTF-8 as U+FFFD, so the text
    # rejoined differs from itself exactly where one was. The fallback cut
    # rejoins too, which makes it no longer a prefix of the value.
    if not value.startswith(text) or "".join(list(text.codepoints())) != text:
        return ""
    return text

# attachment_cut(text, length) -> string: text cut to at most length characters,
# never inside one. A Starlark string is bytes, so text[:length] ended inside a
# character of any script that spends more than one byte on it.
def attachment_cut(text, length):
    if hasattr(mochi.text, "cut"):
        return mochi.text.cut(text, length)
    # No character is longer than four bytes, so the first length of them lie
    # in the first 4 * length bytes, whatever the slice ends inside.
    return "".join(list(text[:length * 4].codepoints())[:length])

# attachment_number reduces a field to a non-negative integer. Floats are
# expected rather than exceptional: a number crossing the network as JSON
# arrives as one. content.star's content_number holds a peer's numbers to the
# same bound and the same float rules: the two are vendored separately, so a
# change to one belongs in the other.
def attachment_number(value):
    kind = type(value)
    if kind == "float":
        # int() raises on NaN and the infinities, and a peer's value reaches
        # here, so one such field aborted the whole event handler. NaN is the
        # one value unequal to itself; an infinity is past either bound.
        if value != value or value < 0 or value > attachment_number_maximum:
            return 0
        value = int(value)
    elif kind != "int":
        return 0
    if value < 0:
        return 0
    # Starlark integers are arbitrary precision and one past the database's
    # cannot be bound as a parameter at all. This is the general bound; ranks
    # are clamped tighter where they are read.
    if value > attachment_number_maximum:
        return 0
    return value

# ---------------------------------------------------------------------------
# Byte transfer (requester and responder)
# ---------------------------------------------------------------------------

# attachment_answer(stream) -> dict or None: The next frame the far end wrote,
# or None where it wrote none or one that is not a dict. stream.read() hands
# back whatever value the peer encoded, and .get on a string or a number
# aborted the handler, skipping the backoff marker, so every request redialled.
def attachment_answer(stream):
    response = stream.read()
    if type(response) != "dict":
        return None
    return response

def attachment_backoff_name(id, variant=""):
    if variant:
        return "backoff/" + id + "_" + variant
    return "backoff/" + id

# attachment_refusal_name(id, variant, requester) is where a pull the source
# refused for who asked rather than for what was asked (a 401 or 403) backs off:
# under the requester. A caller may run on storage another shares - a visitor
# on an owner's - and the attachment's own marker there made one refused
# visitor's verdict the owner's and every other viewer's for the window, and
# stopped the owner's adoption, which reads the same marker.
def attachment_refusal_name(id, variant, requester):
    return "refused/" + requester + "/" + id + ("_" + variant if variant else "")

# Where a pull accumulates an incomplete transfer. Its own prefix, never the
# served name: cache.append writes straight into the entry so interrupted
# bytes survive, and a partial must not be servable until renamed whole.
def attachment_partial_name(id):
    return "partial/" + id

# attachment_pull(id, row, requester, variant="") ensures a remote attachment's
# bytes are in cache, requesting them from the row's provenance entity. True
# when present; None when the source could not be reached, False when it
# answered and the bytes are not to be had. Failures back off, and the marker
# records the class.
def attachment_pull(id, row, requester, variant="", wait=attachment_wait_seconds):
    name = attachment_cache_name(id, variant)
    if mochi.cache.path(name):
        return True
    # Another transfer of this original for this user is waited for, not
    # raced: the request that lost the race answered 503 and marked a source
    # that was answering as unreachable. Variants use no partial, so they
    # never meet one.
    partial = attachment_partial_name(id)
    if not variant:
        waited = mochi.cache.wait(name, partial, wait)
        if waited == True:
            return True
        if waited == None:
            return None
    marker = attachment_backoff_name(id, variant)
    age = mochi.cache.age(marker)
    if age != None and age < attachment_backoff_seconds:
        # Still within the backoff window; not a tombstone. Answer with the
        # class of the failure being backed off ("unreachable" means
        # transport; anything else, including a marker from before classes
        # existed, means the source answered).
        if str(mochi.cache.read(marker) or "") == "unreachable":
            return None
        return False

    entity = row.get("entity", "")
    if not entity or not requester:
        mochi.log.debug("attachment_pull %s: no entity (%s) or requester (%s)", id, entity, requester)
        return False
    refusal = attachment_refusal_name(id, variant, requester)
    age = mochi.cache.age(refusal)
    if age != None and age < attachment_backoff_seconds:
        return False
    # requester is the local entity opening the stream; `to` is the source from
    # app state, never a field a response claims. The frame routes by the app's
    # declared SERVICE, which is not always its URL prefix (comptroller:
    # market).
    services = mochi.app.services()
    # Resume: an earlier attempt's surviving bytes set the offset this request
    # asks the source to continue from. Originals only - a variant declares no
    # size, so a partial of one could never be judged complete - and only on a
    # core carrying the primitives; anywhere else the path below is exactly
    # the whole-transfer one.
    declared = int(row.get("size", 0))
    if not variant and declared >= mochi.file.maximum():
        # More than this platform stores: no transfer could bring it, so the
        # source is not asked. A peer's claim, answered as refused.
        mochi.log.debug("attachment_pull %s: declared size %d is past what can be stored", id, declared)
        mochi.cache.write(marker, "refused")
        return False
    offset = 0
    # Set when the partial's bytes cannot be continued from: the append then
    # starts it over under its hold. The partial is never deleted from out
    # here, where another request's transfer may be appending to it.
    restart = False
    if not variant and declared > 0:
        offset = mochi.cache.size(partial) or 0
        if offset >= declared:
            # A partial at or past the declared size cannot be right - the
            # append would have moved a complete one into place.
            offset = 0
            restart = True
    request = {"id": id, "object": row["object"], "variant": variant}
    if offset:
        request["offset"] = offset
    stream = mochi.stream(
        {"from": requester, "to": entity, "service": services[0] if services else mochi.app.url(), "event": "attachment/fetch"},
        request)
    outcome = False
    # Set when the append could not run here - another transfer held the
    # partial, or this server's own state moved under it: nothing about the
    # source, so no backoff is recorded against it.
    contended = False
    if not stream:
        mochi.log.debug("attachment_pull %s: stream open to %s failed", id, entity)
        outcome = None
    if stream:
        response = attachment_answer(stream)
        if not response:
            # The stream opened and then died before an answer arrived, or
            # what arrived was not an answer - the transport failed, not the
            # source's verdict.
            mochi.log.debug("attachment_pull %s: no response", id)
            outcome = None
        elif response.get("status") != "200":
            mochi.log.debug("attachment_pull %s: response %s", id, str(response))
            if response.get("status") in ["401", "403"]:
                # About the requester, not the attachment: backed off for
                # the requester alone, and nobody else's marker is written.
                mochi.cache.write(refusal, "refused")
                return False
        else:
            # The source continues from our offset only when it says so: a
            # responder from before resume ignores the field and serves the
            # whole file, so an unechoed offset means start over - discard the
            # partial rather than appending a second copy of the front.
            if offset and attachment_number(response.get("offset", 0)) != offset:
                mochi.log.debug("attachment_pull %s: source restarted the transfer", id)
                offset = 0
                restart = True
            # A source stating another size than the row's has other bytes than
            # the row describes, and no transfer of them could complete: asked
            # again they would only cross the wire to be thrown away. A source
            # whose library predates the statement states none.
            stated = response.get("size")
            if not variant and type(stated) == "int" and stated != declared - offset:
                mochi.log.debug("attachment_pull %s: the source states %d bytes where %d are due", id, stated, declared - offset)
            # Bound the transfer to the size the row declares, so a peer cannot
            # push gigabytes through the disk before the size check runs. Core
            # cuts one byte past the bound, so an overrun fails the check below.
            elif not variant and declared > 0:
                # Through the partial, so bytes survive an interruption and
                # the next attempt continues instead of starting over. The
                # append finishes the transfer under its hold: a complete one is
                # moved to the served name, an overrun deleted.
                total = mochi.cache.append(partial, stream, offset, maximum=declared - offset, destination=name, restart=restart)
                if total == None:
                    # The append could not run here - another transfer holds
                    # the partial, or the partial moved under us (an eviction
                    # between looks), or it could not be written or moved into
                    # place. A transfer that began since the wait above is
                    # waited for in turn; otherwise the request is unavailable
                    # for now, with nothing recorded against the source.
                    settled = mochi.cache.wait(name, partial, wait)
                    if settled == True:
                        outcome = True
                    else:
                        outcome = None
                        contended = True
                elif attachment_complete(total, declared, variant):
                    outcome = True
                elif total > declared:
                    # A padded transfer poisoned the partial, which the append
                    # deleted: nothing in it could be trusted to be our bytes.
                    outcome = None
                else:
                    # Short: the wire broke. The partial keeps what arrived,
                    # and the backoff'd retry resumes from it - the transport
                    # class, not a verdict.
                    outcome = None
            else:
                written = mochi.cache.write(name, stream, maximum=attachment_transfer(declared, variant))
                if written != None and attachment_complete(written, declared, variant):
                    outcome = True
                else:
                    # A truncated or padded transfer, or a write the cache
                    # could not commit (None): the source holds the bytes and
                    # the wire or the disk failed to carry them, so the next
                    # retry may succeed - the transport class, not a verdict.
                    mochi.cache.delete(name)
                    outcome = None
    if outcome != True and not contended:
        # Record the failure time and class; attachment_backoff_seconds later
        # the next access retries. cache.age reads the write time without
        # touching it.
        mochi.cache.write(marker, "unreachable" if outcome == None else "refused")
    return outcome

# attachment_transfer(declared, variant) -> int: the ceiling one pull may write.
# Every transfer is bounded, and maximum=0 is core's UNBOUNDED sentinel (its
# 10 GB object maximum) rather than "nothing" - so neither a variant, which
# declares no size at all, nor a row declaring zero may be handed through raw:
# the first let a thumbnail request stream gigabytes, the second let any peer do
# it by declaring nothing. A zero declaration is held to one byte, so core cuts
# at it and the completeness check sees the overrun.
def attachment_transfer(declared, variant=""):
    if variant:
        return attachment_variant_maximum
    return declared if declared > 0 else 1

# attachment_complete judges a pulled body against the size the row declares.
# Both directions matter: a short body is a truncated transfer, and accepting
# it caches a prefix that is then served as whole and never retried. A variant
# declares no size, so only its ceiling judges it.
def attachment_complete(written, declared, variant=""):
    if variant:
        # A variant declares no size, so exactness is not available - but the
        # ceiling is: core cuts one byte past the bound, so a body that reaches
        # it is an overrun and must not be kept and served as the thumbnail.
        # Nor is an empty one: no image encodes to nothing, so it is a source
        # whose variant went between naming it and sending it.
        return written > 0 and written < attachment_variant_maximum
    # Zero is a legitimate declaration - an empty file is a real attachment - so
    # it is held to its word rather than accepting any size.
    if declared == 0:
        return written == 0
    if declared < 0:
        return False
    # Exact in both directions: the source streams a file whose size the row
    # records, so there is no honest way for the two to differ. The transfer
    # bound cuts a padded body to declared+1 so it lands here as an overrun.
    return written == declared

# attachment_respond(e, container, authorize, member=None) answers a byte-pull
# request (an app event) with an attachment's bytes. Fixed sequence: resolve the
# requester from the signed header, authorize it against container, bind the
# requested id to container, then stream. Never trusts a reply-to in the body.
def attachment_respond(e, container, authorize, member=None):
    sender = e.header("from")
    if not sender:
        e.write({"status": "401"})
        return
    if not container:
        e.write({"status": "404"})
        return
    if not authorize(sender, container):
        e.write({"status": "403"})
        return
    # The id and variant are the peer's claims, and both feed functions that
    # abort on a bad shape - the variant goes to mochi.image.variant, which
    # raises for any kind it does not render, so an unvalidated one let a peer
    # kill our responder with a single word.
    id = e.content("id")
    if not attachment_identifier(id):
        e.write({"status": "400"})
        return
    if e.content("variant", "") not in [""] + attachment_variant_kinds:
        e.write({"status": "400"})
        return
    row = attachment_row(id)
    if not row or not attachment_bound(row, container, member):
        e.write({"status": "404"})
        return
    if row.get("entity"):
        # We hold metadata but not the bytes (we are not the source); do not
        # relay another peer's copy.
        e.write({"status": "404"})
        return

    # A requester may ask for an image variant; render it from our own original
    # so the subscriber pulls the small copy rather than the full image. A
    # variant that cannot be produced falls back to the original. The name
    # answered is the variant's, which the relay types the bytes by: a WebP's
    # variant is a JPEG, and a PNG's may be.
    # Every answer states the size of the body that follows it: a relay holds
    # the body to it and tells its client the length, where without one it
    # could only cut an original off at a fixed ceiling.
    variant = e.content("variant", "")
    if variant and attachment_is_image(row["name"]):
        name = mochi.image.variant(attachment_filename(id, row["name"]), attachment_variant_kind(variant))
        if name:
            answer = {"status": "200", "name": attachment_variant_answered(row["name"], variant, name)}
            size = mochi.cache.size(name)
            if size != None:
                answer["size"] = size
            e.write(answer)
            e.write.cache(name)
            return

    # A resuming requester names the offset its surviving partial ends at.
    # Honoured only when it can be honoured exactly - originals, a sane range,
    # a core whose file writer takes an offset - and CONFIRMED by echoing it
    # in the answer: the requester appends only on that echo, so a responder
    # that cannot resume (this branch untaken) serves the whole file and the
    # requester starts over cleanly. Bounds-checked against the file's size.
    # The status goes out before the body, so an own row whose file is missing
    # (the orphan attachment_copy guards against) would
    # answer 200 with nothing behind it - which attachment_pull reads as a
    # transport failure and retries every backoff forever instead of learning
    # the bytes are gone.
    filename = attachment_filename(id, row["name"])
    size = mochi.file.size(filename)
    if size == None:
        e.write({"status": "404"})
        return
    offset = attachment_number(e.content("offset", 0))
    if offset and not variant and offset < size:
        e.write({"status": "200", "offset": offset, "name": row["name"], "size": size - offset})
        e.write.file(filename, offset=offset)
        return
    e.write({"status": "200", "name": row["name"], "size": size})
    e.write.file(filename)

# attachment_relay(a, container, id, variant) streams an attachment of a
# container this server does not hold from the container's entity to the
# caller, as an app's remote view fetches the posts. The caller's own identity
# opens the stream, so the source's responder applies its access rules to
# them on every request. Nothing is stored or cached: the cache is keyed by
# attachment alone, and would hand a later, denied caller the bytes without
# the source being asked. The app gates on a signed-in caller first.
def attachment_relay(a, container, id, variant=""):
    if not a.user or not a.user.identity:
        a.error.label(401, "attachment.errors.denied")
        return
    if not attachment_identifier(id) or variant not in [""] + attachment_variant_kinds:
        a.error.label(404, "attachment.errors.not_found")
        return
    services = mochi.app.services()
    # A source whose library predates mediums refuses the kind as malformed,
    # so a medium is asked again as a preview.
    for want in ([variant, "preview"] if variant == "medium" else [variant]):
        stream = mochi.stream(
            {"from": a.user.identity.id, "to": container, "service": services[0] if services else mochi.app.url(), "event": "attachment/fetch"},
            {"id": id, "variant": want})
        if not stream:
            a.error.label(503, "attachment.errors.unavailable")
            return
        response = attachment_answer(stream)
        if not response:
            a.error.label(503, "attachment.errors.unavailable")
            return
        if response.get("status") != "400" or want != "medium":
            break
    if response.get("status") == "403":
        a.error.label(403, "attachment.errors.denied")
        return
    if response.get("status") != "200":
        a.error.label(404, "attachment.errors.not_found")
        return
    # The name is the source's claim; core sanitises what it serves by type.
    name = response.get("name")
    if type(name) == "string" and name:
        a.header("Content-Type", mochi.file.type(name))
    # The source states the size of what it sends, and the relay is held to it
    # exactly and sends it as the length: an original of any size the platform
    # stores goes through whole. A variant keeps its own ceiling, as the pull
    # holds one to it.
    size = response.get("size")
    ceiling = attachment_variant_maximum if variant else mochi.file.maximum()
    if type(size) == "int" and size >= 0 and size <= ceiling:
        a.write.stream(stream, maximum=size if size > 0 else 1, size=size)
        return
    a.write.stream(stream, maximum=attachment_variant_maximum if variant else attachment_relay_maximum)

# attachment_push(container, object, stored, requester) -> bool: delivers
# locally saved attachments to container's owner as one set. Each file's bytes
# go on an attachment/push stream of their own - metadata, bytes, ack - and the
# owner holds them with no row; a last stream then commits the set, and the
# owner records every row of it at once and announces them. The owner is
# canonical, so a row only exists downstream of the bytes it describes. False
# leaves the owner holding none of the set, and the caller unwinds: a set
# recorded file by file left the owner and every other subscriber showing the
# files before the failure while the uploader was told it failed, and the retry
# duplicated them.
def attachment_push(container, object, stored, requester):
    if not requester:
        return False
    # Route by the app's declared service, not its URL prefix - the same
    # comptroller-shaped distinction attachment_pull carries.
    services = mochi.app.services()
    service = services[0] if services else mochi.app.url()
    headers = {"from": requester, "to": container, "service": service, "event": "attachment/push"}
    staged = []
    for attachment in stored:
        id = attachment["id"]
        entry = {"id": id, "name": attachment["name"],
                 "size": attachment.get("size", 0),
                 "content_type": attachment.get("type") or attachment.get("content_type", ""),
                 "caption": attachment.get("caption", ""),
                 "description": attachment.get("description", "")}
        content = dict(entry)
        content["object"] = object
        content["stage"] = True
        stream = mochi.stream(headers, content)
        if not stream:
            return False
        # Two phases, strictly alternating: the owner answers on the metadata
        # before any byte moves, so whichever side writes, the other reads. A
        # 200 at the go-ahead is an attachment the owner already records, and
        # the bytes stay home.
        response = attachment_answer(stream)
        status = response.get("status") if response else ""
        if status == "200":
            continue
        if status != "100":
            return False
        # write.file closes the write side when the bytes are sent, so the ack
        # read below is unambiguous: the owner answers once it holds them.
        written = stream.write.file(attachment_filename(id, attachment["name"]))
        if written == None:
            return False
        response = attachment_answer(stream)
        if not response or response.get("status") != "200":
            return False
        # An owner whose library predates the commit records the row as it
        # acks, and says nothing of holding the bytes.
        if response.get("staged") == True:
            staged.append(entry)
    if not staged:
        return True
    stream = mochi.stream(headers, {"object": object, "commit": staged})
    if not stream:
        return False
    response = attachment_answer(stream)
    return response != None and response.get("status") == "200"

# attachment_push_receive(e, object, creator="", kind="object") -> list: Answers
# one attachment/push stream, and returns the rows this call recorded, as
# response dicts: none for a file held for its set's commit, for a repeat and
# for a refusal. A stream carries one file's bytes, held with no row, or the
# commit naming the set (attachment_push_commit). AUTHORIZATION IS THE CALLING
# HANDLER'S, as for the HTTP upload action, and so is deciding what kind of
# thing object is; the handler announces what this returns, and only that.
def attachment_push_receive(e, object, creator="", kind="object"):
    kind = attachment_kind(kind)
    commit = e.content("commit")
    if commit != None:
        return attachment_push_commit(e, object, commit, creator, kind)
    id = e.content("id")
    if not attachment_identifier(id):
        e.write({"status": "400"})
        return []
    # An id bound to another owner must not be repointed (attachment_store's
    # rule); one already bound to THIS owner is a retry of a push whose ack
    # was lost, and answering 200 without touching anything makes the retry
    # safe rather than a duplicate. It records nothing, so the handler logs
    # and announces nothing: answering the row as if new let any member replay
    # a push for any id on the object and be credited with it each time.
    if attachment_conflict(id, object, kind):
        e.write({"status": "409"})
        return []
    if attachment_exists(id):
        e.write({"status": "200"})
        return []
    name = attachment_name(attachment_text(e.content("name", ""), attachment_name_maximum))
    if not name:
        e.write({"status": "400"})
        return []
    declared = attachment_number(e.content("size", 0))
    # Go-ahead: the metadata passed judgement, so invite the bytes. The pusher
    # reads this before writing them (see attachment_push on why the phases
    # must alternate).
    e.write({"status": "100"})
    # The declaration bounds the transfer and is held to exactly, as the pull
    # path holds its row's size: without it a pusher wrote the owner's whole
    # remaining quota before any check ran, and a transfer core cut short at
    # that quota was recorded at its truncated length and acked 200 - every
    # subscriber then pulled a prefix that looked complete, because the row
    # agreed with it.
    if e.content("stage") == True:
        if attachment_receive_bytes(attachment_filename(id, name), e, declared) == None:
            e.write({"status": "400"})
            return []
        e.write({"status": "200", "staged": True})
        return []
    # A pusher whose library predates the commit sends no stage and expects
    # the row now, as before. Kept for one release.
    attachment = attachment_receive(object, name, e,
                                    attachment_text(e.content("content_type", ""), attachment_name_maximum), id,
                                    creator=creator,
                                    caption=attachment_text(e.content("caption", ""), attachment_text_maximum),
                                    description=attachment_text(e.content("description", ""), attachment_text_maximum),
                                    declared=declared, kind=kind)
    if not attachment:
        e.write({"status": "400"})
        return []
    e.write({"status": "200"})
    return [attachment]

# attachment_push_commit(e, object, commit, creator, kind) -> list: Records the
# set a pusher's files were held for, every row in one transaction, once each
# file is shown to have arrived whole at the size the commit names. A set with
# a member missing, cut short or malformed records none of it, and the files
# held for it are removed. An id already recorded on object is a repeated
# commit and is skipped, so a commit whose ack was lost can be sent again.
def attachment_push_commit(e, object, commit, creator, kind):
    if type(commit) not in ["list", "tuple"] or not commit or len(commit) > attachment_store_maximum:
        e.write({"status": "400"})
        return []
    refused = ""
    held = []
    entries = []
    seen = {}
    for entry in commit:
        if type(entry) != "dict" or not attachment_identifier(entry.get("id")):
            refused = "400"
            continue
        id = entry["id"]
        if id in seen:
            continue
        seen[id] = True
        if attachment_conflict(id, object, kind):
            refused = "409"
            continue
        if attachment_exists(id):
            continue
        name = attachment_name(attachment_text(entry.get("name", ""), attachment_name_maximum))
        if not name:
            refused = "400"
            continue
        filename = attachment_filename(id, name)
        held.append(filename)
        declared = attachment_number(entry.get("size", 0))
        if mochi.file.size(filename) != declared:
            mochi.log.debug("attachment_push_commit refusing %s: not held at the %d bytes committed", id, declared)
            refused = "400"
            continue
        entries.append({
            "id": id, "name": name, "size": declared,
            "content_type": attachment_type(name, attachment_text(entry.get("content_type", ""), attachment_name_maximum), filename),
            "caption": attachment_text(entry.get("caption", ""), attachment_text_maximum),
            "description": attachment_text(entry.get("description", ""), attachment_text_maximum),
        })
    if refused:
        # No row names these files, so nothing else is removed with them.
        for filename in held:
            mochi.file.delete(filename)
        e.write({"status": refused})
        return []
    if entries:
        created = mochi.time.now()
        handle = mochi.db.transaction()
        for entry in entries:
            handle.execute(
                """insert into attachments ( id, object, kind, entity, name, size, content_type, creator, caption, description, rank, created )
                   values ( ?, ?, ?, '', ?, ?, ?, ?, ?, ?, ( select coalesce( max( rank ), 0 ) + 1 from attachments where object=? and kind=? ), ? )""",
                entry["id"], object, kind, entry["name"], entry["size"], entry["content_type"],
                creator, entry["caption"], entry["description"], object, kind, created)
        handle.commit()
    e.write({"status": "200"})
    prefix = mochi.app.url()
    return [attachment_map(attachment_row(entry["id"]), prefix, "") for entry in entries]

# attachment_accept(rows, sender, object, requester="", kind="object") stores
# the rows as attachment_store does, then takes each one's bytes in from the
# just-online sender. A failed pull leaves that row remote; the submission is
# never rejected over its attachments.
def attachment_accept(rows, sender, object, requester="", kind="object"):
    # Only the ids attachment_store ACCEPTED: re-checking the shape would adopt
    # ids it skipped for a conflict or a provenance mismatch, and adoption pulls
    # from that row's entity and rewrites it to own - charging this user's quota
    # for a row the sender has nothing to do with. Each adopt is a synchronous
    # P2P stream, so the batch is bounded well below the store's row cap.
    accepted = attachment_store(rows, sender, object, kind)  # attachment-ok: the library's; the app's handler authorizes the sender, as for attachment_store itself
    for id in accepted[:attachment_adopt_maximum]:
        # No wait: message handlers run one at a time for the user and app,
        # and a row this cannot adopt stays remote, pulled on first serve.
        attachment_adopt(id, requester, 0)
    if len(accepted) > attachment_adopt_maximum:
        mochi.log.debug("attachment_accept adopted %d of %d rows", attachment_adopt_maximum, len(accepted))
    return len(accepted)

# attachment_adopt(id, requester="", wait=attachment_wait_seconds) turns a
# remote-provenance row into an own one: pull into cache, copy into file storage
# under the name every other host knows, flip the row. The size is re-recorded
# from the copy, not the peer's claim. Idempotent. wait is how long the pull
# waits for another transfer of the original already in flight.
def attachment_adopt(id, requester="", wait=attachment_wait_seconds):
    row = attachment_row(id)
    if not row:
        return False
    if not row.get("entity"):
        return True
    # Another request may be adopting it this moment. Its transfer is waited
    # for and the row read again: that request moves the bytes into storage
    # and drops the cached copy, so the copy waited for may already be gone,
    # and pulling again would fetch the whole original a second time.
    if mochi.cache.wait(attachment_cache_name(id), attachment_partial_name(id), wait) == None:
        return False
    # The cached copy is looked for before the row is read. An adopter flips
    # the row before it drops the copy, so a copy found here is not pulled
    # again though that adopter may drop it a moment later - the copy below
    # then finds it gone and reads the flipped row - and a copy not found with
    # the row still remote means no adoption has finished.
    held = mochi.cache.path(attachment_cache_name(id))
    row = attachment_row(id)
    if not row:
        return False
    if not row.get("entity"):
        return True
    if not held and not attachment_pull(id, row, requester, "", 0):
        return False
    # Another request that waited on the same transfer may be adopting it at
    # this moment: the copy waits for that one's and answers its size, and is
    # moved into place whole, never written over a file being served.
    filename = attachment_filename(id, row["name"])
    size = mochi.cache.copy(attachment_cache_name(id), filename)
    if size == False:
        # The quota or the disk refused the copy. The row stays remote and is
        # served from the cached copy, as an attachment this user cannot hold
        # is; raising here ended the submission's handler half done. An empty
        # file's 0 is not False in Starlark.
        mochi.log.debug("attachment_adopt %s: the copy into storage was refused", id)
        return False
    if size == None:
        # The cached copy is gone: another request adopted the attachment and
        # dropped it, or the cache evicted it.
        current = attachment_row(id)
        return current != None and not current.get("entity")
    # The type too, now the bytes are ours to read: the row's was the peer's claim.
    content_type = attachment_type(row["name"], row.get("content_type", ""), filename)
    mochi.db.execute("update attachments set entity='', size=?, content_type=? where id=?", size, content_type, id)
    # The remote-name cache entries are orphans once the row is ours; variants
    # re-render from the file under their own naming.
    attachment_forget(row)
    return True

# ---------------------------------------------------------------------------
# Orphan sweep
# ---------------------------------------------------------------------------

# Removes stored files no row references - a create writes the file before the
# row, so an abort leaves an orphan. age guards an upload still in flight, whose
# file is indistinguishable from an orphan until its row lands; a handler cannot
# outlive the Starlark time limit.
def attachment_sweep(age=3600):
    files = mochi.file.list("")
    if not files:
        return
    # One query for the whole pass. Testing each candidate with its own
    # attachment_exists made every upload pay a query per stored file - for a
    # user with thousands of attachments in one app, thousands of round trips
    # per save, spent looking for orphans that almost never exist.
    held = {row["id"]: True for row in mochi.db.rows("select id from attachments")}
    for entry in files:
        filename = entry
        under = filename.find("_")
        if under <= 0:
            continue
        id = filename[:under]
        # An attachment id is a 32-character hex uid (mochi.uid with the UUID
        # hyphens removed); anything else is some other app file, left alone.
        if len(id) != 32 or not attachment_hex(id):
            continue
        if id in held:
            continue
        # A disk name the validator refuses was written under an older rule;
        # mochi.file.age would abort the handler on it, and one such file must
        # not cost the user every future upload. Left alone rather than deleted:
        # refusing to sweep a name is safe, deleting it is not.
        if not mochi.text.valid(filename, "filepath"):
            continue
        settled = mochi.file.age(filename)
        if settled == None or settled < age:
            continue
        mochi.file.delete(filename)

# attachment_sweep_due(age=3600) runs the orphan sweep when the last one is
# older than attachment_sweep_seconds, or none has run, and reports whether it
# ran. The marker is written first, so a sweep that aborts is not retried on
# every upload. age is the sweep's own settling period, passed through.
def attachment_sweep_due(age=3600):
    since = mochi.cache.age(attachment_sweep_marker)
    if since != None and since < attachment_sweep_seconds:
        return False
    mochi.cache.write(attachment_sweep_marker, "")
    attachment_sweep(age)
    return True

# attachment_hex reports whether every character is a lowercase hex digit, so
# the orphan sweep only touches uid-shaped names.
def attachment_hex(text):
    for i in range(len(text)):
        if text[i] not in "0123456789abcdef":
            return False
    return True

# ---------------------------------------------------------------------------
# Migration (transition bridge)
# ---------------------------------------------------------------------------

# Where core materialised each user's attachment rows before it dropped its own
# store: one JSON list per (user, app) at the root of the app's file storage.
# Each entry holds an attachment row's columns plus "file", the stored filename
# of an own row ("" for a remote one).
attachment_export_file = "attachments.json"

# attachment_export() returns the rows core's store held for this user and app,
# from the export file core wrote before dropping its own store. Absence means
# no rows - core exported every store that had any before serving a request. An
# export that exists and cannot be read aborts the migration - damaged, not
# empty.
def attachment_export():
    if not mochi.file.exists(attachment_export_file):
        return []
    rows = json.decode(str(mochi.file.read(attachment_export_file) or ""), None)
    if type(rows) != "list":
        mochi.db.abort("attachment export unreadable")
        return None
    return rows

# attachment_migrate() copies attachment rows out of core's store into this
# app's table, once, from a database_upgrade step. Ids are preserved verbatim
# (URLs and remote references depend on them); an own row's file moves to the
# name this library addresses when core kept it under another. It runs from
# steps released before the kind column existed, so its insert names only the
# columns those steps laid: every row lands as an object's, and the app's later
# kind step marks its comments' rows.
def attachment_migrate():
    rows = attachment_export()
    if rows == None:
        return
    for attachment in rows:
        # A non-dict element aborts at .get, and an id carrying a path separator
        # makes a filename mochi.file refuses - so every later delete on that row
        # aborts too. The schema version bumps even on a failed migration, so an
        # abort here is permanent and needs the next version number to repair.
        if type(attachment) != "dict":
            continue
        id = attachment.get("id")
        if not attachment_identifier(id) or attachment_exists(id):
            continue
        # A row a 0.4.181-0.4.195 core deleted was kept, marked and emptied,
        # and exported with the rest: it belongs to no object, and no object
        # lists it.
        object = attachment.get("object", "")
        if type(object) != "string" or not object:
            continue
        name = attachment_name(attachment.get("name", ""))
        entity = attachment_text(attachment.get("entity", ""), attachment_name_maximum)
        if not entity:
            attachment_relocate(id, name, attachment.get("file", ""))
        mochi.db.execute(
            "insert into attachments ( id, object, entity, name, size, content_type, creator, caption, description, rank, created ) values ( ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ? )",
            id, object, entity, name, attachment.get("size", 0),
            attachment.get("content_type", ""), attachment.get("creator", ""), attachment.get("caption", ""),
            attachment.get("description", ""), attachment.get("rank", 0),
            attachment.get("created", 0) or mochi.time.now())

# attachment_relocate(id, name, stored) moves a migrated own row's bytes from the
# name core's store kept them under - "file" in the export, recorded verbatim -
# to the name this library addresses, when the two differ. The library derives
# the address from the row's name through mochi.file.clean and core's store did
# not, so a name that rule rewrites (over the component limit, or carrying a
# character it replaces) left the row pointing at nothing while its bytes sat
# under the old name. A stored name the path validator refuses cannot be moved
# from Starlark at all - mochi.file raises on it - and is left for a repair by
# hand rather than aborting the migration, which would be permanent.
def attachment_relocate(id, name, stored):
    if type(stored) != "string" or not stored:
        return
    canonical = attachment_filename(id, name)
    if stored == canonical:
        return
    if not mochi.text.valid(stored, "filepath"):
        mochi.log.debug("attachment_migrate %s: stored name is not a valid path, bytes left under it", id)
        return
    if not mochi.file.exists(stored) or mochi.file.exists(canonical):
        return
    mochi.file.move(stored, canonical)
