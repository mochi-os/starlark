# Mochi shared Starlark library: Peer-supplied content
# Copyright © 2026 Mochisoft OÜ
# SPDX-License-Identifier: Apache-2.0
#
# Reading values a peer or client supplied without the handler dying on them.
# Starlark has no try/except, so a type error - ordering a peer's string against
# an int - ends the whole handler silently. Each function returns the value when
# it is the type the caller is about to use, and the fallback otherwise.
#
# Every definition is prefixed content_; each app vendors this file as a symlink
# into apps/<app>/lib/, listed first in app.json "execute".

# content_text(e, key, fallback) -> string: a text field from an event payload.
# Non-strings are dropped rather than coerced - str() would store a peer's list
# as "[1, 2, 3]" in somebody's page title.
def content_text(e, key, fallback=None):
	value = e.content(key)
	if type(value) == "string":
		return value
	return fallback

# The largest integer the database binds; the smallest is one below its
# negation. attachments.star's attachment_number holds a peer's numbers to the
# same bound and the same float rules (it also refuses negatives): the two are
# vendored separately, so a change to one belongs in the other.
content_number_maximum = 9223372036854775807

# content_number(e, key, fallback) -> int: a numeric field from an event
# payload. Floats and numeric strings are accepted: a JSON round trip (a
# broadcast replay) turns an int into a float, and the wire is not always CBOR.
# A value no integer the database binds can hold reads as the fallback: int()
# raises on NaN and the infinities, which are ordinary floats to a peer, and a
# number past the bound aborts the caller at its first SQL bind.
def content_number(e, key, fallback=0):
	value = e.content(key)
	kind = type(value)
	if kind == "float":
		# NaN is the one value unequal to itself; an infinity is past either bound.
		if value != value or value > content_number_maximum or value < -content_number_maximum - 1:
			return fallback
		value = int(value)
	elif kind == "string" and mochi.text.valid(value, "integer"):
		value = int(value)
	elif kind != "int":
		return fallback
	if value > content_number_maximum or value < -content_number_maximum - 1:
		return fallback
	return value

# content_is_number(value) -> bool: is this value safe to compare numerically?
# For a field inside a signed payload, where coercing "123" to 123 would change
# the bytes the peer signed and fail the verification.
def content_is_number(value):
	return type(value) in ["int", "float"]

# content_decode(raw, fallback) -> value: json.decode that cannot abort. An
# explicit default is what makes json.decode total; this also catches a decode
# that yields the wrong shape rather than leaving it to the next line.
def content_decode(raw, fallback=None):
	if type(raw) != "string" or raw == "":
		return fallback
	value = json.decode(raw, fallback)
	if value == None:
		return fallback
	return value
