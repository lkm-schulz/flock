#!/usr/bin/env python3
import re
import sys
from pathlib import Path

subject = Path(sys.argv[1]).read_text().split("\n", 1)[0]
pattern = (
    r"(build|chore|ci|docs|feat|fix|init|perf|refactor|revert|style|test)"
    r"(?:\([a-z0-9]+(?:-[a-z0-9]+)*\))?!?: \S(?:.*\S)?"
)
if not re.fullmatch(pattern, subject):
    sys.exit("invalid commit subject: expected type(scope): description")
