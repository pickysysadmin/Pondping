#!/usr/bin/env python3
"""Checks docs/appstore/listing.md against App Store Connect's length limits (#18).

Every `## Field (limit)` heading is followed by a fenced block with the text.
Characters and bytes both have to fit, since Apple counts keywords in bytes.
"""
import pathlib
import re
import sys

text = (pathlib.Path(__file__).parent.parent / "docs/appstore/listing.md").read_text()
fields = re.findall(r"^## ([^\n(]+) \((\d+)\)\n+```none\n(.*?)\n```", text, re.S | re.M)
fields.append(("Review notes", "4000", re.findall(r"```none\n(.*?)\n```", text, re.S)[-1]))
bad = len(fields) != 6
for name, limit, body in fields:
    size = len(body.encode()) if name == "Keywords" else len(body)
    bad |= size > int(limit)
    print(f"{name}: {size} of {limit}{'  TOO LONG' if size > int(limit) else ''}")
sys.exit(bad)
