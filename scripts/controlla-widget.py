#!/usr/bin/env python3
"""Controlla i widget della Main UI: errori che OpenHAB non segnala.

Guarda widgets/*.yaml, lo skeleton (uicomponents_ui_widget.json) e skeleton-openhab/ui.
Cerca:
  1. righe con un contenuto da aprire (slot accordion) e accordionItem: false. Dalla Main UI
     5.3.0 non si aprono più: era «Aggiungi schedule» del termostato (Redmine #1367);
  2. espressioni che usano loop.<nome> fuori dal repeater che lo crea: al posto del valore si
     legge «TypeError: can't access property ...» (Redmine #1367).

Uso: python3 scripts/controlla-widget.py        (esce con 1 se trova qualcosa)
Lo lancia anche l'hook pre-commit. Non scrive niente e non parla con le centraline.
"""
import json
import re
import sys
from pathlib import Path

import yaml

REPO = Path(__file__).resolve().parent.parent
LOOP = re.compile(r"\bloop\.(\w+)")


def loops_of(config):
    name = config.get("for")
    return {name, f"{name}_idx", f"{name}_source"} if name else set()


def check(node, where, known, found):
    if isinstance(node, list):
        for child in node:
            check(child, where, known, found)
        return
    if not isinstance(node, dict):
        return
    config = node.get("config") if isinstance(node.get("config"), dict) else {}
    slots = node.get("slots") if isinstance(node.get("slots"), dict) else {}
    name = node.get("component")
    if name:
        where = f"{where} > {name}" + (f" «{config['title']}»" if config.get("title") else "")
    if slots.get("accordion") and config.get("accordionItem") is False:
        found.append(f"{where}: ha un contenuto da aprire ma accordionItem è false, non si apre")
    for key, value in config.items():
        text = value if isinstance(value, str) else json.dumps(value, ensure_ascii=False)
        if "=" not in text:
            continue
        for loop in sorted(set(LOOP.findall(text)) - known):
            found.append(f"{where}: {key} usa loop.{loop} fuori dal suo repeater")
    if name == "oh-repeater":
        known = known | loops_of(config)
    for child in slots.values():
        check(child, where, known, found)


def widgets():
    for path in sorted([*REPO.glob("widgets/**/*.yaml"), *REPO.glob("skeleton-openhab/ui/**/*.y*ml")]):
        yield path, path.stem, yaml.safe_load(path.read_text(encoding="utf-8"))
    path = REPO / "skeleton-openhab/userdata/jsondb/uicomponents_ui_widget.json"
    for uid, entry in json.loads(path.read_text(encoding="utf-8")).items():
        yield path, uid, entry["value"]


def main():
    total = seen = 0
    for path, uid, widget in widgets():
        seen += 1
        found = []
        check(widget, uid, set(), found)
        for line in dict.fromkeys(found):
            print(f"{path.relative_to(REPO)}: {line}")
            total += 1
    print(f"{seen} widget controllati, {total} problemi")
    return 1 if total else 0


if __name__ == "__main__":
    sys.exit(main())
