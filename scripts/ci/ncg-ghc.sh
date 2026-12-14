#!/usr/bin/env bash

set -euo pipefail

usage() {
  echo "usage: $0 settings <settings file> <svs|alt> <work dir>" >&2
  echo "       $0 topdir <ghc libdir> <svs|alt> <out dir>" >&2
  echo "       $0 as <assembler> <arguments>..." >&2
  exit 2
}

self=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")

set_setting() {
  local file=$1 key=$2 value=$3 tmp
  tmp=$(mktemp)
  awk -v key="$key" -v value="$value" '
    {
      pat = "\\(\"" key "\", *\"[^\"]*\"\\)"
      if (match($0, pat)) {
        $0 = substr($0, 1, RSTART - 1) "(\"" key "\", \"" value "\")" substr($0, RSTART + RLENGTH)
        n++
      }
      print
    }
    END { if (n != 1) exit 1 }
  ' "$file" > "$tmp"
  cat "$tmp" > "$file"
  rm -f "$tmp"
}

get_setting() {
  local file=$1 key=$2
  awk -v key="$key" '
    {
      pat = "\\(\"" key "\", *\"[^\"]*\"\\)"
      if (match($0, pat)) {
        s = substr($0, RSTART, RLENGTH)
        sub("^\\(\"" key "\", *\"", "", s)
        sub("\"\\)$", "", s)
        print s
      }
    }
  ' "$file"
}

settings() {
  local file=$1 mode=$2 work=$3 cc
  if [ -L "$file" ]; then
    cp "$(readlink -f "$file")" "$file.new"
    rm "$file"
    mv "$file.new" "$file"
  fi
  chmod u+w "$file"
  set_setting "$file" "target has subsections via symbols" YES
  if [ "$mode" = alt ]; then
    cc=$(get_setting "$file" "C compiler command")
    mkdir -p "$work"
    cat > "$work/ncg-cc" <<EOF
#!/usr/bin/env bash
exec bash "$self" as "$cc" "\$@"
EOF
    chmod +x "$work/ncg-cc"
    set_setting "$file" "C compiler command" "$work/ncg-cc"
  fi
  grep -o '("target has subsections via symbols", *"[A-Z]*")' "$file"
  grep -o '("C compiler command", *"[^"]*")' "$file"
}

topdir() {
  local libdir=$1 mode=$2 out=$3 parent name entry
  libdir=$(cd "$libdir" && pwd -P)
  parent=$(dirname "$libdir")
  name=$(basename "$libdir")
  rm -rf "$out"
  mkdir -p "$out/$name"
  for entry in "$parent"/*; do
    [ "$(basename "$entry")" = "$name" ] || ln -s "$entry" "$out/"
  done
  for entry in "$libdir"/*; do
    ln -s "$entry" "$out/$name/"
  done
  settings "$out/$name/settings" "$mode" "$out" >&2
  echo "$out/$name"
}

rewrite() {
  awk '
    /^[ \t]*\.(text|data|const|const_data|section)([ \t]|$)/ {
      sect = $1
      if (sect == ".section") sect = $2
      first = 1
      print
      next
    }
    match($0, /^[A-Za-z_$.][A-Za-z0-9_$.]*:/) {
      name = substr($0, 1, RLENGTH - 1)
      if (sect == ".text" && substr(name, 1, 1) != "L") {
        if (first) first = 0
        else print "\t.alt_entry " name
      } else if (sect == ".const" && first) {
        if (substr(name, 1, 1) == "L") print "l" name ":"
        first = 0
      }
      print
      next
    }
    { print }
  ' "$1"
}

as() {
  local real=$1 args=() input="" assembler=0 prev="" arg
  shift
  for arg in "$@"; do
    [ "$prev" = "-x" ] && [ "$arg" = assembler ] && assembler=1
    [ "$prev" = "-c" ] && input=$arg
    prev=$arg
  done
  if [ "$assembler" = 1 ] && [ -n "$input" ] && grep -q '^\.subsections_via_symbols' "$input"; then
    rewrite "$input" > "$input.alt.s"
    for arg in "$@"; do
      if [ "$arg" = "$input" ]; then args+=("$input.alt.s"); else args+=("$arg"); fi
    done
    exec "$real" "${args[@]}"
  fi
  exec "$real" "$@"
}

[ $# -ge 1 ] || usage
cmd=$1
shift
case "$cmd" in
  settings) [ $# -eq 3 ] || usage; settings "$@" ;;
  topdir) [ $# -eq 3 ] || usage; topdir "$@" ;;
  rewrite) [ $# -eq 1 ] || usage; rewrite "$@" ;;
  as) [ $# -ge 1 ] || usage; as "$@" ;;
  *) usage ;;
esac
