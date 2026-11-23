# Mochi shared Starlark library: Games
# Copyright © 2026 Mochisoft OÜ
# SPDX-License-Identifier: Apache-2.0
#
# The protocol chess, go and words share - the version tuple every write is
# ordered by, the complete snapshot every event carries, the reconciliation a
# rejected sender gets - and the actions and handlers whose text is the same in
# all three. Resignation and draws as chess and go play them are in duels.star.
# Each app vendors this file as a symlink into apps/<app>/lib/, listed after
# lib/assets.star in app.json "execute". A file loaded first sees none of the
# app's globals, so the app hands its specifics in as a spec dictionary:
#
#   service    the app's service, and the first segment of its paths
#   columns    the shared columns every snapshot carries
#   terminal   the statuses that end a game
#   public     the columns a websocket payload may carry
#   players    function(game) -> the entities entitled to write the game
#   valid      function(game, state) -> whether an inbound snapshot is well formed
#   name       function(game, entity) -> a player's name from our own row
#   hook       function() registering the app's commit hook
#   outsider   the label refusing a caller who is not one of the players
#
# Concurrency: nothing serialises HTTP actions for a (user, app) and peers have
# no coordinator, so every write is a compare-and-swap on the version tuple
# (revision, terminal, writer, event), compared lexicographically: revision
# leads so causality wins, terminal decides only same-revision conflicts, writer
# breaks ties identically on every peer, event makes the order total. Every
# event carries a complete snapshot of the shared columns, never a delta: core
# acks any handler that returns cleanly, so a rejected lower event is never
# retried and a board carried only by it would be lost.
#
# Protocol invariants: every applied event carries one complete validated state;
# every replica retains the maximum version; a rejected sender learns the
# dominating version (game_reconcile); browser state converges to the local row.
# The games row is canonical and the messages table is an activity feed - never
# reconstruct game state from message history.

# Assets a game's route may relay for one of its players.
game_assets = ("avatar", "banner", "favicon", "style", "information")

# Length of a chat message's excerpt in its notification, in characters.
chat_excerpt_length = 80

def notify(topic, object="", title="", body="", url="", event_id="", name=""):
	mochi.service.call("notifications", "send", topic, object, title, body, url, mochi.app.label("notifications.topic." + topic.replace("/", ".")), name, "", None, event_id)

# textual(value) -> bool: whether a peer-supplied value is a string. Event
# content is decoded CBOR, so a peer controls the types; len() on a number
# raises, and Starlark has no try/except, so the handler aborts part-done.
def textual(value):
	return type(value) == "string"

def event_created(e, now):
	"""Peer-supplied timestamp, clamped to our clock: more than a day behind or five minutes ahead becomes now, so a bad stamp cannot pin the message out of order. None when absent or malformed."""
	created = e.content("created")
	if not mochi.text.valid(str(created), "integer"):
		return None
	created = int(created)
	if created < now - 86400 or created > now + 300:
		return now
	return created

def event_body(value, maximum, fallback):
	"""Peer-supplied display text, clamped to `maximum` rather than rejected: dropping an otherwise-good move over a bad label would leave us behind the sender for good."""
	value = str(value or "")
	if not value or len(value) > maximum:
		return fallback
	return value

def chat_excerpt(body):
	"""The start of a chat message for its notification, cut on a character rather than a byte, so a message in a script of multibyte characters is never cut inside one."""
	points = []
	for point in body.strip().codepoints():
		if len(points) >= chat_excerpt_length:
			break
		points.append(point)
	return "".join(points)

def game_terminal(spec, status):
	return 1 if status in spec["terminal"] else 0

def game_others(spec, game, entity):
	"""The game's players other than entity."""
	return [player for player in spec["players"](game) if player != entity]

def game_state(spec, game, changes):
	"""Complete shared state: the row we read with changes applied.

	None becomes "" so a nullable column survives the round trip through
	an event; 0 and False are preserved, which `or ""` would not."""
	state = {}
	for column in spec["columns"]:
		value = game[column]
		state[column] = "" if value == None else value
	for key, value in changes.items():
		state[key] = "" if value == None else value
	return state

def game_write(spec, game, changes, writer, now):
	"""Apply a local change with a compare-and-swap on the tuple we read. Returns the new state to ship, or None when another writer got there first - the caller must then abandon the change entirely (no message, websocket or event)."""
	state = game_state(spec, game, changes)
	sets = []
	params = []
	for column in spec["columns"]:
		sets.append(column + "=?")
		params.append(state[column])
	revision = game["revision"] + 1
	event = mochi.uid()
	sql = "update games set " + ", ".join(sets) + ", revision=?, writer=?, event=?, updated=? where id=? and revision=? and writer=? and event=?"
	params.extend([revision, writer, event, now, game["id"], game["revision"], game["writer"] or "", game["event"] or ""])
	if mochi.db.execute(sql, *params) == 0:
		return None
	state["revision"] = revision
	state["writer"] = writer
	state["event"] = event
	state["snapshot"] = 1
	return state

def game_apply(spec, e, game, now, sync=False):
	"""Apply an inbound change if it outranks our row. Every event carries a complete snapshot and full version tuple; an event without a snapshot is not one of ours.

	Every check here runs on the sync heal path too, so each must be one no legitimate state ever fails: a state refused here is never applied, and a race between two legitimate acts would diverge for good. A check that consults our stored row belongs in the handler of one event, which answers a refusal with game_reconcile."""
	if not e.content("snapshot"):
		return None
	state = {}
	for column in spec["columns"]:
		value = e.content(column)
		# A field absent from a snapshot is a truncated snapshot, not an
		# empty value: coercing it to "" would let a partial event clear
		# state the sender never meant to change.
		if value == None:
			return None
		state[column] = value
	if not spec["valid"](game, state):
		return None
	revision = e.content("revision")
	if not mochi.text.valid(str(revision), "integer"):
		return None
	revision = int(revision)
	if revision < 0:
		return None
	# Ordering metadata, not game state, but the whole design rests on it
	# being well formed.
	writer = e.content("writer")
	players = spec["players"](game)
	if sync:
		# A relayed snapshot is forwarded by whoever held the winning state, not
		# necessarily its writer. Bind the writer to the game's players and never
		# rewrite it: it decides conflicts.
		if writer not in players:
			return None
	elif writer != e.header("from"):
		# On a direct event the writer must be the authenticated sender: it
		# decides every same-revision tie, so a peer naming someone else
		# could steer them all.
		return None
	# Provenance, on the state itself, so it holds under every event name. A
	# resignation is always its writer's own: action_resign names another
	# player the winner, and nothing writes a row once its game has ended, so
	# no legitimate resigned state names its writer the winner. And a relayed
	# resignation that we wrote is never news to us - only a state lost from
	# our own database could arrive that way; a relayed state that another
	# player wrote is still applied. Draw offers and draw or score agreement
	# are not judged here: one snapshot cannot show them (a legitimate sync
	# delivers an accepted draw whose offer we have since overwritten), so a
	# modified peer can still declare one. That residual is accepted under the
	# games' trust model: friends play, and the clients' rules are
	# authoritative.
	if state["status"] == "resigned":
		if state["winner"] not in players or state["winner"] == writer:
			return None
		if sync and writer == e.header("to"):
			return None
	event = e.content("event")
	if not event or not mochi.text.valid(str(event), "id"):
		return None

	sets = []
	params = []
	for column, value in state.items():
		sets.append(column + "=?")
		params.append(value)
	terminal = spec["terminal"]
	sql = ("update games set " + ", ".join(sets) +
		", revision=?, writer=?, event=?, updated=? where id=?" +
		" and (revision, case when status in (" + ", ".join(["?"] * len(terminal)) + ") then 1 else 0 end, writer, event) < (?, ?, ?, ?)")
	params.extend([revision, writer, event, now, game["id"]])
	params.extend(terminal)
	params.extend([revision, game_terminal(spec, state["status"]), writer, event])
	if mochi.db.execute(sql, *params) == 0:
		# Our state dominates. Send it back, or a peer that acted on a stale view
		# never learns (core acks a clean return). sync is True on the reply path, so
		# this cannot ping-pong.
		if not sync:
			game_reconcile(spec, e, game)
		return None
	return state

def game_reconcile(spec, e, game):
	"""Send our dominating state back to a peer whose event we rejected."""
	current = mochi.db.row("select * from games where id=?", game["id"])
	if not current:
		return
	state = game_state(spec, current, {})
	state["revision"] = current["revision"]
	state["writer"] = current["writer"] or ""
	state["event"] = current["event"] or ""
	state["snapshot"] = 1
	state["game"] = current["id"]
	# Only a peer that already wrote the state we hold can be named as its
	# writer, so an empty writer means there is nothing authoritative to
	# reconcile with yet.
	if not state["writer"]:
		return
	mochi.message.send(
		{"from": e.header("to"), "to": e.header("from"), "service": spec["service"], "event": "sync"},
		state
	)

def game_event(spec, e):
	"""The game an inbound event names, or None: the field must be an id before any SQL sees it (event content is the peer's, and a list or a map there fails the statement and aborts the handler), the game must exist, and the sender must be one of its players."""
	id = e.content("game")
	if not textual(id) or not mochi.text.valid(id, "id"):
		return None
	game = mochi.db.row("select * from games where id=?", id)
	if not game:
		return None
	if e.header("from") not in spec["players"](game):
		return None
	return game

def game_sync(spec, e):
	"""Receive a peer's dominating state after they rejected one of ours."""
	game = game_event(spec, e)
	if not game:
		return
	# One accepted shape, no fallback: anything without a complete snapshot is
	# not a sync frame and must change nothing at all.
	if e.content("snapshot") != 1:
		return
	# sync=True: if OUR state dominates theirs we drop it rather than
	# answering, which is what terminates the exchange.
	state = game_apply(spec, e, game, mochi.time.now(), True)
	if state == None:
		return
	# A repaired row that no open client hears about breaks the invariant that
	# browser state eventually equals the canonical row: without this the peer
	# converges in the database while its browser still shows the state it was
	# repaired out of. type "state" carries no message - it is a cache signal.
	payload = {"type": "state"}
	for key in spec["public"]:
		payload[key] = state[key]
	mochi.websocket.write(game["key"], payload)

def game_load(spec, a):
	"""The game an action names, or None once the action has answered why: a malformed id, no such game, or a caller who is not one of its players."""
	if not mochi.text.valid(a.input("game"), "id"):
		a.error.label(400, "errors.invalid_game_id")
		return None
	game = mochi.db.row("select * from games where id=?", a.input("game"))
	if not game:
		a.error.label(404, "errors.game_not_found")
		return None
	if a.user.identity.id not in spec["players"](game):
		a.error.label(403, spec["outsider"])
		return None
	return game

def action_new(a):
	friends = mochi.service.call("friends", "list", a.user.identity.id) or []
	return {
		"data": {"friends": friends}
	}

def game_asset(spec, a):
	"""Relay an asset of one of the game's players to another of them."""
	asset = a.input("asset")
	if asset not in game_assets:
		a.error.label(404, "errors.unknown_asset")
		return
	# Public route - only a player in this game may resolve its players' assets.
	# Requires a real authenticated caller: an anonymous request to a public
	# action runs as the entity owner, so without the a.user test the ambient
	# owner would satisfy the player check for their own games.
	user_id = a.user.identity.id if a.user and a.user.identity else None
	game = mochi.db.row("select * from games where id=?", a.input("game"))
	if not user_id or not game or user_id not in spec["players"](game):
		a.error.label(403, spec["outsider"])
		return
	# Bind the requested identity to this game, so the route can only resolve
	# its own players rather than any entity the caller names.
	target = a.input("user") or ""
	if target not in spec["players"](game):
		a.error.label(404, "errors.unknown_asset")
		return
	return asset_serve(a, target, "people", asset)

def game_messages(spec, a):
	"""A game's activity feed, newest page first, by cursor."""
	game = game_load(spec, a)
	if not game:
		return

	# Pagination parameters
	limit = 30
	limit_str = a.input("limit")
	if limit_str and mochi.text.valid(limit_str, "positive"):
		limit = min(int(limit_str), 100)

	# Cursor is "<created>:<id>"; created alone is not unique, the id makes the
	# order total. A bare number from an older client is still accepted.
	before_created = None
	before_id = ""
	before_str = a.input("before")
	if before_str:
		parts = str(before_str).split(":")
		if mochi.text.valid(parts[0], "integer"):
			before_created = int(parts[0])
		if len(parts) > 1:
			before_id = parts[1]

	# `!= None`, not truthiness: a created of 0 is a legitimate cursor and
	# the old falsy test read it as "no cursor" and restarted from the top.
	if before_created != None:
		if before_id:
			messages = mochi.db.rows("select * from messages where game=? and (created<? or (created=? and id<?)) order by created desc, id desc limit ?", game["id"], before_created, before_created, before_id, limit + 1)
		else:
			messages = mochi.db.rows("select * from messages where game=? and created<? order by created desc, id desc limit ?", game["id"], before_created, limit + 1)
	else:
		messages = mochi.db.rows("select * from messages where game=? order by created desc, id desc limit ?", game["id"], limit + 1)

	has_more = len(messages) > limit
	if has_more:
		messages = messages[:limit]

	messages = list(reversed(messages))

	next_cursor = None
	if has_more and len(messages) > 0:
		next_cursor = str(messages[0]["created"]) + ":" + str(messages[0]["id"])

	return {
		"data": {
			"messages": messages,
			"more": has_more,
			"cursor": next_cursor
		}
	}

def game_delete(spec, a):
	"""Delete a game that is over. A game still live - in play, or being scored - stays: the other players' copies would wait on a server that no longer holds it, and their next act would be dropped without an answer."""
	game = game_load(spec, a)
	if not game:
		return

	if game["status"] not in spec["terminal"]:
		a.error.label(400, "errors.cannot_delete_an_active_game")
		return

	mochi.db.execute("delete from messages where game=?", game["id"])
	mochi.db.execute("delete from games where id=?", game["id"])

	return {
		"data": {"success": True}
	}

def chat_send(spec, a):
	"""Send a chat message to the game's other players."""
	game = game_load(spec, a)
	if not game:
		return

	body = a.input("body", "")
	if not mochi.text.valid(body, "text"):
		a.error.label(400, "errors.invalid_message")
		return
	if len(body) > 10000:
		a.error.label(400, "errors.message_too_long")
		return
	if not body.strip():
		a.error.label(400, "errors.message_cannot_be_empty")
		return

	spec["hook"]()
	id = mochi.uid()
	now = mochi.time.now()
	mochi.db.execute("insert into messages ( id, game, member, name, body, type, created ) values ( ?, ?, ?, ?, ?, 'message', ? )", id, game["id"], a.user.identity.id, a.user.identity.name, body, now)

	# The commit hook sends the live frame from the stored row, so the sender's
	# own open tabs see the message without a refresh.
	mochi.db.commit.fire("messages", "insert", id)

	for other in game_others(spec, game, a.user.identity.id):
		mochi.message.send(
			{"from": a.user.identity.id, "to": other, "service": spec["service"], "event": "message"},
			{"game": game["id"], "message": id, "created": now, "body": body, "name": a.user.identity.name}
		)

	return {
		"data": {"id": id}
	}

def chat_receive(spec, e):
	"""Receive a chat message from another player."""
	game = game_event(spec, e)
	if not game:
		return

	sender = e.header("from")
	# The sender's id, so a redelivery inserts nothing. One that names a row
	# of ours already drops only the sender's own message.
	id = e.content("message")
	if not textual(id) or not mochi.text.valid(id, "id"):
		return

	created = event_created(e, mochi.time.now())
	if created == None:
		return

	body = e.content("body")
	if not textual(body) or not mochi.text.valid(body, "text"):
		return
	if len(body) > 10000:
		return

	name = spec["name"](game, sender)

	spec["hook"]()
	# A peer-chosen id that already names a row - a redelivery, or a collision
	# with another game's message - inserts nothing, and then the hook would
	# fire a frame for whichever game owns the existing row.
	if mochi.db.execute("insert or ignore into messages ( id, game, member, name, body, type, created ) values ( ?, ?, ?, ?, ?, 'message', ? )", id, game["id"], sender, name, body, created) == 0:
		return

	mochi.db.commit.fire("messages", "insert", id)
	# Label rather than concatenation, matching chat: the body may be 10000
	# characters and a locale may want the name and the text the other way
	# round, neither of which survives name + ": " + body.
	notify("message", game["id"], mochi.app.label("notifications.title.message"), mochi.app.label("notifications.body.message", author=name, excerpt=chat_excerpt(body)), "/" + spec["service"] + "/" + game["id"], event_id="message:" + id, name=name)
