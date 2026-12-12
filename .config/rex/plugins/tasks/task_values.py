"""Shared task tracker IDs, page bounds and event representation."""
import json


def fail(message):
    raise ValueError(message)


def number(value, name):
    if type(value) is not int or not 0 < value <= 2**63 - 1:
        fail(f"{name} must be a positive integer")
    return value


def page_size(args):
    limit = number(args.get("limit", 30), "limit")
    if limit > 100:
        fail("limit must be between 1 and 100")
    return limit


def event_record(row):
    event = dict(row)
    event["changes"] = {key: {"before": pair[0], "after": pair[1]}
                        for key, pair in json.loads(event["changes"]).items()}
    return event
