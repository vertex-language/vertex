#!/bin/sh
# Builds and runs every README snippet with `vertex`, so the pictures only
# ever show code that compiles. Run it before render.js:
#
#   docs/snippets/check.sh
#
# Official-package snippets use sibling checkouts when present (../http,
# ../crypto, ../tensor, ../json, ../serial, ../regex, ../window) or fetch
# from GitHub otherwise. Server/GUI snippets (`http`, `window`) are built,
# not executed.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
vertex=${VERTEX:-$(command -v vertex || printf '%s/target/debug/vertex' "$root")}
parent=$(cd "$root/.." && pwd)

dep_entry() {
    name=$1
    extra=${2:-}
    local_dir="$parent/$name"
    if [ -d "$local_dir" ] && [ -f "$local_dir/vs.mod" ]; then
        if [ -n "$extra" ]; then
            printf '    %s { path = "%s"\n        %s\n    }\n' "$name" "$local_dir" "$extra"
        else
            printf '    %s { path = "%s" }\n' "$name" "$local_dir"
        fi
    else
        if [ -n "$extra" ]; then
            printf '    %s { %s }\n' "$name" "$extra"
        else
            printf '    %s = "*"\n' "$name"
        fi
    fi
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

module() {
    name=$1
    shift
    mkdir -p "$work/$name"
    printf 'name = "%s"\nversion = "0.1.0"\nvertex = "0.3"\n' "$name" > "$work/$name/vs.mod"
    if [ $# -gt 0 ]; then
        printf '\ndeps {\n' >> "$work/$name/vs.mod"
        for line in "$@"; do
            printf '%s\n' "$line" >> "$work/$name/vs.mod"
        done
        printf '}\n' >> "$work/$name/vs.mod"
    fi
}

step() { printf '%-18s' "$1"; }

for f in "$here"/*.vs; do
    name=$(basename "$f" .vs)
    case $name in
        package-*|tests|http|crypto|tensor|json|regex|window) continue ;;
    esac
    step "$name"
    mkdir -p "$work/run/$name"
    cp "$f" "$work/run/$name/main.vs"
    (cd "$work/run/$name" && "$vertex" run main.vs > out.txt) || { echo FAILED; exit 1; }
    echo ok
done

step package-*
module geo
cp "$here/package-main.vs" "$work/geo/main.vs"
mkdir -p "$work/geo/geometry"
cp "$here/package-geometry.vs" "$work/geo/geometry/geometry.vs"
(cd "$work/geo" && "$vertex" run > out.txt) || { echo FAILED; exit 1; }
echo ok

step tests
module math
cp "$here/tests.vs" "$work/math/math.vs"
(cd "$work/math" && "$vertex" test > out.txt) || { echo FAILED; exit 1; }
echo ok

step crypto
module cryptodemo "$(dep_entry crypto)"
cp "$here/crypto.vs" "$work/cryptodemo/main.vs"
(cd "$work/cryptodemo" && "$vertex" run > out.txt) || { echo FAILED; exit 1; }
echo ok

step http
module hellohttp "$(dep_entry http)"
cp "$here/http.vs" "$work/hellohttp/main.vs"
(cd "$work/hellohttp" && "$vertex" build > out.txt) || { echo FAILED; exit 1; }
echo ok

step tensor
module tensordemo "$(dep_entry tensor)"
cp "$here/tensor.vs" "$work/tensordemo/main.vs"
(cd "$work/tensordemo" && "$vertex" run > out.txt) || { echo FAILED; exit 1; }
echo ok

step json
module jsondemo "$(dep_entry serial 'features { "derive" }')" "$(dep_entry json)"
if [ -d "$parent/serial" ] && [ -f "$parent/serial/vs.mod" ]; then
    printf '\npatch {\n    serial { path = "%s" }\n}\n' "$parent/serial" >> "$work/jsondemo/vs.mod"
fi
cp "$here/json.vs" "$work/jsondemo/main.vs"
(cd "$work/jsondemo" && "$vertex" run > out.txt) || { echo FAILED; exit 1; }
echo ok

step regex
module regexdemo "$(dep_entry regex)"
cp "$here/regex.vs" "$work/regexdemo/main.vs"
(cd "$work/regexdemo" && "$vertex" run > out.txt) || { echo FAILED; exit 1; }
echo ok

step window
module windowdemo "$(dep_entry window)"
cp "$here/window.vs" "$work/windowdemo/main.vs"
(cd "$work/windowdemo" && "$vertex" build > out.txt) || { echo FAILED; exit 1; }
echo ok
