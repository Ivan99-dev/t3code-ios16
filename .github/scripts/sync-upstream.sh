#!/usr/bin/env bash
# 将上游 main 增量合并进适配分支。
# 使用裸仓库 + blob:none 部分克隆，避免每个周期完整检出 2GB 以上的上游仓库。
set -euo pipefail

: "${UPSTREAM_REPO:?}" "${SYNC_BRANCH:?}" "${UPSTREAM_BRANCH:=main}"
: "${ORIGIN_URL:?}" "${UPSTREAM_URL:?}"
: "${GITHUB_REPOSITORY:?}" "${GH_TOKEN:?}"
GITHUB_STEP_SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"

work="${RUNNER_TEMP:-/tmp}/sync-upstream"
rm -rf "$work"
mkdir -p "$work"
git init --bare -q "$work/repo.git"
cd "$work/repo.git"

git config user.name "github-actions[bot]"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"

git remote add origin "$ORIGIN_URL"
git remote add upstream "$UPSTREAM_URL"

ours="refs/remotes/origin/${SYNC_BRANCH}"
theirs="refs/remotes/upstream/${UPSTREAM_BRANCH}"

git fetch -q --filter=blob:none --no-tags origin "refs/heads/${SYNC_BRANCH}:${ours}"
git fetch -q --filter=blob:none --no-tags upstream "refs/heads/${UPSTREAM_BRANCH}:${theirs}"

ours_sha=$(git rev-parse "$ours")
theirs_sha=$(git rev-parse "$theirs")
echo "branch ${SYNC_BRANCH}=${ours_sha} upstream ${UPSTREAM_REPO}@${UPSTREAM_BRANCH}=${theirs_sha}"

api() {
  curl -sS -H "Authorization: Bearer ${GH_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -H "Content-Type: application/json" \
    -H "X-GitHub-Api-Version: 2022-11-28" "$@"
}

find_conflict_issue() {
  api "https://api.github.com/repos/${GITHUB_REPOSITORY}/issues?state=open&per_page=100" |
    jq -r '.[] | select(.title | startswith("Upstream sync conflict")) | .number' |
    head -n 1
}

notify_conflict() {
  if [ "${SYNC_NOTIFY:-1}" = "0" ]; then return 0; fi
  local detail="$1"
  local title="Upstream sync conflict: ${UPSTREAM_REPO}@${UPSTREAM_BRANCH} → ${SYNC_BRANCH}"
  local body
  body=$(printf '%s\n\n%s\n' \
    "自动将 \`${UPSTREAM_REPO}@${UPSTREAM_BRANCH}\`（\`${theirs_sha}\`）合并进 \`${SYNC_BRANCH}\`（\`${ours_sha}\`）时发生冲突。工作流已中止合并，**适配分支保持最后可用的提交不变**，没有丢弃任何一侧。" \
    "$detail")
  body="${body}"$'\n\n'"解决方式：在本机执行 \`git fetch upstream && git merge upstream/${UPSTREAM_BRANCH}\`，手工解决冲突并推送 \`${SYNC_BRANCH}\`；之后下一次同步会自动关闭本 issue。"
  local number
  number=$(find_conflict_issue || true)
  local payload
  payload=$(jq -n --arg body "${body}" '{body: $body}')
  if [ -n "$number" ]; then
    api -X POST "https://api.github.com/repos/${GITHUB_REPOSITORY}/issues/${number}/comments" -d "$payload" >/dev/null
  else
    payload=$(jq -n --arg title "${title}" --arg body "${body}" '{title: $title, body: $body}')
    api -X POST "https://api.github.com/repos/${GITHUB_REPOSITORY}/issues" -d "$payload" >/dev/null
  fi
}

resolve_conflict_issue() {
  if [ "${SYNC_NOTIFY:-1}" = "0" ]; then return 0; fi
  local number
  number=$(find_conflict_issue || true)
  [ -n "$number" ] || return 0
  local payload='{"body":"上游已成功合并并推送，关闭此冲突提醒。"}'
  api -X POST "https://api.github.com/repos/${GITHUB_REPOSITORY}/issues/${number}/comments" -d "$payload" >/dev/null || true
  api -X PATCH "https://api.github.com/repos/${GITHUB_REPOSITORY}/issues/${number}" -d '{"state":"closed"}' >/dev/null || true
}

if git merge-base --is-ancestor "$theirs" "$ours"; then
  echo "already up to date"
  echo "result=up-to-date" >> "$GITHUB_OUTPUT"
  printf '### 上游同步\n\n- 结果：无新提交（`%s` 已包含 `%s@%s` `%s`）\n' \
    "${SYNC_BRANCH}" "${UPSTREAM_REPO}" "${UPSTREAM_BRANCH}" "${theirs_sha}" >> "$GITHUB_STEP_SUMMARY"
  resolve_conflict_issue
  exit 0
fi

if ! base_sha=$(git merge-base "$ours" "$theirs"); then
  echo "no merge base" >&2
  notify_conflict "两个分支没有共同祖先（merge-base 失败）。"
  exit 1
fi
echo "merge-base=${base_sha}"

git diff --no-renames --name-only -z "$base_sha" "$ours" > "$work/ours.paths"
git diff --no-renames --name-only -z "$base_sha" "$theirs" > "$work/theirs.paths"

# 列出某个提交里、位于给定路径集合中的 blob oid。
list_blobs() {
  python3 - "$1" "$2" <<'PY'
import subprocess, sys
commit, paths_file = sys.argv[1], sys.argv[2]
with open(paths_file, 'rb') as handle:
    paths = {entry for entry in handle.read().split(b'\0') if entry}
out = subprocess.check_output(['git', 'ls-tree', '-r', '-z', commit])
oids = []
for entry in out.split(b'\0'):
    if not entry:
        continue
    meta, path = entry.split(b'\t', 1)
    parts = meta.split()
    if len(parts) >= 3 and parts[1] == b'blob' and path in paths:
        oids.append(parts[2].decode())
print('\n'.join(sorted(set(oids))))
PY
}

# 上面分别取 ours/base 与 theirs/base 的 blob；ours 与 theirs 都必须从各自远程取，避免混合批次。
prefetch_side() {
  local remote=$1 commit=$2 paths=$3
  local oids
  oids=$(list_blobs "$commit" "$paths")
  if [ -n "$oids" ]; then
    printf '%s\n' "$oids" |
      git -c fetch.negotiationAlgorithm=noop fetch -q "$remote" --no-tags --no-write-fetch-head \
        --recurse-submodules=no --filter=blob:none --stdin
  fi
}

prefetch_side origin "$ours" "$work/ours.paths"
prefetch_side origin "$base_sha" "$work/ours.paths"
prefetch_side upstream "$theirs" "$work/theirs.paths"
prefetch_side upstream "$base_sha" "$work/theirs.paths"

set +e
git merge-tree --write-tree --messages "$ours" "$theirs" > "$work/merge.out" 2> "$work/merge.err"
merge_rc=$?
set -e
if [ "$merge_rc" -gt 1 ]; then
  echo "merge-tree failed (rc=${merge_rc}):" >&2
  cat "$work/merge.err" >&2
  notify_conflict "git merge-tree 运行失败（rc=${merge_rc}）：
\`\`\`
$(tail -n 30 "$work/merge.err")
\`\`\`"
  exit 1
fi

if [ "$merge_rc" -eq 1 ]; then
  # 输出：第一行是树 oid，随后是冲突文件条目，空行后是 Auto-merging / CONFLICT 信息。
  conflicted=$(awk 'NR>1 { if ($0 == "") exit; sub(/^[^\t]*\t/, ""); print }' "$work/merge.out" | sort -u)
  detail="冲突文件：
$(printf '%s\n' "$conflicted" | sed 's/.*/- `&`/' | tr -d '\r')

\`\`\`
$(grep -E 'CONFLICT|Auto-merging' "$work/merge.out" | head -n 40)
\`\`\`"
  echo "$detail"
  notify_conflict "$detail"
  echo "result=conflict" >> "$GITHUB_OUTPUT"
  printf '### 上游同步\n\n- 结果：冲突，已中止合并并保留 `%s` 不变\n\n```\n%s\n```\n' \
    "${SYNC_BRANCH}" "$(grep -E 'CONFLICT|Auto-merging' "$work/merge.out" | head -n 40)" >> "$GITHUB_STEP_SUMMARY"
  exit 1
fi

tree_sha=$(head -n 1 "$work/merge.out")
echo "merged tree=${tree_sha}"

# GITHUB_TOKEN 不能推送包含 .github/workflows 改动的提交：保留本仓库自己的 workflows。
workflow_changes=$(git diff --no-renames --name-only "$ours" "$tree_sha" -- .github/workflows || true)
skipped_workflows=""
if [ -n "$workflow_changes" ]; then
  skipped_workflows="$workflow_changes"
  export GIT_INDEX_FILE="$work/merge.index"
  export GIT_WORK_TREE="$work/merge-wt"
  mkdir -p "$GIT_WORK_TREE"
  git read-tree "$tree_sha"
  git ls-files -- .github/workflows | sed "s/.*/0 0000000000000000000000000000000000000000\t&/" | git update-index --index-info
  if git cat-file -e "$ours:.github/workflows" 2>/dev/null; then
    git read-tree --prefix=.github/workflows/ "$ours:.github/workflows"
  fi
  tree_sha=$(git write-tree)
  unset GIT_INDEX_FILE GIT_WORK_TREE
  echo "kept our .github/workflows; dropped upstream changes to:"
  printf '%s\n' "$skipped_workflows"
fi

new_commits=$(git rev-list --count "${ours}..${theirs}")
commit_msg=$(printf 'chore(sync): merge upstream %s into %s\n\nUpstream: %s@%s (%s new commit(s))\n\nMerged by the scheduled sync-upstream workflow.' \
  "${UPSTREAM_BRANCH}" "${SYNC_BRANCH}" "${UPSTREAM_REPO}" "${theirs_sha}" "${new_commits}")
if [ -n "$skipped_workflows" ]; then
  commit_msg="${commit_msg}"$'\n\n'"Kept this repository's .github/workflows files; upstream changes to them were not applied:"$'\n'"${skipped_workflows}"
fi
merge_commit=$(git commit-tree "$tree_sha" -p "$ours" -p "$theirs" -m "$commit_msg")

git push -q origin "${merge_commit}:refs/heads/${SYNC_BRANCH}"
echo "pushed ${merge_commit}"

echo "result=merged" >> "$GITHUB_OUTPUT"
echo "merge_commit=${merge_commit}" >> "$GITHUB_OUTPUT"
{
  printf '### 上游同步\n\n'
  printf -- '- 结果：已合并并推送 `%s`\n' "${merge_commit}"
  printf -- '- 上游：`%s@%s` `%s`（合并 %s 个新提交）\n' "${UPSTREAM_REPO}" "${UPSTREAM_BRANCH}" "${theirs_sha}" "${new_commits}"
  if [ -n "$skipped_workflows" ]; then
    printf -- '- 因 GITHUB_TOKEN 不能修改 workflows，保留本仓库的 `.github/workflows/`：\n'
    printf '%s\n' "$skipped_workflows" | sed 's/^/  - `/; s/$/`/'
  fi
} >> "$GITHUB_STEP_SUMMARY"
resolve_conflict_issue
