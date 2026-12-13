#!/usr/bin/env python3
"""Create a DC3 Control operator account.

Password is read from stdin (never from a command-line argument) and hashed
with scrypt into .state/control/users.json (mode 0600). There is no default
password; this command must be run before the control plane can be used.
"""

from __future__ import annotations

import argparse
import getpass
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from control.auth import create_user  # noqa: E402


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Create a DC3 Control operator")
    parser.add_argument("username", help="operator username")
    parser.add_argument(
        "--role",
        default="operator",
        choices=["operator", "admin"],
        help="role (default: operator)",
    )
    args = parser.parse_args(argv)
    try:
        password = getpass.getpass(f"Password for {args.username}: ")
        create_user(args.username, password, args.role)
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1
    print(f"user {args.username} created (role {args.role})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
