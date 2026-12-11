#!/usr/bin/env python3
"""Counts the Antigravity CLI's (agy) Gemini tokens on its own, to check Tinybar's ingest.

    python3 -I Scripts/verify-agy.py [CONVERSATIONS ...] [--tinybar USAGE.SQLITE]

CONVERSATIONS defaults to ~/.gemini/antigravity-cli/conversations. Pass an added state folder's
`conversations` beside it to count both, as Tinybar does. Each database is copied with its WAL
into a scratch folder first, since agy keeps them open; the originals are only read.

Tinybar reads the usage from the reply step and skips what it doesn't need from the generation's
blob. This decodes each generation whole and takes the usage from the generation itself:

  gen_metadata.data   1: generation (19: model, 4: usage), 2: packed step indexes
  usage               2: input without cache reads, 5: cache reads, 3: output (thinking + text),
                      7: response id
  steps.metadata      7: completion time (1: seconds) of the generation's first step

A generation counts once its first step has completed, once per response id across every
folder, on the local day it completed. Prints tokens per model for today, 7 days, 30 days and
all time. With --tinybar, also compares every day and model with that store's `gemini` rows and
exits 1 on a difference.
"""
import argparse
import os
import shutil
import sqlite3
import sys
import tempfile
from collections import defaultdict
from datetime import date, datetime, timedelta
from pathlib import Path


def varint(b, i):
    value = shift = 0
    while True:
        byte = b[i]
        i += 1
        value |= (byte & 0x7F) << shift
        shift += 7
        if byte < 0x80:
            return value, i


def message(b):
    """Every field of a protobuf message, as {number: [int or bytes]}."""
    fields, i = defaultdict(list), 0
    while i < len(b):
        key, i = varint(b, i)
        number, wire = key >> 3, key & 7
        if wire == 0:
            value, i = varint(b, i)
        elif wire == 2:
            n, i = varint(b, i)
            value, i = b[i:i + n], i + n
        elif wire == 1:
            value, i = b[i:i + 8], i + 8
        elif wire == 5:
            value, i = b[i:i + 4], i + 4
        else:
            raise ValueError(f"wire type {wire}")
        fields[number].append(value)
    return fields


def first(fields, number, default=None):
    return fields[number][0] if fields.get(number) else default


def generations(path):
    """(response id, model, completed, input, output, cache read) for each finished generation."""
    con = sqlite3.connect(path)
    try:
        for index, data in con.execute("SELECT idx, data FROM gen_metadata ORDER BY idx"):
            top = message(data)
            steps = first(top, 2)
            if not steps:
                continue
            row = con.execute("SELECT metadata FROM steps WHERE idx = ?", (varint(steps, 0)[0],)).fetchone()
            completed = first(message(row[0]), 7) if row and row[0] else None
            if completed is None:
                continue
            gen = message(first(top, 1))
            model = first(gen, 19, b"").decode().strip().lower()
            if not model:
                continue
            usage = message(first(gen, 4, b""))
            tokens = (first(usage, 2, 0), first(usage, 3, 0), first(usage, 5, 0))
            if not any(tokens):
                continue
            key = first(usage, 7, b"").decode() or f"{Path(path).stem}:{index}"
            yield (key, model.rsplit("/", 1)[-1], datetime.fromtimestamp(first(message(completed), 1)), *tokens)
    finally:
        con.close()


def count(folders):
    days, seen, files = defaultdict(lambda: [0, 0, 0]), set(), 0
    with tempfile.TemporaryDirectory() as scratch:
        for db in sorted(db for folder in folders for db in Path(folder).glob("*.db")):
            copy = Path(scratch) / db.name
            for suffix in ("", "-wal", "-shm"):
                if Path(f"{db}{suffix}").exists():
                    shutil.copyfile(f"{db}{suffix}", f"{copy}{suffix}")
            files += 1
            for key, model, when, inp, out, cached in generations(copy):
                if key in seen:
                    continue
                seen.add(key)
                total = days[(when.date().isoformat(), model)]
                total[0] += inp
                total[1] += out
                total[2] += cached
            for suffix in ("", "-wal", "-shm"):
                Path(f"{copy}{suffix}").unlink(missing_ok=True)
    return days, len(seen), files


def tinybar(store):
    # A path with # or ? in it would end the URI's path early.
    con = sqlite3.connect(f"{Path(store).resolve().as_uri()}?mode=ro", uri=True)
    try:
        # Summed over Projects. agy reports no cache writes, so a row with any shows them as a difference.
        return {(d, m): [i, o, r] + ([w] if w else []) for d, m, i, o, r, w in con.execute(
            "SELECT day, model, sum(input), sum(output), sum(cache_read), sum(cache_write) FROM daily_usage "
            "WHERE provider = 'gemini' GROUP BY day, model")}
    finally:
        con.close()


def report(name, days):
    print(name)
    today = date.today()
    for label, n in (("Today", 1), ("7d", 7), ("30d", 30), ("All", None)):
        since = (today - timedelta(days=n - 1)).isoformat() if n else ""
        models = defaultdict(lambda: [0, 0, 0])
        for (day, model), t in days.items():
            if day >= since:
                models[model] = [a + b for a, b in zip(models[model], t)]
        total = sum(sum(t) for t in models.values())
        print(f"  {label}: {total:,} tokens")
        for model, (inp, out, cached) in sorted(models.items(), key=lambda m: -sum(m[1])):
            print(f"    {model}: {inp + out + cached:,} (input {inp:,}, output {out:,}, cache read {cached:,})")


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("conversations", nargs="*", default=[os.path.expanduser("~/.gemini/antigravity-cli/conversations")])
    parser.add_argument("--tinybar", help="a Tinybar usage.sqlite to compare with")
    args = parser.parse_args()
    days, responses, files = count(args.conversations)
    print(f"{files} conversations, {responses} finished generations with tokens, "
          f"{min(d for d, _ in days) if days else '-'} to {max(d for d, _ in days) if days else '-'}")
    report("verify-agy.py", days)
    if not args.tinybar:
        return 0
    theirs = tinybar(args.tinybar)
    report("Tinybar daily_usage (gemini)", theirs)
    diffs = [(k, days.get(k), theirs.get(k)) for k in sorted(set(days) | set(theirs)) if days.get(k) != theirs.get(k)]
    for key, ours, other in diffs:
        print(f"  FAIL {key}: verify-agy.py {ours} vs Tinybar {other}")
    print(f"{'FAIL' if diffs else 'ok  '} {len(set(days) | set(theirs))} day and model rows compared, {len(diffs)} differ")
    return 1 if diffs else 0


if __name__ == "__main__":
    sys.exit(main())
