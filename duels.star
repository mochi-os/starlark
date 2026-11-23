# Mochi shared Starlark library: Duels
# Copyright © 2026 Mochisoft OÜ
# SPDX-License-Identifier: Apache-2.0
#
# Resignation and draws in a game between two players, as chess and go play
# them, over the protocol in games.star. Words has neither draws nor this
# resignation - its winner is the highest remaining score among several players
# - so it does not load this file, and its catalogue carries none of these
# labels. An app vendors it as a symlink into apps/<app>/lib/, listed after
# lib/games.star in app.json "execute", and passes the same spec.
#
# System rows - resign, draw offer, accept and decline - are sent to open
# clients by a direct websocket.write rather than the commit hook: they share
# one row shape, so the hook cannot tell them apart from the row alone. A
# frame's `name` lets the frontend render the localised system text per viewer.

def game_resign(spec, a):
	"""Resign: the opponent wins."""
	game = game_load(spec, a)
	if not game:
		return

	if game["status"] != "active":
		a.error.label(400, "errors.game_is_not_active")
		return

	other = game_others(spec, game, a.user.identity.id)[0]
	winner = other

	now = mochi.time.now()
	state = game_write(spec, game, {"status": "resigned", "winner": winner}, a.user.identity.id, now)
	if state == None:
		a.error.label(409, "errors.game_state_changed")
		return

	id = mochi.uid()
	msg = mochi.app.label("system.resigned", name=a.user.identity.name)
	mochi.db.execute("insert into messages ( id, game, member, name, body, type, event, created ) values ( ?, ?, ?, ?, ?, 'system', 'resign', ? )", id, game["id"], a.user.identity.id, a.user.identity.name, msg, now)

	mochi.websocket.write(game["key"], {"type": "system", "id": id, "event": "resign", "name": a.user.identity.name, "created": now, "body": msg, "winner": winner})

	p2p_data = {"game": game["id"], "created": now, "body": msg}
	for key, value in state.items():
		p2p_data[key] = value
	mochi.message.send(
		{"from": a.user.identity.id, "to": other, "service": spec["service"], "event": "resign"},
		p2p_data
	)

	return {
		"data": {"success": True}
	}

def draw_offer(spec, a):
	"""Offer the opponent a draw."""
	game = game_load(spec, a)
	if not game:
		return

	if game["status"] != "active":
		a.error.label(400, "errors.game_is_not_active")
		return

	if game["draw_offer"] == a.user.identity.id:
		a.error.label(400, "errors.you_already_offered_a_draw")
		return
	# A pending offer is the opponent's to have answered: replacing it with
	# our own silently withdrew theirs and left both sides waiting.
	if game["draw_offer"]:
		a.error.label(400, "errors.opponent_offered_a_draw")
		return

	other = game_others(spec, game, a.user.identity.id)[0]

	now = mochi.time.now()
	state = game_write(spec, game, {"draw_offer": a.user.identity.id}, a.user.identity.id, now)
	if state == None:
		a.error.label(409, "errors.game_state_changed")
		return

	id = mochi.uid()
	msg = mochi.app.label("system.draw_offered", name=a.user.identity.name)
	mochi.db.execute("insert into messages ( id, game, member, name, body, type, event, created ) values ( ?, ?, ?, ?, ?, 'system', 'draw_offer', ? )", id, game["id"], a.user.identity.id, a.user.identity.name, msg, now)

	mochi.websocket.write(game["key"], {"type": "system", "id": id, "event": "draw_offer", "name": a.user.identity.name, "created": now, "body": msg, "draw_offer": a.user.identity.id})

	p2p_data = {"game": game["id"], "created": now, "body": msg}
	for key, value in state.items():
		p2p_data[key] = value
	mochi.message.send(
		{"from": a.user.identity.id, "to": other, "service": spec["service"], "event": "draw/offer"},
		p2p_data
	)

	return {
		"data": {"success": True}
	}

def draw_accept(spec, a):
	"""Accept the opponent's draw offer: the game ends drawn."""
	game = game_load(spec, a)
	if not game:
		return

	if game["status"] != "active":
		a.error.label(400, "errors.game_is_not_active")
		return

	if not game["draw_offer"] or game["draw_offer"] == a.user.identity.id:
		a.error.label(400, "errors.no_draw_offer_to_accept")
		return

	other = game_others(spec, game, a.user.identity.id)[0]

	now = mochi.time.now()
	# A concurrent decline advances the tuple, so this accept loses the CAS
	# rather than both emitting a contradictory system message.
	state = game_write(spec, game, {"status": "draw", "draw_offer": None}, a.user.identity.id, now)
	if state == None:
		a.error.label(409, "errors.game_state_changed")
		return

	id = mochi.uid()
	msg = mochi.app.label("system.draw_agreed")
	mochi.db.execute("insert into messages ( id, game, member, name, body, type, event, created ) values ( ?, ?, ?, ?, ?, 'system', 'draw_accept', ? )", id, game["id"], a.user.identity.id, a.user.identity.name, msg, now)

	mochi.websocket.write(game["key"], {"type": "system", "id": id, "event": "draw_accept", "name": a.user.identity.name, "created": now, "body": msg})

	p2p_data = {"game": game["id"], "created": now, "body": msg}
	for key, value in state.items():
		p2p_data[key] = value
	mochi.message.send(
		{"from": a.user.identity.id, "to": other, "service": spec["service"], "event": "draw/accept"},
		p2p_data
	)

	return {
		"data": {"success": True}
	}

def draw_decline(spec, a):
	"""Decline the opponent's draw offer: play goes on."""
	game = game_load(spec, a)
	if not game:
		return

	if game["status"] != "active":
		a.error.label(400, "errors.game_is_not_active")
		return

	if not game["draw_offer"] or game["draw_offer"] == a.user.identity.id:
		a.error.label(400, "errors.no_draw_offer_to_decline")
		return

	other = game_others(spec, game, a.user.identity.id)[0]

	now = mochi.time.now()
	state = game_write(spec, game, {"draw_offer": None}, a.user.identity.id, now)
	if state == None:
		a.error.label(409, "errors.game_state_changed")
		return

	id = mochi.uid()
	msg = mochi.app.label("system.draw_declined", name=a.user.identity.name)
	mochi.db.execute("insert into messages ( id, game, member, name, body, type, event, created ) values ( ?, ?, ?, ?, ?, 'system', 'draw_decline', ? )", id, game["id"], a.user.identity.id, a.user.identity.name, msg, now)

	mochi.websocket.write(game["key"], {"type": "system", "id": id, "event": "draw_decline", "name": a.user.identity.name, "created": now, "body": msg, "draw_offer": ""})

	p2p_data = {"game": game["id"], "created": now, "body": msg}
	for key, value in state.items():
		p2p_data[key] = value
	mochi.message.send(
		{"from": a.user.identity.id, "to": other, "service": spec["service"], "event": "draw/decline"},
		p2p_data
	)

	return {
		"data": {"success": True}
	}

def duel_system(spec, game, sender, name, event, body, state, now):
	"""Store an inbound system row and tell open clients, with the applied state: a snapshot may have repaired more than the event's own subject - a draw offer can carry a board move we never received - so an open client would otherwise keep stale values until it refetched."""
	id = mochi.uid()
	mochi.db.execute("insert into messages ( id, game, member, name, body, type, event, created ) values ( ?, ?, ?, ?, ?, 'system', ?, ? )", id, game["id"], sender, name, body, event, now)
	frame = {"type": "system", "id": id, "event": event, "name": name, "created": now, "body": body}
	for key in spec["public"]:
		frame[key] = state[key]
	mochi.websocket.write(game["key"], frame)

def game_resigned(spec, e):
	"""Receive the opponent's resignation."""
	game = game_event(spec, e)
	if not game:
		return

	sender = e.header("from")
	sender_name = spec["name"](game, sender)

	# The snapshot must carry the sender's OWN resignation: a peer can only
	# resign for itself, so the winner is another player.
	winner = e.content("winner")
	if e.content("status") != "resigned" or winner == sender or winner not in spec["players"](game):
		return

	now = mochi.time.now()
	state = game_apply(spec, e, game, now)
	if state == None:
		return

	duel_system(spec, game, sender, sender_name, "resign", mochi.app.label("system.resigned", name=sender_name), state, now)
	notify("activity", game["id"], mochi.app.label("notifications.title.game"), mochi.app.label("notifications.body.opponent_resigned"), "/" + spec["service"] + "/" + game["id"], event_id="resign:" + game["id"], name=sender_name)

def draw_offered(spec, e):
	"""Receive the opponent's draw offer."""
	game = game_event(spec, e)
	if not game:
		return

	sender = e.header("from")
	sender_name = spec["name"](game, sender)

	# An offer is the sender's own: a snapshot naming the recipient as the
	# offerer would plant an offer in their name.
	if e.content("draw_offer") != sender:
		return

	# Ordering is the version tuple, not the wall clock: a clock gate here would
	# lose a higher-ordered offer to skew, or to any local move, since every state
	# change bumps `updated`.
	now = mochi.time.now()
	incoming = str(e.content("created", "0"))
	if not mochi.text.valid(incoming, "integer"):
		incoming = str(now)

	state = game_apply(spec, e, game, now)
	if state == None:
		return

	duel_system(spec, game, sender, sender_name, "draw_offer", mochi.app.label("system.draw_offered", name=sender_name), state, now)
	notify("activity", game["id"], mochi.app.label("notifications.title." + spec["service"]), mochi.app.label("notifications.body.draw_offered"), "/" + spec["service"] + "/" + game["id"], event_id="draw_offer:" + game["id"] + ":" + incoming, name=sender_name)

def draw_accepted(spec, e):
	"""Receive the opponent's acceptance of our draw offer."""
	game = game_event(spec, e)
	if not game:
		return

	sender = e.header("from")
	sender_name = spec["name"](game, sender)

	# Only OUR offer can be accepted, and it always precedes the acceptance on
	# the same ordered stream, so the stored row is safe to consult here.
	if e.content("status") != "draw" or game["draw_offer"] != e.header("to"):
		return

	now = mochi.time.now()
	state = game_apply(spec, e, game, now)
	if state == None:
		return

	duel_system(spec, game, sender, sender_name, "draw_accept", mochi.app.label("system.draw_agreed"), state, now)
	notify("activity", game["id"], mochi.app.label("notifications.title." + spec["service"]), mochi.app.label("notifications.body.draw_agreed"), "/" + spec["service"] + "/" + game["id"], event_id="draw_accept:" + game["id"], name=sender_name)

def draw_declined(spec, e):
	"""Receive the opponent's refusal of our draw offer."""
	game = game_event(spec, e)
	if not game:
		return

	sender = e.header("from")
	sender_name = spec["name"](game, sender)

	# A decline clears the offer and changes nothing else about the outcome.
	if e.content("draw_offer") or e.content("status") != "active":
		return

	now = mochi.time.now()
	state = game_apply(spec, e, game, now)
	if state == None:
		return

	duel_system(spec, game, sender, sender_name, "draw_decline", mochi.app.label("system.draw_declined", name=sender_name), state, now)
	notify("activity", game["id"], mochi.app.label("notifications.title." + spec["service"]), mochi.app.label("notifications.body.draw_declined"), "/" + spec["service"] + "/" + game["id"], event_id="draw_decline:" + game["id"] + ":" + sender, name=sender_name)
