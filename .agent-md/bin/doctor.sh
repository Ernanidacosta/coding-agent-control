#!/bin/bash
# doctor.sh — check an agent-md installation for common wiring problems
# Usage: ./.agent-md/bin/doctor.sh

set -u

FAIL=0

ok() { printf 'ok  %s\n' "$*"; }
warn() { printf 'warn %s\n' "$*"; }
bad() { printf 'bad %s\n' "$*"; FAIL=1; }

have() {
  command -v "$1" >/dev/null 2>&1
}

have git || bad "git is not installed"
have jq || bad "jq is not installed; hooks need it for JSON parsing"
have bash || bad "bash is not installed"

SHARED_LIB=.claude/hooks/_lib.sh
if [ -f "$SHARED_LIB" ]; then
  # shellcheck source=.claude/hooks/_lib.sh
  . "$SHARED_LIB"
else
  bad "shared policy library missing: $SHARED_LIB"
fi

if [ -f AGENT.md ]; then
  ok "AGENT.md exists"
else
  bad "AGENT.md missing"
fi

if [ -f AGENT.md ] && [ -f CLAUDE.md ]; then
  if cmp -s AGENT.md CLAUDE.md; then
    ok "CLAUDE.md matches AGENT.md"
  else
    bad "CLAUDE.md drifted from AGENT.md"
  fi
fi

if [ -f AGENTS.md ]; then
  ok "AGENTS.md exists"
elif [ -d .codex ] || [ -d .cursor ] || [ -d .windsurf ]; then
  warn "AGENTS.md missing for an installed Codex/Cursor/Windsurf integration"
fi
if [ -f .claude/settings.json ]; then
  ok "Claude settings installed (files present)"
elif [ -f CLAUDE.md ]; then
  warn "Claude settings missing for the installed Claude integration"
fi
if [ -f .codex/hooks.json ]; then
  ok "Codex hooks installed (files present)"
elif [ -d .codex ]; then
  warn "Codex hooks missing for the installed Codex integration"
fi
if [ -f .codex/hooks.json ]; then
  for SHARED_HOOK in _lib.sh block-destructive.sh truncation-check.sh \
    stop-verify.sh state-enforcement.sh sensory-reminder.sh; do
    if [ ! -f ".claude/hooks/$SHARED_HOOK" ]; then
      bad "Codex shared hook dependency missing: .claude/hooks/$SHARED_HOOK"
    fi
  done
fi
# --- Host hook activation --------------------------------------------------
# Installed hooks are not operational hooks. Each host is asked only what it
# answers read-only. Readiness here means the host's own prerequisites hold;
# the doctor never reports execution, which only a real session observes.
info() { printf 'info %s\n' "$*"; }

# codex_hooks_listing <root> — the host's hooks/list answer for <root>, read
# through the experimental app-server protocol, bounded and with no state
# change. Prints nothing and fails when the listing cannot be read.
codex_hooks_listing() {
  local root="$1" dir pid writer result="" deadline
  dir=$(mktemp -d "${TMPDIR:-/tmp}/agent-md-doctor.XXXXXX") || return 1
  mkfifo "$dir/in" || { rmdir "$dir"; return 1; }
  timeout 20 codex app-server < "$dir/in" > "$dir/out" 2>/dev/null &
  pid=$!
  # The request stream stays open until the answer arrives: the app-server
  # stops at end of input before answering.
  exec {writer}>"$dir/in"
  printf '%s\n' \
    '{"id":1,"method":"initialize","params":{"clientInfo":{"name":"coding-agent-control-doctor","version":"1"}}}' \
    '{"method":"initialized"}' \
    "$(jq -cn --arg c "$root" '{id:2,method:"hooks/list",params:{cwds:[$c]}}')" >&"$writer"
  deadline=$((SECONDS + 20))
  while :; do
    result=$(jq -c 'select(.id == 2)' "$dir/out" 2>/dev/null | head -n 1)
    [ -z "$result" ] || break
    # A server that answered and exited between the two reads still answered.
    if ! kill -0 "$pid" 2>/dev/null; then
      result=$(jq -c 'select(.id == 2)' "$dir/out" 2>/dev/null | head -n 1)
      break
    fi
    [ "$SECONDS" -lt "$deadline" ] || break
    sleep 0.05
  done
  exec {writer}>&-
  kill "$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  rm -f "$dir/in" "$dir/out"
  rmdir "$dir" 2>/dev/null
  [ -n "$result" ] || return 1
  printf '%s\n' "$result"
}

# Codex may load project hooks from the Git main checkout of a linked worktree.
# Resolve that one alternate origin through Git, never through path ancestry.
codex_main_hooks_source() {
  local git_dir common main
  git_dir=$(git rev-parse --absolute-git-dir 2>/dev/null) || return
  common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return
  [ "$git_dir" != "$common" ] || return 0
  IFS= read -r -d '' main < <(git worktree list --porcelain -z 2>/dev/null) || return
  [[ "$main" == 'worktree '* ]] || return
  main=$(cd "${main#worktree }" 2>/dev/null && pwd -P) || return
  [ "$(git -C "$main" rev-parse --show-toplevel 2>/dev/null)" = "$main" ] || return
  [ "$(git -C "$main" rev-parse --absolute-git-dir 2>/dev/null)" = "$common" ] || return
  [ ! -L "$main/.codex" ] && [ ! -L "$main/.codex/hooks.json" ] \
    && [ -f "$main/.codex/hooks.json" ] || return
  printf '%s\n' "$main/.codex/hooks.json"
}

if [ -f .claude/settings.json ] || [ -f .codex/hooks.json ]; then
  printf 'Host hook activation:\n'
  HOST_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
  HOST_ROOT=$(cd "$HOST_ROOT" && pwd -P)
fi

if [ -f .claude/settings.json ]; then
  if [ "$(uname -s 2>/dev/null)" = Darwin ]; then
    CLAUDE_MANAGED=${AGENT_MD_CLAUDE_MANAGED_SETTINGS:-/Library/Application Support/ClaudeCode/managed-settings.json}
  else
    CLAUDE_MANAGED=${AGENT_MD_CLAUDE_MANAGED_SETTINGS:-/etc/claude-code/managed-settings.json}
  fi
  CLAUDE_OFF=""
  for CLAUDE_SETTINGS in .claude/settings.json .claude/settings.local.json \
    "$HOME/.claude/settings.json" "$CLAUDE_MANAGED"; do
    [ -f "$CLAUDE_SETTINGS" ] || continue
    if jq -e '.disableAllHooks == true' "$CLAUDE_SETTINGS" >/dev/null 2>&1; then
      CLAUDE_OFF="${CLAUDE_OFF}${CLAUDE_OFF:+; }disableAllHooks in ${CLAUDE_SETTINGS}"
    fi
  done
  if [ -f "$CLAUDE_MANAGED" ] && jq -e '.allowManagedHooksOnly == true' "$CLAUDE_MANAGED" >/dev/null 2>&1; then
    CLAUDE_OFF="${CLAUDE_OFF}${CLAUDE_OFF:+; }allowManagedHooksOnly in ${CLAUDE_MANAGED}"
  fi
  if [ -n "$CLAUDE_OFF" ]; then
    warn "[WARNING HOST_HOOKS_DISABLED] Claude Code will not run the coding-agent-control hooks: ${CLAUDE_OFF}. Recovery: remove that setting, or ask the administrator who manages it."
  else
    info "[INFO HOST_HOOKS_UNVERIFIED] Claude Code: settings register the hooks and no settings file turns them off, but Claude Code offers no non-interactive hook listing, so their state and execution are not verified. Recovery: review them with /hooks and confirm in a session."
  fi
fi

if [ -f .codex/hooks.json ]; then
  # The handlers install.sh owns, by event, matcher and command: what the host
  # must list for these hooks to run, whatever the installed file now says.
  CODEX_CAC_HANDLERS=$(jq -cn '
    def cac($script): "bash \"$(git rev-parse --show-toplevel)/.codex/hooks/" + $script + "\"";
    [{event: "preToolUse", matcher: "Bash", command: cac("pre-tool-use.sh")},
     {event: "postToolUse", matcher: "Bash", command: cac("post-tool-use.sh")},
     {event: "subagentStop", matcher: null, command: cac("stop.sh")},
     {event: "stop", matcher: null, command: cac("stop.sh")}]')
  CODEX_STATE=""
  if ! have codex; then
    info "[INFO HOST_HOOKS_UNVERIFIED] Codex: the CLI is not on PATH, so whether Codex discovered, approved and enabled these hooks is unknown. Recovery: in Codex, open /hooks for this project and review them."
  elif ! CODEX_ANSWER=$(codex_hooks_listing "$HOST_ROOT") \
    || ! CODEX_STATE=$(printf '%s' "$CODEX_ANSWER" | jq -ce \
      --arg root "$HOST_ROOT" --arg main "$(codex_main_hooks_source)" --argjson cac "$CODEX_CAC_HANDLERS" '
      def matches($h):
        .eventName == $h.event and .command == $h.command
        and ((.matcher // "") | if . == "" then null else . end) == $h.matcher;
      (.result.data | if type == "array" then . else error("no listing") end) |
      [.[] | select(.cwd == $root)] |
      (if length == 1 and (.[0].hooks | type == "array") then .[0] else error("no unique listing for cwd") end) as $data |
      [$data.hooks[] | select(.source == "project" or .source == null) | . as $hook |
        select(any($cac[]; . as $h | $hook | matches($h)))] as $mine |
      if ([$mine[].sourcePath] | unique | length) > 1 or any($mine[];
        .source != "project" or
        (.sourcePath != ($root + "/.codex/hooks.json") and ($main == "" or .sourcePath != $main)))
      then error("unconfirmed project hook origin") else
      {missing: [$cac[] as $h | select(any($mine[]; matches($h)) | not) | $h.event],
       pending: [$mine[] | select(.trustStatus == "untrusted" or .trustStatus == "modified") | "\(.eventName) (\(.trustStatus))"],
       disabled: [$mine[] | select(.enabled != true) | .eventName],
       unknown: [$mine[] | select((.trustStatus | IN("trusted", "managed", "untrusted", "modified")) | not) | .eventName],
       notes: [($data.warnings[]?, $data.errors[]?) | tostring]}
      end' 2>/dev/null); then
    warn "[WARNING HOST_HOOKS_INDETERMINATE] Codex: the host listing could not be read or its project hook origin could not be established. Recovery: review the project handlers in /hooks."
  else
    CODEX_LIST() { printf '%s' "$CODEX_STATE" | jq -r --arg k "$1" '.[$k] | join(", ")'; }
    CODEX_READY=1
    if [ -n "$(CODEX_LIST missing)" ]; then
      CODEX_READY=0
      warn "[WARNING HOST_HOOKS_NOT_DISCOVERED] Codex does not list these expected coding-agent-control project hooks: $(CODEX_LIST missing). Codex loads project hooks only from a trusted project, and only the handlers .codex/hooks.json defines. Recovery: if .codex/hooks.json lost or changed these handlers, rerun install.sh; otherwise open codex in this project, trust it, then review the hooks with /hooks."
    fi
    if [ -n "$(CODEX_LIST pending)" ]; then
      CODEX_READY=0
      warn "[WARNING HOST_HOOKS_PENDING_APPROVAL] Codex has not approved these hooks, so it skips them (silently under codex exec): $(CODEX_LIST pending). Recovery: review and trust them with /hooks; any later change to a hook needs review again."
    fi
    if [ -n "$(CODEX_LIST disabled)" ]; then
      CODEX_READY=0
      warn "[WARNING HOST_HOOKS_DISABLED] Codex has these coding-agent-control hooks disabled: $(CODEX_LIST disabled). Recovery: enable them in /hooks."
    fi
    if [ -n "$(CODEX_LIST unknown)" ]; then
      CODEX_READY=0
      warn "[WARNING HOST_HOOKS_INDETERMINATE] Codex reports an unrecognized trust status for: $(CODEX_LIST unknown). Recovery: review them with /hooks."
    fi
    [ -z "$(CODEX_LIST notes)" ] || info "Codex hook listing notes: $(CODEX_LIST notes)"
    if [ "$CODEX_READY" -eq 1 ]; then
      ok "[INFO HOST_HOOKS_READY] Codex lists every coding-agent-control handler for this project, by event, matcher and command, as trusted and enabled (experimental app-server hooks/list). Activation prerequisites are confirmed; doctor does not observe execution."
    fi
  fi
fi

if [ -d .agent-md/bin ]; then ok "agent-md helpers present"; else warn ".agent-md/bin missing"; fi
if [ -d memory ]; then ok "memory directory present"; else warn "memory directory missing"; fi

if [ -f "$SHARED_LIB" ]; then
  CONTRACT=$(effective_verification_contract_json worktree)
  printf 'Verification:\n'
  if [ "$(printf '%s' "$CONTRACT" | jq -r '.valid')" != true ]; then
    bad "$(policy_human_message "$(printf '%s' "$CONTRACT" | jq -c '.error')")"
  else
    printf '  %-12s %-10s %-15s %s\n' check policy origin availability
    while IFS= read -r SPEC; do
      [ -n "$SPEC" ] || continue
      CHECK_NAME=$(printf '%s' "$SPEC" | jq -r '.name')
      REQUIREMENT=$(printf '%s' "$SPEC" | jq -r '.requirement')
      ORIGIN=$(printf '%s' "$SPEC" | jq -r '.origin')
      COMMAND=$(printf '%s' "$SPEC" | jq -r '.command')
      AVAILABILITY="not configured"
      if [ "$ORIGIN" != "not configured" ]; then
        if verification_command_preflight "$COMMAND"; then
          AVAILABILITY="available"
        else
          PREFLIGHT_STATUS=$?
          case "$PREFLIGHT_STATUS" in
            1) AVAILABILITY="unavailable" ;;
            2) AVAILABILITY="not preflighted" ;;
            *) AVAILABILITY="invalid" ;;
          esac
        fi
      fi
      printf '  %-12s %-10s %-15s %s\n' \
        "$CHECK_NAME" "$REQUIREMENT" "$ORIGIN" "$AVAILABILITY"
      if [ "$REQUIREMENT" = required ] && [ "$ORIGIN" = "not configured" ]; then
        bad "[ERROR VERIFY_UNAVAILABLE] Required check '$CHECK_NAME' has no command. Recovery: configure verify.$CHECK_NAME."
      elif [ "$AVAILABILITY" = unavailable ] || [ "$AVAILABILITY" = invalid ]; then
        if [ "$REQUIREMENT" = required ]; then
          bad "[ERROR VERIFY_UNAVAILABLE] Required check '$CHECK_NAME' is $AVAILABILITY. Recovery: fix or install its command."
        else
          warn "[WARNING VERIFY_UNAVAILABLE] Optional check '$CHECK_NAME' is $AVAILABILITY."
        fi
      fi
    done < <(printf '%s' "$CONTRACT" | jq -c \
      '.checks[] | select(.name != "independent" and .name != "approval")')
    TIMEOUT=$(printf '%s' "$CONTRACT" | jq -r '.timeout_seconds // empty')
    if [ -n "$TIMEOUT" ]; then
      if have timeout || have gtimeout; then
        ok "verification timeout is ${TIMEOUT}s"
      else
        bad "[ERROR VERIFY_UNAVAILABLE] timeout is configured but timeout/gtimeout is unavailable"
      fi
    elif [ "$(printf '%s' "$CONTRACT" | jq -r '.total_timeout_seconds // empty')" != "" ]; then
      ok "per-check timeout is not configured; the total completion deadline bounds each execution"
    elif [ "$(printf '%s' "$CONTRACT" | jq \
      '[.checks[] | select(.name != "independent" and .name != "approval" and .origin != "not configured")] | length')" -eq 0 ]; then
      ok "verification timeout is not applicable until a check is configured or inferred"
    else
      warn "per-check timeout is not configured; the legacy completion budget is reported below"
    fi
  fi
fi

if [ -f "$SHARED_LIB" ]; then
  CONTROL=$(effective_control_requirements_json worktree "$CONTRACT")
  CONTROL_SOURCE=$(printf '%s' "$CONTROL" | jq -r '.source')
  CONTROL_BASELINE_RISK=$(printf '%s' "$CONTROL" | jq -r '.baseline.risk // "not established"')
  CONTROL_PROPOSED_RISK=$(printf '%s' "$CONTROL" | jq -r '.proposal.risk // "not declared"')
  CONTROL_EFFECTIVE_RISK=$(printf '%s' "$CONTROL" | jq -r '.effective.risk // "not established"')
  CONTROL_DOWNGRADE=$(printf '%s' "$CONTROL" | jq -r '.risk_downgrade')
  CONTROL_POLICY_STATUS=$(printf '%s' "$CONTROL" | jq -r '.policy.status')
  printf 'Control:\n'
  printf '  source: %s\n' "$CONTROL_SOURCE"
  printf '  baseline risk: %s\n' "$CONTROL_BASELINE_RISK"
  printf '  proposed risk: %s\n' "$CONTROL_PROPOSED_RISK"
  printf '  effective risk: %s\n' "$CONTROL_EFFECTIVE_RISK"
  printf '  downgrade status: %s\n' "$CONTROL_DOWNGRADE"
  printf '  policy baseline/proposal: %s\n' "$CONTROL_POLICY_STATUS"
  if [ "$CONTROL_SOURCE" = legacy-progress ]; then
    printf '  legacy state: detected; migration recommended\n'
    printf '  Recovery: explicitly create and review .project-control.toml; no automatic migration is performed.\n'
  elif [ "$CONTROL_SOURCE" = none ]; then
    printf '  Recovery: create .project-control.toml before claiming completion; ordinary work may continue.\n'
  elif [ "$CONTROL_DOWNGRADE" = pending ]; then
    printf '  Recovery: establish the downgrade through out-of-band human review or authority-separated approval.\n'
  else
    printf '  Recovery: none.\n'
  fi

  COMPLETION_BUDGET=$(completion_budget_json "$CONTRACT" "$CONTROL" host)
  printf 'Completion timing:\n'
  printf '  per-check timeout: %s\n' "$(printf '%s' "$CONTRACT" | jq -r '.timeout_seconds // "not configured"')"
  printf '  total budget: %s\n' "$(printf '%s' "$COMPLETION_BUDGET" | jq -r '.seconds // "unbounded"')"
  printf '  total budget source: %s\n' "$(printf '%s' "$COMPLETION_BUDGET" | jq -r '.source')"
  if [ -z "${TIMEOUT:-}" ] \
    && [ "$(printf '%s' "$COMPLETION_BUDGET" | jq -r '.bounded')" = true ] \
    && ! completion_timeout_utility_available; then
    bad "[ERROR VERIFY_UNAVAILABLE] The total completion deadline requires timeout/gtimeout. Recovery: install a compatible timeout utility."
  fi
  for COMPLETION_HOST in claude codex; do
    COMPLETION_HOST_TIMEOUT=$(completion_host_timeout_seconds "$COMPLETION_HOST" 2>/dev/null || true)
    if [ -z "$COMPLETION_HOST_TIMEOUT" ]; then
      case "$COMPLETION_HOST" in
        claude) [ -f .claude/settings.json ] || continue ;;
        codex) [ -f .codex/hooks.json ] || continue ;;
      esac
    fi
    COMPLETION_PREFLIGHT=$(completion_host_preflight_json \
      "$COMPLETION_BUDGET" "$COMPLETION_HOST" "$COMPLETION_HOST_TIMEOUT")
    if [ "$(printf '%s' "$COMPLETION_PREFLIGHT" | jq -r '.valid')" = true ]; then
      printf '  %s envelope: %ss, compatible\n' "$COMPLETION_HOST" "$COMPLETION_HOST_TIMEOUT"
    else
      bad "$(policy_human_message "$(printf '%s' "$COMPLETION_PREFLIGHT" | jq -c '.result')")"
    fi
  done

  printf 'Working state:\n'
  if [ -f memory/progress.md ]; then
    if git ls-files --error-unmatch memory/progress.md >/dev/null 2>&1; then
      printf '  progress: present, tracked, legacy-compatible\n'
    else
      printf '  progress: present, local/untracked\n'
    fi
    DOCTOR_PROGRESS_STATUS=$(progress_status_from_content "$(cat memory/progress.md)")
    DOCTOR_PROGRESS_STATUS=${DOCTOR_PROGRESS_STATUS:-invalid}
  else
    printf '  progress: absent; ordinary work remains available\n'
    DOCTOR_PROGRESS_STATUS=absent
  fi

  printf 'Completion:\n'
  printf '  claim state: %s\n' "$DOCTOR_PROGRESS_STATUS"
  printf '  currently required guarantees: Risk %s plus the effective verification policy\n' "$CONTROL_EFFECTIVE_RISK"
  if [ "$DOCTOR_PROGRESS_STATUS" = "done" ] && \
    { [ "$CONTROL_EFFECTIVE_RISK" = "not established" ] || [ "$(printf '%s' "$CONTROL" | jq -r '.valid')" != true ]; }; then
    printf '  blockers: control baseline is missing or invalid\n'
    printf '  Recovery: establish valid Git-bound control before asking for completion acceptance.\n'
  elif [ "$CONTROL_DOWNGRADE" = pending ]; then
    printf '  blockers: proposed downgrade does not reduce current requirements\n'
    printf '  Recovery: keep the baseline requirements or establish authorized downgrade authority.\n'
  else
    printf '  blockers: none detected by configuration-only diagnosis\n'
    printf '  Recovery: run agent-md verify to evaluate fresh evidence before accepting done.\n'
  fi
fi

if [ -f "$SHARED_LIB" ] && [ -f memory/progress.md ]; then
  PROGRESS_CONTENT=$(cat memory/progress.md)
  printf 'Risk:\n'
  if ! PROGRESS_ERROR=$(validate_progress_content "$PROGRESS_CONTENT"); then
    bad "[ERROR STATE_PROGRESS_INVALID] $PROGRESS_ERROR"
  else
    PROGRESS_STATUS=$(progress_status_from_content "$PROGRESS_CONTENT")
    RISK_VALUE=$(printf '%s' "$CONTROL" | jq -r '.effective.risk // empty')
    if [ -n "$RISK_VALUE" ]; then RISK_COUNT=1; else RISK_COUNT=0; fi
    RISK_FILES=$(risk_changed_files worktree || true)
    RISK_SIGNALS=$(risk_signals_for_files "$RISK_FILES" worktree)
    RISK_UNDERRATING_SIGNALS=$(risk_underrating_signals "$RISK_VALUE" "$RISK_SIGNALS")
    printf '  declared: %s\n' "${RISK_VALUE:-not declared}"
    printf '  status: %s\n' "$PROGRESS_STATUS"
    printf '  signals: %s\n' "$(if [ -n "$RISK_SIGNALS" ]; then printf '%s\n' "$RISK_SIGNALS" | awk 'BEGIN { first=1 } { if (!first) printf ", "; printf "%s", $0; first=0 } END { print "" }'; else printf none; fi)"
    if [ "$RISK_COUNT" -eq 0 ]; then
      if [ -n "$RISK_FILES" ]; then
        warn "[WARNING RISK_NOT_DECLARED] Relevant work has no declared Risk; no low default was inferred."
      fi
      printf '  consistency: not declared\n'
    elif [ "$RISK_COUNT" -ne 1 ] || ! printf '%s\n' "$RISK_VALUE" | grep -Eq '^(low|medium|high|critical)$'; then
      bad "[ERROR RISK_INVALID] Risk must occur once and be low, medium, high, or critical."
      printf '  consistency: invalid\n'
    elif [ -n "$RISK_UNDERRATING_SIGNALS" ]; then
      RISK_UNDERRATING_RESULT=$(risk_result_json warn warning RISK_POSSIBLY_UNDERRATED \
        "Declared Risk '${RISK_VALUE}' may be inconsistent with observed sensitive paths or operations." \
        "Review the declared Risk; signals are advisory and never rewrite it automatically." \
        "$RISK_VALUE" "$PROGRESS_STATUS" "$RISK_UNDERRATING_SIGNALS" "$RISK_FILES" risk)
      warn "$(policy_human_message "$RISK_UNDERRATING_RESULT")"
      printf '  consistency: review suggested\n'
    else
      printf '  consistency: ok\n'
    fi

    if [ "$(printf '%s' "$CONTRACT" | jq -r '.valid')" = true ]; then
      printf 'Requirements:\n'
      REQUIRED_MISSING=$(printf '%s' "$CONTRACT" | jq '[.checks[] | select(.requirement == "required" and .origin == "not configured")] | length')
      if [ "$REQUIRED_MISSING" -eq 0 ]; then
        printf '  required checks: configured\n'
      else
        printf '  required checks: missing\n'
      fi
      RUNTIME_COUNT=$(printf '%s' "$CONTRACT" | jq '[.checks[] | select((.name == "runtime" or .name == "smoke") and .origin != "not configured")] | length')
      if [ "$RUNTIME_COUNT" -gt 0 ]; then
        printf '  runtime/smoke: configured\n'
      elif printf '%s\n' "$RISK_VALUE" | grep -Eq '^(medium|high|critical)$'; then
        printf '  runtime/smoke: not configured (applicability advisory)\n'
      else
        printf '  runtime/smoke: not required by current risk\n'
      fi

      for EVIDENCE_CHECK in independent approval; do
        EVIDENCE_ORIGIN=$(printf '%s' "$CONTRACT" | jq -r --arg check "$EVIDENCE_CHECK" '.checks[] | select(.name == $check) | .origin')
        EVIDENCE_CAPABILITIES=$(printf '%s' "$CONTRACT" | jq -r --arg check "$EVIDENCE_CHECK" \
          '.checks[] | select(.name == $check) | .capabilities | if length == 0 then "not declared" else join(", ") end')
        if [ "$EVIDENCE_CHECK" = independent ]; then
          EVIDENCE_HEADING="Independent verification"
          EVIDENCE_DETAIL_LABEL=Independent
          EVIDENCE_MISSING_CODE=RISK_INDEPENDENT_VERIFICATION_REQUIRED
          case "$RISK_VALUE" in high|critical) EVIDENCE_REQUIRED=yes ;; *) EVIDENCE_REQUIRED=no ;; esac
        else
          EVIDENCE_HEADING="Human approval"
          EVIDENCE_DETAIL_LABEL=Approval
          EVIDENCE_MISSING_CODE=RISK_HUMAN_APPROVAL_REQUIRED
          if [ "$RISK_VALUE" = critical ]; then EVIDENCE_REQUIRED=yes; else EVIDENCE_REQUIRED=no; fi
        fi
        EVIDENCE_REQUIRED_NOW=no
        if [ "$PROGRESS_STATUS" = "done" ] && [ "$EVIDENCE_REQUIRED" = yes ]; then
          EVIDENCE_REQUIRED_NOW=yes
        fi

        printf '%s:\n' "$EVIDENCE_HEADING"
        printf '  required for completion: %s\n' "$EVIDENCE_REQUIRED"
        printf '  required now: %s\n' "$EVIDENCE_REQUIRED_NOW"
        printf '  configured: %s\n' "$(if [ "$EVIDENCE_ORIGIN" = configured ]; then printf yes; else printf no; fi)"
        if [ "$EVIDENCE_ORIGIN" != configured ]; then
          printf '  status: not configured\n'
          printf '  blocking now: %s\n' "$EVIDENCE_REQUIRED_NOW"
          if [ "$EVIDENCE_REQUIRED_NOW" = yes ]; then
            printf '  Effect: completion is blocked; implementation work remains available.\n'
            printf '  Recovery: configure a trusted verify.%s command and provide the required external evidence.\n' "$EVIDENCE_CHECK"
            bad "[ERROR $EVIDENCE_MISSING_CODE] $EVIDENCE_HEADING is required before this ${RISK_VALUE}-risk task can be completed. Recovery: configure a trusted verify.$EVIDENCE_CHECK command and rerun agent-md verify."
          elif [ "$EVIDENCE_REQUIRED" = yes ]; then
            printf '  Effect: implementation work may continue; completion will require this capability.\n'
            printf '  Recovery: configure verify.%s before claiming done.\n' "$EVIDENCE_CHECK"
          else
            printf '  Effect: the current task does not require this capability.\n'
            printf '  Recovery: none; configure it only when project policy requires it.\n'
          fi
          continue
        fi

        EVIDENCE_ANCHOR=$(attestation_trust_anchor_json "$(toml_path)" "$EVIDENCE_CHECK")
        EVIDENCE_MISSING_CAPABILITIES=$(attestation_missing_capabilities "$CONTRACT" "$EVIDENCE_CHECK")
        if [ -n "$EVIDENCE_MISSING_CAPABILITIES" ]; then
          EVIDENCE_STATUS=unavailable
        elif [ "$(printf '%s' "$EVIDENCE_ANCHOR" | jq -r '.eligible')" != true ]; then
          EVIDENCE_STATUS=untrusted
        else
          EVIDENCE_STATUS=ready
        fi
        EVIDENCE_BLOCKING_NOW=no
        if [ "$EVIDENCE_REQUIRED_NOW" = yes ] && [ "$EVIDENCE_STATUS" != ready ]; then
          EVIDENCE_BLOCKING_NOW=yes
        fi
        printf '  status: %s\n' "$EVIDENCE_STATUS"
        printf '  blocking now: %s\n' "$EVIDENCE_BLOCKING_NOW"
        case "$EVIDENCE_STATUS:$EVIDENCE_REQUIRED_NOW:$EVIDENCE_REQUIRED" in
          ready:*:yes)
            printf '  Effect: no wiring blocker detected; verify/Stop still validate the external evidence.\n'
            printf '  Recovery: none for wiring; run agent-md verify when claiming completion.\n'
            ;;
          ready:*:no)
            printf '  Effect: the current task does not require this configured capability.\n'
            printf '  Recovery: none.\n'
            ;;
          unavailable:yes:*)
            printf '  Effect: completion is blocked; implementation work remains available.\n'
            printf '  Recovery: install or expose the declared provider capability, then rerun agent-md verify.\n'
            ;;
          unavailable:no:yes)
            printf '  Effect: implementation work may continue; completion will require this capability.\n'
            printf '  Recovery: install or expose the declared provider capability before claiming done.\n'
            ;;
          untrusted:yes:*)
            printf '  Effect: completion is blocked because the configured verifier is not trusted.\n'
            printf '  Recovery: restore the reviewed verifier and declared files to HEAD, then rerun doctor.\n'
            ;;
          untrusted:no:yes)
            printf '  Effect: implementation work may continue; completion will require a trusted verifier.\n'
            printf '  Recovery: establish and review the verifier baseline before claiming done.\n'
            ;;
          *)
            printf '  Effect: the current task does not require this capability.\n'
            printf '  Recovery: optional; fix the provider only before a task requires it.\n'
            ;;
        esac

        # Advanced trust details remain available after the simple status.
        printf '%s verifier:\n' "$EVIDENCE_DETAIL_LABEL"
        printf '  path: %s\n' "$(printf '%s' "$EVIDENCE_ANCHOR" | jq -r '.path')"
        printf '  origin: %s\n' "$(printf '%s' "$EVIDENCE_ANCHOR" | jq -r '.location')"
        printf '  integrity: %s\n' "$(printf '%s' "$EVIDENCE_ANCHOR" | jq -r '.integrity')"
        printf '  executable: %s\n' "$(printf '%s' "$EVIDENCE_ANCHOR" | jq -r 'if .executable then "yes" else "no" end')"
        printf '  trust: %s\n' "$(printf '%s' "$EVIDENCE_ANCHOR" | jq -r '.trust')"
        printf '  capabilities: %s\n' "$EVIDENCE_CAPABILITIES"
        if [ "$EVIDENCE_CAPABILITIES" = "not declared" ]; then
          printf '  capability status: not declared\n'
        elif [ -n "$EVIDENCE_MISSING_CAPABILITIES" ]; then
          printf '  capability status: unavailable\n'
          while IFS= read -r EVIDENCE_CAPABILITY; do
            [ -n "$EVIDENCE_CAPABILITY" ] || continue
            printf '  dependency %s: unavailable\n' "$EVIDENCE_CAPABILITY"
          done <<EOF
$EVIDENCE_MISSING_CAPABILITIES
EOF
          if [ "$EVIDENCE_REQUIRED_NOW" = yes ]; then
            bad "[ERROR VERIFY_UNAVAILABLE] $EVIDENCE_HEADING is required now, but a declared provider capability is unavailable. Recovery: install or expose the capability and rerun agent-md verify."
          elif [ "$EVIDENCE_REQUIRED" = yes ]; then
            warn "[WARNING VERIFY_UNAVAILABLE] $EVIDENCE_HEADING is unavailable, but it does not block the current status. Recovery: install or expose the capability before claiming done."
          fi
        else
          printf '  capability status: available\n'
        fi
        if [ "$(printf '%s' "$EVIDENCE_ANCHOR" | jq -r '.eligible')" != true ]; then
          if [ "$EVIDENCE_REQUIRED_NOW" = yes ]; then
            bad "[ERROR RISK_ATTESTATION_UNTRUSTED] $EVIDENCE_HEADING cannot be accepted because its verifier is not trusted: $(printf '%s' "$EVIDENCE_ANCHOR" | jq -r '.reason'). Recovery: restore the reviewed verifier baseline and rerun doctor."
          elif [ "$EVIDENCE_REQUIRED" = yes ]; then
            warn "[WARNING RISK_ATTESTATION_UNTRUSTED] $EVIDENCE_HEADING is not ready, but it does not block the current status: $(printf '%s' "$EVIDENCE_ANCHOR" | jq -r '.reason'). Recovery: review and commit the verifier baseline before claiming done."
          fi
        elif [ "$EVIDENCE_REQUIRED" = yes ] && \
          [ "$(printf '%s' "$EVIDENCE_ANCHOR" | jq -r '.location')" = external ]; then
          warn "$EVIDENCE_HEADING uses an environment-managed verifier; agent-md does not audit broader host ownership or parent directories."
        fi
      done
    fi
  fi
fi

# Git binding. A policy or Risk record that never reaches a commit stays a local
# proposal, and a global, repository or local ignore rule can keep it (or the
# installed tooling) out of Git without any trace. Report it; never edit rules.
doctor_ignore_rule() {
  local rule source pattern scope local_exclude
  rule=$(git check-ignore -v -- "$1" 2>/dev/null) || return 1
  rule=${rule%%$'\t'*}
  [[ "$rule" =~ ^(.*):([0-9]+):(.*)$ ]] || return 1
  source=${BASH_REMATCH[1]}
  pattern=${BASH_REMATCH[3]}
  case "$pattern" in '!'*) return 1 ;; esac
  local_exclude=$(git rev-parse --git-path info/exclude 2>/dev/null || true)
  case "$source" in
    .git/info/exclude|"$local_exclude") scope="repository-local exclude, this clone only" ;;
    /*) scope="global/host ignore" ;;
    *) scope="repository .gitignore" ;;
  esac
  printf '%s: %s:%s: %s' "$scope" "$source" "${BASH_REMATCH[2]}" "$pattern"
}

if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  printf 'Git binding:\n'
  for GIT_BOUND_FILE in "${AGENT_MD_TOML:-agent-md.toml}" .project-control.toml; do
    case "$GIT_BOUND_FILE" in /*|*..*) continue ;; esac
    if [ "$GIT_BOUND_FILE" = .project-control.toml ]; then GIT_BOUND_SUBJECT="its Risk"; else GIT_BOUND_SUBJECT="its policy"; fi
    if git cat-file -e "HEAD:$GIT_BOUND_FILE" 2>/dev/null; then
      printf '  %s: Git-bound (HEAD)\n' "$GIT_BOUND_FILE"
    elif git ls-files --error-unmatch -- "$GIT_BOUND_FILE" >/dev/null 2>&1; then
      warn "[WARNING CONTROL_NOT_GIT_BOUND] $GIT_BOUND_FILE is staged but not committed; it is not a Git-bound baseline yet. Recovery: review and commit it."
    elif [ -e "$GIT_BOUND_FILE" ]; then
      if GIT_BOUND_RULE=$(doctor_ignore_rule "$GIT_BOUND_FILE"); then
        warn "[WARNING CONTROL_NOT_GIT_BOUND] $GIT_BOUND_FILE exists only in the worktree; $GIT_BOUND_SUBJECT is a local proposal, not a Git-bound baseline. It is ignored by Git ($GIT_BOUND_RULE). Recovery: ignore rules are unchanged; review the rule, then git add -f $GIT_BOUND_FILE and commit it."
      else
        warn "[WARNING CONTROL_NOT_GIT_BOUND] $GIT_BOUND_FILE exists only in the worktree; $GIT_BOUND_SUBJECT is a local proposal, not a Git-bound baseline. Recovery: review it, then git add $GIT_BOUND_FILE and commit it."
      fi
    else
      printf '  %s: absent\n' "$GIT_BOUND_FILE"
    fi
  done
  for CRITICAL_FILE in AGENT.md AGENTS.md CLAUDE.md .agent-md/bin/doctor.sh \
    .claude/hooks/_lib.sh .codex/hooks/stop.sh .githooks/pre-commit; do
    [ -e "$CRITICAL_FILE" ] || continue
    CRITICAL_RULE=$(doctor_ignore_rule "$CRITICAL_FILE") || continue
    warn "[WARNING CRITICAL_FILE_IGNORED] $CRITICAL_FILE is ignored by Git ($CRITICAL_RULE); it never reaches a commit or another clone. Recovery: ignore rules are unchanged; review the rule, then git add -f $CRITICAL_FILE to version it."
  done
fi

# Install provenance is operational metadata the installer records. Doctor only
# reports it: a legacy install without it, or an unreadable record, never fails
# the installation, and nothing here contacts the source it names.
INSTALL_PROVENANCE=.agent-md/install-provenance.json
printf 'Installation:\n'
if [ ! -f "$INSTALL_PROVENANCE" ]; then
  printf '  provenance: not recorded (legacy, self or pre-provenance install)\n'
  printf '  Effect: none; enforcement does not depend on it.\n'
  printf '  Recovery: reinstall with install.sh --ref=<release tag> to record a reproducible source.\n'
elif ! PROVENANCE_FIELDS=$(jq -er '
    select(.project == "coding-agent-control" and (.source | type) == "string") |
    [.source, (.ref // "-"), (.archive_commit // ""), (.source_url // "")] | @tsv
  ' "$INSTALL_PROVENANCE" 2>/dev/null); then
  warn "install provenance is unreadable: $INSTALL_PROVENANCE"
else
  IFS=$'\t' read -r PROVENANCE_SOURCE PROVENANCE_REF PROVENANCE_COMMIT PROVENANCE_URL <<EOF
$PROVENANCE_FIELDS
EOF
  printf '  source: %s\n' "$PROVENANCE_SOURCE"
  printf '  ref: %s\n' "$PROVENANCE_REF"
  if [ -n "$PROVENANCE_COMMIT" ]; then
    printf '  archive commit: %s (declared by the archive, not verified)\n' "$PROVENANCE_COMMIT"
  else
    printf '  archive commit: not recorded\n'
  fi
  [ -z "$PROVENANCE_URL" ] || printf '  source url: %s\n' "$PROVENANCE_URL"
  case "$PROVENANCE_SOURCE" in
    github-ref) printf '  reproduce: install.sh --ref=%s\n' "$PROVENANCE_REF" ;;
    development) printf '  note: main is a moving branch; reinstall with --ref=<release tag> for a stable baseline\n' ;;
  esac
  printf '  Provenance is operational metadata: not a receipt, attestation or trust anchor, and no proof that installed files are unmodified.\n'
fi

# Semantic memory is optional. ICM is the current reference integration;
# detection is read-only and doctor never starts it or calls a daemon/API.
ICM_ENABLED=""
if [ -f "$SHARED_LIB" ]; then
  ICM_ENABLED=$(read_toml "$(toml_path)" integrations.icm enabled)
fi

printf 'Semantic memory:\n'
if [ "$ICM_ENABLED" = "true" ]; then
  printf '  provider: ICM\n'
  printf '  required now: no\n'
  if have icm; then
    printf '  status: available\n'
    printf '  blocking now: no\n'
    printf '  Effect: historical and semantic recall is available; operational correctness remains in Git and memory/.\n'
    printf '  Recovery: none.\n'
    ok "optional semantic memory provider is available"
  else
    printf '  status: unavailable\n'
    printf '  blocking now: no\n'
    printf '  Effect: historical recall is unavailable; core workflow unaffected.\n'
    printf '  Recovery: install ICM for recall, or disable [integrations.icm].\n'
    ICM_RESULT=$(policy_result_json \
      "warn" "warning" "INTEGRATION_ICM_UNAVAILABLE" \
      "The configured ICM semantic-memory integration is unavailable; core workflow unaffected." \
      "Install ICM for recall, or disable the optional [integrations.icm] declaration.")
    warn "$(policy_human_message "$ICM_RESULT")"
  fi
else
  printf '  provider: none\n'
  printf '  required now: no\n'
  printf '  status: not configured\n'
  printf '  blocking now: no\n'
  printf '  Effect: none; Git and memory/ provide the complete operational workflow.\n'
  printf '  Recovery: none; configure a provider only if historical recall is useful.\n'
  ok "semantic memory is optional and not configured"
fi

if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  HOOKS_PATH=$(git config --get core.hooksPath || true)
  if [ "$HOOKS_PATH" = ".githooks" ]; then
    ok "git hook fallback is active"
  elif [ -f .githooks/pre-commit ]; then
    ok "optional git hook fallback is installed but not active"
  fi
else
  warn "not inside a git worktree"
fi

if [ "$FAIL" -eq 0 ]; then
  ok "agent-md doctor finished"
else
  bad "agent-md doctor found problems"
fi

exit "$FAIL"
