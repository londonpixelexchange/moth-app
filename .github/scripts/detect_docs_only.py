"""Skip expensive checks only for a complete, known documentation-only diff."""

import json
import os
from pathlib import Path, PurePosixPath
import re
import subprocess


def is_documentation(path):
    parts = PurePosixPath(path).parts
    return path.endswith(".md") and (len(parts) == 1 or parts[0] == "docs")


def docs_only(event_name, event):
    if event_name == "pull_request":
        base = event["pull_request"]["base"]["sha"]
        head = event["pull_request"]["head"]["sha"]
        revisions = [f"{base}...{head}"]
    elif event_name == "push":
        base, head = event["before"], event["after"]
        revisions = [base, head]
    else:
        # Scheduled and manually requested checks always run in full.
        return False

    if not all(re.fullmatch(r"[0-9a-f]{40}", sha) and int(sha, 16) for sha in (base, head)):
        return False
    # Disabling rename detection checks both the old and new paths. A source
    # file renamed to Markdown must still trigger the build and analysis.
    result = subprocess.run(
        ["git", "diff", "--name-only", "--no-renames", "-z", *revisions, "--"],
        check=True, capture_output=True,
    )
    paths = result.stdout.decode("utf-8").split("\0")[:-1]
    return bool(paths) and all(is_documentation(path) for path in paths)


def main():
    try:
        event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
        result = docs_only(os.environ["GITHUB_EVENT_NAME"], event)
    except (KeyError, ValueError, OSError, subprocess.CalledProcessError):
        # Missing history or an unexpected event must never skip verification.
        result = False
    value = str(result).lower()
    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        output.write(f"docs_only={value}\n")
    print("Documentation only; macOS checks skipped." if result else "Full checks required.")


if __name__ == "__main__":
    main()
