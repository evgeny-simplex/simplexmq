#!/usr/bin/env bash
set -euxo pipefail

HC=ghc-9.14.1
HCPKG=ghc-pkg-9.14.1
CABAL=cabal-3.16.0.0
args=(-w "$HC" --enable-tests --enable-benchmarks)

mkdir -p pgs/sdist pgs/unpacked
cd pgs
echo "packages: ../postgresql-simple/." > cabal.project
"$CABAL" sdist all --output-dir sdist
find sdist -maxdepth 1 -type f -name '*.tar.gz' -exec tar -C unpacked -xzf {} \;
pkgdir=$(find "$PWD/unpacked" -maxdepth 1 -type d -regex '.*/postgresql-simple-[0-9.]*')

cat > cabal.project <<EOF
packages: $pkgdir
package postgresql-simple
    ghc-options: -Werror=missing-methods -Werror=missing-fields
package postgresql-simple
    ghc-options: -Werror=unused-packages
package postgresql-simple
    ghc-options: -Werror=incomplete-patterns -Werror=incomplete-uni-patterns
EOF
"$HCPKG" list --simple-output --names-only | tr ' ' '\n' | grep -v -x -e '' -e postgresql-simple | sed 's/^/constraints: any./; s/$/ installed/' > cabal.project.local
cat cabal.project cabal.project.local

"$CABAL" build "${args[@]}" --dry-run all
"$CABAL" build -w "$HC" --disable-tests --disable-benchmarks --dependencies-only all
"$CABAL" build "${args[@]}" --dependencies-only all
"$CABAL" build -w "$HC" --disable-tests --disable-benchmarks all
"$CABAL" build "${args[@]}" all
"$CABAL" test "${args[@]}" all --test-show-details=direct
(cd "$pkgdir" && "$CABAL" check)
"$CABAL" haddock --disable-documentation --haddock-all --with-haddock haddock-9.14.1 "${args[@]}" all
rm cabal.project.local
"$CABAL" build -w "$HC" --disable-tests --disable-benchmarks all
