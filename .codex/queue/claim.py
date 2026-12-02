#!/usr/bin/env python3
"""Claim one row against snapshots screened by the queue coordinator."""

import argparse
from contextlib import ExitStack
from datetime import datetime, timezone
from hashlib import sha256
import os
from pathlib import Path
import re
from secrets import token_hex
from stat import S_IMODE
import sys
from tempfile import NamedTemporaryFile


def lock_for(plan):
    name = ".queue.lock" if plan.parent.name == "queue" else ".plan.lock"
    return plan.parent / name


def snapshot(plan):
    try:
        return plan.read_bytes()
    except FileNotFoundError:
        return None


def claim_row(data, item, expected, claim):
    lines = data.decode("utf-8").splitlines(keepends=True)
    matches = [
        index
        for index, line in enumerate(lines)
        if re.match(r"^\s*\|\s*" + re.escape(item) + r"\s*\|", line)
    ]
    if len(matches) != 1:
        raise ValueError(f"{item}: expected one row, found {len(matches)}")
    index = matches[0]
    prefix, old, ending = lines[index].rsplit("|", 2)
    if old.strip() != expected or ending.strip():
        raise ValueError(f"{item}: status changed or row malformed")
    lines[index] = f"{prefix}| {claim} |{ending}"
    return "".join(lines).encode("utf-8")


def reserve(plan, item, expected, checks):
    with ExitStack() as locks:
        # Even an absent plan can be guarded if its directory already exists.
        lock_paths = {lock_for(path) for path in checks if path.parent.exists()}
        for lock in sorted(lock_paths):
            lock.mkdir()
            locks.callback(lock.rmdir)

        for path, digest in checks.items():
            data = snapshot(path)
            actual = "-" if data is None else sha256(data).hexdigest()
            if actual != digest:
                raise ValueError(f"snapshot changed: {path}")
            if path == plan:
                if data is None:
                    raise ValueError(f"plan is missing: {plan}")
                plan_data = data

        stamp = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        claim = f"in progress ({token_hex(3)}, {stamp})"
        updated = claim_row(plan_data, item, expected, claim)
        with NamedTemporaryFile(dir=plan.parent, delete=False) as handle:
            temp = Path(handle.name)
            locks.callback(temp.unlink, missing_ok=True)
            handle.write(updated)
        temp.chmod(S_IMODE(plan.stat().st_mode))
        os.replace(temp, plan)
    return claim


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("plan", type=Path)
    parser.add_argument("item")
    parser.add_argument("expected")
    parser.add_argument("digest")
    parser.add_argument("guards", nargs="*", metavar="OTHER_PLAN SHA")
    args = parser.parse_args()
    if not re.fullmatch(r"[A-Za-z]?[0-9]+[a-z]?", args.item):
        parser.error("invalid item ID")
    if len(args.guards) % 2:
        parser.error("expected OTHER_PLAN SHA pairs")

    plan = args.plan.absolute()
    checks = {plan: args.digest}
    for path, digest in zip(args.guards[::2], args.guards[1::2]):
        path = Path(path).absolute()
        if path in checks:
            parser.error(f"duplicate snapshot: {path}")
        checks[path] = digest
    try:
        print(reserve(plan, args.item, args.expected, checks))
    except FileExistsError as error:
        print(f"lock busy: {error.filename}", file=sys.stderr)
        return 75
    except (OSError, ValueError) as error:
        print(error, file=sys.stderr)
        return 3
    return 0


if __name__ == "__main__":
    sys.exit(main())
