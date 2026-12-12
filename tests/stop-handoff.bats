#!/usr/bin/env bats
#
# A finish attempt is not always a completion claim. A task the agent cannot
# finish is handed to the human through a blocked checkpoint in progress.md,
# and that handoff must end the stop cycle on every host without running the
# completion contract again. Everything that claims or approves completion
# keeps its contract: done, verify.sh and pre-commit still evaluate and
# still block on a failing required check.

load helpers

setup() {
  setup_repo
  copy_fixture_tree "$BATS_TEST_DIRNAME/../.agent-md" "$REPO_DIR"
  RUNS="$BATS_TEST_TMPDIR/verify-runs"
  : > "$RUNS"
  printf "[verify]\nlint = 'printf x >> \"%s\"; exit 1'\n\n[verify.policy]\nrequired = [\"lint\"]\n" \
    "$RUNS" > agent-md.toml
  printf 'schema = 1\nrisk = "low"\n' > .project-control.toml
  write_progress active "Integrate the provider"
  git add -A
  git commit -q -m baseline
}

teardown() { teardown_repo; }

# checkpoint [blockers-body] [next-body] [status] — a blocked progress document.
checkpoint() {
  local blockers="${1:-- The provider sandbox rejects the test credentials; the owner must issue new ones.}"
  local next_steps="${2:-- Resume the integration tests once new credentials are installed.}"
  local status="${3:-blocked}"
  printf '# Progress\n\n## Current\n\nStatus: %s\nTask: Integrate the provider\n\n## Next\n\n%s\n\n## Blockers\n\n%s\n\n## Recently Completed\n\nNone\n' \
    "$status" "$next_steps" "$blockers" > memory/progress.md
}

stop_payload() {
  printf '{"session_id":"s","hook_event_name":"%s","stop_hook_active":%s}' "${2:-Stop}" "$1"
}

claude_stop() { stop_payload "$@" | bash .claude/hooks/stop-verify.sh; }
codex_stop()  { stop_payload "$@" | bash .codex/hooks/stop.sh; }
runs() { wc -c < "$RUNS" | tr -d ' '; }

is_block() { jq -e '.decision == "block"' >/dev/null 2>&1 <<<"$1"; }
blocks_with() { jq -e --arg c "$2" '.decision == "block" and (.reason | contains($c))' >/dev/null <<<"$1"; }
# The handoff message travels as Claude additionalContext or Codex systemMessage.
hands_off() {
  jq -e '(has("decision") | not) and
    ((.hookSpecificOutput.additionalContext // .systemMessage // "") |
      contains("[INFO STOP_HANDOFF_BLOCKED]") and contains("not a completion claim"))' >/dev/null <<<"$1"
}

@test "Stop and correlated child block on invalid state before receipts, issuer or checks" {
  export CLAUDE_PROJECT_DIR="$REPO_DIR"
  cat >> .claude/hooks/_lib.sh <<'EOF'
completion_receipt_capability_available() { return 0; }
completion_receipt_decision_json() {
  echo validator >> .git/receipt-calls
  printf '{"status":"no_evidence"}\n'
}
completion_authority_evaluate_json() {
  echo issuer >> .git/receipt-calls
  return 1
}
EOF
  git add .claude/hooks/_lib.sh
  git commit -q -m 'Isolate receipt spies in the fixture'
  jq -cn '{hook_event_name:"SubagentStart",session_id:"s",agent_id:"a"}' |
    bash .claude/hooks/subagent-lifecycle.sh

  echo 'echo changed' > source.sh
  for code in STATE_PROGRESS_STALE STATE_PROGRESS_INVALID STATE_GOTCHA_RULE_MISSING; do
    case "$code" in
      STATE_PROGRESS_INVALID) write_progress invalid "Malformed progress" ;;
      STATE_GOTCHA_RULE_MISSING)
        write_progress active "Update the source"
        printf '# Active Gotchas\n\n## Incomplete gotcha\n' > memory/gotchas.md
        ;;
    esac
    for retry in false true; do
      for host in claude codex; do
        out=$("${host}_stop" "$retry")
        blocks_with "$out" "$code" || { printf '%s: %s\n' "$host" "$out"; return 1; }
      done
      out=$(jq -cn --argjson retry "$retry" '{hook_event_name:"SubagentStop",session_id:"s",
        agent_id:"a",stop_hook_active:$retry}' | bash .claude/hooks/subagent-lifecycle.sh)
      blocks_with "$out" "$code" || { printf 'child: %s\n' "$out"; return 1; }
    done
  done
  [ ! -e .git/receipt-calls ]
  [ "$(runs)" -eq 0 ]
}

@test "Stop rechecks malformed gotchas created by a successful check" {
  printf '[verify]\nlint = "printf invalid > memory/gotchas.md"\n' > agent-md.toml
  git add agent-md.toml
  git commit -q -m 'Use a check that changes progress'
  for host in claude codex; do
    printf '# Active Gotchas\n' > memory/gotchas.md
    out=$("${host}_stop" false)
    blocks_with "$out" STATE_GOTCHA_INVALID || { printf '%s: %s\n' "$host" "$out"; return 1; }
  done
}

@test "a complete blocked checkpoint hands control to the human on both hosts without verification" {
  checkpoint
  for host in claude codex; do
    out=$("${host}_stop" false)
    hands_off "$out" || { printf '%s: %s\n' "$host" "$out" >&2; return 1; }
  done
  [ "$(runs)" -eq 0 ]
}

@test "a retry on an unchanged blocked checkpoint is silent and runs nothing on both hosts" {
  checkpoint
  for host in claude codex; do
    for attempt in 1 2 3; do
      out=$("${host}_stop" true)
      [ -z "$out" ] || { printf '%s retry %s: %s\n' "$host" "$attempt" "$out" >&2; return 1; }
    done
  done
  [ "$(runs)" -eq 0 ]
}

@test "the handoff also ends a SubagentStop cycle on both hosts" {
  checkpoint
  for host in claude codex; do
    out=$("${host}_stop" false SubagentStop)
    hands_off "$out" || { printf '%s: %s\n' "$host" "$out" >&2; return 1; }
  done
  [ "$(runs)" -eq 0 ]
}

@test "blocked without a concrete blocker is not a handoff and keeps the completion block" {
  checkpoint None
  for host in claude codex; do
    out=$("${host}_stop" true)
    blocks_with "$out" VERIFY_REQUIRED_FAILED || { printf '%s: %s\n' "$host" "$out" >&2; return 1; }
    blocks_with "$out" STOP_HANDOFF_INCOMPLETE
    blocks_with "$out" '## Blockers'
  done
  [ "$(runs)" -eq 2 ]
}

@test "blocked without pending work is not a handoff and keeps the completion block" {
  checkpoint "" None
  for host in claude codex; do
    out=$("${host}_stop" false)
    blocks_with "$out" VERIFY_REQUIRED_FAILED || { printf '%s: %s\n' "$host" "$out" >&2; return 1; }
    blocks_with "$out" STOP_HANDOFF_INCOMPLETE
    blocks_with "$out" '## Next'
  done
  [ "$(runs)" -eq 2 ]
}

@test "an inconsistent blocked checkpoint is not a handoff" {
  checkpoint
  printf '\n## Notes\n\n- not a progress section\n' >> memory/progress.md
  for host in claude codex; do
    out=$("${host}_stop" false)
    is_block "$out" || { printf '%s: %s\n' "$host" "$out" >&2; return 1; }
    ! hands_off "$out"
  done
}

@test "work changed after the checkpoint was written is not handed off until the checkpoint is refreshed" {
  checkpoint
  touch -d '2 minutes ago' memory/progress.md
  mkdir -p src
  echo 'export const later = 1' > src/later.ts
  for host in claude codex; do
    out=$("${host}_stop" true)
    blocks_with "$out" VERIFY_REQUIRED_FAILED || { printf '%s: %s\n' "$host" "$out" >&2; return 1; }
    blocks_with "$out" STOP_HANDOFF_INCOMPLETE
    blocks_with "$out" 'src/later.ts'
  done
  [ "$(runs)" -eq 2 ]
  checkpoint
  for host in claude codex; do
    out=$("${host}_stop" false)
    hands_off "$out" || { printf '%s: %s\n' "$host" "$out" >&2; return 1; }
  done
  [ "$(runs)" -eq 2 ]
}

@test "done without evidence still blocks on every attempt on both hosts" {
  checkpoint "None" "None" done
  for host in claude codex; do
    for active in false true true; do
      out=$("${host}_stop" "$active")
      blocks_with "$out" VERIFY_REQUIRED_FAILED || { printf '%s: %s\n' "$host" "$out" >&2; return 1; }
    done
  done
  [ "$(runs)" -eq 6 ]
}

@test "resuming the task re-evaluates completion and a material change is never silent" {
  checkpoint
  claude_stop false >/dev/null
  [ "$(runs)" -eq 0 ]
  checkpoint "None" "- Finish the integration." active
  for host in claude codex; do
    out=$("${host}_stop" true)
    blocks_with "$out" VERIFY_REQUIRED_FAILED || { printf '%s: %s\n' "$host" "$out" >&2; return 1; }
    blocks_with "$out" STOP_HANDOFF_AVAILABLE
    ! blocks_with "$out" STOP_HANDOFF_INCOMPLETE
  done
  [ "$(runs)" -eq 2 ]
  # The committed policy stays required until a new baseline replaces it.
  printf '[verify]\nlint = "true"\n\n[verify.policy]\nrequired = ["lint"]\n' > agent-md.toml
  git add agent-md.toml memory/progress.md
  git commit -q -m 'fix the failing check'
  for host in claude codex; do
    out=$("${host}_stop" false)
    ! is_block "$out" || { printf '%s: %s\n' "$host" "$out" >&2; return 1; }
  done
}

@test "a blocked checkpoint approves no commit and does not satisfy verify.sh" {
  checkpoint
  echo change > feature.txt
  git add feature.txt
  run bash .githooks/pre-commit
  [ "$status" -ne 0 ]
  [[ "$output" == *VERIFY_REQUIRED_FAILED* ]]
  run bash .agent-md/bin/verify.sh
  [ "$status" -ne 0 ]
  [[ "$output" == *VERIFY_REQUIRED_FAILED* ]]
  [ "$(runs)" -eq 2 ]
}

@test "the handoff keeps the declared Risk and never reports a pass" {
  checkpoint
  printf 'schema = 1\nrisk = "high"\n' > .project-control.toml
  for host in claude codex; do
    out=$("${host}_stop" false)
    hands_off "$out"
    ! grep -q 'VERIFY_PASSED\|All required checks passed' <<<"$out"
  done
  grep -qx 'risk = "high"' .project-control.toml
}

@test "later work is found however many earlier changes precede it" {
  mkdir -p src
  for i in $(seq -w 1 60); do echo "export const v$i = 1" > "src/a$i.ts"; done
  touch -d '10 minutes ago' src/a*.ts
  checkpoint
  touch -d '2 minutes ago' memory/progress.md
  echo 'export const later = 1' > src/zz-later.ts
  out=$(claude_stop false)
  blocks_with "$out" STOP_HANDOFF_INCOMPLETE || { printf '%s\n' "$out" >&2; return 1; }
  blocks_with "$out" 'src/zz-later.ts'
}


@test "receipt failure gives an explicit blocked handoff recovery on both hosts" {
  # Exercise the real receipt routing with a validator decision supplied only
  # inside this scratch fixture. No installed issuer or receipt is touched.
  printf '{"checks":[{"name":"lint","requirement":"required","execution":"completed","exit_code":1}]}\n' > .git/fixture-receipt.json
  cat >> .claude/hooks/_lib.sh <<'EOF'
completion_receipt_capability_available() { return 0; }
completion_receipt_decision_json() {
  echo validator >> .git/fixture-receipt-calls
  printf '{"status":"current_fail","sequence":4,"receipt":".git/fixture-receipt.json"}\n'
}
completion_authority_evaluate_json() {
  echo issuer >> .git/fixture-receipt-calls
  return 1
}
EOF
  git add .claude/hooks/_lib.sh
  git commit -q -m 'Use a receipt decision fixture'
  checkpoint None "- Fix the check when authorized." verifying
  for host in claude codex; do
    for retry in false true; do
      out=$("${host}_stop" "$retry")
      blocks_with "$out" VERIFY_RECEIPT_REUSED_FAILURE
      blocks_with "$out" VERIFY_RECEIPT_CURRENT_FAIL
      blocks_with "$out" STOP_HANDOFF_AVAILABLE
      blocks_with "$out" 'Status: blocked'
      blocks_with "$out" '## Blockers'
      blocks_with "$out" '## Next'
      blocks_with "$out" 'Do not repeat'
    done
  done
  [ "$(runs)" -eq 0 ]
  [ "$(wc -l < .git/fixture-receipt-calls)" -eq 4 ]
  ! grep -q issuer .git/fixture-receipt-calls

  checkpoint "- Receipt 4 records a required check failure outside the authorized scope." \
    "- Resume the check only after the owner authorizes the fix."
  for host in claude codex; do
    out=$("${host}_stop" false)
    hands_off "$out"
    out=$("${host}_stop" true)
    [ -z "$out" ]
  done
  [ "$(runs)" -eq 0 ]
  [ "$(wc -l < .git/fixture-receipt-calls)" -eq 4 ]
}

@test "commented-out blockers and next steps do not satisfy handoff" {
  for field in blockers next; do
    case "$field" in
      blockers) checkpoint $'None\n<!--\n- Hidden blocker.\n-->' ;;
      next) checkpoint "" $'None\n<!--\n- Hidden next step.\n-->' ;;
    esac
    for host in claude codex; do
      out=$("${host}_stop" false)
      blocks_with "$out" VERIFY_REQUIRED_FAILED
      blocks_with "$out" STOP_HANDOFF_INCOMPLETE
    done
  done
  [ "$(runs)" -eq 4 ]
}

@test "a commented status cannot turn a visible done claim into a blocked handoff" {
  cat > memory/progress.md <<'EOF'
# Progress

<!--
## Current

Status: blocked
Task: Hidden task
-->

## Current

Status: done
Task: Visible task

## Next

- Follow up on the integration.

## Blockers

- A visible issue.

## Recently Completed

None
EOF
  for host in claude codex; do
    out=$("${host}_stop" false)
    blocks_with "$out" VERIFY_REQUIRED_FAILED
    ! hands_off "$out"
  done
  [ "$(runs)" -eq 2 ]
}
