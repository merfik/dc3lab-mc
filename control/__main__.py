"""Allow ``python3 -m control`` from the UI project root."""

from control.server import main

raise SystemExit(main())
