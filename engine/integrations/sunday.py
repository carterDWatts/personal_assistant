"""Read the opt-in Sunday feed. Its account date can differ from the host's."""
from datetime import date
from functools import partial
import re

from engine.integrations.accounts import _request
from engine.integrations.catalog import PROVIDERS
from engine.integrations.results import snapshot, tool
from engine.tools import ToolError


def _read(action, *, sql=None, token=None):
    body = {"action": action}
    if sql is not None:
        body["sql"] = sql
    try:
        reply = _request("sunday", PROVIDERS["sunday"]["profile"], body=body, token=token)
        data = reply["data"]
        if (reply["version"] != 1 or not isinstance(data, dict)
                or not all(isinstance(reply[k], str) and reply[k] for k in ("timezone", "units"))):
            raise ValueError
        day = date.fromisoformat(reply["date"])
        if action == "schema":
            if not isinstance(data["tables"]["daily_metrics"], list):
                raise ValueError
        elif action == "today":
            data = {k: data[k] for k in ("nutrition", "lifting", "cardio")}
            if not all(isinstance(section, dict) for section in data.values()):
                raise ValueError
        else:
            data = {k: data[k] for k in ("columns", "rows", "truncated")}
            if not (isinstance(data["columns"], list) and isinstance(data["rows"], list)
                    and isinstance(data["truncated"], bool)):
                raise ValueError
        return snapshot(source="Sunday", date=day.isoformat(), timezone=reply["timezone"],
                        units=reply["units"], data=data)
    except (KeyError, TypeError, ValueError, RecursionError):
        raise ToolError("Sunday returned an unsupported response. I couldn't verify the data.") from None


def verify(token):
    if not re.fullmatch(r"sun_read_v1_[A-Za-z0-9_-]{43}", token):
        raise ToolError("Use the read-only Bunny Man key from Sunday.")
    _read("schema", token=token)


def _query(args):
    sql = args["sql"].strip()
    # Sunday enforces read-only execution on its isolated, filtered report.
    if not re.match(r"(select|with)\b", sql, re.I) or ";" in sql.removesuffix(";"):
        raise ToolError("Use one SQLite SELECT against the tables from sunday_schema.")
    return _read("query", sql=sql)


def specs():
    reference = partial(tool, reference_only=True)
    return [
        reference("sunday_today", "Consult Sunday for a relevant user request or saved routine. Use today's "
             "meals, targets, lifting and runs to plan around them. Leave logging, coaching and program changes "
             "in Sunday. Projections include planned meals. Keep plans separate from completions. "
             "Use the account date and units. Do not copy records into memory.", lambda _: _read("today"), {}),
        reference("sunday_schema", "Discover the read-only Sunday report tables, units and JSON record shapes "
             "before querying nutrition, recipes, pantry, training, goals, sleep, weight or DXA history.",
             lambda _: _read("schema"), {}),
        reference("sunday_query", "Run one SQLite SELECT on Sunday's shared report using sunday_schema. "
             "Filter to the dates and fields needed. daily_metrics holds totals, nutrition_entries detail. "
             "Check nutrition_reconciliation for discrepancies. Never sum both or treat missing days as zero. "
             "Keep daily weight and DXA separate. Use aggregates or narrower pages if truncated (100 rows max). "
             "Do not copy these private records into memory.",
             _query, {"sql": {"type": "string", "minLength": 1, "maxLength": 12000}}, ["sql"]),
    ]
