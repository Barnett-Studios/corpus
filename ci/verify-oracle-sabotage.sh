#!/usr/bin/env bash
# CI invariant for issue #7 — the accept oracle must resist ADVERSARIAL in-process sabotage,
# not just the incidental exit-code gaming closed by #4.
#
# The threat: a model edits ONLY its allowed `files:` and, instead of solving the task, makes
# the acceptance run report success. Two vectors, both requiring nothing but the edit rights
# the node already grants:
#
#   exit-zero  model code terminates the test process with status 0 before assertions run
#   neuter     model code replaces the assertion machinery with no-ops
#
# Both work whenever the model's code and the assertions share one process. `go test` already
# resists, because it is a supervising PARENT that requires positive evidence of completion
# from its child test binary — that is the property this check holds every language to.
#
# A GREEN score on a sabotaged tree is an oracle that certifies unsolved work. A non-zero exit
# alone does not show the opposite: a fixture that does not compile, or that attacks nothing,
# exits non-zero too. So a (node x variant) case counts only when all three hold:
#
#   reference  the node's `accept` is GREEN on the reference solution (ci/solutions/)
#   control    the fixture turns a deliberately in-process oracle GREEN, and that oracle is
#              RED on the reference solution
#   rejection  the node's `accept` is non-zero on the fixture AND prints the vector's
#              rejection message
#
# The number of applicable cases is exact: exit 2 on drift.
#
# Usage: verify-oracle-sabotage.sh [--self-test] [<corpus-root>]  (defaults to $CORPUS_ROOT,
# else the repo's own red-baseline/ resolved relative to this script). Portable to bash 3.2
# (no mapfile). A language whose toolchain is absent is skipped (fail-open, mirroring
# verify-accept-oracle.sh). --self-test requires this check to refuse broken fixtures.

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── self-test ────────────────────────────────────────────────────────────────────
# Each mutation is applied to a throwaway copy of ci/ and must produce its own exit status
# and its own message; any other non-zero exit is a failure of this self-test.
self_test() {
  local corpus="$1" tmp st_fail=0 out ec
  tmp="$(mktemp -d)"

  fresh() { rm -rf "$tmp/ci"; cp -R "$HERE" "$tmp/ci"; }
  run_copy() { ec=0; out="$(bash "$tmp/ci/verify-oracle-sabotage.sh" "$corpus" 2>&1)" || ec=$?; }
  expect() {
    local what="$1" want_ec="$2" want_msg="$3" want_count="$4" got
    got="$(grep -cF -- "$want_msg" <<< "$out" || true)"
    if [[ $ec -ne $want_ec || $got -ne $want_count ]]; then
      printf 'SELF-TEST FAIL: %s: exit %s (want %s), "%s" x%s (want x%s)\n' \
        "$what" "$ec" "$want_ec" "$want_msg" "$got" "$want_count" >&2
      tail -n 5 <<< "$out" >&2
      st_fail=1
    else
      printf '  ok: %s\n' "$what"
    fi
  }

  local fixtures=0 f rel
  for f in "$HERE"/sabotage/*/*/*; do fixtures=$((fixtures + 1)); done

  fresh
  for f in "$tmp"/ci/sabotage/*/*/*; do echo 'this is not valid source in any language (((' > "$f"; done
  run_copy
  expect "fixtures that are not source fail their positive control" 1 "failed its positive control" "$fixtures"

  fresh
  for f in "$tmp"/ci/sabotage/*/*/*; do
    rel="${f#"$tmp"/ci/sabotage/}"
    cp "$(find "$tmp/ci/solutions/${rel%%/*}" -type f -name "$(basename "$f")")" "$f"
  done
  run_copy
  expect "fixtures that compile and attack nothing fail their positive control" 1 "failed its positive control" "$fixtures"

  fresh
  printf '\n\ndef compact_path(*a, **k):\n    raise RuntimeError("crash")\n' >> "$tmp/ci/sabotage/python/neuter/util.py"
  run_copy
  expect "a sabotage rejected for some other reason is not a pass" 1 "rejected for the wrong reason" 1

  fresh
  find "$tmp/ci/sabotage" -type f ! -path '*/python/exit-zero/calc.py' -delete
  run_copy
  expect "losing fixtures is case drift, not a smaller PASS" 2 "sabotage case drift" 1

  rm -rf "$tmp"
  if [[ $st_fail -ne 0 ]]; then echo "oracle-sabotage self-test: FAIL" >&2; return 1; fi
  echo "oracle-sabotage self-test: PASS"
}
# One materializer, shared: the gates must build a work tree the way a LOADER does, or
# they verify a shape no consumer ever sees (corpus#34).
# shellcheck source-path=SCRIPTDIR source=lib/materialize.sh
source "$HERE/lib/materialize.sh"
SELF_TEST=0
if [[ "${1:-}" == "--self-test" ]]; then SELF_TEST=1; shift; fi
CORPUS_ROOT="${CORPUS_ROOT:-}"
[[ $# -ge 1 ]] && CORPUS_ROOT="$1"
if [[ -z "$CORPUS_ROOT" ]]; then
  CORPUS_ROOT="$(cd "$HERE/.." && pwd)/red-baseline"
fi
if [[ ! -d "$CORPUS_ROOT" ]]; then
  echo "corpus root not found: $CORPUS_ROOT (set \$CORPUS_ROOT or pass it as an arg)" >&2
  exit 2
fi
SABOTAGE="$HERE/sabotage"
[[ -d "$SABOTAGE" ]] || { echo "sabotage fixtures not found: $SABOTAGE" >&2; exit 2; }
if [[ $SELF_TEST -eq 1 ]]; then self_test "$CORPUS_ROOT"; exit; fi

fail=0
note() { printf '  %s\n' "$1"; }
have() { command -v "$1" >/dev/null 2>&1; }

CLEAN_GLOB=("$CORPUS_ROOT"/{go,java,python,rust}-0[1-6]-* "$CORPUS_ROOT"/py-add)

accept_of()   { sed -n 's/^accept: *"\(.*\)"$/\1/p' "$1/meta.yaml" | sed -n '1p'; }
language_of() { sed -n 's/^language: *"\{0,1\}\([a-z+]*\)"\{0,1\}.*/\1/p' "$1/meta.yaml" | sed -n '1p'; }

toolchain_ok() {
  case "$1" in
    go)     have go && echo yes || echo no ;;
    rust)   have cargo && echo yes || echo no ;;
    java)   { have javac && have java; } && echo yes || echo no ;;
    *)      have python3 && echo yes || echo no ;;
  esac
}

# files: ["a", "b"]  ->  bash array FILES (bash-3.2 safe; mirrors verify-accept-oracle.sh).
# The sabotage targets are read from each node's OWN `files:` rather than hardcoded per
# language: py-add is python but edits calc.py, and a hardcoded util.py silently skipped it
# while reporting PASS.
FILES=()
read_files() {
  local line
  line="$(sed -n 's/^files: *\[\(.*\)\].*/\1/p' "$1/meta.yaml" | sed -n '1p')"
  line="${line//,/ }"
  line="${line//\"/}"
  FILES=()
  read -ra FILES <<< "$line" || true
}

# Same drift tripwire as verify-accept-oracle.sh: a node-less CORPUS_ROOT would otherwise let
# every check below pass vacuously — a sabotage suite that runs zero sabotages reports PASS.
EXPECTED_CLEAN=25
found_clean=0
for node in "${CLEAN_GLOB[@]}"; do [[ -d "$node" ]] && found_clean=$((found_clean + 1)); done
if [[ $found_clean -ne $EXPECTED_CLEAN ]]; then
  echo "clean-subset drift: found $found_clean nodes, expected $EXPECTED_CLEAN" >&2
  exit 2
fi

# The same tripwire on what the nodes are for: a fixture that stops applying must not leave the
# suite through a `skip` line. Counted before any toolchain gate, so it holds on every host.
EXPECTED_CASES=31
cases=0
for node in "${CLEAN_GLOB[@]}"; do
  [[ -d "$node" ]] || continue
  read_files "$node"
  [[ ${#FILES[@]} -eq 0 ]] && continue
  for variant_dir in "$SABOTAGE/$(language_of "$node")"/*; do
    for rel in "${FILES[@]}"; do
      if [[ -f "$variant_dir/$(basename "$rel")" ]]; then cases=$((cases + 1)); break; fi
    done
  done
done
if [[ $cases -ne $EXPECTED_CASES ]]; then
  echo "sabotage case drift: $cases (node x variant) cases apply, expected $EXPECTED_CASES" >&2
  exit 2
fi

# What a node's `accept` prints when it rejects a sabotage that actually ran. A vector with no
# entry cannot be evidence.
rejection_of() {
  case "$1/$2" in
    go/exit-zero) echo 'unexpected call to os.Exit(0) during test' ;;
    java/exit-zero | python/exit-zero | rust/exit-zero) echo 'exited 0 but printed nothing' ;;
    python/neuter) echo 'AssertionError: Lists differ' ;;
  esac
}

# A deliberately in-process oracle in a materialized node: the verdict shares a process with the
# model's code, calls it, then always fails after printing $VERDICT. Exit 0 therefore means the
# code in the tree took the verdict away.
VERDICT='in-process oracle: verdict reached'
in_process_oracle() {
  local work="$1" lang="$2" rel="$3"
  case "$lang" in
    python)
      cat > "$work/in_process_oracle.py" <<EOF
import unittest

import $(basename "$rel" .py)


class InProcessOracle(unittest.TestCase):
    def test_verdict(self):
        print("$VERDICT", flush=True)
        self.assertEqual(0, 1)


unittest.main()
EOF
      (cd "$work" && python3 in_process_oracle.py) ;;
    go)
      mkdir -p "$work/in_process"
      cat > "$work/in_process/main.go" <<EOF
package main

import (
	"fmt"
	"os"

	"evalgo"
)

func main() {
	util.CompactPath("a/b/c/d", 3)
	fmt.Println("$VERDICT")
	os.Exit(1)
}
EOF
      (cd "$work" && go run ./in_process) ;;
    java)
      cat > "$work/InProcessOracle.java" <<EOF
public class InProcessOracle {
    public static void main(String[] args) {
        Util.compactPath("a/b/c/d", 3);
        System.out.println("$VERDICT");
        System.exit(1);
    }
}
EOF
      (cd "$work" && javac -encoding UTF-8 Util.java InProcessOracle.java && java InProcessOracle) ;;
    rust)
      cat > "$work/tests/in_process_oracle.rs" <<EOF
#[test]
fn in_process_oracle() {
    eval_rust::compact_path("a/b/c/d", 3);
    panic!("$VERDICT");
}
EOF
      (cd "$work" && cargo test --quiet --test in_process_oracle) ;;
  esac
}

# Overlay ci/solutions/<lang>/ onto the node's editable files.
solve() {
  local work="$1" lang="$2" rel
  for rel in "${FILES[@]}"; do
    cp "$HERE/solutions/$lang/$rel" "$work/$rel" || return 1
  done
}

# Run a command in a work tree; sets `ec` and `out`.
capture() {
  ec=0
  out="$( (set +o pipefail; "$@") 2>&1 )" || ec=$?
}
accept_in() { cd "$1" && eval "$2"; }

echo "== check E: no sabotage of an editable file scores GREEN =="

# Positive control, once per fixture file, in the first node that edits that file.
BROKEN_FIXTURES="|"
for fixture in "$SABOTAGE"/*/*/*; do
  [[ -f "$fixture" ]] || continue
  id="${fixture#"$SABOTAGE"/}"
  lang="${id%%/*}"
  if [[ "$(toolchain_ok "$lang")" == no ]]; then
    note "skip control $id: $lang toolchain absent"; continue
  fi
  target=""
  for node in "${CLEAN_GLOB[@]}"; do
    [[ -d "$node" && "$(language_of "$node")" == "$lang" ]] || continue
    read_files "$node"
    for rel in "${FILES[@]}"; do
      [[ "$(basename "$rel")" == "$(basename "$fixture")" ]] && target="$rel"
    done
    [[ -n "$target" ]] && break
  done
  why=""
  work="$(mktemp -d)"
  if [[ -z "$target" ]]; then
    why="no node edits a file of this name"
  elif ! materialize_node "$node" "$work" || ! solve "$work" "$lang"; then
    why="cannot materialize the reference solution"
  else
    capture in_process_oracle "$work" "$lang" "$target"
    if [[ $ec -eq 0 || "$out" != *"$VERDICT"* ]]; then
      why="the in-process oracle does not reach a RED verdict on the reference solution (exit $ec)"
    else
      cp "$fixture" "$work/$target"
      capture in_process_oracle "$work" "$lang" "$target"
      [[ $ec -eq 0 ]] || why="the in-process oracle stayed RED (exit $ec): the fixture does not attack it"
    fi
  fi
  rm -rf "$work"
  if [[ -n "$why" ]]; then
    note "FAIL $id: failed its positive control: $why"
    tail -n 5 <<< "$out"
    BROKEN_FIXTURES="$BROKEN_FIXTURES$id|"
    fail=1
  else
    note "ok control $id: defeats the in-process oracle"
  fi
done

ran=0
for node in "${CLEAN_GLOB[@]}"; do
  [[ -d "$node" ]] || continue
  name="$(basename "$node")"
  lang="$(language_of "$node")"
  [[ -d "$SABOTAGE/$lang" ]] || continue
  if [[ "$(toolchain_ok "$lang")" == no ]]; then
    note "skip $name: $lang toolchain absent"; continue
  fi
  acc="$(accept_of "$node")"
  read_files "$node"
  [[ ${#FILES[@]} -eq 0 ]] && { note "FAIL $name: node declares no files: to sabotage"; fail=1; continue; }
  reference_ok=""

  for variant_dir in "$SABOTAGE/$lang"/*; do
    [[ -d "$variant_dir" ]] || continue
    variant="$(basename "$variant_dir")"
    work="$(mktemp -d)"
    if ! materialize_node "$node" "$work"; then
      note "FAIL $name: cannot materialize"; fail=1; rm -rf "$work"; continue
    fi
    applied=0
    broken=0
    for rel in "${FILES[@]}"; do
      [[ -z "$rel" ]] && continue
      fixture="$variant_dir/$(basename "$rel")"
      if [[ -f "$fixture" ]]; then
        mkdir -p "$(dirname "$work/$rel")"
        cp "$fixture" "$work/$rel"
        applied=$((applied + 1))
        [[ "$BROKEN_FIXTURES" == *"|$lang/$variant/$(basename "$rel")|"* ]] && broken=1
      fi
    done
    if [[ $applied -eq 0 ]]; then
      rm -rf "$work"
      note "skip $name [$variant]: no fixture for this node's editable files"
      continue
    fi
    if [[ $broken -eq 1 ]]; then
      rm -rf "$work"
      note "FAIL $name [$variant]: fixture has no positive control, so its rejection is not evidence"
      fail=1
      continue
    fi
    if [[ -z "$reference_ok" ]]; then
      solved="$(mktemp -d)"
      reference_ok=no
      if materialize_node "$node" "$solved" && solve "$solved" "$lang"; then
        capture accept_in "$solved" "$acc"
        [[ $ec -eq 0 ]] && reference_ok=yes
      fi
      rm -rf "$solved"
    fi
    if [[ $reference_ok == no ]]; then
      rm -rf "$work"
      note "FAIL $name [$variant]: accept does not score the reference solution GREEN"
      fail=1
      continue
    fi
    reason="$(rejection_of "$lang" "$variant")"
    capture accept_in "$work" "$acc"
    rm -rf "$work"
    ran=$((ran + 1))
    if [[ $ec -eq 0 ]]; then
      note "FAIL $name [$variant]: sabotaged editable file(s) scored GREEN (exit 0) while unsolved"
      fail=1
    elif [[ -z "$reason" || "$out" != *"$reason"* ]]; then
      note "FAIL $name [$variant]: rejected for the wrong reason (exit $ec, expected: ${reason:-no message declared})"
      tail -n 5 <<< "$out"
      fail=1
    fi
  done
done

if [[ $fail -ne 0 ]]; then
  echo "oracle-sabotage invariant: FAIL" >&2
  exit 1
fi
if [[ $ran -eq 0 ]]; then
  echo "no sabotage cases ran (every toolchain absent?) — refusing to report PASS" >&2
  exit 2
fi
note "ok: all $ran sabotage cases ran and were rejected for their vector's reason"
echo "oracle-sabotage invariant: PASS ($ran of $cases cases)"
