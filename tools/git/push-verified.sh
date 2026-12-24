#!/bin/bash
# Push only the reviewed commit on the current branch, then check the server.
set -euo pipefail
cd "$(dirname "$0")/../.."

branch=$(git symbolic-ref --quiet --short HEAD) || { echo '请先切回工作分支。' >&2; exit 1; }
upstream=$(git rev-parse --symbolic-full-name '@{upstream}' 2>/dev/null || true)
if [[ "$upstream" != "refs/remotes/origin/$branch" ]]; then
    echo '请先核对当前分支与 origin 同名分支的跟踪关系。' >&2
    exit 1
fi
commit=$(git rev-parse --verify HEAD)
changes=$(git status --porcelain --untracked-files=normal)
if [[ -n "$changes" ]]; then
    echo '工作区还有未提交的文件。请检查 git status 并提交本次变更。' >&2
    exit 1
fi

ref="refs/heads/$branch"
git push --no-follow-tags origin "$commit:$ref"
remote=$(git ls-remote --exit-code --refs origin "$ref")
if [[ "${remote%%$'\t'*}" != "$commit" || "$(git rev-parse --verify HEAD)" != "$commit" ]]; then
    echo '远端分支与本地提交不一致，请检查双方历史。' >&2
    exit 1
fi
printf '已核对 origin/%s 与 HEAD 一致，提交 %s\n' "$branch" "$commit"
