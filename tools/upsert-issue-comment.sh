#!/bin/sh
set -eu

# Issue にワークフローの返信を付ける。既にあれば、新しく足さずにそれを書き換える。
#
# Usage: upsert-issue-comment.sh OWNER/REPO ISSUE_NUMBER BODY_FILE
#
# 編集やラベルの付け外しのたびにワークフローが動くため、毎回投稿すると1件のIssueに
# 返信が際限なく増える。更新の対象は、本文にマーカーを持つ github-actions[bot] の
# コメントだけにする。他人のコメントにマーカーを書き込まれても、そちらを書き換えない。

repo=$1
issue=$2
file=$3
marker='<!-- device-support-triage -->'

# 一覧を取れなければ止まる。取れないまま投稿すると、API制限に当たっている最中に
# 返信を増やすことになる。
ids=$(gh api "repos/$repo/issues/$issue/comments" --paginate --jq \
  "[.[] | select(.user.login == \"github-actions[bot]\" and (.body | contains(\"$marker\")))] | .[0].id // empty")
id=$(printf '%s\n' "$ids" | head -n 1)

marked="$file.marked"
{ printf '%s\n\n' "$marker"; cat "$file"; } > "$marked"

if [ -n "$id" ]; then
  gh api --method PATCH "repos/$repo/issues/comments/$id" -F "body=@$marked" > /dev/null
else
  gh issue comment "$issue" --repo "$repo" --body-file "$marked"
fi
