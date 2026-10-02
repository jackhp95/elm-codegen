#!/bin/bash
set -u

root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
export TMPDIR="$tmp"
watcher=""

cleanup() {
  if [ -n "$watcher" ]; then
    kill "$watcher" 2>/dev/null
    wait "$watcher" 2>/dev/null
  fi
  rm -rf -- "$tmp"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $1"
  exit 1
}

wait_for() {
  for _ in $(seq 1 120); do
    "$@" && return 0
    sleep 0.5
  done
  return 1
}

command -v elm >/dev/null || fail "elm is not on PATH, run this through npm"
[ -f "$root/dist/bin.js" ] || fail "dist is missing, run npm run build first"

mkdir -p "$tmp/project/codegen"
cd "$tmp/project" || exit 1

cat >codegen/elm.json <<'JSON'
{
    "type": "application",
    "source-directories": ["."],
    "elm-version": "0.19.1",
    "dependencies": {
        "direct": { "elm/core": "1.0.5", "elm/json": "1.1.3" },
        "indirect": {}
    },
    "test-dependencies": {
        "direct": {},
        "indirect": {}
    }
}
JSON

cat >good.elm <<'ELM'
port module Generate exposing (main)


port onSuccessSend : List { path : String, contents : String, warnings : List { declaration : String, warning : String } } -> Cmd msg


main : Program () () ()
main =
    Platform.worker
        { init = \_ -> ( (), onSuccessSend [ { path = "Hello.elm", contents = "module Hello exposing (..)\n", warnings = [] } ] )
        , update = \_ model -> ( model, Cmd.none )
        , subscriptions = \_ -> Sub.none
        }
ELM

cat >broken.elm <<'ELM'
module Generate exposing (main)


main : Program () () ()
main =
    thisDoesNotExist
ELM

cp good.elm codegen/Generate.elm
node "$root/bin/elm-codegen" run >good.log 2>&1 || { cat good.log; fail "the working generator should exit 0"; }
[ -f generated/Hello.elm ] || fail "the working generator should write generated/Hello.elm"
rm -rf generated

cp broken.elm codegen/Generate.elm
node "$root/bin/elm-codegen" run >run.log 2>&1
status=$?
[ "$status" -eq 1 ] || fail "run exited $status on a generator that does not compile, expected 1"
grep -q "thisDoesNotExist" run.log || fail "run failed for a reason other than the broken generator"

node -e '
require(process.argv[1]).run("Generate.elm", { debug: false, output: "generated", flags: null, cwd: "codegen" })
' "$root/dist/index.js" >api.log 2>&1
status=$?
[ "$status" -eq 1 ] || fail "run API exited $status on a generator that does not compile, expected 1"

node "$root/bin/elm-codegen" run --watch >watch.log 2>&1 &
watcher=$!

wait_for grep -q "Compilation failed" watch.log || fail "watch never reported the compile error"
kill -0 "$watcher" 2>/dev/null || fail "watch exited on a compile error, expected it to keep watching"

failures_logged() {
  [ "$(grep -c "Compilation failed" watch.log)" -ge 2 ]
}

for _ in $(seq 1 20); do
  printf '\n' >>codegen/Generate.elm
  sleep 1.5
  failures_logged && break
done
failures_logged || fail "watch did not regenerate after the edit"
kill -0 "$watcher" 2>/dev/null || fail "watch exited when regenerating after an edit"

for _ in $(seq 1 20); do
  cp good.elm codegen/Generate.elm
  sleep 1.5
  [ -f generated/Hello.elm ] && break
done
[ -f generated/Hello.elm ] || fail "watch did not regenerate once the generator was fixed"

echo "PASS: compile failure exits 1; --watch survives it and regenerates"
