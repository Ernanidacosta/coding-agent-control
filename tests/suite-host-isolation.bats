#!/usr/bin/env bats
#
# The Codex Stop wrapper exports CODING_AGENT_CONTROL_HOST so the shared Stop
# handler selects the Codex envelope. Verification inherits that environment,
# and so does the suite it runs. Each test must instead start from its own host
# context: a Claude fixture installed without Codex wiring otherwise fails host
# preflight before it reaches the behavior it asserts.

load helpers

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  FIXTURE="$BATS_TEST_TMPDIR/suite"
  mkdir -p "$FIXTURE/tests"
  cp "$REPO/tests/"{run.sh,helpers.bash} "$FIXTURE/tests/"
  # Written with printf: bats preprocesses any source line that starts with
  # the test keyword, including one inside a heredoc of this file.
  printf '%s\n' "@test \"host identity is not inherited\" {" \
    '  [ -z "${CODING_AGENT_CONTROL_HOST+set}" ]' '}' > "$FIXTURE/tests/probe.bats"
}

@test "the suite runner does not pass the invoking hook's host identity to tests" {
  for host in codex claude; do
    run env CODING_AGENT_CONTROL_HOST="$host" BATS_JOBS=1 bash "$FIXTURE/tests/run.sh"
    [ "$status" -eq 0 ] || { printf 'host=%s\n%s\n' "$host" "$output" >&2; return 1; }
    [[ "$output" == *'ok 1 host identity is not inherited'* ]]
  done
}

linked_invoker() {
  setup_repo
  printf 'caller index\n' > source.txt
  git add source.txt
  git commit -qm invoking
  INVOKER="$BATS_TEST_TMPDIR/linked invoker"
  git worktree add -qb invoking "$INVOKER" HEAD
  printf 'caller worktree\n' > "$INVOKER/source.txt"
  printf 'local work\n' > "$INVOKER/local.txt"
  INVOKER_DIR=$(git -C "$INVOKER" rev-parse --absolute-git-dir)
  INVOKER_INDEX=$(git -C "$INVOKER" rev-parse --path-format=absolute --git-path index)
  SHARED_CONFIG="$(git -C "$INVOKER" rev-parse --path-format=absolute --git-common-dir)/config"
  invoker_snapshot > "$BATS_TEST_TMPDIR/invoker-before"
}

teardown() {
  if [ -n "${REPO_DIR:-}" ]; then teardown_repo; fi
}

invoker_snapshot() {
  git -C "$INVOKER" rev-parse HEAD
  git -C "$INVOKER" for-each-ref --format='%(refname) %(objectname)'
  sha256sum "$INVOKER_INDEX" "$SHARED_CONFIG" "$INVOKER/source.txt" "$INVOKER/local.txt"
  git --no-optional-locks -C "$INVOKER" status --porcelain=v1 --untracked-files=all
}

run_as_linked_precommit() {
  # Native pre-commit in a linked worktree exports these absolute paths.
  run env GIT_DIR="$INVOKER_DIR" GIT_INDEX_FILE="$INVOKER_INDEX" \
    GIT_AUTHOR_NAME="Invoking Author" GIT_AUTHOR_EMAIL="author@example.invalid" \
    GIT_COMMITTER_NAME="Invoking Committer" GIT_COMMITTER_EMAIL="committer@example.invalid" \
    BATS_JOBS=1 bash "$@"
}

invoker_preserved() {
  invoker_snapshot > "$BATS_TEST_TMPDIR/invoker-after"
  diff -u "$BATS_TEST_TMPDIR/invoker-before" "$BATS_TEST_TMPDIR/invoker-after"
}

@test "suite runner isolates nested Git operations from a linked pre-commit" {
  linked_invoker
  export NESTED_REPO="$BATS_TEST_TMPDIR/nested"
  git init -q "$NESTED_REPO"
  printf '%s\n' '@test "test owns its repository and its commit identity" {' \
    '  git -C "$NESTED_REPO" config user.name "Fixture Author"' \
    '  git -C "$NESTED_REPO" config user.email fixture@example.invalid' \
    '  printf "fixture content\n" > "$NESTED_REPO/source.txt"' \
    '  git -C "$NESTED_REPO" add source.txt' \
    '  git -C "$NESTED_REPO" commit -qm fixture' \
    '  [ "$(git -C "$NESTED_REPO" log -1 --format="%an/%cn")" = "Fixture Author/Fixture Author" ]' \
    '}' > "$FIXTURE/tests/probe.bats"
  run_as_linked_precommit "$FIXTURE/tests/run.sh"
  invoker_preserved
  [ "$status" -eq 0 ] || { printf '%s\n' "$output" >&2; return 1; }
  [ "$(git -C "$NESTED_REPO" show HEAD:source.txt)" = "fixture content" ]
}

@test "smoke runner keeps its disposable Git setup out of the linked invoker" {
  linked_invoker
  run_as_linked_precommit "$REPO/tests/smoke.sh"
  invoker_preserved
  [ "$status" -eq 0 ] || { printf '%s\n' "$output" >&2; return 1; }
  [[ "$output" == *"coding-agent-control smoke: pass"* ]]
}
