#!/usr/bin/env python3
"""Prints the server.cfg reference (every key, default, limits, what it does)
as a Markdown table, read from server_config.gd itself (DEFAULT_TEXT and
the clamps in _take), so the README never drifts from the code:

    python tools/cfg_reference.py > table.md
"""
import pathlib
import re

source = (pathlib.Path(__file__).resolve().parents[1] / "server_config.gd").read_text(encoding="utf-8")
text = source.split('const DEFAULT_TEXT := """', 1)[1].split('"""', 1)[0]
consts = {"Proto.MOD_MOST": "32", "Proto.MOD_BYTES_MOST >> 20": "128"}
limits = {}
for section, key, low, high in re.findall(r'file\.get_value\("(\w+)", "(\w+)".*?\), [^,]+\), ([^,]+), ([^)]+?)\)\n', source):
    limits[(section, key)] = f"{consts.get(low.strip(), low.strip())} - {consts.get(high.strip(), high.strip())}"
extra = {
    ("server", "name"): "up to 24 characters; [ ] and control characters dropped",
    ("server", "motd"): "up to 160 characters",
    ("server", "name_color"): "#rrggbb, anything else gives #ffcc44",
    ("server", "list_url"): "http(s) only, up to 200 characters",
}
rows = []
section = ""
notes = []
for line in text.splitlines():
    line = line.strip()
    if line.startswith("[") and line.endswith("]"):
        section = line[1:-1]
        notes = []
    elif line.startswith(";"):
        notes.append(line[1:].strip())
    elif "=" in line and section:
        key, value = [part.strip() for part in line.split("=", 1)]
        limit = limits.get((section, key), extra.get((section, key), ""))
        about = " ".join(notes).replace("|", "\\|")
        rows.append(f"| `[{section}] {key}` | `{value}` | {limit} | {about} |")
        notes = []
print("| key | default | limits | what it does |")
print("|---|---|---|---|")
print("\n".join(rows))
