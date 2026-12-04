import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

from detect_docs_only import docs_only, is_documentation, main


class DocumentationChangesTests(unittest.TestCase):
    def test_documentation_allowlist(self):
        for path in ("CODE_OF_CONDUCT.md", "README.md", "docs/usage.md"):
            with self.subTest(path=path):
                self.assertTrue(is_documentation(path))
        for path in ("Moth/App.swift", "build.sh", "docs/example.py",
                     ".github/workflows/ci.yml", "Vendor/SwiftTerm/README.md",
                     "Moth/Resources/help.md", "LICENSE"):
            with self.subTest(path=path):
                self.assertFalse(is_documentation(path))

    def test_manual_and_scheduled_runs_are_full(self):
        for event_name in ("workflow_dispatch", "schedule", "merge_group"):
            self.assertFalse(docs_only(event_name, {}))

    def test_missing_history_falls_back_to_full_checks(self):
        with tempfile.TemporaryDirectory() as folder:
            event = Path(folder, "event.json")
            output = Path(folder, "output")
            event.write_text(json.dumps({"before": "a" * 40, "after": "b" * 40}))
            with patch.dict(os.environ, GITHUB_EVENT_NAME="push",
                            GITHUB_EVENT_PATH=str(event), GITHUB_OUTPUT=str(output)):
                with patch("detect_docs_only.subprocess.run", side_effect=subprocess.CalledProcessError(128, "git")):
                    main()
            self.assertEqual(output.read_text(), "docs_only=false\n")

    def test_invalid_or_new_branch_revisions_run_full_checks(self):
        for base in ("0" * 40, "--help", "invalid"):
            self.assertFalse(docs_only("push", {"before": base, "after": "b" * 40}))


class GitDiffTests(unittest.TestCase):
    def setUp(self):
        self.folder = tempfile.TemporaryDirectory()
        self.addCleanup(self.folder.cleanup)
        self.previous_directory = os.getcwd()
        os.chdir(self.folder.name)
        self.addCleanup(os.chdir, self.previous_directory)
        self.git("init", "-q", "-b", "main")
        self.write("README.md", "Initial documentation")
        self.write("Moth/App.swift", "// source")
        self.base = self.commit()

    def git(self, *args):
        return subprocess.check_output(["git", *args], stderr=subprocess.PIPE).decode().strip()

    def write(self, path, content):
        file = Path(path)
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(content)

    def commit(self):
        self.git("add", ".")
        self.git("-c", "user.name=CI Test", "-c", "user.email=ci@example.invalid",
                 "-c", "commit.gpgsign=false", "commit", "-qm", "Test fixture")
        return self.git("rev-parse", "HEAD")

    def push_docs_only(self, head):
        return docs_only("push", {"before": self.base, "after": head})

    def test_code_of_conduct_addition_skips(self):
        self.write("CODE_OF_CONDUCT.md", "Community standards")
        self.assertTrue(self.push_docs_only(self.commit()))

    def test_mixed_change_runs_full_checks(self):
        self.write("README.md", "Updated documentation")
        self.write("Moth/App.swift", "// changed source")
        self.assertFalse(self.push_docs_only(self.commit()))

    def test_code_renamed_to_markdown_runs_full_checks(self):
        self.git("mv", "Moth/App.swift", "removed-source.md")
        self.assertFalse(self.push_docs_only(self.commit()))

    def test_source_deletion_runs_full_checks(self):
        Path("Moth/App.swift").unlink()
        self.assertFalse(self.push_docs_only(self.commit()))

    def test_documentation_deletion_skips(self):
        Path("README.md").unlink()
        self.assertTrue(self.push_docs_only(self.commit()))

    def test_large_diff_does_not_hide_source_changes(self):
        for index in range(350):
            self.write(f"docs/{index}.md", "Documentation")
        self.write("Moth/App.swift", "// changed source")
        self.assertFalse(self.push_docs_only(self.commit()))

    def test_pull_request_uses_merge_base(self):
        self.git("checkout", "-qb", "documentation")
        self.write("CODE_OF_CONDUCT.md", "Community standards")
        head = self.commit()
        self.git("checkout", "-q", "main")
        self.write("Moth/App.swift", "// independently changed on main")
        base = self.commit()
        self.assertTrue(docs_only("pull_request", {
            "pull_request": {"base": {"sha": base}, "head": {"sha": head}},
        }))

    def test_empty_diff_runs_full_checks(self):
        self.assertFalse(self.push_docs_only(self.base))


if __name__ == "__main__":
    unittest.main()
