#!/bin/sh
# Builds and runs every README snippet with this checkout's `vertex`, so the
# pictures only ever show code that compiles. Run it before render.js:
#
#   docs/snippets/check.sh
#
# `http.vs` and `crypto.vs` use the official packages from sibling checkouts
# (HTTP and CRYPTO, default ../http and ../crypto). The server in `http.vs` is
# built, not run.
set -eu

here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
vertex=${VERTEX:-$root/target/debug/vertex}
http=${HTTP:-$root/../http}
crypto=${CRYPTO:-$root/../crypto}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# package NAME [DEPENDENCY PATH]: a package folder with a vs.mod.
package() {
    mkdir -p "$work/$1/src"
    printf '[package]\nname = "%s"\nversion = "0.1.0"\n' "$1" > "$work/$1/vs.mod"
    if [ $# -eq 3 ]; then
        printf '\n[dependencies]\n%s = { path = "%s" }\n' "$2" "$3" >> "$work/$1/vs.mod"
    fi
}

step() { printf '%-18s' "$1"; }

for f in "$here"/*.vs; do
    name=$(basename "$f" .vs)
    case $name in
        package-*|tests|http|crypto) continue ;;
    esac
    step "$name"
    mkdir -p "$work/run/$name"
    cp "$f" "$work/run/$name/main.vs"
    (cd "$work/run/$name" && "$vertex" run main.vs > out.txt) || { echo FAILED; exit 1; }
    echo ok
done

step package-*
package geo
cp "$here/package-main.vs" "$work/geo/src/main.vs"
mkdir -p "$work/geo/src/geometry"
cp "$here/package-geometry.vs" "$work/geo/src/geometry/geometry.vs"
(cd "$work/geo" && "$vertex" run > out.txt) || { echo FAILED; exit 1; }
echo ok

step tests
package math
cp "$here/tests.vs" "$work/math/src/math.vs"
(cd "$work/math" && "$vertex" test > out.txt) || { echo FAILED; exit 1; }
echo ok

step crypto
package cryptodemo crypto "$crypto"
cp "$here/crypto.vs" "$work/cryptodemo/src/main.vs"
(cd "$work/cryptodemo" && "$vertex" run > out.txt) || { echo FAILED; exit 1; }
echo ok

step http
package hellohttp http "$http"
cp "$here/http.vs" "$work/hellohttp/src/main.vs"
(cd "$work/hellohttp" && "$vertex" build > out.txt) || { echo FAILED; exit 1; }
echo ok
