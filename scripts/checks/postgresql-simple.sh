#!/usr/bin/env bash
set -euo pipefail

root=$1
base=187e4ac44b079a6fc8739777e3f5f6fee0510dd5
commit=20070bac60fae73010171cfc1771ab121a51b02d
export GIT_AUTHOR_NAME="Evgeny @ SimpleX Chat"
export GIT_AUTHOR_EMAIL=259188159+evgeny-simplex@users.noreply.github.com
export GIT_AUTHOR_DATE="1796135199 +0000"
export GIT_COMMITTER_NAME="$GIT_AUTHOR_NAME"
export GIT_COMMITTER_EMAIL="$GIT_AUTHOR_EMAIL"
export GIT_COMMITTER_DATE="$GIT_AUTHOR_DATE"

git clone https://github.com/haskellari/postgresql-simple.git postgresql-simple
git -C postgresql-simple checkout -b ghc-914 "$base"
git -C postgresql-simple apply ../scripts/checks/postgresql-simple.patch
git -C postgresql-simple commit -a -m "Allow base-4.22, containers-0.8 and template-haskell-2.24"
test "$(git -C postgresql-simple rev-parse HEAD)" = "$commit"
git -C postgresql-simple show --stat HEAD

cat > cabal.project.local <<EOF
source-repository-package
    type: git
    location: file://$root/postgresql-simple
    tag: $commit
EOF
cat cabal.project.local
