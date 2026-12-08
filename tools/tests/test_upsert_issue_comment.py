#!/usr/bin/env python3
"""upsert-issue-comment.sh の回帰テスト。`gh` は代役に差し替え、ネットワークには触れない。

Run with: python3 -I tools/tests/test_upsert_issue_comment.py

代役の `gh api` は、用意したコメント一覧に本物の `jq` を適用して返す。スクリプトが渡す
絞り込みの式そのものを、なりすましのコメントに対して試すため。
"""

import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent.parent
SCRIPT = ROOT / "tools" / "upsert-issue-comment.sh"
MARKER = "<!-- device-support-triage -->"

STUB = r'''#!/bin/sh
echo "$*" >> "$GH_LOG"
case "$1" in
  api)
    case "$*" in
      *--method*PATCH*) exit 0 ;;
      *) # 一覧の取得: --jq の式を本物の jq で適用する
         expr=$(printf '%s\n' "$@" | sed -n '/^--jq$/{n;p;}')
         [ -n "$GH_FAIL_LIST" ] && { echo "rate limited" >&2; exit 1; }
         jq -r "$expr" "$GH_COMMENTS" ;;
    esac ;;
  issue) exit 0 ;;
esac
'''


class Upsert(unittest.TestCase):
    def setUp(self):
        if shutil.which("jq") is None:
            self.skipTest("jq が無い")
        self.dir = Path(tempfile.mkdtemp())
        (self.dir / "bin").mkdir()
        stub = self.dir / "bin" / "gh"
        stub.write_text(STUB)
        stub.chmod(0o755)
        self.body = self.dir / "comment.md"
        self.body.write_text("申請の内容を読み取れました。\n")
        self.log = self.dir / "gh.log"
        self.log.write_text("")

    def tearDown(self):
        shutil.rmtree(self.dir, ignore_errors=True)

    def run_script(self, comments: list[dict], **env) -> subprocess.CompletedProcess:
        (self.dir / "comments.json").write_text(json.dumps(comments))
        return subprocess.run(
            ["sh", str(SCRIPT), "o/r", "31", str(self.body)],
            capture_output=True, text=True, check=False, cwd=self.dir,
            env={**os.environ, "PATH": f"{self.dir / 'bin'}:{os.environ['PATH']}",
                 "GH_LOG": str(self.log), "GH_COMMENTS": str(self.dir / "comments.json"), **env},
        )

    def calls(self) -> list[str]:
        return self.log.read_text().splitlines()

    @staticmethod
    def comment(login: str, body: str, id: int) -> dict:
        return {"id": id, "user": {"login": login}, "body": body}

    def test_the_first_report_creates_one_comment_with_the_marker(self):
        done = self.run_script([])
        self.assertEqual(done.returncode, 0, done.stderr)
        creates = [c for c in self.calls() if c.startswith("issue comment")]
        self.assertEqual(len(creates), 1)
        sent = Path(creates[0].split("--body-file ")[1]).read_text()
        self.assertTrue(sent.startswith(MARKER))
        self.assertIn("申請の内容を読み取れました。", sent)

    def test_a_later_run_updates_the_comment_instead_of_adding_another(self):
        done = self.run_script([self.comment("github-actions[bot]", f"{MARKER}\n古い内容", 777)])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse([c for c in self.calls() if c.startswith("issue comment")])
        patches = [c for c in self.calls() if "PATCH" in c]
        self.assertEqual(len(patches), 1)
        self.assertIn("repos/o/r/issues/comments/777", patches[0])

    def test_a_person_cannot_make_the_bot_edit_their_comment(self):
        # 本文にマーカーを書いた第三者のコメントは、更新の対象にしない。
        done = self.run_script([self.comment("mallory", f"{MARKER}\n偽物", 999)])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse([c for c in self.calls() if "PATCH" in c])
        self.assertTrue([c for c in self.calls() if c.startswith("issue comment")])

    def test_the_bots_other_comments_are_left_alone(self):
        done = self.run_script([self.comment("github-actions[bot]", "別の用途のコメント", 5)])
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse([c for c in self.calls() if "PATCH" in c])

    def test_with_several_marked_comments_the_first_is_the_one_updated(self):
        done = self.run_script([
            self.comment("github-actions[bot]", f"{MARKER}\na", 10),
            self.comment("github-actions[bot]", f"{MARKER}\nb", 20),
        ])
        self.assertEqual(done.returncode, 0, done.stderr)
        patches = [c for c in self.calls() if "PATCH" in c]
        self.assertEqual(len(patches), 1)
        self.assertIn("comments/10", patches[0])

    def test_a_failed_listing_stops_rather_than_posting_a_duplicate(self):
        # 一覧を取れないまま投稿すると、制限に当たっている最中に返信を増やしてしまう。
        done = self.run_script([], GH_FAIL_LIST="1")
        self.assertNotEqual(done.returncode, 0)
        self.assertFalse([c for c in self.calls() if c.startswith("issue comment")])


if __name__ == "__main__":
    unittest.main()
