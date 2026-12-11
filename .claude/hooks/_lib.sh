#!/bin/bash
# _lib.sh — shared helpers for agent-md hooks.
# Source this from other hooks:  . "$(dirname "$0")/_lib.sh"
#
# Kept minimal on purpose — shell, not Python, so hooks stay dependency-free.
# All functions are safe to call with `set -u` enabled.

# agent-md.toml is read strictly. toml_document parses the whole file once and
# prints its records only when every line is valid TOML inside the subset the
# policy uses; anything else yields one ERROR record and exit status 2, so an
# invalid file is never interpreted in part and no two readers can disagree
# about what it means.
#
# Supported: [table] headers with bare dotted names, bare keys, single-line
# basic and literal strings, booleans, decimal integers, and arrays of those
# (multi-line, trailing comma, comments). A string's value is the text between
# its quotes, verbatim: escape sequences must be valid TOML but are not
# decoded, which keeps the meaning every earlier release and the authority
# give them. Everything else valid in TOML is refused explicitly rather than
# guessed at: quoted or dotted keys, multi-line strings, inline tables, arrays
# of tables, nested arrays, floats, and dates.
#
# Records are separated by newlines and fields by \037:
#   K <table> <key> <string|boolean|integer|array> <value>
#   E <table> <key> <type> <value>      one per array element, in order
#   ERROR <line> <reason>               reasons never quote file content
toml_document() {
  local file="$1"
  # A resolution that loaded this file with toml_document_cache answers
  # from that parse: the same records and status, without parsing again.
  if [ -n "${toml_cache_file:-}" ] && [ "$file" = "$toml_cache_file" ]; then
    [ -z "$toml_cache_records" ] || printf '%s\n' "$toml_cache_records"
    return "$toml_cache_status"
  fi
  awk '
    function fail_at(line, reason) {
      printf "ERROR\037%d\037%s\n", line, reason
      failed = 1
      exit 2
    }
    function fail(reason) { fail_at(NR, where == "" ? reason : reason " in " where) }
    function skip_ws() {
      while (pos <= len && (substr(text, pos, 1) == " " || substr(text, pos, 1) == "\t")) pos++
    }
    function at_end_or_comment() {
      skip_ws()
      return pos > len || substr(text, pos, 1) == "#"
    }
    function check_comment(    i, c) {
      for (i = pos + 1; i <= len; i++) {
        c = substr(text, i, 1)
        if (c ~ /[\001-\010\012-\037\177]/) fail("control character in a comment")
      }
    }
    function bare_key(    start, key) {
      start = pos
      while (pos <= len && substr(text, pos, 1) ~ /[A-Za-z0-9_-]/) pos++
      key = substr(text, start, pos - start)
      if (key == "") {
        if (substr(text, pos, 1) == "\"" || substr(text, pos, 1) == "\047")
          fail("quoted keys are not supported; use a bare key")
        fail("expected a bare key")
      }
      return key
    }
    # Parses one single-line string at pos; sets value to the text between the
    # quotes, verbatim. Escape sequences must be valid TOML so the string ends
    # where every reader agrees it ends, but they are kept as written, as every
    # earlier release and the authority do.
    function string_value(    quote, start, c, e, n) {
      quote = substr(text, pos, 1)
      if (substr(text, pos, 3) == quote quote quote) fail("multi-line strings are not supported")
      pos++
      start = pos
      while (pos <= len) {
        c = substr(text, pos, 1)
        if (c == quote) {
          value = substr(text, start, pos - start)
          pos++
          return
        }
        if (c == "\\" && quote == "\"") {
          e = substr(text, pos + 1, 1)
          n = (e == "u" ? 4 : (e == "U" ? 8 : 0))
          if (n > 0) {
            if (substr(text, pos + 2, n) !~ /^[0-9A-Fa-f]+$/ || length(substr(text, pos + 2, n)) != n)
              fail("invalid unicode escape in a double-quoted string")
            pos += 2 + n
            continue
          }
          if (e !~ /^[btnfr"\\]$/) fail("invalid escape sequence in a double-quoted string")
          pos += 2
          continue
        }
        if (c ~ /[\001-\010\012-\037\177]/) fail("control character in a string")
        pos++
      }
      fail("unterminated string")
    }
    # Parses one value at pos (possibly continuing an array on later lines is
    # handled by the caller); sets vtype and value.
    function scalar_value(    c, token, start) {
      c = substr(text, pos, 1)
      if (c == "\"" || c == "\047") { string_value(); vtype = "string"; return }
      if (c == "{") fail("inline tables are not supported")
      start = pos
      while (pos <= len && substr(text, pos, 1) !~ /[ \t,\]#]/) pos++
      token = substr(text, start, pos - start)
      if (token == "true" || token == "false") { vtype = "boolean"; value = token; return }
      if (token ~ /^[+-]?(0|[1-9](_?[0-9])*)$/) { vtype = "integer"; value = token; return }
      if (token == "") fail("expected a value")
      if (token ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-/ || token ~ /^[0-9][0-9]:[0-9][0-9]/) fail("dates and times are not supported")
      if (token ~ /^[+-]?(0[xob]|inf$|nan$|[0-9_]+[.eE])/) fail("only decimal integers are supported as numbers")
      fail("invalid value; strings must be quoted")
    }
    function emit(record) { out = out record "\n" }
    # Array parsing keeps its own state so it can span lines.
    function array_step(    c) {
      while (1) {
        skip_ws()
        if (pos > len || substr(text, pos, 1) == "#") {
          if (pos <= len) check_comment()
          return 0
        }
        c = substr(text, pos, 1)
        if (expect_value) {
          if (c == "]") { pos++; array_open = 0; return 1 }
          if (c == ",") fail("unexpected comma in an array")
          if (c == "[") fail("nested arrays are not supported")
          scalar_value()
          emit("E\037" array_section "\037" array_key "\037" vtype "\037" value)
          expect_value = 0
          continue
        }
        if (c == ",") { pos++; expect_value = 1; continue }
        if (c == "]") { pos++; array_open = 0; return 1 }
        fail("expected a comma or the end of the array")
      }
    }
    function finish_line() {
      if (!at_end_or_comment()) fail("unexpected text after the value")
      if (pos <= len) check_comment()
    }
    function table_header(    name, part, i, n, parts, prefix) {
      if (substr(text, pos, 2) == "[[") fail("arrays of tables are not supported")
      pos++
      skip_ws()
      name = bare_key()
      skip_ws()
      while (substr(text, pos, 1) == ".") {
        pos++
        skip_ws()
        name = name "." bare_key()
        skip_ws()
      }
      if (substr(text, pos, 1) != "]") fail("malformed table header")
      pos++
      finish_line()
      if (name in tables) fail("table [" name "] is defined more than once")
      if (name in keys) fail("table [" name "] conflicts with a key of the same name")
      n = split(name, parts, ".")
      prefix = ""
      for (i = 1; i < n; i++) {
        prefix = (prefix == "" ? parts[i] : prefix "." parts[i])
        if (prefix in keys) fail("table [" name "] conflicts with key " prefix)
      }
      tables[name] = 1
      section = name
    }
    function key_value(    key, path) {
      key = bare_key()
      skip_ws()
      if (substr(text, pos, 1) == ".") fail("dotted keys are not supported; use a [table] header")
      if (substr(text, pos, 1) != "=") fail("expected \047=\047 after the key; free text is not valid TOML")
      pos++
      skip_ws()
      path = (section == "" ? key : section "." key)
      if (path in keys) fail("duplicate key " path)
      where = path
      if (path in tables) fail("key " path " conflicts with a table of the same name")
      for (t in tables) if (index(t, path ".") == 1) fail("key " path " conflicts with table [" t "]")
      keys[path] = 1
      if (pos > len) fail("expected a value")
      if (substr(text, pos, 1) == "[") {
        emit("K\037" section "\037" key "\037array\037")
        pos++
        array_open = 1; array_line = NR; expect_value = 1
        array_section = section; array_key = key
        if (array_step()) finish_line()
        return
      }
      scalar_value()
      emit("K\037" section "\037" key "\037" vtype "\037" value)
      finish_line()
    }
    BEGIN { section = ""; array_open = 0 }
    {
      text = $0
      sub(/\r$/, "", text)
      len = length(text)
      pos = 1
      if (!array_open) where = ""
      if (array_open) {
        if (array_step()) finish_line()
        next
      }
      skip_ws()
      if (pos > len) next
      c = substr(text, pos, 1)
      if (c == "#") { check_comment(); next }
      if (c == "[") { table_header(); next }
      if (c ~ /[A-Za-z0-9_"\047-]/) { key_value(); next }
      fail("expected \047key = value\047 or a [table] header")
    }
    END {
      if (failed) exit 2
      if (array_open) fail_at(array_line, "unterminated array")
      printf "%s", out
    }
  ' "$file"
}

# toml_document_cache <file>
# Parses <file> once for the resolution that calls it. The caller declares
# `local toml_cache_file toml_cache_records toml_cache_status`, so the parse is
# visible to every reader it calls, including subshells, and ends when the
# caller returns: nothing outlives one resolution, and another file is always
# parsed on its own.
toml_document_cache() {
  toml_cache_file=""
  [ -f "$1" ] || return 0
  toml_cache_records=$(toml_document "$1")
  toml_cache_status=$?
  toml_cache_file="$1"
}

# toml_validate <file>
# Prints "line N: reason" and returns 2 when the file is not a valid policy
# document. A missing file is valid: it declares nothing.
toml_validate() {
  local file="$1" doc
  [ -f "$file" ] || return 0
  if doc=$(toml_document "$file"); then
    return 0
  fi
  printf '%s\n' "$doc" | awk 'BEGIN { FS = "\037" } $1 == "ERROR" { printf "line %s: %s", $2, $3; exit }'
  return 2
}

# read_toml <file> <section> <key>
# Prints a scalar value or nothing; returns 2 when the document is invalid.
read_toml() {
  local file="$1" section="$2" key="$3" doc
  [ -f "$file" ] || return 0
  doc=$(toml_document "$file") || return 2
  printf '%s\n' "$doc" | awk -v section="$section" -v key="$key" '
    BEGIN { FS = "\037" }
    $1 == "K" && $2 == section && $3 == key { if ($4 != "array") print $5; exit }
  '
}

# read_toml_array <file> <section> <key>
# Prints one string element per line. Return codes distinguish a valid key
# (0, including an empty array), a missing key/file (1), and malformed input
# (2): an invalid document, a value that is not an array, or a non-string
# element.
read_toml_array() {
  local file="$1" section="$2" key="$3" doc
  [ -f "$file" ] || return 1
  doc=$(toml_document "$file") || return 2
  printf '%s\n' "$doc" | awk -v section="$section" -v key="$key" '
    BEGIN { FS = "\037" }
    $1 == "K" && $2 == section && $3 == key { found = 1; if ($4 != "array") bad = 1; next }
    $1 == "E" && $2 == section && $3 == key {
      if ($4 != "string") bad = 1
      else items[++count] = $5
    }
    END {
      if (!found) exit 1
      if (bad) exit 2
      for (i = 1; i <= count; i++) print items[i]
    }
  '
}

# toml_key_present <file> <section> <key>
# Distinguishes an absent scalar from a deliberately empty one. The latter
# matters for executable verification commands: `lint = ""` is invalid,
# not equivalent to an omitted optional check.
toml_key_present() {
  local file="$1" section="$2" key="$3" doc
  [ -f "$file" ] || return 1
  doc=$(toml_document "$file") || return 1
  printf '%s\n' "$doc" | awk -v section="$section" -v key="$key" '
    BEGIN { FS = "\037" }
    $1 == "K" && $2 == section && $3 == key { found = 1; exit }
    END { exit (found ? 0 : 1) }
  '
}

# project_root — the root of the Git worktree that owns these hooks. Hosts
# start hooks from the session directory, which can be a subdirectory or a
# different repository, so it is never used to find the project.
project_root() {
  local hooks root
  hooks=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P) || return 1
  root=$(git -C "$hooks" rev-parse --show-toplevel 2>/dev/null) || return 1
  [ -n "$root" ] && [ "$root/.claude/hooks/_lib.sh" -ef "$hooks/_lib.sh" ] || return 1
  printf '%s\n' "$root"
}

# enter_project_root — make project_root the working directory, so policy,
# state and configured checks resolve as verify.sh and pre-commit resolve them.
enter_project_root() {
  local root
  root=$(project_root) || return 1
  [ . -ef "$root" ] || cd "$root" || return 1
}

project_root_unavailable_result() {
  policy_result_json fail error VERIFY_UNAVAILABLE \
    "The completion contract cannot be evaluated because these hooks are not inside the root of a Git worktree." \
    "Run coding-agent-control from the root of a Git repository, or initialize one with git init."
}

# toml_path — location of the config file (override with AGENT_MD_TOML env)
toml_path() {
  echo "${AGENT_MD_TOML:-agent-md.toml}"
}

project_control_path() {
  printf '%s\n' '.project-control.toml'
}

# Completion timing has three deliberately separate layers:
#
#   timeout_seconds             maximum for one check/provider execution
#   total_timeout_seconds       core deadline for one complete evaluation
#   host handler timeout        outer transport envelope only
#
# These constants are the single source for deterministic non-policy reserves.
# They give the core time to resolve policy and emit a structured result before
# the host transport terminates the process. The 300-second legacy Stop budget
# preserves the historical finite host capacity only when neither total nor
# per-check policy exists; standalone legacy verify/pre-commit stay explicitly
# unbounded as before.
completion_legacy_overhead_seconds() { printf '30\n'; }
completion_legacy_stop_budget_seconds() { printf '300\n'; }
completion_transport_margin_seconds() { printf '30\n'; }
completion_state_handler_budget_seconds() { printf '10\n'; }
completion_sensory_handler_budget_seconds() { printf '10\n'; }

completion_timeout_command() {
  if command -v timeout >/dev/null 2>&1; then
    printf 'timeout\n'
  elif command -v gtimeout >/dev/null 2>&1; then
    printf 'gtimeout\n'
  else
    return 1
  fi
}

# A deadline must not depend on the command honoring SIGTERM. GNU timeout and
# gtimeout use SIGKILL here. Their deadline-driven 137 is normalized to the
# existing canonical timeout status 124; an earlier ordinary 137 stays intact.
# Isolate the shell's kill notification; command stdout/stderr stay unchanged.
completion_execute_bounded_command() {
  local seconds="$1" timeout_command execution_started execution_exit
  shift
  timeout_command=$(completion_timeout_command) || return 127
  execution_started=$SECONDS
  {
    if "$timeout_command" -s KILL "${seconds}s" "$@" 2>&3 3>&-; then
      execution_exit=0
    else
      execution_exit=$?
    fi
  } 3>&2 2>/dev/null
  if [ "$execution_exit" -eq 137 ] \
    && [ "$((SECONDS - execution_started))" -ge "$seconds" ]; then
    return 124
  fi
  return "$execution_exit"
}

# Bash SECONDS is an elapsed-time counter inherited by command substitutions.
# It is independent of filesystem timestamps and available in the Bash 3.2+
# runtime already required by these hooks. One-second granularity is sufficient
# because host envelopes reserve a separate finalization margin.
completion_evaluation_begin() {
  AGENT_MD_COMPLETION_STARTED_SECONDS=$SECONDS
  AGENT_MD_COMPLETION_TOTAL_SECONDS=""
  export AGENT_MD_COMPLETION_STARTED_SECONDS AGENT_MD_COMPLETION_TOTAL_SECONDS
}

completion_deadline_configure() {
  local budget="$1"
  if [ "$budget" = null ] || [ -z "$budget" ]; then
    AGENT_MD_COMPLETION_TOTAL_SECONDS=""
  else
    AGENT_MD_COMPLETION_TOTAL_SECONDS="$budget"
  fi
  export AGENT_MD_COMPLETION_TOTAL_SECONDS
}

completion_deadline_remaining_seconds() {
  local elapsed remaining
  [ -n "${AGENT_MD_COMPLETION_TOTAL_SECONDS:-}" ] || return 1
  elapsed=$((SECONDS - ${AGENT_MD_COMPLETION_STARTED_SECONDS:-SECONDS}))
  remaining=$((AGENT_MD_COMPLETION_TOTAL_SECONDS - elapsed))
  if [ "$remaining" -gt 0 ]; then printf '%s\n' "$remaining"; else printf '0\n'; fi
}

# completion_effective_timeout_json [per-check-timeout]
# Describes the bound for the next subprocess. limited_by_total distinguishes a
# global deadline from a normal per-check timeout when `timeout` exits 124.
completion_effective_timeout_json() {
  local per_check="${1:-}" remaining="" effective="" limited=false
  remaining=$(completion_deadline_remaining_seconds 2>/dev/null || true)
  if [ -n "$remaining" ]; then
    if [ "$remaining" -le 0 ]; then
      jq -cn '{available:false,seconds:0,limited_by_total:true}'
      return 0
    fi
    if [ -z "$per_check" ] || [ "$remaining" -le "$per_check" ]; then
      effective="$remaining"
      limited=true
    else
      effective="$per_check"
    fi
  else
    effective="$per_check"
  fi
  jq -cn --arg seconds "$effective" --argjson limited "$limited" \
    '{available:true,seconds:(if $seconds == "" then null else ($seconds | tonumber) end),limited_by_total:$limited}'
}

# file_exists_in_snapshot <path> <worktree|staged|head|parent>
file_exists_in_snapshot() {
  local path="$1" scope="${2:-worktree}"
  case "$scope" in
    worktree) [ -f "$path" ] ;;
    staged) git cat-file -e ":${path}" 2>/dev/null ;;
    head) git cat-file -e "HEAD:${path}" 2>/dev/null ;;
    parent) git cat-file -e "HEAD^:${path}" 2>/dev/null ;;
    *) return 1 ;;
  esac
}

# file_snapshot <path> <worktree|staged|head|parent>
file_snapshot() {
  local path="$1" scope="${2:-worktree}"
  case "$scope" in
    worktree) [ -f "$path" ] && cat "$path" ;;
    staged) git show ":${path}" 2>/dev/null ;;
    head) git show "HEAD:${path}" 2>/dev/null ;;
    parent) git show "HEAD^:${path}" 2>/dev/null ;;
  esac
}

# snapshot_to_temp <path> <scope> <destination>
# Materializes a snapshot for the deliberately small parsers. An absent file
# becomes an empty config, preserving the existing no-config heuristic mode.
snapshot_to_temp() {
  local path="$1" scope="$2" destination="$3"
  : > "$destination"
  file_exists_in_snapshot "$path" "$scope" || return 0
  file_snapshot "$path" "$scope" > "$destination"
}

# --- Authenticated verification receipt protocol --------------------------
#
# Phase A defines deterministic state identity and the provider-neutral data
# contract only. These helpers do not issue, persist, or trust a receipt. In
# particular, a caller-provided authentication result is meaningful only after
# a future gate obtains it from an eligible authority-separated provider.

verification_receipt_protocol_schema() {
  printf '1\n'
}

# The receipt cache and local working memory are never verification inputs.
# Their own validators remain responsible for completion claims and state.
verification_receipt_path_is_structurally_excluded() {
  case "$1" in
    .git|.git/*|.agent/verification|.agent/verification/*|\
    memory/agents.md|memory/plan.md|memory/progress.md|memory/verify.md|memory/gotchas.md) return 0 ;;
    *) return 1 ;;
  esac
}

verification_receipt_hash_algorithm() {
  printf 'sha256\n'
}

verification_receipt_sha256_stream() {
  local output
  if command -v sha256sum >/dev/null 2>&1; then
    output=$(sha256sum) || return 1
    printf '%s\n' "${output%% *}"
  elif command -v shasum >/dev/null 2>&1; then
    output=$(shasum -a 256) || return 1
    printf '%s\n' "${output%% *}"
  elif command -v openssl >/dev/null 2>&1; then
    output=$(openssl dgst -sha256) || return 1
    printf '%s\n' "${output##* }"
  else
    return 127
  fi
}

# Hashes a byte stream with the dependency-light SHA-256 implementation
# available on the host. The digest supplies deterministic identity, not
# authority; absence of a supported implementation fails identity construction.
verification_receipt_stream_fingerprint_json() {
  local algorithm value
  algorithm=$(verification_receipt_hash_algorithm) || return 1
  value=$(verification_receipt_sha256_stream) || return 1
  jq -cn --arg algorithm "$algorithm" --arg value "$value" \
    '{algorithm:$algorithm,value:$value}'
}

verification_receipt_json_fingerprint_json() {
  local value="$1" canonical
  canonical=$(printf '%s' "$value" | jq -cS . 2>/dev/null) || return 1
  printf '%s' "$canonical" | verification_receipt_stream_fingerprint_json
}

# Hash the raw target bytes of a symlink without following it. readlink writes
# one terminator newline; dd removes exactly that byte while preserving any
# newline that is part of the target itself.
verification_receipt_symlink_digest() {
  local path="$1" target_file content_file target_size digest
  target_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-link-target.XXXXXX") || return 1
  content_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-link-content.XXXXXX") || {
    rm -f "$target_file"
    return 1
  }
  if ! readlink "./$path" > "$target_file"; then
    rm -f "$target_file" "$content_file"
    return 1
  fi
  target_size=$(file_size "$target_file") || {
    rm -f "$target_file" "$content_file"
    return 1
  }
  if [ "$target_size" -lt 1 ]; then
    rm -f "$target_file" "$content_file"
    return 1
  fi
  if ! dd if="$target_file" of="$content_file" bs=1 count=$((target_size - 1)) 2>/dev/null; then
    rm -f "$target_file" "$content_file"
    return 1
  fi
  digest=$(verification_receipt_sha256_stream < "$content_file") || {
    rm -f "$target_file" "$content_file"
    return 1
  }
  rm -f "$target_file" "$content_file"
  printf '%s\n' "$digest"
}

verification_receipt_index_blob_digest() {
  local oid="$1" blob_file digest
  blob_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-index-blob.XXXXXX") || return 1
  if ! git cat-file blob "$oid" > "$blob_file"; then
    rm -f "$blob_file"
    return 1
  fi
  digest=$(verification_receipt_sha256_stream < "$blob_file") || {
    rm -f "$blob_file"
    return 1
  }
  rm -f "$blob_file"
  printf '%s\n' "$digest"
}

verification_receipt_index_state_json() {
  local path="$1" records_file record prefix mode="" oid="" digest="" stage="" count=0
  records_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-index-state.XXXXXX") || return 1
  if ! git --literal-pathspecs ls-files --stage -z -- "$path" > "$records_file"; then
    rm -f "$records_file"
    return 1
  fi
  while IFS= read -r -d '' record; do
    prefix=${record%%$'\t'*}
    read -r mode oid stage <<< "$prefix"
    count=$((count + 1))
  done < "$records_file"
  rm -f "$records_file"

  if [ "$count" -eq 0 ]; then
    jq -cn '{valid:true,state:"absent"}'
  elif [ "$count" -ne 1 ] || [ "$stage" != 0 ]; then
    jq -cn '{valid:false,state:"conflicted",error:"index contains unresolved stages"}'
  else
    case "$mode" in
      100644|100755) ;;
      120000) ;;
      160000)
        jq -cn --arg mode "$mode" --arg oid "$oid" \
          '{valid:false,state:"unsupported",mode:$mode,oid:$oid,error:"gitlinks are not supported by receipt protocol v1"}'
        return 0
        ;;
      *)
        jq -cn --arg mode "$mode" --arg oid "$oid" \
          '{valid:false,state:"unsupported",mode:$mode,oid:$oid,error:"unsupported index mode"}'
        return 0
        ;;
    esac
    digest=$(verification_receipt_index_blob_digest "$oid") || return 1
    jq -cn --arg mode "$mode" --arg oid "$oid" --arg digest "$digest" \
      '{valid:true,state:"present",mode:$mode,oid:$oid,digest:$digest}'
  fi
}

verification_receipt_worktree_state_json() {
  local path="$1" mode digest
  if [ -L "$path" ]; then
    digest=$(verification_receipt_symlink_digest "$path") || {
      jq -cn '{valid:false,state:"unsupported",error:"symlink target could not be hashed"}'
      return 0
    }
    jq -cn --arg digest "$digest" \
      '{valid:true,state:"present",kind:"symlink",mode:"120000",digest:$digest}'
  elif [ -f "$path" ]; then
    if [ -x "$path" ]; then mode=100755; else mode=100644; fi
    digest=$(verification_receipt_sha256_stream < "$path") || {
      jq -cn '{valid:false,state:"unreadable",error:"file content could not be hashed"}'
      return 0
    }
    jq -cn --arg mode "$mode" --arg digest "$digest" \
      '{valid:true,state:"present",kind:"file",mode:$mode,digest:$digest}'
  elif [ -e "$path" ]; then
    jq -cn '{valid:false,state:"unsupported",error:"special filesystem entries are not supported by receipt protocol v1"}'
  else
    jq -cn '{valid:true,state:"absent"}'
  fi
}

verification_receipt_manifest_entry_json() {
  local path="$1" scope="$2" index_state worktree_state
  index_state=$(verification_receipt_index_state_json "$path") || return 1
  if [ "$scope" = staged ]; then
    jq -cn --arg path "$path" --argjson index "$index_state" \
      '{valid:$index.valid,path:$path,index:$index}'
    return 0
  fi
  worktree_state=$(verification_receipt_worktree_state_json "$path") || return 1
  jq -cn --arg path "$path" --argjson index "$index_state" --argjson worktree "$worktree_state" \
    '{valid:($index.valid and $worktree.valid),path:$path,index:$index,worktree:$worktree}'
}

# verification_receipt_conversion_is_inert <paths-file>
#
# True only when Git applies no content conversion to any enumerated path, so
# a clean worktree file is byte-identical to its index blob. This is a proof
# obligation rather than a heuristic: any configured attribute or autocrlf
# mode makes it false and the caller rehashes every blob itself.
verification_receipt_conversion_is_inert() {
  local paths_file="$1" autocrlf
  autocrlf=$(git config --get core.autocrlf 2>/dev/null || printf 'false')
  case "$autocrlf" in true|input) return 1 ;; esac
  [ -s "$paths_file" ] || return 0
  git check-attr --stdin -z text eol crlf working-tree-encoding filter \
    < "$paths_file" 2>/dev/null \
    | tr '\000' '\n' \
    | awk 'NR % 3 == 0 && $0 != "unspecified" { bad = 1; exit } END { exit bad ? 1 : 0 }'
}

# verification_receipt_worktree_scan <paths-file> <records-out> <pairs-out> <digests-out>
#
# Classifies every path with shell builtins. Entries that need no content hash,
# and the rare names sha256sum would escape, are written complete to
# <records-out> as six NUL separated fields: path, state, kind, mode, digest,
# error. Ordinary names are written to <pairs-out> as NUL separated
# path/mode pairs and digested by a single batched sha256 pass into
# <digests-out>, which the assembly step joins by name.
verification_receipt_worktree_scan() {
  local paths_file="$1" records="$2" pairs="$3" digests="$4"
  local names path mode digest
  names=$(mktemp "${TMPDIR:-/tmp}/agent-md-wt-names.XXXXXX") || return 1
  : > "$records"; : > "$pairs"; : > "$digests"; : > "$names"

  while IFS= read -r -d '' path; do
    if [ -L "$path" ]; then
      if digest=$(verification_receipt_symlink_digest "$path"); then
        printf '%s\000present\000symlink\000120000\000%s\000\000' "$path" "$digest" >> "$records"
      else
        printf '%s\000unsupported\000symlink\000\000\000symlink target could not be hashed\000' "$path" >> "$records"
      fi
    elif [ -f "$path" ]; then
      if [ -x "$path" ]; then mode=100755; else mode=100644; fi
      case "$path" in
        *[\\]*|*$'\n'*)
          # sha256sum escapes these names, so they never enter the batch.
          if digest=$(verification_receipt_sha256_stream < "$path" 2>/dev/null); then
            printf '%s\000present\000file\000%s\000%s\000\000' "$path" "$mode" "$digest" >> "$records"
          else
            printf '%s\000unreadable\000file\000\000\000file content could not be hashed\000' "$path" >> "$records"
          fi
          ;;
        *)
          printf '%s\000%s\000' "$path" "$mode" >> "$pairs"
          printf '%s\000' "$path" >> "$names"
          ;;
      esac
    elif [ -e "$path" ]; then
      printf '%s\000unsupported\000special\000\000\000special filesystem entries are not supported by receipt protocol v1\000' "$path" >> "$records"
    else
      printf '%s\000absent\000\000\000\000\000' "$path" >> "$records"
    fi
  done < "$paths_file"

  if [ -s "$names" ]; then
    xargs -0 sha256sum -- < "$names" > "$digests" 2>/dev/null || :
  fi
  rm -f "$names"
  return 0
}

# verification_receipt_unique_paths <raw-in> <out>
# Collapses the HEAD/index/untracked union to one occurrence per path. jq owns
# the deduplication so unusual byte sequences in pathnames survive intact.
verification_receipt_unique_paths() {
  jq -Rsj '
    ([0] | implode) as $nul
    | split($nul) | map(select(length > 0)) | unique
    | map(. + $nul) | join("")
  ' < "$1" > "$2"
}

# verification_receipt_manifest_jq <mode> <scope> <head> <inert> <files...>
# One jq program serves both passes so the reuse rule cannot drift between
# planning which blobs still need reading and assembling the final manifest.
verification_receipt_manifest_jq() {
  local mode="$1" scope="$2" head="$3" inert="$4"
  local paths="$5" index="$6" records="$7" pairs="$8" shaout="$9" modified="${10}" resolved="${11}"
  jq -nj --arg mode "$mode" --arg scope "$scope" --arg head "$head" \
    --argjson schema "$(verification_receipt_protocol_schema)" --argjson inert "$inert" \
    --rawfile paths "$paths" --rawfile index "$index" --rawfile records "$records" \
    --rawfile pairs "$pairs" --rawfile shaout "$shaout" --rawfile modified "$modified" \
    --rawfile resolved "$resolved" '
    def nulsplit($s; $nul): if $s == "" then [] else ($s | split($nul) | map(select(length > 0))) end;
    def chunk($n): . as $a | [range(0; ($a | length); $n) | $a[.:. + $n]];
    ([0] | implode) as $nul
    | ([9] | implode) as $tab
    | ($shaout | split("\n") | map(select(length > 0))
        | map({key: .[66:], value: .[0:64]}) | from_entries) as $BATCH
    | ((if $records == "" then [] else ($records | split($nul)) end | chunk(6)
         | map(select(length == 6))
         | map({key: .[0], value: {state: .[1], kind: .[2], mode: .[3], digest: .[4], error: .[5]}}))
       + (if $pairs == "" then [] else ($pairs | split($nul)) end | chunk(2)
         | map(select(length == 2))
         | map(. as $p | {key: $p[0], value: (
             if ($BATCH[$p[0]] // "") == "" then
               {state: "unreadable", kind: "file", mode: "", digest: "", error: "file content could not be hashed"}
             else
               {state: "present", kind: "file", mode: $p[1], digest: $BATCH[$p[0]], error: ""}
             end)}))
       | from_entries) as $WT
    | (nulsplit($modified; $nul) | map({key: ., value: true}) | from_entries) as $MOD
    | (nulsplit($resolved; $nul) | chunk(2) | map(select(length == 2))
        | map({key: .[0], value: .[1]}) | from_entries) as $RESOLVED
    | (nulsplit($index; $nul) | map(
         (index($tab)) as $t
         | (.[0:$t] | split(" ")) as $f
         | {path: .[$t+1:], mode: $f[0], oid: $f[1], stage: $f[2]})
       | group_by(.path)
       | map({key: .[0].path, value: .}) | from_entries) as $IDX
    | def reusable($e):
        $inert
        and ($MOD[$e.path] != true)
        and (($WT[$e.path].state // "") == "present")
        and (($WT[$e.path].kind // "") == "file")
        and (($WT[$e.path].mode // "") == $e.mode)
        and (($WT[$e.path].digest // "") != "");
      def supported($m): $m == "100644" or $m == "100755" or $m == "120000";
      def needs_read: [ $IDX | to_entries[] | .value
          | select(length == 1) | .[0]
          | select(.stage == "0") | select(supported(.mode))
          | select(reusable(.) | not) | .oid ] | unique;
      def index_state($p):
        ($IDX[$p] // []) as $r
        | if ($r | length) == 0 then {valid: true, state: "absent"}
          elif ($r | length) != 1 or $r[0].stage != "0" then
            {valid: false, state: "conflicted", error: "index contains unresolved stages"}
          else $r[0] as $e
            | if $e.mode == "160000" then
                {valid: false, state: "unsupported", mode: $e.mode, oid: $e.oid,
                 error: "gitlinks are not supported by receipt protocol v1"}
              elif supported($e.mode) then
                {valid: true, state: "present", mode: $e.mode, oid: $e.oid,
                 digest: (if reusable($e) then $WT[$e.path].digest else $RESOLVED[$e.oid] end)}
              else
                {valid: false, state: "unsupported", mode: $e.mode, oid: $e.oid,
                 error: "unsupported index mode"}
              end
          end;
      def worktree_state($p):
        ($WT[$p] // {state: "absent"}) as $w
        | if $w.state == "absent" then {valid: true, state: "absent"}
          elif $w.state == "present" and $w.kind == "symlink" then
            {valid: true, state: "present", kind: "symlink", mode: "120000", digest: $w.digest}
          elif $w.state == "present" then
            {valid: true, state: "present", kind: "file", mode: $w.mode, digest: $w.digest}
          elif $w.state == "unreadable" then
            {valid: false, state: "unreadable", error: $w.error}
          else {valid: false, state: "unsupported", error: $w.error}
          end;
      if $mode == "plan" then
        (needs_read | map(. + $nul) | join(""))
      else
        (nulsplit($paths; $nul) | map(
           . as $p
           | index_state($p) as $ix
           | if $scope == "staged" then {valid: $ix.valid, path: $p, index: $ix}
             else worktree_state($p) as $wt
               | {valid: ($ix.valid and $wt.valid), path: $p, index: $ix, worktree: $wt}
             end)
         | sort_by(.path)) as $entries
        | {valid: ($entries | all(.valid == true)),
           schema: $schema,
           scope: $scope,
           head: (if $head == "" then null else $head end),
           exclusions: [".git/**", ".agent/verification/**", "memory/agents.md",
                        "memory/plan.md", "memory/progress.md", "memory/verify.md",
                        "memory/gotchas.md"],
           entries: $entries}
      end
  '
}

# verification_receipt_source_manifest_json [worktree|staged]
#
# HEAD supplies the factual base. The manifest enumerates the complete HEAD and
# index path sets (not only `git diff` output), plus non-ignored untracked files
# for worktree scope. This catches deletes, mode changes, staged/unstaged
# divergence, and assume-unchanged paths. JSON escaping plus canonical sorting
# provide unambiguous framing for unusual pathnames.
#
# Every Git query and every digest pass is batched, so process count is
# bounded by the number of stages rather than by the number of files. Blob
# contents are only re-read from the object database when Git cannot already
# prove the worktree file is byte-identical to the blob.
verification_receipt_source_manifest_json() {
  local scope="${1:-worktree}" head="" inert=false path oid digest
  local raw filtered paths index records pairs shaout modified resolved plan manifest
  local GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ATTR_NOSYSTEM=1
  export GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM GIT_ATTR_NOSYSTEM
  case "$scope" in
    worktree|staged) ;;
    *)
      jq -cn --arg scope "$scope" \
        '{valid:false,schema:1,scope:$scope,error:"receipt scope must be worktree or staged"}'
      return 0
      ;;
  esac
  if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    jq -cn --arg scope "$scope" \
      '{valid:false,schema:1,scope:$scope,error:"verification receipts require a Git worktree"}'
    return 0
  fi

  raw=$(mktemp "${TMPDIR:-/tmp}/agent-md-receipt-raw.XXXXXX") || return 1
  filtered=$(mktemp "${TMPDIR:-/tmp}/agent-md-receipt-filtered.XXXXXX") || return 1
  paths=$(mktemp "${TMPDIR:-/tmp}/agent-md-receipt-paths.XXXXXX") || return 1
  index=$(mktemp "${TMPDIR:-/tmp}/agent-md-receipt-index.XXXXXX") || return 1
  records=$(mktemp "${TMPDIR:-/tmp}/agent-md-receipt-records.XXXXXX") || return 1
  pairs=$(mktemp "${TMPDIR:-/tmp}/agent-md-receipt-pairs.XXXXXX") || return 1
  shaout=$(mktemp "${TMPDIR:-/tmp}/agent-md-receipt-sha.XXXXXX") || return 1
  modified=$(mktemp "${TMPDIR:-/tmp}/agent-md-receipt-modified.XXXXXX") || return 1
  resolved=$(mktemp "${TMPDIR:-/tmp}/agent-md-receipt-resolved.XXXXXX") || return 1
  plan=$(mktemp "${TMPDIR:-/tmp}/agent-md-receipt-plan.XXXXXX") || return 1
  # shellcheck disable=SC2064 # The paths are fixed at trap installation time.
  trap "rm -f '$raw' '$filtered' '$paths' '$index' '$records' '$pairs' '$shaout' '$modified' '$resolved' '$plan'" RETURN

  head=$(git rev-parse --verify HEAD 2>/dev/null || true)
  : > "$raw"
  if [ -n "$head" ]; then
    git ls-tree -r -z --name-only HEAD >> "$raw" || return 1
  fi
  git ls-files -z --cached >> "$raw" || return 1
  if [ "$scope" = worktree ]; then
    git ls-files -z --others --exclude-standard >> "$raw" || return 1
  fi

  : > "$filtered"
  while IFS= read -r -d '' path; do
    verification_receipt_path_is_structurally_excluded "$path" && continue
    printf '%s\000' "$path" >> "$filtered"
  done < "$raw"
  verification_receipt_unique_paths "$filtered" "$paths" || return 1

  git ls-files --stage -z > "$index" || return 1
  git diff-files -z --name-only > "$modified" 2>/dev/null || : > "$modified"
  if verification_receipt_conversion_is_inert "$paths"; then inert=true; fi
  verification_receipt_worktree_scan "$paths" "$records" "$pairs" "$shaout" || return 1

  verification_receipt_manifest_jq plan "$scope" "$head" "$inert" \
    "$paths" "$index" "$records" "$pairs" "$shaout" "$modified" "$resolved" > "$plan" || return 1

  : > "$resolved"
  while IFS= read -r -d '' oid; do
    digest=$(git cat-file blob "$oid" 2>/dev/null | verification_receipt_sha256_stream) || return 1
    [ -n "$digest" ] || return 1
    printf '%s\000%s\000' "$oid" "$digest" >> "$resolved"
  done < "$plan"

  manifest=$(verification_receipt_manifest_jq assemble "$scope" "$head" "$inert" \
    "$paths" "$index" "$records" "$pairs" "$shaout" "$modified" "$resolved") || return 1
  printf '%s\n' "$manifest"
}

verification_receipt_mechanism_manifest_json() {
  local scope="${1:-worktree}" files_file path entry files valid=false
  files_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-receipt-mechanism.XXXXXX") || return 1
  : > "$files_file"
  for path in \
    .claude/hooks/_lib.sh \
    .claude/hooks/stop-verify.sh \
    .agent-md/bin/verify.sh; do
    entry=$(verification_receipt_manifest_entry_json "$path" "$scope") || {
      rm -f "$files_file"
      return 1
    }
    printf '%s\n' "$entry" >> "$files_file"
  done
  files=$(jq -sc 'sort_by(.path)' "$files_file")
  rm -f "$files_file"
  if [ "$scope" = staged ]; then
    valid=$(printf '%s' "$files" | jq 'all(.[]; .valid and .index.state == "present")')
  else
    valid=$(printf '%s' "$files" | jq 'all(.[]; .valid and .worktree.state == "present")')
  fi
  jq -cn --argjson schema "$(verification_receipt_protocol_schema)" \
    --arg scope "$scope" --argjson valid "$valid" --argjson files "$files" \
    '{valid:$valid,schema:$schema,scope:$scope,files:$files}'
}

# Ordinary coverage is calculated separately from external authority. A valid
# local receipt can never satisfy the independent or approval arrays.
verification_receipt_requirements_json() {
  local contract="$1" control="$2"
  jq -cn --argjson contract "$contract" --argjson control "$control" '
    def ordinary_spec:
      {name,requirement,origin,command};
    ($control.effective.risk // null) as $risk
    | ([ $contract.checks[] |
          select(.name != "independent" and .name != "approval" and .requirement == "required") |
          ordinary_spec ] | sort_by(.name,.command,.origin,.requirement)) as $required
    | ([ $contract.checks[] |
          select((.name == "runtime" or .name == "smoke") and .origin != "not configured") |
          ordinary_spec ] | sort_by(.name,.command,.origin,.requirement)) as $runtime
    | {
        valid:($contract.valid == true and $control.valid == true),
        required:$required,
        any_of:(if (($risk == "medium" or $risk == "high" or $risk == "critical") and ($runtime | length) > 0)
                then [{name:"runtime-or-smoke",checks:$runtime}]
                else [] end),
        external:([if ($risk == "high" or $risk == "critical") then "independent" else empty end,
                   if ($risk == "critical" or
                       ($control.risk_downgrade == "pending" and $control.downgrade_authority == "approval"))
                   then "approval" else empty end] | unique)
      }
  '
}

verification_receipt_identity_json() {
  local scope="${1:-worktree}" source contract control mechanism requirements components
  local source_fingerprint contract_fingerprint control_fingerprint mechanism_fingerprint
  source=$(verification_receipt_source_manifest_json "$scope") || return 1
  contract=$(effective_verification_contract_json "$scope") || return 1
  control=$(effective_control_requirements_json "$scope") || return 1
  mechanism=$(verification_receipt_mechanism_manifest_json "$scope") || return 1
  requirements=$(verification_receipt_requirements_json "$contract" "$control") || return 1
  if [ "$(printf '%s' "$source" | jq -r '.valid')" != true ] \
    || [ "$(printf '%s' "$contract" | jq -r '.valid')" != true ] \
    || [ "$(printf '%s' "$control" | jq -r '.valid')" != true ] \
    || [ "$(printf '%s' "$mechanism" | jq -r '.valid')" != true ] \
    || [ "$(printf '%s' "$requirements" | jq -r '.valid')" != true ]; then
    # The component manifests reach megabytes in a large repository, which is
    # past ARG_MAX for a command line, so they are handed to jq as files.
    components=$(mktemp "${TMPDIR:-/tmp}/agent-md-receipt-components.XXXXXX") || return 1
    printf '%s\n%s\n%s\n%s\n' "$source" "$contract" "$control" "$mechanism" > "$components"
    jq -cn --argjson schema "$(verification_receipt_protocol_schema)" --arg scope "$scope" \
      --slurpfile components "$components" \
      '{valid:false,schema:$schema,scope:$scope,error:"current verification identity is invalid",
        components:{source:$components[0],contract:$components[1],
                    control:$components[2],mechanism:$components[3]}}'
    rm -f "$components"
    return 0
  fi
  source_fingerprint=$(verification_receipt_json_fingerprint_json "$source") || return 1
  contract_fingerprint=$(verification_receipt_json_fingerprint_json "$contract") || return 1
  control_fingerprint=$(verification_receipt_json_fingerprint_json "$control") || return 1
  mechanism_fingerprint=$(verification_receipt_json_fingerprint_json "$mechanism") || return 1
  jq -cn --argjson schema "$(verification_receipt_protocol_schema)" --arg scope "$scope" \
    --argjson source "$source_fingerprint" --argjson contract "$contract_fingerprint" \
    --argjson control "$control_fingerprint" --argjson mechanism "$mechanism_fingerprint" \
    --argjson requirements "$requirements" '
      {valid:true,schema:$schema,scope:$scope,
       fingerprints:{source:$source,contract:$contract,control:$control,mechanism:$mechanism},
       requirements:$requirements}
    '
}

# Phase A shipped a prototype receipt validator here. It is gone.
#
# It described a different artefact from the one the authority actually issues:
# a string sequence instead of a number, an issuer string instead of a key, a
# literal command in each check instead of the command identity, and a
# pass/warn/fail result. Nothing in the product ever called it, and keeping it
# would have left two receipt protocols with two acceptance paths, one of which
# no issuer could satisfy and no validator enforced.
#
# The semantics it carried are the ones that survived: the four fingerprints,
# the effective requirements (required, any_of, external) and the coverage rule
# that a receipt never satisfies independent verification or human approval.
# Those live in verification_receipt_requirements_json and the manifest
# producers above, which the authority vendors verbatim and the parity suite
# holds to this core byte for byte.
#
# Deciding whether a receipt may be reused is now one program,
# examples/local-issuer/receipt-verify.sh, which runs unprivileged, verifies
# the signature, asks the authority state what is current and revalidates the
# live workspace. A caller consumes its structured result; it does not
# reimplement any of this.

risk_rank() {
  case "$1" in
    low) printf '1\n' ;;
    medium) printf '2\n' ;;
    high) printf '3\n' ;;
    critical) printf '4\n' ;;
    *) printf '0\n' ;;
  esac
}

stricter_risk() {
  local first="${1:-}" second="${2:-}"
  if [ "$(risk_rank "$first")" -ge "$(risk_rank "$second")" ]; then
    printf '%s\n' "$first"
  else
    printf '%s\n' "$second"
  fi
}

# project_control_json_from_content <toml>
# Parses only the root-level schema and risk fields intentionally exposed by
# .project-control.toml. This is not a general TOML parser.
project_control_json_from_content() {
  local content="$1" parsed valid schema risk error
  parsed=$(printf '%s\n' "$content" | awk '
    function trim(value) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      return value
    }
    function fail(message) {
      if (error == "") error = message
    }
    /^[[:space:]]*($|#)/ { next }
    {
      line = $0
      sub(/[[:space:]]*#.*$/, "", line)
      if (line ~ /^[[:space:]]*schema[[:space:]]*=/) {
        schema_count++
        value = line
        sub(/^[[:space:]]*schema[[:space:]]*=[[:space:]]*/, "", value)
        schema = trim(value)
      } else if (line ~ /^[[:space:]]*risk[[:space:]]*=/) {
        risk_count++
        value = line
        sub(/^[[:space:]]*risk[[:space:]]*=[[:space:]]*/, "", value)
        value = trim(value)
        if (value ~ /^"[^"]*"$/ || value ~ /^\047[^\047]*\047$/) {
          risk = substr(value, 2, length(value) - 2)
        } else {
          fail("risk must be a quoted string")
        }
      } else {
        fail("only schema and risk are allowed")
      }
    }
    END {
      if (schema_count != 1 || schema != "1") fail("schema must occur exactly once with value 1")
      if (risk_count != 1) fail("risk must occur exactly once")
      if (risk !~ /^(low|medium|high|critical)$/) fail("risk must be low, medium, high, or critical")
      if (error == "") print "ok\t" schema "\t" risk
      else print "error\t\t\t" error
    }
  ')
  valid=${parsed%%$'\t'*}
  if [ "$valid" = ok ]; then
    schema=$(printf '%s' "$parsed" | cut -f2)
    risk=$(printf '%s' "$parsed" | cut -f3)
    jq -cn --arg risk "$risk" --argjson schema "$schema" \
      '{valid:true, schema:$schema, risk:$risk}'
  else
    error=$(printf '%s' "$parsed" | cut -f4-)
    jq -cn --arg error "$error" \
      '{valid:false, schema:null, risk:null, error:$error}'
  fi
}

# stat_mtime <path> — portable mtime in epoch seconds (Linux + macOS).
stat_mtime() {
  stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null
}

# file_size <path> — portable byte size (Linux + macOS).
file_size() {
  stat -c %s "$1" 2>/dev/null || stat -f %z "$1" 2>/dev/null
}

# policy_result_json <status> <severity> <code> <message> <suggestion> [paths]
# Builds the small internal result contract shared by agent-md controls.
# Paths are newline-delimited so filenames containing spaces remain intact.
# Hook wrappers translate this result to each host's existing JSON shape.
policy_result_json() {
  local result_status="$1" severity="$2" code="$3" message="$4"
  local suggestion="$5" paths="${6:-}" paths_json
  paths_json=$(printf '%s' "$paths" | jq -Rsc 'split("\n") | map(select(length > 0))')
  jq -cn \
    --arg status "$result_status" \
    --arg severity "$severity" \
    --arg code "$code" \
    --arg message "$message" \
    --arg suggestion "$suggestion" \
    --argjson paths "$paths_json" '
      {
        status: $status,
        severity: $severity,
        code: $code,
        message: $message,
        suggestion: $suggestion
      } + if ($paths | length) > 0 then {paths: $paths} else {} end
    '
}

# diagnostic_language
# Resolves the user's environment preference without changing structured results.
# Only the explicitly supported presentation languages are returned.
diagnostic_language() {
  local requested normalized
  requested=${CODING_AGENT_CONTROL_LANG-}
  [ -n "$requested" ] || requested=${LC_ALL-}
  [ -n "$requested" ] || requested=${LC_MESSAGES-}
  [ -n "$requested" ] || requested=${LANG-}
  [ -n "$requested" ] || requested=en

  normalized=${requested%%@*}
  normalized=${normalized%%.*}
  normalized=$(printf '%s' "$normalized" | tr '[:upper:]_' '[:lower:]-')
  case "$normalized" in
    pt|pt-br) printf 'pt-BR\n' ;;
    en|en-us) printf 'en\n' ;;
    *) printf 'en\n' ;;
  esac
}

diagnostic_label() {
  local language="$1" label="$2"
  case "$language:$label" in
    pt-BR:problem) printf 'Problema\n' ;;
    pt-BR:impact) printf 'Impacto\n' ;;
    pt-BR:action) printf 'Ação\n' ;;
    pt-BR:related-files) printf 'Arquivos relacionados\n' ;;
    *:problem) printf 'Problem\n' ;;
    *:impact) printf 'Impact\n' ;;
    *:action) printf 'Action\n' ;;
    *:related-files) printf 'Related files\n' ;;
  esac
}

diagnostic_related_paths_human() {
  local result="$1" language="$2" path_count remaining path
  path_count=$(printf '%s' "$result" | jq '(.paths // []) | length')
  [ "$path_count" -gt 0 ] || return 0

  printf '\n%s:\n' "$(diagnostic_label "$language" related-files)"
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    printf '  %s\n' "$path"
  done < <(printf '%s' "$result" | jq -r '(.paths // [])[0:3][]')

  if [ "$path_count" -gt 3 ]; then
    remaining=$((path_count - 3))
    if [ "$language" = pt-BR ]; then
      printf '  +%s arquivos relacionados\n' "$remaining"
    else
      printf '  +%s related files\n' "$remaining"
    fi
  fi
}

risk_diagnostic_human_message() {
  local result="$1" language="$2" severity code risk current_status result_status
  local migration_signal problem impact action
  severity=$(printf '%s' "$result" | jq -r '.severity | ascii_upcase')
  code=$(printf '%s' "$result" | jq -r '.code')
  risk=$(printf '%s' "$result" | jq -r '.risk // "not declared"')
  current_status=$(printf '%s' "$result" | jq -r '.current_status // "absent"')
  result_status=$(printf '%s' "$result" | jq -r '.status')
  migration_signal=$(printf '%s' "$result" | jq -r \
    '(.observed_signals // []) | index("migration") != null')

  case "$code:$language" in
    RISK_POSSIBLY_UNDERRATED:pt-BR)
      if [ "$migration_signal" = true ]; then
        problem="Foram detectados indícios de alterações relacionadas a migração/schema enquanto o Risk declarado está como ${risk}."
      else
        problem="Foram detectados indícios de alterações potencialmente sensíveis enquanto o Risk declarado está como ${risk}."
      fi
      impact="Aviso de revisão apenas. O Risk declarado e os requisitos de verificação não foram alterados automaticamente."
      action="Revise se Risk ${risk} continua adequado."
      ;;
    RISK_POSSIBLY_UNDERRATED:*)
      if [ "$migration_signal" = true ]; then
        problem="Changes associated with migration/schema-sensitive behavior were detected while the declared Risk is ${risk}."
      else
        problem="Potentially sensitive changes were detected while the declared Risk is ${risk}."
      fi
      impact="Advisory review only. The declared Risk and verification requirements were not changed automatically."
      action="Review whether Risk ${risk} is still appropriate."
      ;;
    RISK_RUNTIME_EVIDENCE_REQUIRED:pt-BR)
      if [ "$result_status" = fail ]; then
        problem="A verificação runtime ou smoke foi declarada aplicável para Risk ${risk}, mas nenhum check válido passou."
        impact="A conclusão está bloqueada até que a evidência runtime ou smoke obrigatória passe."
        action="Corrija e execute novamente o check verify.runtime ou verify.smoke configurado antes de concluir a tarefa."
      else
        problem="A tarefa está em ${current_status} com Risk ${risk}, mas nenhum check runtime ou smoke declara se evidência executável em runtime se aplica."
        impact="Aviso apenas. Lint e testes podem ter passado; este aviso não bloqueia a conclusão."
        action="Se a mudança afetou comportamento em runtime, considere declarar verify.runtime ou verify.smoke. Se não houver uma evidência executável apropriada, nenhuma ação automática é necessária."
      fi
      ;;
    RISK_RUNTIME_EVIDENCE_REQUIRED:*)
      if [ "$result_status" = fail ]; then
        problem="Runtime or smoke verification was declared applicable for Risk ${risk}, but no valid check passed."
        impact="Completion is blocked until the required runtime or smoke evidence passes."
        action="Fix and rerun the configured verify.runtime or verify.smoke check before completing the task."
      else
        problem="The task is ${current_status} with Risk ${risk}, but no runtime or smoke check declares whether executable runtime evidence applies."
        impact="Advisory only. Lint and tests may have passed; completion is not blocked by this warning."
        action="If the change affects runtime behavior, consider declaring verify.runtime or verify.smoke. If no executable runtime evidence is appropriate, no automatic action is required."
      fi
      ;;
  esac

  # Compatibility debt: structured missing_requirement="risk" is semantically
  # inaccurate and remains temporarily for compatibility. Presentation must not
  # describe an existing Risk declaration as missing.
  printf '[%s %s]\n\n' "$severity" "$code"
  printf '%s:\n%s\n' "$(diagnostic_label "$language" problem)" "$problem"
  printf '\n%s:\n%s\n' "$(diagnostic_label "$language" impact)" "$impact"
  printf '\n%s:\n%s\n' "$(diagnostic_label "$language" action)" "$action"

  diagnostic_related_paths_human "$result" "$language"
}

default_policy_human_message() {
  local result="$1" result_status severity code message suggestion paths rendered
  local risk current_status signals missing_requirement
  severity=$(printf '%s' "$result" | jq -r '.severity | ascii_upcase')
  code=$(printf '%s' "$result" | jq -r '.code')
  message=$(printf '%s' "$result" | jq -r '.message')
  suggestion=$(printf '%s' "$result" | jq -r '.suggestion // empty')
  paths=$(printf '%s' "$result" | jq -r '(.paths // []) | join(", ")')
  risk=$(printf '%s' "$result" | jq -r '.risk // empty')
  current_status=$(printf '%s' "$result" | jq -r '.current_status // empty')
  signals=$(printf '%s' "$result" | jq -r '(.observed_signals // []) | join(", ")')
  missing_requirement=$(printf '%s' "$result" | jq -r '.missing_requirement // empty')
  result_status=$(printf '%s' "$result" | jq -r '.status')

  rendered="[${severity} ${code}] ${message}"
  [ -z "$risk" ] || rendered="${rendered} Risk: ${risk}."
  [ -z "$current_status" ] || rendered="${rendered} Current status: ${current_status}."
  [ -z "$signals" ] || rendered="${rendered} Signals: ${signals}."
  if [ "$result_status" != pass ] && [ -n "$missing_requirement" ]; then
    rendered="${rendered} Missing: ${missing_requirement}."
  fi
  [ -z "$paths" ] || rendered="${rendered} Paths: ${paths}."
  [ -z "$suggestion" ] || rendered="${rendered} Recovery: ${suggestion}"
  printf '%s\n' "$rendered"
}

# policy_human_message <policy-result-json>
# Keeps hook output readable while exposing stable severity/code tokens. Locale
# affects only the presentation of explicitly supported diagnostics.
policy_human_message() {
  local result="$1" code
  code=$(printf '%s' "$result" | jq -r '.code')
  case "$code" in
    RISK_POSSIBLY_UNDERRATED|RISK_RUNTIME_EVIDENCE_REQUIRED)
      risk_diagnostic_human_message "$result" "$(diagnostic_language)"
      ;;
    *)
      default_policy_human_message "$result"
      ;;
  esac
}

# --- Stop-hook input contract -------------------------------------------
#
# Claude Code sends one JSON object on stdin for Stop and SubagentStop.
# Two fields matter to these policies:
#
#   stop_hook_active  true when this stop attempt follows an earlier one
#                     that a hook already answered in the same cycle.
#   hook_event_name   "Stop" or "SubagentStop".
#
# stop_hook_active is not evidence and never releases enforcement. A
# required check that still fails, invalid enforcement configuration, an
# operational-state violation, or missing Risk evidence blocks on every
# attempt, retry or not. What the flag does tell us is that the agent has
# already received this cycle's advisory context once. Advisory context
# carries no decision the agent can satisfy, so repeating it cannot change
# the outcome and only feeds the agent back into another turn. That is the
# loop this contract removes, without a retry counter and without relying
# on the host's consecutive-block cap.

# hook_input_is_retry <raw-stdin>
# True when the payload is an object whose stop_hook_active is exactly
# true. Malformed, empty, or absent input reads as a first attempt: the
# fail-safe direction is one extra advisory message, never a suppressed
# block.
hook_input_is_retry() {
  local raw="${1:-}"
  [ -n "$raw" ] || return 1
  printf '%s' "$raw" | jq -e 'type == "object" and .stop_hook_active == true' >/dev/null 2>&1
}

# hook_input_stop_event <raw-stdin>
# Echoes back the stop event we were invoked for so hookSpecificOutput
# names the right event. Anything unrecognized falls back to Stop.
hook_input_stop_event() {
  local raw="${1:-}" name
  name=$(printf '%s' "$raw" | jq -r 'if type == "object" then (.hook_event_name // empty) else empty end' 2>/dev/null || true)
  case "$name" in
    Stop|SubagentStop) printf '%s\n' "$name" ;;
    *) printf 'Stop\n' ;;
  esac
}

# emit_stop_block <reason>
# Blocking decisions are unconditional. They never consult stop_hook_active.
emit_stop_block() {
  jq -n --arg r "$1" '{decision: "block", reason: $r}'
}

# emit_stop_advisory <raw-stdin> <message>
# Emits non-blocking context once per stop cycle and stays silent on a
# retry, so advisory text cannot restart the agent indefinitely.
emit_stop_advisory() {
  local raw="$1" message="$2" event
  hook_input_is_retry "$raw" && return 0
  event=$(hook_input_stop_event "$raw")
  jq -n --arg e "$event" --arg m "$message" \
    '{hookSpecificOutput: {hookEventName: $e, additionalContext: $m}}'
}

# --- Blocked-task handoff ------------------------------------------------
#
# A finish attempt is not always a completion claim. A task the agent cannot
# finish is handed to the human through a checkpoint in memory/progress.md:
# Status: blocked, the Task, at least one concrete ## Blockers item and at
# least one ## Next item naming the pending work and what resumes it. Such a
# stop claims nothing, so it runs no verification and produces no completion,
# commit, Risk or receipt evidence; done, verify.sh and pre-commit keep their
# contracts. Anything short of that checkpoint is not a handoff and receives
# the ordinary completion evaluation. The checks are structural only.

# stop_handoff_checkpoint_json <progress-content>
stop_handoff_checkpoint_json() {
  local content="$1" progress_status invalid counts
  progress_status=$(progress_status_from_content "$content")
  if [ "$progress_status" != blocked ]; then
    jq -cn --arg status "$progress_status" '{status:$status,handoff:false,problems:[]}'
    return 0
  fi
  invalid=$(validate_progress_content "$content") && invalid=""
  counts=$(printf '%s\n' "$content" | awk '
    /^<!--/ { if ($0 !~ /-->/) in_comment = 1; next }
    in_comment { if ($0 ~ /-->/) in_comment = 0; next }
    /^## / { section = substr($0, 4); next }
    section == "Current" && /^Task:/ {
      task = substr($0, 6); gsub(/^[[:space:]]+|[[:space:]]+$/, "", task)
    }
    section == "Blockers" && /^- [^[:space:]]/ { blockers++ }
    section == "Next" && /^- [^[:space:]]/ { pending++ }
    END { printf "%d\t%d\t%s\n", blockers, pending, task }
  ')
  jq -cn --arg invalid "$invalid" --arg counts "$counts" --arg later "$(stop_handoff_later_paths)" '
    ($counts | split("\t")) as $c |
    ($c[0] | tonumber) as $blockers | ($c[1] | tonumber) as $pending |
    ([ (if $invalid != "" then "progress.md is not valid: \($invalid)" else empty end),
       (if $blockers == 0 then "## Blockers names no concrete blocker" else empty end),
       (if $pending == 0 then "## Next names no pending work or resume condition" else empty end),
       (if $later != "" then "relevant work changed after the checkpoint was written (\($later)); update progress.md to describe it" else empty end)
     ]) as $problems |
    {status:"blocked", handoff:($problems | length == 0), task:($c[2] // ""),
     blockers:$blockers, next:$pending, problems:$problems}'
}

# stop_handoff_later_paths — operationally relevant worktree changes newer than
# memory/progress.md (the first three, comma separated). A checkpoint written
# before later work does not describe the state it hands over. A policy that
# cannot be read reports itself, so it never counts as current.
# Ceiling: uncommitted, existing files whose mtime is later by at least one
# second; committed work, deletions and time-preserving moves are not seen.
# Revisit when: a stale handoff hides work a human then misses.
stop_handoff_later_paths() {
  local progress_mtime file file_mtime later="" found=0
  progress_mtime=$(stat_mtime memory/progress.md) || return 0
  if ! load_effective_state_globs worktree >/dev/null 2>&1; then
    printf 'state policy unreadable'
    return 0
  fi
  while IFS= read -r file; do
    if [ -z "$file" ] || [ ! -e "$file" ]; then continue; fi
    file_mtime=$(stat_mtime "$file") || continue
    [ "$file_mtime" -gt "$progress_mtime" ] || continue
    later="${later}${later:+, }${file}"
    found=$((found + 1))
    [ "$found" -lt 3 ] || break
  done < <(changed_files worktree | filter_effectively_relevant_files)
  printf '%s' "$later"
}

# stop_handoff_message <checkpoint-json>
stop_handoff_message() {
  local checkpoint="$1" message
  message=$(printf '%s' "$checkpoint" | jq -r '
    "Task \"\(.task)\" is handed to the human as blocked with \(.blockers) blocker(s) and \(.next) next step(s). This stop is not a completion claim: no verification ran, and no completion, commit, Risk or receipt evidence was produced."')
  policy_human_message "$(policy_result_json pass info STOP_HANDOFF_BLOCKED "$message" \
    "Resume by setting Status: active; completion still requires Status: done and passing verification." \
    memory/progress.md)"
}

# stop_handoff_hint <checkpoint-json>
# Explains the recovery path without treating a failed check as completion.
stop_handoff_hint() {
  local checkpoint="$1" problems
  if [ "$(printf '%s' "$checkpoint" | jq -r '.status')" != blocked ]; then
    printf '\n\n%s' "$(policy_human_message "$(policy_result_json warn warning STOP_HANDOFF_AVAILABLE \
      "Do not repeat the same Stop attempt without resolving the failure or recording a real blocked handoff." \
      "If the failure cannot be resolved within the authorized task, update memory/progress.md with Status: blocked, the actual Task, the concrete failure under ## Blockers, and pending work and resume condition under ## Next. Report the task as blocked, not done. Preserve unrelated work and receipts." \
      memory/progress.md)")"
    return 0
  fi
  problems=$(printf '%s' "$checkpoint" | jq -r '.problems | join("; ")')
  [ -n "$problems" ] || return 0
  printf '\n\n%s' "$(policy_human_message "$(policy_result_json warn warning STOP_HANDOFF_INCOMPLETE \
    "Status is blocked, but this is not a handoff checkpoint: ${problems}." \
    "To hand the task to the human, record the concrete blocker under ## Blockers and the pending work and resume condition under ## Next; otherwise keep working." \
    memory/progress.md)")"
}

# detect_pm — prints the detected Node package manager based on lockfile,
# or nothing. Order: pnpm > yarn > bun > npm > (nothing).
detect_pm() {
  if   [ -f "pnpm-lock.yaml" ];                       then echo pnpm
  elif [ -f "yarn.lock" ];                            then echo yarn
  elif [ -f "bun.lockb" ] || [ -f "bun.lock" ];       then echo bun
  elif [ -f "package-lock.json" ] || [ -f "package.json" ]; then echo npm
  fi
}

# npm_test_cmd — prints the test-runner invocation for the detected PM,
# or nothing if no JS project was detected.
npm_test_cmd() {
  case "$(detect_pm)" in
    pnpm) echo "pnpm test --silent" ;;
    yarn) echo "yarn test --silent" ;;
    bun)  echo "bun test" ;;
    npm)  echo "npm test --silent" ;;
    *)    echo "" ;;
  esac
}

# has_npm_test_script — returns 0 if package.json declares a real test script.
has_npm_test_script() {
  [ -f "package.json" ] || return 1
  local t
  t=$(jq -r '.scripts.test // empty' package.json 2>/dev/null)
  [ -n "$t" ] && [ "$t" != 'echo "Error: no test specified" && exit 1' ]
}

verification_check_names() {
  printf '%s\n' typecheck lint test integration smoke runtime independent approval
}

# infer_verification_command <check>
# Heuristics are deliberately small and observable. Explicit [verify]
# commands always win. Empty output means no fallback was detected.
infer_verification_command() {
  local check="$1" npm_command
  case "$check" in
    typecheck)
      if [ -f tsconfig.json ]; then
        printf '%s\n' 'npx --no-install tsc --noEmit'
      elif [ -f mypy.ini ] || grep -q '\[tool.mypy\]' pyproject.toml 2>/dev/null; then
        printf '%s\n' 'mypy .'
      elif [ -f Cargo.toml ]; then
        printf '%s\n' 'cargo check'
      fi
      ;;
    lint)
      if compgen -G '.eslintrc*' >/dev/null || compgen -G 'eslint.config.*' >/dev/null; then
        printf '%s\n' 'npx --no-install eslint .'
      elif [ -f ruff.toml ] || [ -f .ruff.toml ] \
        || grep -q '\[tool.ruff' pyproject.toml 2>/dev/null; then
        printf '%s\n' 'ruff check .'
      fi
      ;;
    test)
      npm_command=$(npm_test_cmd)
      if [ -n "$npm_command" ] && has_npm_test_script; then
        printf '%s\n' "$npm_command"
      elif [ -f pytest.ini ] || grep -q '\[tool.pytest' pyproject.toml 2>/dev/null; then
        printf '%s\n' 'pytest --tb=short -q'
      elif [ -f Cargo.toml ]; then
        printf '%s\n' 'cargo test'
      fi
      ;;
  esac
}

verification_invalid_contract_json() {
  local message="$1" suggestion="${2:-Fix agent-md.toml before running verification.}"
  local result
  result=$(policy_result_json fail error CONFIG_INVALID "$message" "$suggestion")
  jq -cn --argjson error "$result" '{valid:false, checks:[], error:$error}'
}

# verification_contract_json [config] [label]
# label names the snapshot in diagnostics (default: config).
# Resolves the complete, deterministic contract without executing checks.
# The intentionally small schema uses only existing scalar/string-array
# parser support:
#   [verify] <check> = "command"
#   [verify.policy] required = ["lint", "test"]
#   [verify.policy] timeout_seconds = 300
#   [verify.policy] total_timeout_seconds = 420
# Without `required`, resolved checks retain the legacy required behavior.
verification_contract_json() {
  local config="${1:-$(toml_path)}" label="${2:-${1:-$(toml_path)}}" toml_error
  local required_values required_status
  local required_declared=0 timeout_value="" total_timeout_value="" check_names check command origin requirement
  local seen_required="" value trusted_values trusted_status trusted_files
  local capability_values capability_status capabilities
  local check_args=()
  local preparation='null' preparation_command="" preparation_timeout="" preparation_provider=""
  local toml_cache_file toml_cache_records toml_cache_status
  toml_document_cache "$config"

  if ! toml_error=$(toml_validate "$config"); then
    verification_invalid_contract_json \
      "Invalid ${label}: ${toml_error}." \
      "Fix ${label} so every line is valid TOML in the supported subset; no part of an invalid policy is applied."
    return 0
  fi

  required_values=$(read_toml_array "$config" verify.policy required)
  required_status=$?
  case "$required_status" in
    0) required_declared=1 ;;
    1) required_values="" ;;
    *)
      verification_invalid_contract_json \
        "Invalid ${label}: verify.policy.required must be an array of quoted check names."
      return 0
      ;;
  esac

  while IFS= read -r value; do
    [ -n "$value" ] || continue
    case "$value" in
      typecheck|lint|test|integration|smoke|runtime) ;;
      *)
        verification_invalid_contract_json \
          "Invalid ${label}: unknown required verification check '${value}'."
        return 0
        ;;
    esac
    if printf '%s\n' "$seen_required" | grep -qxF "$value"; then
      verification_invalid_contract_json \
        "Invalid ${label}: required verification check '${value}' is duplicated."
      return 0
    fi
    if [ -n "$seen_required" ]; then
      seen_required="${seen_required}
${value}"
    else
      seen_required="$value"
    fi
  done <<EOF
$required_values
EOF

  if toml_key_present "$config" verify.policy timeout_seconds; then
    timeout_value=$(read_toml "$config" verify.policy timeout_seconds)
    case "$timeout_value" in
      ''|*[!0-9]*|0)
        verification_invalid_contract_json \
          "Invalid ${label}: verify.policy.timeout_seconds must be a positive integer."
        return 0
        ;;
    esac
  fi

  if toml_key_present "$config" verify.policy total_timeout_seconds; then
    total_timeout_value=$(read_toml "$config" verify.policy total_timeout_seconds)
    case "$total_timeout_value" in
      ''|*[!0-9]*|0)
        verification_invalid_contract_json \
          "Invalid ${label}: verify.policy.total_timeout_seconds must be a positive integer."
        return 0
        ;;
    esac
  fi

  if toml_key_present "$config" verify.preparation command \
    || toml_key_present "$config" verify.preparation timeout_seconds \
    || toml_key_present "$config" verify.preparation provider; then
    preparation_command=$(read_toml "$config" verify.preparation command)
    preparation_timeout=$(read_toml "$config" verify.preparation timeout_seconds)
    preparation_provider=$(read_toml "$config" verify.preparation provider)
    case "$preparation_timeout" in
      ''|*[!0-9]*|0)
        verification_invalid_contract_json \
          "Invalid ${label}: verify.preparation.timeout_seconds must be a positive integer."
        return 0 ;;
    esac
    if [ -z "$preparation_command" ] || [ -z "$preparation_provider" ] \
      || ! bash -n -c "$preparation_command" >/dev/null 2>&1; then
      verification_invalid_contract_json \
        "Invalid ${label}: verify.preparation requires a provider and a valid nonempty command."
      return 0
    fi
    preparation=$(jq -cn --arg provider "$preparation_provider" \
      --arg command "$preparation_command" --argjson timeout "$preparation_timeout" \
      '{provider:$provider,command:$command,timeout_seconds:$timeout}')
    if [ -n "$total_timeout_value" ] \
      && [ "$preparation_timeout" -gt "$total_timeout_value" ]; then
      verification_invalid_contract_json \
        "Invalid ${label}: preparation timeout exceeds the total evaluation budget."
      return 0
    fi
  fi

  check_names=$(verification_check_names)
  while IFS= read -r check; do
    command=""
    origin="not configured"
    trusted_files='[]'
    capabilities='[]'
    if toml_key_present "$config" verify "$check"; then
      command=$(read_toml "$config" verify "$check")
      if [ -z "$command" ]; then
        verification_invalid_contract_json \
          "Invalid ${label}: verify.${check} is configured with an empty command."
        return 0
      fi
      if ! bash -n -c "$command" >/dev/null 2>&1; then
        verification_invalid_contract_json \
          "Invalid ${label}: verify.${check} is not valid shell syntax."
        return 0
      fi
      origin="configured"
    else
      command=$(infer_verification_command "$check")
      [ -z "$command" ] || origin="inferred"
    fi

    if [ "$check" = independent ] || [ "$check" = approval ]; then
      requirement="conditional"
      trusted_values=$(read_toml_array "$config" verify.attestation "${check}_files")
      trusted_status=$?
      case "$trusted_status" in
        0)
          while IFS= read -r value; do
            [ -n "$value" ] || continue
            case "$value" in
              /*|..|../*|*/../*|*/..)
                verification_invalid_contract_json \
                  "Invalid ${label}: verify.attestation.${check}_files must contain repository-relative paths without traversal."
                return 0
                ;;
            esac
            if printf '%s' "$trusted_files" | jq -e --arg value "$value" 'index($value) != null' >/dev/null; then
              verification_invalid_contract_json \
                "Invalid ${label}: trusted attestation file '${value}' is duplicated for ${check}."
              return 0
            fi
            trusted_files=$(printf '%s' "$trusted_files" | jq -c --arg value "$value" '. + [$value]')
          done <<EOF
$trusted_values
EOF
          ;;
        1) ;;
        *)
          verification_invalid_contract_json \
            "Invalid ${label}: verify.attestation.${check}_files must be an array of quoted repository-relative paths."
          return 0
          ;;
      esac

      capability_values=$(read_toml_array "$config" verify.attestation "${check}_capabilities")
      capability_status=$?
      case "$capability_status" in
        0)
          if [ "$origin" != configured ]; then
            verification_invalid_contract_json \
              "Invalid ${label}: verify.attestation.${check}_capabilities requires verify.${check}."
            return 0
          fi
          while IFS= read -r value; do
            [ -n "$value" ] || continue
            if ! printf '%s\n' "$value" | grep -Eq '^[A-Za-z0-9][A-Za-z0-9._+-]*$'; then
              verification_invalid_contract_json \
                "Invalid ${label}: verify.attestation.${check}_capabilities must contain literal command names, not paths or shell expressions."
              return 0
            fi
            if printf '%s' "$capabilities" | jq -e --arg value "$value" 'index($value) != null' >/dev/null; then
              verification_invalid_contract_json \
                "Invalid ${label}: attestation capability '${value}' is duplicated for ${check}."
              return 0
            fi
            capabilities=$(printf '%s' "$capabilities" | jq -c --arg value "$value" '. + [$value]')
          done <<EOF
$capability_values
EOF
          ;;
        1) ;;
        *)
          verification_invalid_contract_json \
            "Invalid ${label}: verify.attestation.${check}_capabilities must be an array of quoted command names."
          return 0
          ;;
      esac
    elif [ "$required_declared" -eq 1 ]; then
      if printf '%s\n' "$required_values" | grep -qxF "$check"; then
        requirement="required"
      else
        requirement="optional"
      fi
    elif [ "$origin" = "not configured" ]; then
      requirement="optional"
    else
      requirement="required"
    fi

    check_args+=(
      --arg "${check}_requirement" "$requirement"
      --arg "${check}_origin" "$origin"
      --arg "${check}_command" "$command"
      --argjson "${check}_trusted_files" "$trusted_files"
      --argjson "${check}_capabilities" "$capabilities"
    )
  done <<EOF
$check_names
EOF

  jq -cn \
    "${check_args[@]}" \
    --arg check_names "$check_names" \
    --argjson preparation "$preparation" \
    --arg timeout "$timeout_value" \
    --arg total_timeout "$total_timeout_value" \
    --arg mode "$(if [ "$required_declared" -eq 1 ]; then printf explicit; else printf legacy; fi)" '
      {
        valid: true,
        policy: $mode,
        timeout_seconds: (if $timeout == "" then null else ($timeout | tonumber) end),
        total_timeout_seconds: (if $total_timeout == "" then null else ($total_timeout | tonumber) end),
        checks: ($check_names | split("\n") | map(. as $name | {
          name: $name,
          requirement: $ARGS.named[$name + "_requirement"],
          origin: $ARGS.named[$name + "_origin"],
          command: $ARGS.named[$name + "_command"],
          trusted_files: $ARGS.named[$name + "_trusted_files"],
          capabilities: $ARGS.named[$name + "_capabilities"]
        }))
      }
      | if $preparation == null then . else .preparation = $preparation end
    '
}

# merge_verification_contracts <baseline-json> <proposal-json>
# Established configured commands remain conservative across policy changes:
# distinct configured commands for the same check both run. Inferred commands
# are fallback only; when an explicit configured command exists for that check,
# the inferred fallback does not compete with it. Conditional attestation
# declarations remain singular and continue through their existing HEAD trust
# validation.
merge_verification_contracts() {
  local baseline="$1" proposal="$2"
  if [ "$(printf '%s' "$baseline" | jq -r '.valid')" != true ]; then
    printf '%s\n' "$baseline"
    return 0
  fi
  if [ "$(printf '%s' "$proposal" | jq -r '.valid')" != true ]; then
    printf '%s\n' "$proposal"
    return 0
  fi

  jq -cn --argjson baseline "$baseline" --argjson proposal "$proposal" '
    def ordinary:
      [($baseline.checks + $proposal.checks)[] |
        select(.name != "independent" and .name != "approval")]
      | group_by(.name)
      | map(
          . as $same_name
          | (if any($same_name[]; .origin == "configured")
             then [$same_name[] | select(.origin == "configured")]
             else $same_name
             end)
          | group_by(.command)
          | map(
              . as $group
              | $group[0]
              | .requirement = (if any($group[]; .requirement == "required") then "required" else "optional" end)
              | .origin = (if any($group[]; .origin == "configured") then "configured"
                           elif any($group[]; .origin == "inferred") then "inferred"
                           else "not configured" end)
            )
        )
      | add // [];
    def spec($contract; $name):
      [$contract.checks[] | select(.name == $name)][0];
    def attestation($name):
      (spec($baseline; $name)) as $old
      | (spec($proposal; $name)) as $new
      | if $old.origin == "configured" and $new.origin != "configured" then $old
        else $new
        end;
    ([ $baseline.timeout_seconds, $proposal.timeout_seconds ] | map(select(. != null))) as $timeouts
    | ([ $baseline.total_timeout_seconds, $proposal.total_timeout_seconds ] | map(select(. != null))) as $total_timeouts
    | {
        valid: true,
        policy: "effective",
        timeout_seconds: (if ($timeouts | length) == 0 then null else ($timeouts | min) end),
        total_timeout_seconds: (if ($total_timeouts | length) == 0 then null else ($total_timeouts | min) end),
        checks: (ordinary + [attestation("independent"), attestation("approval")]),
        baseline_contract: $baseline,
        proposal_contract: $proposal
      }
      | if $proposal.preparation == null then . else .preparation = $proposal.preparation end
  '
}

# effective_verification_contract_json [worktree|staged]
effective_verification_contract_json() {
  local scope="${1:-worktree}" config baseline_file proposal_file
  local baseline proposal merged
  config=$(toml_path)

  # A config outside the repository cannot be a Git-bound baseline. It remains
  # supported as a proposal for compatibility, but never erases the empty
  # baseline contract.
  case "$config" in
    /*|*'..'*)
      baseline=$(verification_contract_json /dev/null)
      proposal=$(verification_contract_json "$config")
      merge_verification_contracts "$baseline" "$proposal"
      return 0
      ;;
  esac

  baseline_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-baseline-config.XXXXXX") || return 1
  proposal_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-proposal-config.XXXXXX") || {
    rm -f "$baseline_file"
    return 1
  }
  snapshot_to_temp "$config" head "$baseline_file"
  snapshot_to_temp "$config" "$scope" "$proposal_file"
  baseline=$(verification_contract_json "$baseline_file" "$config (HEAD baseline)")
  proposal=$(verification_contract_json "$proposal_file" "$config ($scope)")
  rm -f "$baseline_file" "$proposal_file"
  merged=$(merge_verification_contracts "$baseline" "$proposal")
  printf '%s\n' "$merged"
}

# verification_command_preflight <command>
# Returns 0 for an obviously available direct command, 1 for an obviously
# unavailable one, 2 when safe static inspection cannot decide, and 3 for
# invalid shell syntax. It never executes the configured check.
verification_command_preflight() {
  local command="$1" first rest
  bash -n -c "$command" >/dev/null 2>&1 || return 3
  rest="$command"
  while :; do
    first=${rest%%[[:space:]]*}
    [ "$first" = "$rest" ] && rest="" || rest=${rest#"$first"}
    rest=${rest#"${rest%%[![:space:]]*}"}
    case "$first" in
      *=*) [ -n "$rest" ] || return 2 ;;
      ''|'!'|'('|'{') return 2 ;;
      *) break ;;
    esac
  done
  first=${first#\"}; first=${first%\"}
  first=${first#\'}; first=${first%\'}
  # shellcheck disable=SC2016 # case patterns intentionally match literal shell syntax.
  case "$first" in
    *'$('*|*'`'*|*'|'*|*'&'*|*';'*|*'<'*|*'>'*) return 2 ;;
  esac
  command -v "$first" >/dev/null 2>&1 && return 0
  [ -x "$first" ] && return 0
  return 1
}

verification_result_json() {
  local status="$1" severity="$2" code="$3" message="$4" suggestion="$5"
  local check="$6" requirement="$7" origin="$8" command="$9"
  local exit_code="${10:-}" evidence="${11:-}" truncated="${12:-false}"
  jq -cn \
    --arg status "$status" --arg severity "$severity" --arg code "$code" \
    --arg message "$message" --arg suggestion "$suggestion" \
    --arg check "$check" --arg requirement "$requirement" \
    --arg origin "$origin" --arg command "$command" \
    --arg exit_code "$exit_code" --arg evidence "$evidence" \
    --argjson truncated "$truncated" '
      {
        status:$status, severity:$severity, code:$code,
        message:$message, suggestion:$suggestion,
        check:$check, requirement:$requirement, origin:$origin,
        command:$command, evidence:$evidence, truncated:$truncated
      } + if $exit_code == "" then {} else {exit_code:($exit_code | tonumber)} end
    '
}

# --- Commit authorship policy --------------------------------------------
#
# Two controls are deliberately separate.
#
#   Commit execution authority — who may run `git commit`. That stays with
#     the human and is unchanged by anything here.
#   Commit authorship — whose name the resulting history carries. An agent
#     may draft a subject and body, but the commit is the developer's work
#     and the message must not say otherwise.
#
# This enforces the second. It never touches user.name, user.email, or the
# message content; it reports and blocks, and the human edits and retries.
#
# Detection is deliberately narrow. A blanket ban on Co-Authored-By would
# break legitimate human pair authorship, and scanning prose for the word
# "Claude" would block a commit that merely describes this project. So only
# two things are examined: trailer-shaped lines, and the standalone footer
# lines agents append. Ordinary prose is never inspected.

# Trailer keys that exist only to credit an agent. Blocked on any value.
# Pipe-delimited for exact membership, so no key is matched as a substring.
commit_attribution_agent_keys() {
  printf '%s\n' '|claude-session|codex-session|agent-session|generated-by|generated-with|ai-assisted-by|'
}

# Trailer keys that carry authorship and are therefore checked against the
# agent identities below. A human value on these keys is always allowed.
commit_attribution_authorship_keys() {
  printf '%s\n' '|co-authored-by|signed-off-by|on-behalf-of|'
}

# Identities that name an agent rather than a person. Applied only to the
# value of an authorship trailer. Word boundaries are spelled out so that a
# person named Bardot or Hellman is not mistaken for a model.
commit_attribution_agent_identity_pattern() {
  printf '%s\n' '(^|[^a-z])(claude|anthropic|chatgpt|openai|copilot|codex|cursor|windsurf|gemini|bard|devin)([^a-z]|$)|gpt-?[0-9]|[[]bot[]]|noreply@(anthropic|openai)|copilot@github'
}

# Standalone footer lines agents append. Anchored at line start so that prose
# mentioning a tool mid-sentence is not attribution.
commit_attribution_agent_footer_pattern() {
  printf '%s\n' '^[[:space:]]*(🤖[[:space:]]*)?generated (with|by) |^[[:space:]]*https?://(claude[.]ai/code/session|claude[.]com/claude-code)'
}

# commit_attribution_offending_lines <message-file>
# Prints "<line number><tab><line>" for each line that credits an agent.
# Empty output means the message carries no agent authorship metadata.
#
# Git comment lines are ignored because git strips them, and scanning stops
# at the scissors marker so a `git commit --verbose` diff is never treated as
# part of the message. That matters here: the diff can legitimately contain
# the very strings this policy blocks.
commit_attribution_offending_lines() {
  local file="$1"
  [ -f "$file" ] || return 0
  awk \
    -v agent_keys="$(commit_attribution_agent_keys)" \
    -v authorship_keys="$(commit_attribution_authorship_keys)" \
    -v identity="$(commit_attribution_agent_identity_pattern)" \
    -v footer="$(commit_attribution_agent_footer_pattern)" '
    /^#/ && /^#.*>8/ { exit }
    /^#/ { next }
    {
      lowered = tolower($0)
      if (lowered ~ footer) { printf "%d\t%s\n", FNR, $0; next }
      colon = index($0, ":")
      if (colon < 2) next
      key = tolower(substr($0, 1, colon - 1))
      if (key !~ /^[a-z][a-z0-9-]*$/) next
      if (index(agent_keys, "|" key "|") > 0) { printf "%d\t%s\n", FNR, $0; next }
      if (index(authorship_keys, "|" key "|") > 0) {
        value = tolower(substr($0, colon + 1))
        if (value ~ identity) printf "%d\t%s\n", FNR, $0
      }
    }
  ' "$file"
}

# commit_attribution_result <message-file>
# Prints one structured policy result, or nothing when the message is clean.
# Integrity class: a message that misstates authorship is blocking.
commit_attribution_result() {
  local file="$1" offending count result
  offending=$(commit_attribution_offending_lines "$file")
  [ -n "$offending" ] || return 0
  count=$(printf '%s\n' "$offending" | awk 'END { print NR }')
  result=$(policy_result_json \
    "fail" "error" "COMMIT_AI_ATTRIBUTION" \
    "${count} commit message line(s) attribute authorship to an AI agent; authorship belongs to the developer." \
    "Delete the line(s) listed below and commit again. Drafting a subject and body with an agent is fine; crediting one in history is not.")
  printf '%s' "$result" | jq -c --arg lines "$offending" '. + {lines: ($lines | split("\n") | map(select(length > 0)))}'
}

# --- Verification evidence excerpts ---------------------------------------
#
# Hook output becomes agent context, so a check's output is always excerpted
# rather than dumped. Which part to keep depends on what happened.
#
# A passing check keeps the first lines: a successful run states what it did
# up front. A failing check needs the opposite. The first lines of a long
# failing run are almost always the part that succeeded, which is how a real
# failure can hide behind a truncation notice while the excerpt shows nothing
# but passing records.
#
# Selection for a failure is runner-agnostic. It anchors on failure records
# wherever they appear, keeps a little context around each, and always keeps
# the end of the output. When nothing recognizable is found, the end of the
# output is the evidence. This is not a parser for any one runner and must
# not become one.

# Evidence budget in content lines. Gap markers are not counted; they are a
# handful of characters each and they carry the omission count.
verification_evidence_max_lines() { printf '30\n'; }

# Explicit failure records, in the shapes real tools print. Word boundaries
# are spelled out and brackets are written as character classes because
# neither \b nor backslash escapes survive awk's -v processing portably.
verification_evidence_strong_pattern() {
  printf '%s\n' '^not ok|^panic:|^[[:space:]]*Traceback [(]most recent call last[)]|^##[[]error[]]|^E[[:space:]]|^[[:space:]]*(✗|✘)[[:space:]]|(^|[^A-Za-z])FAILED([^A-Za-z]|$)|(^|[^A-Za-z])error([[][A-Za-z0-9_]+[]])?( [A-Za-z]*[0-9]+)?:|(^|[^A-Za-z])ERROR:'
}

# Generic error words. Consulted only when no explicit failure record exists,
# because words like FAIL appear inside passing test descriptions and would
# otherwise refill the excerpt with the very lines that hid the failure.
verification_evidence_weak_pattern() {
  printf '%s\n' '(^|[^A-Za-z])(FAIL|ERROR|ERRORS|Exception|AssertionError)([^A-Za-z]|$)|Segmentation fault|command not found'
}

# verification_evidence <output-file> <exit-code>
# Prints the excerpt. Never decides pass or fail; the caller already has the
# exit status and this only chooses which lines to show.
verification_evidence() {
  local file="$1" exit_code="${2:-0}" max
  max=$(verification_evidence_max_lines)

  if [ "$exit_code" -eq 0 ]; then
    awk -v max="$max" 'NR <= max' "$file"
    return 0
  fi

  awk -v max="$max" -v before=1 -v after_max=20 -v tail=5 \
    -v strong="$(verification_evidence_strong_pattern)" \
    -v weak="$(verification_evidence_weak_pattern)" '
    FNR == NR {
      if ($0 ~ strong) strong_line[++strong_n] = FNR
      else if ($0 ~ weak) weak_line[++weak_n] = FNR
      total = FNR
      next
    }
    FNR == 1 {
      if (total <= max) {
        for (i = 1; i <= total; i++) want[i] = 1
      } else {
        tail_start = total - tail + 1
        if (tail_start < 1) tail_start = 1
        for (i = tail_start; i <= total; i++) { want[i] = 1; count++ }
        markers = strong_n
        for (i = 1; i <= strong_n; i++) marker[i] = strong_line[i]
        if (markers == 0) {
          markers = weak_n
          for (i = 1; i <= weak_n; i++) marker[i] = weak_line[i]
        }
        # Name every failure record before giving any of them context, so a
        # run with many failures still lists them all.
        for (i = 1; i <= markers && count < max; i++)
          if (!(marker[i] in want)) { want[marker[i]] = 1; count++ }
        # One line of lead-in each.
        for (i = 1; i <= markers && count < max; i++) {
          j = marker[i] - before
          if (j >= 1 && !(j in want)) { want[j] = 1; count++ }
        }
        # Then widen the window after each record one round at a time. What
        # explains a failure is what follows it: the assertion, the traceback,
        # the compiler note. A lone failure gets a deep excerpt; many failures
        # share the remaining budget evenly.
        for (radius = 1; radius <= after_max && count < max; radius++)
          for (i = 1; i <= markers && count < max; i++) {
            j = marker[i] + radius
            if (j <= total && !(j in want)) { want[j] = 1; count++ }
          }
      }
    }
    {
      if (FNR in want) {
        if (gap > 0) {
          if (tail_start > 0 && FNR == tail_start)
            printf "... (%d line%s omitted; end of output follows)\n", gap, (gap == 1 ? "" : "s")
          else
            printf "... (%d line%s omitted)\n", gap, (gap == 1 ? "" : "s")
          gap = 0
        }
        print
      } else gap++
    }
  ' "$file" "$file"
}

run_verification_check() {
  local spec="$1" timeout_seconds="${2:-}" name requirement origin command
  local output_file exit_code evidence line_count truncated=false label
  local status severity code message suggestion
  name=$(printf '%s' "$spec" | jq -r '.name')
  requirement=$(printf '%s' "$spec" | jq -r '.requirement')
  origin=$(printf '%s' "$spec" | jq -r '.origin')
  command=$(printf '%s' "$spec" | jq -r '.command')
  label=$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]')

  if [ "$origin" = "not configured" ]; then
    verification_result_json \
      "$(if [ "$requirement" = required ]; then printf fail; else printf warn; fi)" \
      "$(if [ "$requirement" = required ]; then printf error; else printf warning; fi)" \
      VERIFY_UNAVAILABLE \
      "$(if [ "$requirement" = required ]; then printf Required; else printf Optional; fi) verification check '${name}' has no configured or inferred command." \
      "Configure verify.${name} in agent-md.toml and rerun agent-md-verify." \
      "$name" "$requirement" "$origin" "" "" "No command was resolved."
    return 0
  fi

  output_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-verify.XXXXXX") || {
    verification_result_json fail error VERIFY_UNAVAILABLE \
      "Verification check '${name}' could not create diagnostic output storage." \
      "Check temporary-directory permissions and rerun agent-md-verify." \
      "$name" "$requirement" "$origin" "$command" "" "The check did not run."
    return 0
  }

  if [ -n "$timeout_seconds" ]; then
    if ! completion_timeout_utility_available; then
      rm -f "$output_file"
      verification_result_json \
        "$(if [ "$requirement" = required ]; then printf fail; else printf warn; fi)" \
        "$(if [ "$requirement" = required ]; then printf error; else printf warning; fi)" \
        VERIFY_UNAVAILABLE \
        "Verification check '${name}' requires a timeout utility, but neither timeout nor gtimeout is available." \
        "Install a compatible timeout utility or remove verify.policy.timeout_seconds, then rerun agent-md-verify." \
        "$name" "$requirement" "$origin" "$command" "" "The check did not run."
      return 0
    fi
    if completion_execute_bounded_command "$timeout_seconds" bash -c "$command" >"$output_file" 2>&1; then
      exit_code=0
    else
      exit_code=$?
    fi
  elif bash -c "$command" >"$output_file" 2>&1; then
    exit_code=0
  else
    exit_code=$?
  fi

  line_count=$(awk 'END { print NR }' "$output_file")
  evidence=$(verification_evidence "$output_file" "$exit_code")
  if [ -z "$evidence" ]; then
    evidence="No output; exit code ${exit_code}."
  fi
  if [ "${line_count:-0}" -gt "$(verification_evidence_max_lines)" ]; then truncated=true; fi
  rm -f "$output_file"

  if [ "$exit_code" -eq 0 ]; then
    status=pass; severity=info; code=VERIFY_PASSED
    message="Verification check '${name}' (${label}, ${requirement}, ${origin}) passed."
    suggestion=""
  elif [ "$exit_code" -eq 124 ]; then
    code=VERIFY_TIMEOUT
    message="Verification check '${name}' (${label}, ${requirement}, ${origin}) exceeded ${timeout_seconds} seconds."
    suggestion="Inspect the hanging check and rerun agent-md-verify."
    if [ "$requirement" = required ]; then status=fail; severity=error; else status=warn; severity=warning; fi
  elif [ "$exit_code" -eq 126 ] || [ "$exit_code" -eq 127 ]; then
    code=VERIFY_UNAVAILABLE
    message="Verification check '${name}' (${label}, ${requirement}, ${origin}) was not executable."
    suggestion="Install or correct the command, then rerun agent-md-verify."
    if [ "$requirement" = required ]; then status=fail; severity=error; else status=warn; severity=warning; fi
  else
    if [ "$requirement" = required ]; then
      status=fail; severity=error; code=VERIFY_REQUIRED_FAILED
      message="Required verification check '${name}' (${label}, ${origin}) failed."
    else
      status=warn; severity=warning; code=VERIFY_OPTIONAL_FAILED
      message="Optional verification check '${name}' (${label}, ${origin}) failed."
    fi
    suggestion="Fix the failing check and rerun agent-md-verify."
  fi

  verification_result_json "$status" "$severity" "$code" "$message" "$suggestion" \
    "$name" "$requirement" "$origin" "$command" "$exit_code" "$evidence" "$truncated"
}

# run_resolved_verification_contract <contract-json>
# Returns one JSON summary. Exit status is intentionally always zero so hook
# wrappers can translate results without `set -e` surprises; `.status` is the
# authoritative control signal.
run_resolved_verification_contract() {
  local contract="$1" error_result results_file specs
  local spec result timeout_seconds effective_timeout timeout_info limited_by_total
  local resolved_count=0 results status index=0 pending timeout_result
  if [ "$(printf '%s' "$contract" | jq -r '.valid')" != true ]; then
    error_result=$(printf '%s' "$contract" | jq -c '.error')
    jq -cn --argjson contract "$contract" --argjson result "$error_result" \
      '{status:"fail", contract:$contract, results:[$result]}'
    return 0
  fi

  timeout_seconds=$(printf '%s' "$contract" | jq -r '.timeout_seconds // empty')
  specs=$(printf '%s' "$contract" | jq -c '[.checks[] |
    select(.requirement != "conditional" and
      (.origin != "not configured" or .requirement == "required"))]')
  results_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-results.XXXXXX") || {
    error_result=$(policy_result_json fail error VERIFY_UNAVAILABLE \
      "Verification could not create result storage." \
      "Check temporary-directory permissions and rerun agent-md-verify.")
    jq -cn --argjson contract "$contract" --argjson result "$error_result" \
      '{status:"fail", contract:$contract, results:[$result]}'
    return 0
  }

  while IFS= read -r spec; do
    [ -n "$spec" ] || continue
    pending=$(printf '%s' "$specs" | jq -c --argjson index "$index" \
      '[.[$index + 1:][] | .name]')
    timeout_info=$(completion_effective_timeout_json "$timeout_seconds")
    if [ "$(printf '%s' "$timeout_info" | jq -r '.available')" != true ]; then
      result=$(completion_total_timeout_result_json \
        "check:$(printf '%s' "$spec" | jq -r '.name')" \
        "$(printf '%s' "$spec" | jq -r '.name')" "$pending")
      printf '%s\n' "$result" >> "$results_file"
      break
    fi
    effective_timeout=$(printf '%s' "$timeout_info" | jq -r '.seconds // empty')
    limited_by_total=$(printf '%s' "$timeout_info" | jq -r '.limited_by_total')

    if [ "$(printf '%s' "$spec" | jq -r '.origin')" != "not configured" ]; then
      resolved_count=$((resolved_count + 1))
      result=$(run_verification_check "$spec" "$effective_timeout")
      if [ "$limited_by_total" = true ] \
        && [ "$(printf '%s' "$result" | jq -r '.code')" = VERIFY_TIMEOUT ]; then
        timeout_result=$(completion_total_timeout_result_json \
          "check:$(printf '%s' "$spec" | jq -r '.name')" \
          "$(printf '%s' "$spec" | jq -r '.name')" "$pending")
        result=$(jq -cn --argjson timeout "$timeout_result" --argjson original "$result" '
          $timeout + {
            exit_code:($original.exit_code // 124),
            evidence:($original.evidence // ""),
            truncated:($original.truncated // false),
            command:($original.command // "")
          }
        ')
        printf '%s\n' "$result" >> "$results_file"
        break
      fi
      printf '%s\n' "$result" >> "$results_file"
    else
      result=$(run_verification_check "$spec" "$effective_timeout")
      printf '%s\n' "$result" >> "$results_file"
    fi
    index=$((index + 1))
  done < <(printf '%s' "$specs" | jq -c '.[]')

  if [ "$resolved_count" -eq 0 ] && [ ! -s "$results_file" ]; then
    result=$(verification_result_json warn warning VERIFY_NOT_CONFIGURED \
      "No verification checks were configured or inferred; completion is unverified." \
      "Declare verification commands in agent-md.toml." \
      contract optional "not configured" "" "" "No checks ran.")
    printf '%s\n' "$result" >> "$results_file"
  fi

  results=$(jq -sc '.' "$results_file")
  rm -f "$results_file"
  status=$(printf '%s' "$results" | jq -r '
    if any(.[]; .status == "fail") then "fail"
    elif any(.[]; .status == "warn") then "warn"
    else "pass" end
  ')
  jq -cn --arg status "$status" --argjson contract "$contract" --argjson results "$results" \
    '{status:$status, contract:$contract, results:$results}'
}

# run_verification_contract [config]
# Backward-compatible single-config entry point used by downstream installs.
run_verification_contract() {
  local config="${1:-$(toml_path)}" contract
  contract=$(verification_contract_json "$config")
  run_resolved_verification_contract "$contract"
}

# run_effective_verification_contract [worktree|staged]
# Backward-compatible ordinary-check entry point. Completion adapters use
# run_completion_evaluation so Risk/providers and checks share one deadline.
# It executes the conservative union of Git baseline and current proposal.
run_effective_verification_contract() {
  local scope="${1:-worktree}" contract
  contract=$(effective_verification_contract_json "$scope")
  run_resolved_verification_contract "$contract"
}

completion_timeout_utility_available() {
  completion_timeout_command >/dev/null 2>&1
}

# run_completion_evaluation <context-json> [completion|advisory]
#
# This is the shared deadline-aware executor for Stop, verify.sh, and
# pre-commit. Call completion_evaluation_begin before resolving the context so
# contract/control resolution consumes the same core deadline as subprocesses.
# --- Receipt-first completion ------------------------------------------------
#
# Completion normally runs the ordinary contract from scratch. When a local
# authority is installed, an evaluation it already performed can stand in for
# that work, provided the evaluation is authenticated, still current, and still
# describes this workspace. Deciding that is not done here: it is one program,
# receipt-verify.sh, which runs unprivileged and answers with a structured
# result. This routes on that answer and never re-implements it.
#
# The routing in one sentence: reuse what is already proven, ask the authority
# when nothing is, and fall back to the ordinary path whenever either of those
# is unavailable or untrustworthy.
#
# Nothing here is required. A project with no authority installed takes the
# legacy path unchanged, which is why every lookup below fails soft.

# Installed locations, fixed and absolute. There is deliberately no environment
# variable that redirects them: a caller that could point completion at its own
# validator could also make it say that verification passed.
COMPLETION_AUTHORITY_LIB_DIR=/usr/local/lib/agent-md

completion_receipt_validator_path() {
  printf '%s/receipt-verify.sh' "$COMPLETION_AUTHORITY_LIB_DIR"
}

completion_receipt_issuer_path() {
  printf '%s/agent-md-issuer' "$COMPLETION_AUTHORITY_LIB_DIR"
}

completion_receipt_capability_available() {
  local validator; validator=$(completion_receipt_validator_path)
  [ -f "$validator" ] && [ -r "$validator" ]
}

# completion_receipt_decision_json <workspace>
# The validator's structured answer, or nothing when it could not be consulted.
completion_receipt_decision_json() {
  local workspace="$1" out
  out=$(bash "$(completion_receipt_validator_path)" "$workspace" worktree 2>/dev/null) || true
  printf '%s' "$out" | jq -e 'type == "object" and (.status | type) == "string"' >/dev/null 2>&1 \
    || return 1
  printf '%s' "$out"
}

# completion_authority_evaluate_json <workspace>
# Asks the authority to perform an evaluation, which is what produces the next
# receipt. This is the existing capability and the only one that can create
# evidence; there is no refresh, issue or sign entry point anywhere.
#
# sudo -n throughout: a completion handler must never stop to ask for a
# password. Without a non-interactive rule this simply fails and the caller
# falls back.
completion_authority_evaluate_json() {
  local workspace="$1" issuer out
  issuer=$(completion_receipt_issuer_path)
  [ -f "$issuer" ] || return 1
  command -v sudo >/dev/null 2>&1 || return 1
  out=$(printf '{"protocol":1,"scope":"worktree","workspace":"%s"}' "$workspace" \
    | sudo -n -u "${AUTHORITY_SERVICE_USER:-agentmd}" "$issuer" evaluate 2>/dev/null) || true
  printf '%s' "$out" | jq -e 'type == "object" and (.status | type) == "string"' >/dev/null 2>&1 \
    || return 1
  printf '%s' "$out"
}

# completion_receipt_verification_json <decision> <contract>
# Turns a reusable decision into the verification object the rest of completion
# already understands, so that Risk, the summary and the human output need no
# special case for a reused result.
#
# The per-check detail is read from the receipt the decision names. That is not
# a second trust decision: the validator has already established that this
# receipt is authentic, current and applicable, and reusing it is precisely
# what that conclusion licenses. Reading it faithfully also matters, because
# Risk looks for a passing runtime or smoke result and would otherwise lose
# evidence the receipt genuinely carries.
completion_receipt_verification_json() {
  local decision="$1" contract="$2" receipt_path receipt results status sequence
  receipt_path=$(printf '%s' "$decision" | jq -r '.receipt // empty')
  sequence=$(printf '%s' "$decision" | jq -r '.sequence // empty')
  [ -n "$receipt_path" ] && [ -f "$receipt_path" ] || return 1
  receipt=$(cat "$receipt_path" 2>/dev/null) || return 1
  printf '%s' "$receipt" | jq -e '(.checks | type) == "array"' >/dev/null 2>&1 || return 1

  results=$(printf '%s' "$receipt" | jq -c --arg seq "$sequence" '
    [ .checks[] |
      (if .execution == "completed" and .exit_code == 0 then "pass" else "fail" end) as $s |
      {
        status: $s,
        severity: (if $s == "pass" then "info"
                   elif .requirement == "required" then "error"
                   else "warning" end),
        code: (if $s == "pass" then "VERIFY_RECEIPT_REUSED" else "VERIFY_RECEIPT_REUSED_FAILURE" end),
        message: (if $s == "pass"
                  then "Reused authenticated evidence for \(.name) from receipt \($seq)."
                  else "Authenticated evidence records \(.name) as failed for this state (receipt \($seq))."
                  end),
        suggestion: (if $s == "pass" then ""
                     else "Fix the failing check; the next completion re-evaluates it." end),
        check: .name,
        requirement: .requirement,
        origin: "authenticated receipt",
        command: "",
        evidence: "",
        truncated: false
      } + (if .exit_code == null then {} else {exit_code: .exit_code} end) ]')

  status=pass
  printf '%s' "$results" | jq -e 'any(.[]; .requirement == "required" and .status != "pass")' \
    >/dev/null 2>&1 && status=fail

  jq -cn --arg status "$status" --argjson contract "$contract" --argjson results "$results" \
    '{status:$status, contract:$contract, results:$results}'
}

# A note that survives into the human summary, so a reused result never looks
# like a run that happened now.
completion_receipt_notice_result_json() {
  local decision="$1" severity="$2" code="$3" message="$4" suggestion="$5"
  jq -cn --arg severity "$severity" --arg code "$code" \
    --arg message "$message" --arg suggestion "$suggestion" \
    --argjson external "$(printf '%s' "$decision" | jq -c '.requires_external // []')" '
      {status:(if $severity == "info" then "pass" else "warn" end),
       severity:$severity, code:$code, message:$message, suggestion:$suggestion,
       check:"receipt", requirement:"optional", origin:"authenticated receipt",
       command:"", evidence:"", truncated:false,
       requires_external:$external}'
}

# run_receipt_first_verification_contract <contract> <workspace>
#
# Prints the verification object when an authenticated evaluation could stand in
# for the ordinary contract, and prints nothing when the caller should run the
# ordinary contract itself. Never blocks on its own: the strongest answer it can
# give is "run the real thing", which is what the caller already does.
run_receipt_first_verification_contract() {
  local contract="$1" workspace="$2" decision status verification notice issued

  completion_receipt_capability_available || return 1
  decision=$(completion_receipt_decision_json "$workspace") || return 1
  status=$(printf '%s' "$decision" | jq -r '.status')

  case "$status" in
    reusable_ordinary|current_fail)
      ;;
    stale|no_evidence|insufficient_coverage|unauthenticated_terminal|unresolved_pending)
      # Nothing reusable exists yet. Asking the authority to evaluate is the
      # fresh verification: it runs the ordinary checks once, under its own
      # boundary, and issues the receipt that the next completion will reuse.
      # A pending reservation takes this path too, which is also how an
      # abandoned one is recovered; the terminal result underneath it is never
      # reused.
      issued=$(completion_authority_evaluate_json "$workspace") || return 1
      case "$(printf '%s' "$issued" | jq -r '.status')" in
        authenticated_pass|authenticated_fail) ;;
        *)
          # identity_changed, a refusal, or anything the authority could not
          # complete. One attempt only: retrying a workspace that moves under
          # the evaluation would loop.
          return 1 ;;
      esac
      decision=$(completion_receipt_decision_json "$workspace") || return 1
      status=$(printf '%s' "$decision" | jq -r '.status')
      case "$status" in
        reusable_ordinary|current_fail) ;;
        *) return 1 ;;
      esac
      ;;
    invalid_receipt|unavailable)
      # Evidence exists and does not hold up, or the store cannot be read
      # safely. This is not the same event as having no receipt, and falling
      # back in silence would hide exactly what the signature exists to reveal.
      # It does not block: the ordinary contract is stronger than any receipt
      # and is always available, so blocking would trade a real guarantee for
      # none and hand anyone who can corrupt a file a way to stop the work.
      printf 'WARNING [%s] %s\n' "$(printf '%s' "$decision" | jq -r '.status')" \
        "$(printf '%s' "$decision" | jq -r '.reason')" >&2
      printf 'Falling back to full verification. The authenticated receipt for this workspace was not trustworthy.\n' >&2
      return 1
      ;;
    *)
      return 1 ;;
  esac

  verification=$(completion_receipt_verification_json "$decision" "$contract") || return 1

  if [ "$status" = current_fail ]; then
    notice=$(completion_receipt_notice_result_json "$decision" warning VERIFY_RECEIPT_CURRENT_FAIL \
      "Ordinary verification already failed for this exact state; it was not run again." \
      "Resolve the actual failing check before retrying completion. Do not change unrelated workspace files just to invalidate the receipt.")
  else
    notice=$(completion_receipt_notice_result_json "$decision" info VERIFY_RECEIPT_REUSED \
      "Ordinary verification was reused from an authenticated receipt; the checks did not run again." \
      "")
  fi
  printf '%s' "$verification" | jq -c --argjson notice "$notice" '.results += [$notice]'
}

# run_completion_evaluation <context> [boundary] [receipt_mode]
#
# receipt_mode is "receipt-first" only where reuse is wanted. The Stop handler
# passes it; verify.sh and the pre-commit hook deliberately do not, because
# asking for verification explicitly should verify rather than consult a cache.
run_completion_evaluation() {
  local context="$1" boundary="${2:-completion}" receipt_mode="${3:-off}"
  local contract control budget verification risk summary timeout_result remaining
  local reused
  contract=$(printf '%s' "$context" | jq -c '.contract')
  control=$(printf '%s' "$context" | jq -c '.control')
  budget=$(printf '%s' "$context" | jq -c '.budget')
  completion_deadline_configure "$(printf '%s' "$budget" | jq -r '.seconds // empty')"

  if [ "$(printf '%s' "$budget" | jq -r '.bounded')" = true ] \
    && ! completion_timeout_utility_available; then
    timeout_result=$(policy_result_json fail error VERIFY_UNAVAILABLE \
      "The core completion deadline requires a timeout utility, but neither timeout nor gtimeout is available." \
      "Install a compatible timeout utility before running bounded completion verification.")
    timeout_result=$(printf '%s' "$timeout_result" | jq -c \
      '. + {check:"completion",requirement:"required",origin:"completion-deadline",command:""}')
    verification=$(jq -cn --argjson contract "$contract" --argjson result "$timeout_result" \
      '{status:"fail",contract:$contract,results:[$result]}')
    risk=$(jq -cn --arg risk "$(printf '%s' "$control" | jq -r '.effective.risk // empty')" \
      '{status:"pass",risk:(if $risk == "" then null else $risk end),current_status:null,observed_signals:[],results:[]}')
  else
    # An authenticated evaluation that already covers this exact state stands
    # in for running the ordinary contract again. When there is none, or it
    # cannot be trusted, this produces nothing and the ordinary path runs
    # exactly as it always has.
    reused=""
    # An invalid contract is never stood in for: the authority reads the
    # policy with its own reader, and a receipt must not cover a file the core
    # refuses.
    if [ "$receipt_mode" = receipt-first ] \
      && [ "$(printf '%s' "$context" | jq -r '.scope')" = worktree ] \
      && [ "$(printf '%s' "$contract" | jq -r '.valid')" = true ]; then
      # stderr is deliberately not redirected: a receipt that does not hold up
      # warns there, and swallowing it would turn corruption into silence.
      reused=$(run_receipt_first_verification_contract "$contract" "$PWD") || reused=""
    fi
    if [ -n "$reused" ]; then
      verification="$reused"
    else
      verification=$(run_resolved_verification_contract "$contract")
    fi
    if printf '%s' "$verification" | jq -e \
      'any(.results[]; .code == "VERIFY_TOTAL_TIMEOUT")' >/dev/null; then
      risk=$(jq -cn --arg risk "$(printf '%s' "$control" | jq -r '.effective.risk // empty')" \
        '{status:"pass",risk:(if $risk == "" then null else $risk end),current_status:null,observed_signals:[],results:[]}')
    else
      risk=$(run_risk_contract "$verification" "$(printf '%s' "$context" | jq -r '.scope')" \
        "$boundary" "$control")
    fi
  fi
  summary=$(combine_policy_summaries "$verification" "$risk")

  remaining=$(completion_deadline_remaining_seconds 2>/dev/null || true)
  if [ "$remaining" = 0 ] \
    && ! printf '%s' "$summary" | jq -e \
      'any(.results[]; .code == "VERIFY_TOTAL_TIMEOUT")' >/dev/null; then
    timeout_result=$(completion_total_timeout_result_json decision completion '[]')
    summary=$(printf '%s' "$summary" | jq -c --argjson result "$timeout_result" '
      .results += [$result] | .status = "fail"
    ')
  fi

  jq -cn --argjson context "$context" --argjson verification "$verification" \
    --argjson risk "$risk" --argjson summary "$summary" \
    '{context:$context,verification:$verification,risk:$risk,summary:$summary}'
}

verification_result_human() {
  local result="$1" base check requirement origin command exit_code evidence truncated
  local anchor_path anchor_location anchor_integrity anchor_trust attestation_kind attestation_origin attestation_commit
  local total_timeout timeout_stage unchecked
  base=$(policy_human_message "$result")
  check=$(printf '%s' "$result" | jq -r '.check // empty')
  requirement=$(printf '%s' "$result" | jq -r '.requirement // empty')
  origin=$(printf '%s' "$result" | jq -r '.origin // empty')
  command=$(printf '%s' "$result" | jq -r '.command // empty')
  exit_code=$(printf '%s' "$result" | jq -r '.exit_code // empty')
  evidence=$(printf '%s' "$result" | jq -r '.evidence // empty')
  truncated=$(printf '%s' "$result" | jq -r '.truncated // false')
  printf '%s\n' "$base"
  [ -z "$check" ] || printf 'Check: %s (%s, %s)\n' "$check" "$requirement" "$origin"
  [ -z "$command" ] || printf 'Command: %s\n' "$command"
  [ -z "$exit_code" ] || printf 'Exit code: %s\n' "$exit_code"
  total_timeout=$(printf '%s' "$result" | jq -r '.total_timeout_seconds // empty')
  timeout_stage=$(printf '%s' "$result" | jq -r '.timeout_stage // empty')
  unchecked=$(printf '%s' "$result" | jq -r '(.unchecked_checks // []) | join(", ")')
  [ -z "$total_timeout" ] || printf 'Total completion budget: %ss\n' "$total_timeout"
  [ -z "$timeout_stage" ] || printf 'Timeout stage: %s\n' "$timeout_stage"
  [ -z "$unchecked" ] || printf 'Not evaluated: %s\n' "$unchecked"
  if [ -n "$evidence" ]; then
    printf 'Evidence:\n%s\n' "$evidence"
  fi
  if [ "$truncated" = true ]; then
    if [ -n "$exit_code" ] && [ "$exit_code" != 0 ]; then
      printf 'Evidence is an excerpt around detected failures plus the end of the output; rerun the command above for complete output.\n'
    else
      printf 'Evidence is the first %s lines; rerun the command above for complete output.\n' \
        "$(verification_evidence_max_lines)"
    fi
  fi
  anchor_path=$(printf '%s' "$result" | jq -r '.trust_anchor.path // empty')
  if [ -n "$anchor_path" ]; then
    anchor_location=$(printf '%s' "$result" | jq -r '.trust_anchor.location // "unknown"')
    anchor_integrity=$(printf '%s' "$result" | jq -r '.trust_anchor.integrity // "unknown"')
    anchor_trust=$(printf '%s' "$result" | jq -r '.trust_anchor.trust // "unknown"')
    printf 'Trust anchor: %s (%s, %s, %s)\n' \
      "$anchor_path" "$anchor_location" "$anchor_integrity" "$anchor_trust"
  fi
  attestation_kind=$(printf '%s' "$result" | jq -r '.attestation.kind // empty')
  if [ -n "$attestation_kind" ]; then
    attestation_origin=$(printf '%s' "$result" | jq -r '.attestation.origin // "unknown"')
    attestation_commit=$(printf '%s' "$result" | jq -r '.attestation.target.commit // "unbound"')
    printf 'Attestation: %s from %s for commit %s\n' \
      "$attestation_kind" "$attestation_origin" "$attestation_commit"
  fi
}

verification_summary_human() {
  local summary="$1" selector="${2:-all}" result
  while IFS= read -r result; do
    [ -n "$result" ] || continue
    verification_result_human "$result"
    printf '\n'
  done < <(printf '%s' "$summary" | jq -c --arg selector "$selector" '
    .results[] |
    select($selector == "all" or .status == $selector or
      ($selector == "nonpass" and .status != "pass"))
  ')
}

# Defaults intentionally favor executable product/test code. Metadata and
# agent infrastructure are excluded separately. scripts/** and tools/**
# are not ignored: executable files there match the extension globs below.
default_source_globs() {
  printf '%s\n' \
    'src/**' 'app/**' 'apps/**' 'lib/**' 'packages/**' \
    'test/**' 'tests/**' 'spec/**' \
    '*.c' '*.cc' '*.cpp' '*.cxx' '*.h' '*.hpp' '*.cs' \
    '*.go' '*.java' '*.kt' '*.kts' '*.php' '*.py' '*.pyi' \
    '*.rb' '*.rs' '*.scala' '*.swift' \
    '*.sh' '*.bash' '*.zsh' '*.bats' \
    '*.js' '*.jsx' '*.mjs' '*.cjs' '*.ts' '*.tsx' \
    '*.vue' '*.svelte' '*.astro' '*.html' \
    '*.css' '*.scss' '*.sass' '*.less' \
    '*.sql' '*.graphql' '*.gql' '*.proto' '*.tf'
}

default_ignore_globs() {
  printf '%s\n' \
    'memory/**' 'docs/**' '.agent/**' '.agent-md/**' '.agents/**' \
    '.claude/**' '.codex/**' '.cursor/**' '.githooks/**' \
    '.github/**' '.windsurf/**' \
    '*.md' 'LICENSE' 'LICENSE.*' \
    '.gitignore' '.gitattributes' '.editorconfig' '.ai-memory.toml' \
    '.project-control.toml' \
    'agent-md.toml' 'agent-md.toml.example'
}

state_globs_json() {
  local config="$1" sources ignores parsed status source_json ignore_json toml_error
  local toml_cache_file toml_cache_records toml_cache_status
  toml_document_cache "$config"
  if ! toml_error=$(toml_validate "$config"); then
    jq -cn --arg error "Invalid ${config}: ${toml_error}." \
      '{valid:false,error:$error,source_globs:[],ignore_globs:[]}'
    return 0
  fi
  parsed=$(read_toml_array "$config" state source_globs)
  status=$?
  case "$status" in
    0) sources="$parsed" ;;
    1) sources=$(default_source_globs) ;;
    *)
      jq -cn --arg error "Invalid ${config}: state.source_globs must be an array of quoted strings." \
        '{valid:false,error:$error,source_globs:[],ignore_globs:[]}'
      return 0
      ;;
  esac

  parsed=$(read_toml_array "$config" state ignore_globs)
  status=$?
  case "$status" in
    0) ignores="$parsed" ;;
    1) ignores=$(default_ignore_globs) ;;
    *)
      jq -cn --arg error "Invalid ${config}: state.ignore_globs must be an array of quoted strings." \
        '{valid:false,error:$error,source_globs:[],ignore_globs:[]}'
      return 0
      ;;
  esac

  source_json=$(printf '%s' "$sources" | jq -Rsc 'split("\n") | map(select(length > 0))')
  ignore_json=$(printf '%s' "$ignores" | jq -Rsc 'split("\n") | map(select(length > 0))')
  jq -cn --argjson sources "$source_json" --argjson ignores "$ignore_json" \
    '{valid:true,source_globs:$sources,ignore_globs:$ignores}'
}

# load_state_globs — populates the two newline-delimited globals below.
# A configured key replaces its default independently. Empty arrays are
# therefore meaningful and must not be confused with absent keys.
load_state_globs() {
  local config resolved
  config=$(toml_path)
  AGENT_MD_STATE_ERROR=""
  resolved=$(state_globs_json "$config")
  if [ "$(printf '%s' "$resolved" | jq -r '.valid')" != true ]; then
    AGENT_MD_STATE_ERROR=$(printf '%s' "$resolved" | jq -r '.error')
    return 2
  fi
  AGENT_MD_SOURCE_GLOBS=$(printf '%s' "$resolved" | jq -r '.source_globs[]')
  AGENT_MD_IGNORE_GLOBS=$(printf '%s' "$resolved" | jq -r '.ignore_globs[]')
}

# load_effective_state_globs [worktree|staged]
# Keeps separate classifiers and treats a path as relevant when either the
# established baseline or the current proposal considers it relevant.
load_effective_state_globs() {
  local scope="${1:-worktree}" config baseline_file proposal_file baseline proposal
  config=$(toml_path)
  AGENT_MD_STATE_ERROR=""
  baseline_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-baseline-state.XXXXXX") || return 2
  proposal_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-proposal-state.XXXXXX") || {
    rm -f "$baseline_file"
    return 2
  }
  case "$config" in
    /*|*'..'*) : > "$baseline_file"; cp "$config" "$proposal_file" 2>/dev/null || : > "$proposal_file" ;;
    *) snapshot_to_temp "$config" head "$baseline_file"; snapshot_to_temp "$config" "$scope" "$proposal_file" ;;
  esac
  baseline=$(state_globs_json "$baseline_file")
  proposal=$(state_globs_json "$proposal_file")
  if [ "$(printf '%s' "$baseline" | jq -r '.valid')" != true ]; then
    AGENT_MD_STATE_ERROR=$(printf '%s' "$baseline" | jq -r '.error')
    AGENT_MD_STATE_ERROR=${AGENT_MD_STATE_ERROR//$baseline_file/$config}
    rm -f "$baseline_file" "$proposal_file"
    return 2
  fi
  if [ "$(printf '%s' "$proposal" | jq -r '.valid')" != true ]; then
    AGENT_MD_STATE_ERROR=$(printf '%s' "$proposal" | jq -r '.error')
    AGENT_MD_STATE_ERROR=${AGENT_MD_STATE_ERROR//$proposal_file/$config}
    rm -f "$baseline_file" "$proposal_file"
    return 2
  fi
  rm -f "$baseline_file" "$proposal_file"
  AGENT_MD_BASELINE_SOURCE_GLOBS=$(printf '%s' "$baseline" | jq -r '.source_globs[]')
  AGENT_MD_BASELINE_IGNORE_GLOBS=$(printf '%s' "$baseline" | jq -r '.ignore_globs[]')
  AGENT_MD_PROPOSAL_SOURCE_GLOBS=$(printf '%s' "$proposal" | jq -r '.source_globs[]')
  AGENT_MD_PROPOSAL_IGNORE_GLOBS=$(printf '%s' "$proposal" | jq -r '.ignore_globs[]')
}

path_matches_globs() {
  local path="$1" patterns="$2" pattern
  while IFS= read -r pattern; do
    [ -n "$pattern" ] || continue
    # shellcheck disable=SC2254
    case "$path" in
      $pattern) return 0 ;;
    esac
  done <<EOF
$patterns
EOF
  return 1
}

path_is_operationally_relevant() {
  local path="$1"
  path_matches_globs "$path" "$AGENT_MD_IGNORE_GLOBS" && return 1
  path_matches_globs "$path" "$AGENT_MD_SOURCE_GLOBS"
}

path_is_effectively_relevant() {
  local path="$1"
  if ! path_matches_globs "$path" "$AGENT_MD_BASELINE_IGNORE_GLOBS" \
    && path_matches_globs "$path" "$AGENT_MD_BASELINE_SOURCE_GLOBS"; then
    return 0
  fi
  if ! path_matches_globs "$path" "$AGENT_MD_PROPOSAL_IGNORE_GLOBS" \
    && path_matches_globs "$path" "$AGENT_MD_PROPOSAL_SOURCE_GLOBS"; then
    return 0
  fi
  return 1
}

changed_files() {
  local scope="${1:-worktree}"
  if [ "$scope" = "staged" ]; then
    git diff --cached --name-only -- 2>/dev/null
    return
  fi
  {
    git diff --name-only -- 2>/dev/null
    git diff --cached --name-only -- 2>/dev/null
    git ls-files --others --exclude-standard 2>/dev/null
  } | sort -u
}

filter_operationally_relevant_files() {
  local file
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    if path_is_operationally_relevant "$file"; then
      printf '%s\n' "$file"
    fi
  done
}

filter_effectively_relevant_files() {
  local file
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    if path_is_effectively_relevant "$file"; then
      printf '%s\n' "$file"
    fi
  done
}

# validate_progress_content <markdown>
# Validates the deliberately small operational-state format. This is a
# line-oriented contract checker, not a general Markdown parser.
validate_progress_content() {
  local content="$1"
  printf '%s\n' "$content" | awk '
    function trim(value) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      return value
    }
    function fail(message) {
      if (!bad) print message
      bad = 1
    }
    function body_item(line, section_name) {
      if (line == "None") return 1
      if (line ~ /^- [^[:space:]]/) return 1
      fail(section_name " must contain list items or the literal None.")
      return 0
    }

    BEGIN { stage = 0; section = "preamble" }

    /^<!--/ { if ($0 !~ /-->/) in_comment = 1; next }
    in_comment { if ($0 ~ /-->/) in_comment = 0; next }

    /^# / {
      h1_count++
      if ($0 != "# Progress") fail("The document must start with exactly # Progress.")
      next
    }

    /^## / {
      heading = substr($0, 4)
      if (heading == "Current") {
        current_count++
        if (stage != 0) fail("## Current must be the first section.")
        stage = 1; section = "current"
      } else if (heading == "Scope") {
        scope_count++
        if (stage != 1) fail("Optional ## Scope must follow ## Current.")
        stage = 2; section = "scope"
      } else if (heading == "Next") {
        next_count++
        if (stage != 1 && stage != 2) fail("## Next must follow ## Current or ## Scope.")
        stage = 3; section = "next"
      } else if (heading == "Blockers") {
        blockers_count++
        if (stage != 3) fail("## Blockers must follow ## Next.")
        stage = 4; section = "blockers"
      } else if (heading == "Recently Completed") {
        recent_section_count++
        if (stage != 4) fail("## Recently Completed must follow ## Blockers.")
        stage = 5; section = "recent"
      } else {
        fail("Unknown progress section: ## " heading ".")
        section = "unknown"
      }
      next
    }

    /^[[:space:]]*$/ { next }

    {
      if (section == "current") {
        if ($0 ~ /^Status:/) {
          status_count++
          status_value = trim(substr($0, 8))
        } else if ($0 ~ /^Task:/) {
          task_count++
          task_value = trim(substr($0, 6))
        } else if ($0 ~ /^Risk:/) {
          risk_count++
          risk_value = trim(substr($0, 6))
        } else {
          fail("## Current accepts only Status, Task, and Risk fields.")
        }
      } else if (section == "scope") {
        if ($0 ~ /^- [^[:space:]]/) scope_item_count++
        else fail("## Scope must contain non-empty list items.")
      } else if (section == "next") {
        if (body_item($0, "## Next")) next_item_count++
      } else if (section == "blockers") {
        if (body_item($0, "## Blockers")) blocker_item_count++
      } else if (section == "recent") {
        if (body_item($0, "## Recently Completed")) {
          recent_body_count++
          if ($0 ~ /^- /) recent_item_count++
        }
      } else if (section == "preamble") {
        fail("Only blank lines are allowed before ## Current.")
      } else {
        fail("Content appears under an invalid progress section.")
      }
    }

    END {
      if (h1_count != 1) fail("The document must contain exactly one # Progress heading.")
      if (current_count != 1 || next_count != 1 || blockers_count != 1 || recent_section_count != 1 || stage != 5)
        fail("Required sections are ## Current, optional ## Scope, ## Next, ## Blockers, and ## Recently Completed in that order.")
      if (scope_count > 1) fail("The document may contain at most one ## Scope section.")
      if (status_count != 1) fail("## Current must contain exactly one Status field.")
      if (status_value !~ /^(planned|active|blocked|verifying|done)$/)
        fail("Status must be planned, active, blocked, verifying, or done.")
      if (task_count > 1) fail("## Current may contain at most one Task field.")
      if (status_value ~ /^(active|blocked|verifying)$/ && (task_count != 1 || task_value == ""))
        fail("Task is required when Status is active, blocked, or verifying.")
      if (scope_count == 1 && scope_item_count == 0) fail("Remove an empty ## Scope section or add at least one path glob.")
      if (next_item_count == 0) fail("## Next must explicitly contain list items or None.")
      if (blocker_item_count == 0) fail("## Blockers must explicitly contain list items or None.")
      if (recent_body_count == 0) fail("## Recently Completed must explicitly contain list items or None.")
      if (recent_item_count > 5) fail("## Recently Completed may contain at most five items.")
      exit (bad ? 1 : 0)
    }
  '
}

progress_status_from_content() {
  local content="$1"
  printf '%s\n' "$content" | awk '
    /^<!--/ { if ($0 !~ /-->/) in_comment = 1; next }
    in_comment { if ($0 ~ /-->/) in_comment = 0; next }
    /^## Current$/ { current = 1; next }
    /^## / { current = 0 }
    current && /^Status:/ {
      value = substr($0, 8)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      print value
      exit
    }
  '
}

progress_scope_from_content() {
  local content="$1"
  printf '%s\n' "$content" | awk '
    /^## Scope$/ { scope = 1; next }
    /^## / { scope = 0 }
    scope && /^- [^[:space:]]/ { print substr($0, 3) }
  '
}

progress_risk_count_from_content() {
  local content="$1"
  printf '%s\n' "$content" | awk '
    /^## Current$/ { current = 1; next }
    /^## / { current = 0 }
    current && /^Risk:/ { count++ }
    END { print count + 0 }
  '
}

progress_risk_from_content() {
  local content="$1"
  printf '%s\n' "$content" | awk '
    /^## Current$/ { current = 1; next }
    /^## / { current = 0 }
    current && /^Risk:/ {
      value = substr($0, 6)
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      print value
      exit
    }
  '
}

progress_risk_candidate_json() {
  local content="$1" count risk
  if [ -z "$content" ]; then
    jq -cn '{present:false,valid:true,risk:null}'
    return 0
  fi
  count=$(progress_risk_count_from_content "$content")
  risk=$(progress_risk_from_content "$content")
  if [ "$count" -eq 0 ]; then
    jq -cn '{present:false,valid:true,risk:null}'
  elif [ "$count" -eq 1 ] && printf '%s\n' "$risk" | grep -Eq '^(low|medium|high|critical)$'; then
    jq -cn --arg risk "$risk" '{present:true,valid:true,risk:$risk}'
  else
    jq -cn --arg risk "$risk" \
      '{present:true,valid:false,risk:(if $risk == "" then null else $risk end),error:"Risk must occur once and be low, medium, high, or critical."}'
  fi
}

snapshot_relation_to_head() {
  local path="$1" scope="${2:-worktree}" baseline_file proposal_file relation
  baseline_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-baseline-file.XXXXXX") || return 1
  proposal_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-proposal-file.XXXXXX") || {
    rm -f "$baseline_file"
    return 1
  }
  if file_exists_in_snapshot "$path" head; then
    file_snapshot "$path" head > "$baseline_file"
    if ! file_exists_in_snapshot "$path" "$scope"; then
      relation=deleted
    else
      file_snapshot "$path" "$scope" > "$proposal_file"
      if cmp -s "$baseline_file" "$proposal_file"; then relation=established; else relation=proposed; fi
    fi
  elif file_exists_in_snapshot "$path" "$scope"; then
    relation=proposed
  else
    relation=absent
  fi
  rm -f "$baseline_file" "$proposal_file"
  printf '%s\n' "$relation"
}

# effective_control_requirements_json [worktree|staged] [resolved-contract]
# Resolves Git-bound baseline plus current proposal without executing checks or
# external verifiers. A caller that already resolved the effective verification
# contract may pass it to avoid parsing the same baseline/proposal twice. Git
# proves content/binding, not human authorship.
effective_control_requirements_json() {
  local scope="${1:-worktree}" resolved_contract="${2:-}" control_path progress_path config
  local baseline_source=none baseline_risk="" baseline_valid=true legacy=false
  local head_declared_risk="" parent_risk="" baseline_authority="git-bound"
  local proposal_control_risk="" proposal_progress_risk="" proposal_risk=""
  local proposal_valid=true control_content progress_content parsed candidate
  local effective_risk="" downgrade=none downgrade_authority=none results='[]' result contract policy_status
  control_path=$(project_control_path)
  progress_path=memory/progress.md
  config=$(toml_path)

  if file_exists_in_snapshot "$control_path" head; then
    control_content=$(file_snapshot "$control_path" head)
    parsed=$(project_control_json_from_content "$control_content")
    baseline_source=project-control
    if [ "$(printf '%s' "$parsed" | jq -r '.valid')" = true ]; then
      baseline_risk=$(printf '%s' "$parsed" | jq -r '.risk')
      head_declared_risk="$baseline_risk"
    else
      baseline_valid=false
      result=$(policy_result_json fail error CONTROL_INVALID \
        "The Git-bound .project-control.toml baseline is invalid: $(printf '%s' "$parsed" | jq -r '.error')." \
        "Restore a reviewed schema = 1 control record with one valid risk value." "$control_path")
      results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
    fi
  elif file_exists_in_snapshot "$progress_path" head; then
    progress_content=$(file_snapshot "$progress_path" head)
    candidate=$(progress_risk_candidate_json "$progress_content")
    if [ "$(printf '%s' "$candidate" | jq -r '.valid')" = true ] \
      && [ "$(printf '%s' "$candidate" | jq -r '.present')" = true ]; then
      baseline_source="legacy-progress"
      baseline_risk=$(printf '%s' "$candidate" | jq -r '.risk')
      legacy=true
    elif [ "$(printf '%s' "$candidate" | jq -r '.valid')" != true ]; then
      baseline_valid=false
      result=$(policy_result_json fail error CONTROL_INVALID \
        "The legacy tracked progress Risk baseline is invalid." \
        "Correct the tracked legacy Risk or explicitly establish .project-control.toml." "$progress_path")
      results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
    fi
  fi

  if file_exists_in_snapshot "$control_path" "$scope"; then
    control_content=$(file_snapshot "$control_path" "$scope")
    parsed=$(project_control_json_from_content "$control_content")
    if [ "$(printf '%s' "$parsed" | jq -r '.valid')" = true ]; then
      proposal_control_risk=$(printf '%s' "$parsed" | jq -r '.risk')
    else
      proposal_valid=false
      result=$(policy_result_json fail error CONTROL_INVALID \
        "The proposed .project-control.toml is invalid: $(printf '%s' "$parsed" | jq -r '.error')." \
        "Use only schema = 1 and one quoted risk value: low, medium, high, or critical." "$control_path")
      results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
    fi
  elif [ "$baseline_source" = project-control ]; then
    result=$(policy_result_json warn warning CONTROL_BASELINE_REQUIRED \
      "The Git-bound project control record is absent from the current proposal; its guarantees remain effective." \
      "Restore .project-control.toml or establish a reviewed replacement baseline." "$control_path")
    results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
  fi

  if file_exists_in_snapshot "$progress_path" "$scope"; then
    progress_content=$(file_snapshot "$progress_path" "$scope")
    candidate=$(progress_risk_candidate_json "$progress_content")
    if [ "$(printf '%s' "$candidate" | jq -r '.valid')" != true ]; then
      proposal_valid=false
      result=$(policy_result_json fail error RISK_INVALID \
        "The local completion claim contains an invalid Risk proposal." \
        "Correct or remove the local Risk field; it cannot override the Git-bound baseline." "$progress_path")
      results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
    elif [ "$(printf '%s' "$candidate" | jq -r '.present')" = true ]; then
      proposal_progress_risk=$(printf '%s' "$candidate" | jq -r '.risk')
    fi
  fi

  proposal_risk=$(stricter_risk "$proposal_control_risk" "$proposal_progress_risk")
  effective_risk=$(stricter_risk "$baseline_risk" "$proposal_risk")
  if [ -n "$baseline_risk" ] && [ -n "$proposal_risk" ] \
    && [ "$(risk_rank "$proposal_risk")" -lt "$(risk_rank "$baseline_risk")" ]; then
    downgrade=pending
    result=$(policy_result_json warn warning CONTROL_RISK_DOWNGRADE_PENDING \
      "The proposed Risk downgrade does not reduce the effective requirements." \
      "Establish the lower Risk through a reviewed Git baseline or an authority-separated approval verifier." "$control_path")
    results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
  fi

  if [ -n "$resolved_contract" ]; then
    contract="$resolved_contract"
  else
    contract=$(effective_verification_contract_json "$scope")
  fi
  policy_status=$(snapshot_relation_to_head "$config" "$scope")
  if [ "$(printf '%s' "$contract" | jq -r '.valid')" != true ]; then
    result=$(printf '%s' "$contract" | jq -c '.error')
    results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
  fi

  # When a strong approval verifier is configured, a downgrade committed in
  # HEAD relative to its parent remains pending until that verifier approves
  # the exact HEAD target. Without such a provider, HEAD is an explicitly
  # human-established/out-of-band baseline; Git binds content but cannot prove
  # who authored it.
  if [ -n "$head_declared_risk" ] && git rev-parse --verify HEAD^ >/dev/null 2>&1; then
    if file_exists_in_snapshot "$control_path" parent; then
      parsed=$(project_control_json_from_content "$(file_snapshot "$control_path" parent)")
      if [ "$(printf '%s' "$parsed" | jq -r '.valid')" = true ]; then
        parent_risk=$(printf '%s' "$parsed" | jq -r '.risk')
      fi
    elif file_exists_in_snapshot "$progress_path" parent; then
      candidate=$(progress_risk_candidate_json "$(file_snapshot "$progress_path" parent)")
      if [ "$(printf '%s' "$candidate" | jq -r '.valid and .present')" = true ]; then
        parent_risk=$(printf '%s' "$candidate" | jq -r '.risk')
      fi
    fi
    if [ -n "$parent_risk" ] \
      && [ "$(risk_rank "$head_declared_risk")" -lt "$(risk_rank "$parent_risk")" ]; then
      if [ "$(printf '%s' "$contract" | jq -r '[.checks[] | select(.name == "approval")][0].origin // "not configured"')" = configured ]; then
        baseline_risk="$parent_risk"
        proposal_risk=$(stricter_risk "$head_declared_risk" "$proposal_progress_risk")
        effective_risk=$(stricter_risk "$baseline_risk" "$proposal_risk")
        downgrade=pending
        downgrade_authority=approval
        baseline_authority="approval-required"
      else
        baseline_authority="human-established-out-of-band"
      fi
    fi
  fi

  jq -cn \
    --arg source "$baseline_source" --arg baseline_risk "$baseline_risk" \
    --arg proposal_risk "$proposal_risk" --arg effective_risk "$effective_risk" \
    --arg downgrade "$downgrade" --arg downgrade_authority "$downgrade_authority" \
    --arg baseline_authority "$baseline_authority" --arg policy_status "$policy_status" \
    --argjson baseline_valid "$baseline_valid" --argjson proposal_valid "$proposal_valid" \
    --argjson legacy "$legacy" --argjson contract "$contract" --argjson results "$results" '
      {
        valid: ($baseline_valid and $proposal_valid and $contract.valid),
        source: $source,
        legacy: $legacy,
        baseline: {risk:(if $baseline_risk == "" then null else $baseline_risk end), authority:$baseline_authority},
        proposal: {risk:(if $proposal_risk == "" then null else $proposal_risk end)},
        effective: {risk:(if $effective_risk == "" then null else $effective_risk end)},
        risk_downgrade: $downgrade,
        downgrade_authority: $downgrade_authority,
        policy: {status:$policy_status, contract:$contract},
        results: $results
      }
    '
}

# completion_budget_json <contract> <control> [host|standalone]
#
# Explicit totals are already merged conservatively by the contract resolver.
# Legacy contracts with a per-check timeout retain the sum of every maximum
# subprocess budget that can apply, plus deterministic core overhead. With no
# finite per-check bound, standalone verification remains explicitly unbounded;
# Stop uses the historical 300-second capacity as a documented compatibility
# ceiling so the core can fail structurally before the host transport does.
completion_budget_json() {
  local contract="$1" control="$2" context="${3:-standalone}"
  local explicit per_check preparation stage_count overhead seconds source bounded=true
  explicit=$(printf '%s' "$contract" | jq -r '.total_timeout_seconds // empty')
  per_check=$(printf '%s' "$contract" | jq -r '.timeout_seconds // empty')
  preparation=$(printf '%s' "$contract" | jq -r '.preparation.timeout_seconds // 0')
  stage_count=$(jq -cn --argjson contract "$contract" --argjson control "$control" '
    ($control.effective.risk // null) as $risk
    | ([ $contract.checks[] |
          select(.name != "independent" and .name != "approval" and .origin != "not configured")
       ] | length) as $ordinary
    | ([ $contract.checks[] |
          select(.name == "independent" and .origin == "configured" and
                 ($risk == "high" or $risk == "critical"))
       ] | length) as $independent
    | ([ $contract.checks[] |
          select(.name == "approval" and .origin == "configured" and
                 ($risk == "critical" or
                  ($control.risk_downgrade == "pending" and $control.downgrade_authority == "approval")))
       ] | length) as $approval
    | ($ordinary + $independent + $approval)
  ')

  if [ -n "$explicit" ]; then
    seconds="$explicit"
    source=explicit
  elif [ -n "$per_check" ]; then
    overhead=$(completion_legacy_overhead_seconds)
    seconds=$((stage_count * (per_check + preparation) + overhead))
    source="legacy-derived"
  elif [ "$context" = host ]; then
    seconds=$(completion_legacy_stop_budget_seconds)
    source="legacy-stop-compatibility"
  else
    seconds=null
    source="legacy-unbounded"
    bounded=false
  fi

  jq -cn --arg source "$source" --argjson bounded "$bounded" \
    --arg seconds "$seconds" --arg per_check "$per_check" \
    --argjson stage_count "$stage_count" '
      {
        valid:true,
        source:$source,
        bounded:$bounded,
        seconds:(if $seconds == "null" then null else ($seconds | tonumber) end),
        per_check_seconds:(if $per_check == "" then null else ($per_check | tonumber) end),
        potential_subprocesses:$stage_count
      }
    '
}

completion_evaluation_context_json() {
  local scope="${1:-worktree}" execution_context="${2:-standalone}"
  local contract control budget
  contract=$(effective_verification_contract_json "$scope") || return 1
  control=$(effective_control_requirements_json "$scope" "$contract") || return 1
  budget=$(completion_budget_json "$contract" "$control" "$execution_context") || return 1
  jq -cn --arg scope "$scope" --arg context "$execution_context" \
    --argjson contract "$contract" --argjson control "$control" --argjson budget "$budget" \
    '{scope:$scope,execution_context:$context,contract:$contract,control:$control,budget:$budget}'
}

completion_total_timeout_result_json() {
  local stage="$1" check="${2:-completion}" pending="${3:-[]}" base total
  total=${AGENT_MD_COMPLETION_TOTAL_SECONDS:-0}
  base=$(policy_result_json fail error VERIFY_TOTAL_TIMEOUT \
    "Completion verification exhausted its ${total}-second total budget while evaluating '${stage}'." \
    "Make verification faster, or human-review and establish a larger total budget as a new Git baseline; synchronize host hooks and rerun the complete evaluation.")
  jq -cn --argjson base "$base" --arg stage "$stage" --arg check "$check" \
    --argjson total "$total" --argjson pending "$pending" '
      $base + {
        check:$check,
        requirement:"required",
        origin:"completion-deadline",
        command:"",
        total_timeout_seconds:$total,
        timeout_stage:$stage,
        unchecked_checks:$pending
      }
    '
}

completion_host_timeout_seconds() {
  local host="$1" root="${2:-$(git rev-parse --show-toplevel 2>/dev/null || pwd)}"
  local config needle event="${3:-Stop}"
  case "$event" in Stop|SubagentStop) ;; *) return 1 ;; esac
  case "$host" in
    claude)
      config="$root/.claude/settings.json"
      needle='.claude/hooks/stop-verify.sh'
      if [ "$event" = SubagentStop ]; then needle='.claude/hooks/subagent-lifecycle.sh'; fi
      ;;
    codex)
      config="$root/.codex/hooks.json"
      needle='.codex/hooks/stop.sh'
      ;;
    *) return 1 ;;
  esac
  [ -f "$config" ] || return 1
  jq -er --arg needle "$needle" --arg event "$event" '
    [.hooks[$event][]?.hooks[]? |
      select((.command // "") | contains($needle)) |
      .timeout] | unique |
    if length == 1 and (.[0] | type) == "number" and .[0] > 0 and (.[0] | floor) == .[0]
    then .[0] else empty end
  ' "$config" 2>/dev/null
}

completion_host_reservation_seconds() {
  local host="$1" event="${2:-Stop}" reserve
  reserve=$(completion_transport_margin_seconds)
  if [ "$host" = codex ] || { [ "$host" = claude ] && [ "$event" = SubagentStop ]; }; then
    reserve=$((reserve + $(completion_state_handler_budget_seconds) + $(completion_sensory_handler_budget_seconds)))
  fi
  printf '%s\n' "$reserve"
}

# completion_host_preflight_json <budget-json> <claude|codex> <handler-timeout> [event]
# Returns a structured blocking result before checks when the finite host
# transport cannot honor the core evaluation budget.
completion_host_preflight_json() {
  local budget="$1" host="$2" handler_timeout="${3:-}" event="${4:-Stop}" reserve capacity base
  reserve=$(completion_host_reservation_seconds "$host" "$event")
  if [ -z "$handler_timeout" ]; then
    base=$(policy_result_json fail error VERIFY_HOST_TIMEOUT_INCOMPATIBLE \
      "The ${host} ${event} handler timeout could not be resolved, so its transport envelope cannot be verified." \
      "Reinstall or synchronize the coding-agent-control ${host} hook configuration before completion.")
    jq -cn --argjson result "$base" --arg host "$host" \
      '{valid:false,host:$host,result:$result}'
    return 0
  fi
  capacity=$((handler_timeout - reserve))
  if [ "$(printf '%s' "$budget" | jq -r '.bounded')" != true ]; then
    base=$(policy_result_json fail error VERIFY_HOST_TIMEOUT_INCOMPATIBLE \
      "The effective completion budget is legacy-unbounded, but the ${host} ${event} handler has a finite ${handler_timeout}-second envelope." \
      "Declare verify.policy.total_timeout_seconds and rerun the installer to synchronize the ${host} hook.")
    jq -cn --argjson result "$base" --arg host "$host" \
      --argjson handler "$handler_timeout" --argjson reserve "$reserve" \
      '{valid:false,host:$host,handler_timeout_seconds:$handler,reserved_seconds:$reserve,result:$result}'
    return 0
  fi
  if [ "$capacity" -lt "$(printf '%s' "$budget" | jq -r '.seconds')" ]; then
    base=$(policy_result_json fail error VERIFY_HOST_TIMEOUT_INCOMPATIBLE \
      "The ${host} ${event} handler allows ${handler_timeout} seconds, but the core completion budget plus reserved transport time requires more." \
      "Rerun the coding-agent-control installer after changing timeout policy, or synchronize the owned ${host} ${event} handler timeout by hand. An installer run using skip or --no-overwrite for this host config leaves the envelope untouched and will not resolve this.")
    jq -cn --argjson result "$base" --arg host "$host" \
      --argjson handler "$handler_timeout" --argjson reserve "$reserve" \
      --argjson required "$(printf '%s' "$budget" | jq '.seconds')" \
      '{valid:false,host:$host,handler_timeout_seconds:$handler,reserved_seconds:$reserve,
        completion_budget_seconds:$required,result:$result}'
    return 0
  fi
  jq -cn --arg host "$host" --argjson handler "$handler_timeout" \
    --argjson reserve "$reserve" --argjson budget "$(printf '%s' "$budget" | jq '.seconds')" \
    '{valid:true,host:$host,handler_timeout_seconds:$handler,reserved_seconds:$reserve,
      completion_budget_seconds:$budget}'
}

risk_result_json() {
  local result_status="$1" severity="$2" code="$3" message="$4"
  local suggestion="$5" risk="$6" current_status="$7" signals="${8:-}"
  local paths="${9:-}" missing_requirement="${10:-}" base signals_json
  base=$(policy_result_json "$result_status" "$severity" "$code" "$message" "$suggestion" "$paths")
  signals_json=$(printf '%s' "$signals" | jq -Rsc 'split("\n") | map(select(length > 0))')
  jq -cn \
    --argjson base "$base" --arg risk "$risk" --arg current_status "$current_status" \
    --arg missing_requirement "$missing_requirement" --argjson signals "$signals_json" '
      $base + {
        risk: (if $risk == "" then null else $risk end),
        current_status: $current_status,
        observed_signals: $signals
      } + if $missing_requirement == "" then {} else {missing_requirement:$missing_requirement} end
    '
}

risk_changed_files() {
  local scope="${1:-worktree}" modified_files
  load_effective_state_globs "$scope" || return 2
  modified_files=$(changed_files "$scope")
  printf '%s\n' "$modified_files" | filter_effectively_relevant_files
}

risk_file_has_destructive_sql() {
  local file="$1" scope="${2:-worktree}" diff_content
  case "$file" in *.sql) ;; *) return 1 ;; esac
  if [ "$scope" = staged ]; then
    diff_content=$(git diff --cached --unified=0 -- "$file" 2>/dev/null)
  elif git ls-files --error-unmatch "$file" >/dev/null 2>&1; then
    diff_content=$(git diff HEAD --unified=0 -- "$file" 2>/dev/null)
  elif [ -f "$file" ]; then
    diff_content=$(sed 's/^/+/' "$file")
  else
    return 1
  fi
  printf '%s\n' "$diff_content" \
    | grep -Eiv '^\+\+\+' \
    | grep -Eiq '^\+.*(DROP[[:space:]]+TABLE|TRUNCATE([[:space:]]+TABLE)?|DELETE[[:space:]]+FROM)'
}

# risk_signals_for_files <newline-paths> [worktree|staged]
# Signals are audit hints, never an automatic risk classification.
risk_signals_for_files() {
  local files="$1" scope="${2:-worktree}" file lower signals=""
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    # Large path sets must yield to the same completion deadline as checks.
    if [ "$(completion_deadline_remaining_seconds 2>/dev/null || true)" = 0 ]; then
      return 124
    fi
    lower=$(printf '%s' "$file" | tr '[:upper:]' '[:lower:]')
    if printf '%s\n' "$lower" | grep -Eq '(^|[/_.-])(auth|authentication|authorization)([/_.-]|$)'; then
      signals="${signals}\nauth"
    fi
    if printf '%s\n' "$lower" | grep -Eq '(^|[/_.-])(permission|permissions|rbac|acl)([/_.-]|$)'; then
      signals="${signals}\npermissions"
    fi
    if printf '%s\n' "$lower" | grep -Eq '(^|[/_.-])(credential|credentials|secret|secrets|vault)([/_.-]|$)'; then
      signals="${signals}\ncredentials"
    fi
    if printf '%s\n' "$lower" | grep -Eq '(^|[/_.-])(production|prod)([/_.-]|$)'; then
      signals="${signals}\nproduction"
    fi
    if printf '%s\n' "$lower" | grep -Eq '(^|[/_.-])(payment|payments|billing|checkout|invoice)([/_.-]|$)'; then
      signals="${signals}\npayments"
    fi
    if printf '%s\n' "$lower" | grep -Eq '(^|[/_.-])(migration|migrations|schema)([/_.-]|$)'; then
      signals="${signals}\nmigration"
    fi
    if printf '%s\n' "$lower" | grep -Eq '(^|[/_.-])(infra|infrastructure|terraform|deploy|deployment|k8s|helm)([/_.-]|$)|\.tf$'; then
      signals="${signals}\ninfrastructure"
    fi
    if printf '%s\n' "$lower" | grep -Eq '(^|[/_.-])(openapi|swagger|public-api|public_api)([/_.-]|$)|(^|/)public/api/|(^|/)api/public/'; then
      signals="${signals}\npublic-api"
    fi
    if risk_file_has_destructive_sql "$file" "$scope"; then
      signals="${signals}\ndestructive-db"
    fi
  done <<EOF
$files
EOF
  printf '%b\n' "$signals" | awk 'NF' | sort -u
}

risk_underrating_signals() {
  local risk="$1" signals="$2" signal
  while IFS= read -r signal; do
    [ -n "$signal" ] || continue
    case "$risk:$signal" in
      low:*|medium:*|high:credentials|high:production|high:destructive-db|\
      high:payments|high:public-api) printf '%s\n' "$signal" ;;
    esac
  done <<EOF
$signals
EOF
}

# The verifier declaration itself is trusted only when its exact command was
# already present in the factual HEAD version of agent-md.toml. Full trust also
# requires attestation_trust_anchor_json: this helper remains public for legacy
# callers that only need the config-provenance predicate.
risk_evidence_command_trusted() {
  local config="$1" check="$2" head_config head_command current_command
  case "$config" in /*|*'..'*) return 1 ;; esac
  git rev-parse --verify HEAD >/dev/null 2>&1 || return 1
  git cat-file -e "HEAD:${config}" 2>/dev/null || return 1
  head_config=$(mktemp "${TMPDIR:-/tmp}/agent-md-head-config.XXXXXX") || return 1
  if ! git show "HEAD:${config}" > "$head_config" 2>/dev/null; then
    rm -f "$head_config"
    return 1
  fi
  if ! toml_key_present "$head_config" verify "$check"; then
    rm -f "$head_config"
    return 1
  fi
  head_command=$(read_toml "$head_config" verify "$check")
  current_command=$(read_toml "$config" verify "$check")
  rm -f "$head_config"
  [ -n "$head_command" ] && [ "$head_command" = "$current_command" ]
}

# attestation_anchor_result_json <eligible> <check> <command> <path>
#   <location> <integrity> <executable> <reason> <trusted-files-json>
attestation_anchor_result_json() {
  local eligible="$1" check="$2" command="$3" path="$4" location="$5"
  local integrity="$6" executable="$7" reason="$8" trusted_files="${9:-[]}"
  jq -cn \
    --argjson eligible "$eligible" --arg check "$check" --arg command "$command" \
    --arg path "$path" --arg location "$location" --arg integrity "$integrity" \
    --argjson executable "$executable" --arg reason "$reason" \
    --argjson trusted_files "$trusted_files" '
      {
        eligible:$eligible,
        check:$check,
        command:$command,
        path:$path,
        location:$location,
        integrity:$integrity,
        executable:$executable,
        trust:(if $eligible then "eligible" else "untrusted" end),
        reason:$reason,
        trusted_files:$trusted_files
      }
    '
}

attestation_command_is_direct_path() {
  local command="$1"
  [ -n "$command" ] || return 1
  case "$command" in
    *[[:space:]]*|*';'*|*'|'*|*'&'*|*'<'*|*'>'*|*'`'*|*'$'*|*'('*|*')'*|*'{'*|*'}'*) return 1 ;;
  esac
  return 0
}

attestation_path_has_traversal() {
  case "$1" in ..|../*|*/../*|*/..) return 0 ;; esac
  return 1
}

attestation_file_world_writable() {
  local mode
  mode=$(stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null) || return 1
  case "$mode" in *[2367]) return 0 ;; esac
  return 1
}

# attestation_trust_anchor_json <config> <independent|approval>
# Performs read-only trust-anchor validation. Repo-local anchors and their
# explicitly declared files must be ordinary, unchanged HEAD blobs. External
# anchors are environment-managed: agent-md checks direct-path executability,
# rejects symlinks and detectable executor/world-writable files or immediate
# directories, but does not pretend to audit the wider host filesystem.
attestation_trust_anchor_json() {
  local config="$1" check="$2" command="" root path="" relative="" location="unknown"
  local integrity="unknown" executable=false reason="" head_config current_files head_files
  local current_status head_status trusted_files='[]' file mode resolved
  local current_capabilities head_capabilities current_capability_status head_capability_status

  case "$check" in independent|approval) ;;
    *)
      attestation_anchor_result_json false "$check" "" "" unknown invalid false invalid-kind
      return 0
      ;;
  esac

  command=$(read_toml "$config" verify "$check")
  if [ -z "$command" ]; then
    attestation_anchor_result_json false "$check" "" "" unknown missing false not-configured
    return 0
  fi
  if ! risk_evidence_command_trusted "$config" "$check"; then
    attestation_anchor_result_json false "$check" "$command" "$command" unknown config-changed false config-not-in-head
    return 0
  fi
  if ! attestation_command_is_direct_path "$command"; then
    attestation_anchor_result_json false "$check" "$command" "$command" unknown invalid false not-direct-path
    return 0
  fi
  if attestation_path_has_traversal "$command"; then
    attestation_anchor_result_json false "$check" "$command" "$command" unknown invalid false path-traversal
    return 0
  fi

  head_config=$(mktemp "${TMPDIR:-/tmp}/agent-md-head-config.XXXXXX") || {
    attestation_anchor_result_json false "$check" "$command" "$command" unknown unavailable false temp-unavailable
    return 0
  }
  if ! git show "HEAD:${config}" > "$head_config" 2>/dev/null; then
    rm -f "$head_config"
    attestation_anchor_result_json false "$check" "$command" "$command" unknown config-changed false config-not-in-head
    return 0
  fi
  current_files=$(read_toml_array "$config" verify.attestation "${check}_files")
  current_status=$?
  head_files=$(read_toml_array "$head_config" verify.attestation "${check}_files")
  head_status=$?
  current_capabilities=$(read_toml_array "$config" verify.attestation "${check}_capabilities")
  current_capability_status=$?
  head_capabilities=$(read_toml_array "$head_config" verify.attestation "${check}_capabilities")
  head_capability_status=$?
  rm -f "$head_config"
  if [ "$current_status" -ne "$head_status" ] || [ "$current_files" != "$head_files" ]; then
    attestation_anchor_result_json false "$check" "$command" "$command" unknown config-changed false trusted-files-config-changed
    return 0
  fi
  if [ "$current_capability_status" -ne "$head_capability_status" ] \
    || [ "$current_capabilities" != "$head_capabilities" ]; then
    attestation_anchor_result_json false "$check" "$command" "$command" unknown config-changed false capabilities-config-changed
    return 0
  fi
  if [ "$current_status" -eq 0 ]; then
    trusted_files=$(printf '%s' "$current_files" | jq -Rsc 'split("\n") | map(select(length > 0))')
  fi

  root=$(git rev-parse --show-toplevel 2>/dev/null) || {
    attestation_anchor_result_json false "$check" "$command" "$command" unknown unavailable false not-in-git
    return 0
  }
  root=$(cd "$root" 2>/dev/null && pwd -P) || {
    attestation_anchor_result_json false "$check" "$command" "$command" unknown unavailable false root-unavailable
    return 0
  }

  case "$command" in
    /*) path="$command" ;;
    */*) path="$root/${command#./}" ;;
    *)
      resolved=$(command -v "$command" 2>/dev/null || true)
      case "$resolved" in /*) path="$resolved" ;; *) path="$command" ;; esac
      ;;
  esac

  case "$path" in
    "$root"/*)
      location="repo-local"
      relative=${path#"$root"/}
      if [ "$current_status" -ne 0 ]; then
        attestation_anchor_result_json false "$check" "$command" "$path" "$location" undeclared false trusted-files-not-declared "$trusted_files"
        return 0
      fi
      if [ -L "$path" ]; then
        attestation_anchor_result_json false "$check" "$command" "$path" "$location" symlink false symlink "$trusted_files"
        return 0
      fi
      if [ ! -f "$path" ]; then
        reason=missing
        git cat-file -e "HEAD:${relative}" 2>/dev/null || reason=not-in-head
        attestation_anchor_result_json false "$check" "$command" "$path" "$location" missing false "$reason" "$trusted_files"
        return 0
      fi
      if ! git cat-file -e "HEAD:${relative}" 2>/dev/null; then
        attestation_anchor_result_json false "$check" "$command" "$path" "$location" worktree-only false not-in-head "$trusted_files"
        return 0
      fi
      mode=$(git ls-tree HEAD -- "$relative" | awk 'NR == 1 { print $1 }')
      if [ "$mode" != 100755 ] || [ ! -x "$path" ]; then
        attestation_anchor_result_json false "$check" "$command" "$path" "$location" mode-mismatch false not-executable "$trusted_files"
        return 0
      fi
      if ! git diff --quiet HEAD -- "$relative"; then
        attestation_anchor_result_json false "$check" "$command" "$path" "$location" modified true modified "$trusted_files"
        return 0
      fi
      integrity="clean-vs-head"
      executable=true
      ;;
    *)
      location="external"
      if [ -L "$path" ]; then
        attestation_anchor_result_json false "$check" "$command" "$path" "$location" symlink false symlink "$trusted_files"
        return 0
      fi
      if [ ! -f "$path" ] || [ ! -x "$path" ]; then
        attestation_anchor_result_json false "$check" "$command" "$path" "$location" unavailable false missing-or-not-executable "$trusted_files"
        return 0
      fi
      if attestation_file_world_writable "$path"; then
        attestation_anchor_result_json false "$check" "$command" "$path" "$location" world-writable true world-writable "$trusted_files"
        return 0
      fi
      if [ -w "$path" ] || [ -w "$(dirname "$path")" ]; then
        attestation_anchor_result_json false "$check" "$command" "$path" "$location" executor-writable true executor-writable "$trusted_files"
        return 0
      fi
      integrity="environment-managed"
      executable=true
      ;;
  esac

  while IFS= read -r file; do
    [ -n "$file" ] || continue
    if attestation_path_has_traversal "$file"; then
      attestation_anchor_result_json false "$check" "$command" "$path" "$location" trusted-file-invalid "$executable" trusted-file-traversal "$trusted_files"
      return 0
    fi
    file=${file#./}
    if [ -L "$root/$file" ]; then
      attestation_anchor_result_json false "$check" "$command" "$path" "$location" trusted-file-symlink "$executable" trusted-file-symlink "$trusted_files"
      return 0
    fi
    if [ ! -f "$root/$file" ] || ! git cat-file -e "HEAD:${file}" 2>/dev/null; then
      attestation_anchor_result_json false "$check" "$command" "$path" "$location" trusted-file-missing "$executable" trusted-file-not-in-head "$trusted_files"
      return 0
    fi
    if ! git diff --quiet HEAD -- "$file"; then
      attestation_anchor_result_json false "$check" "$command" "$path" "$location" trusted-file-modified "$executable" trusted-file-modified "$trusted_files"
      return 0
    fi
  done <<EOF
$current_files
EOF

  attestation_anchor_result_json true "$check" "$command" "$path" "$location" "$integrity" "$executable" eligible "$trusted_files"
}

attestation_current_target_json() {
  local scope="${1:-worktree}" relevant_files status head
  head=$(git rev-parse --verify HEAD 2>/dev/null) || {
    jq -cn '{eligible:false, binding:"none", reason:"head-unavailable", relevant_paths:[]}'
    return 0
  }
  relevant_files=$(risk_changed_files "$scope")
  status=$?
  if [ "$status" -ne 0 ]; then
    jq -cn '{eligible:false, binding:"none", reason:"classifier-unavailable", relevant_paths:[]}'
    return 0
  fi
  if [ -n "$relevant_files" ]; then
    jq -cn --arg commit "$head" \
      --argjson paths "$(printf '%s' "$relevant_files" | jq -Rsc 'split("\n") | map(select(length > 0))')" \
      '{eligible:false, binding:"unsupported-dirty-worktree", reason:"operational-worktree-dirty",
        commit:$commit, relevant_paths:$paths}'
    return 0
  fi
  jq -cn --arg commit "$head" \
    '{eligible:true, binding:"commit", commit:$commit, relevant_paths:[]}'
}

attestation_execution_json() {
  local anchor="$1" timeout_seconds="${2:-}" path stdout_file stderr_file exit_code
  local stdout stderr stdout_lines stderr_lines truncated=false
  path=$(printf '%s' "$anchor" | jq -r '.path')
  stdout_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-attestation-out.XXXXXX") || return 1
  stderr_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-attestation-err.XXXXXX") || {
    rm -f "$stdout_file"
    return 1
  }
  if [ -n "$timeout_seconds" ]; then
    if ! completion_timeout_utility_available; then
      rm -f "$stdout_file" "$stderr_file"
      jq -cn '{exit_code:127, stdout:"", stderr:"timeout utility unavailable", truncated:false}'
      return 0
    fi
    if completion_execute_bounded_command "$timeout_seconds" "$path" >"$stdout_file" 2>"$stderr_file"; then
      exit_code=0
    else
      exit_code=$?
    fi
  elif "$path" >"$stdout_file" 2>"$stderr_file"; then
    exit_code=0
  else
    exit_code=$?
  fi
  stdout_lines=$(wc -l < "$stdout_file" | tr -d ' ')
  stderr_lines=$(wc -l < "$stderr_file" | tr -d ' ')
  stdout=$(awk 'NR <= 30' "$stdout_file")
  stderr=$(awk 'NR <= 30' "$stderr_file")
  if [ "${stdout_lines:-0}" -gt 30 ] || [ "${stderr_lines:-0}" -gt 30 ]; then truncated=true; fi
  rm -f "$stdout_file" "$stderr_file"
  jq -cn --argjson exit_code "$exit_code" --arg stdout "$stdout" --arg stderr "$stderr" \
    --argjson truncated "$truncated" \
    '{exit_code:$exit_code, stdout:$stdout, stderr:$stderr, truncated:$truncated}'
}

attestation_risk_result_json() {
  local result_status="$1" severity="$2" code="$3" message="$4" suggestion="$5"
  local risk="$6" current_status="$7" signals="$8" check="$9" anchor="${10}"
  local target="${11:-null}" attestation="${12:-null}" execution="${13:-null}" base
  base=$(risk_result_json "$result_status" "$severity" "$code" "$message" "$suggestion" \
    "$risk" "$current_status" "$signals" "" "$check")
  jq -cn --argjson base "$base" --arg check "$check" --argjson anchor "$anchor" \
    --argjson target "$target" --argjson attestation "$attestation" --argjson execution "$execution" '
      $base + {
        check:$check,
        requirement:"required",
        origin:$anchor.location,
        command:$anchor.command,
        trust_anchor:$anchor
      }
      + if $target == null then {} else {current_target:$target} end
      + if $attestation == null then {} else {attestation:$attestation} end
      + if $execution == null then {} else {
          exit_code:$execution.exit_code,
          evidence:([$execution.stdout, $execution.stderr] | map(select(length > 0)) | join("\n")),
          truncated:$execution.truncated
        } end
    '
}

completion_risk_total_timeout_result_json() {
  local stage="$1" check="$2" risk="$3" current_status="$4" signals="$5"
  local pending="${6:-[]}" execution="${7:-null}" base total
  total=${AGENT_MD_COMPLETION_TOTAL_SECONDS:-0}
  base=$(risk_result_json fail error VERIFY_TOTAL_TIMEOUT \
    "Completion verification exhausted its ${total}-second total budget while evaluating '${stage}'." \
    "Make verification faster, or human-review and establish a larger total budget as a new Git baseline; synchronize host hooks and rerun the complete evaluation." \
    "$risk" "$current_status" "$signals" "" "$check")
  jq -cn --argjson base "$base" --arg stage "$stage" --arg check "$check" \
    --argjson total "$total" --argjson pending "$pending" --argjson execution "$execution" '
      $base + {
        check:$check,
        requirement:"required",
        origin:"completion-deadline",
        command:"",
        total_timeout_seconds:$total,
        timeout_stage:$stage,
        unchecked_checks:$pending
      }
      + if $execution == null then {} else {
          exit_code:($execution.exit_code // 124),
          evidence:([$execution.stdout, $execution.stderr] | map(select(length > 0)) | join("\n")),
          truncated:($execution.truncated // false)
        } end
    '
}

# attestation_missing_capabilities <verification-contract-json> <check>
# Prints configured command capabilities that are absent from PATH. Capability
# names are diagnostic metadata only: providers remain outside the generic core.
attestation_missing_capabilities() {
  local contract="$1" check="$2" capability
  while IFS= read -r capability; do
    [ -n "$capability" ] || continue
    command -v "$capability" >/dev/null 2>&1 || printf '%s\n' "$capability"
  done < <(printf '%s' "$contract" | jq -r --arg check "$check" \
    '.checks[] | select(.name == $check) | .capabilities[]?')
}

risk_attestation_capability_warning() {
  local contract="$1" check="$2" risk="$3" current_status="$4" signals="$5"
  local spec origin missing message suggestion label
  spec=$(printf '%s' "$contract" | jq -c --arg check "$check" '.checks[] | select(.name == $check)')
  origin=$(printf '%s' "$spec" | jq -r '.origin // "not configured"')
  [ "$origin" = configured ] || return 0
  missing=$(attestation_missing_capabilities "$contract" "$check")
  [ -n "$missing" ] || return 0
  if [ "$check" = independent ]; then label="Independent verification"; else label="Human approval"; fi
  message="${label} is configured but currently unavailable because a provider capability is missing: $(printf '%s' "$missing" | awk 'BEGIN { first=1 } { if (!first) printf ", "; printf "%s", $0; first=0 } END { print "" }'). Ordinary work may continue."
  suggestion="Install or expose the declared capability before claiming completion; agent-md will not install provider tools automatically."
  risk_result_json warn warning VERIFY_UNAVAILABLE "$message" "$suggestion" \
    "$risk" "$current_status" "$signals" "" "${check}-capability"
}

risk_attestation_integrity_result() {
  local contract="$1" check="$2" risk="$3" current_status="$4" signals="$5" config="$6"
  local spec origin anchor message suggestion label
  spec=$(printf '%s' "$contract" | jq -c --arg check "$check" '.checks[] | select(.name == $check)')
  origin=$(printf '%s' "$spec" | jq -r '.origin')
  [ "$origin" = configured ] || return 0
  anchor=$(attestation_trust_anchor_json "$config" "$check")
  [ "$(printf '%s' "$anchor" | jq -r '.eligible')" = true ] && return 0
  if [ "$check" = independent ]; then label="Independent verification"; else label="Human approval"; fi
  message="${label} cannot be accepted because its configured verifier or reviewed files are not in a trusted state: $(printf '%s' "$anchor" | jq -r '.reason')."
  suggestion="Restore the verifier and declared files to reviewed HEAD content before committing. Use doctor for trust details."
  attestation_risk_result_json fail error RISK_ATTESTATION_UNTRUSTED "$message" "$suggestion" \
    "$risk" "$current_status" "$signals" "$check" "$anchor"
}

risk_attestation_integrity_warning() {
  local contract="$1" check="$2" risk="$3" current_status="$4" signals="$5" config="$6"
  local spec origin anchor message suggestion label
  spec=$(printf '%s' "$contract" | jq -c --arg check "$check" '.checks[] | select(.name == $check)')
  origin=$(printf '%s' "$spec" | jq -r '.origin')
  [ "$origin" = configured ] || return 0
  anchor=$(attestation_trust_anchor_json "$config" "$check")
  [ "$(printf '%s' "$anchor" | jq -r '.eligible')" = true ] && return 0
  if [ "$check" = independent ]; then label="Independent verification"; else label="Human approval"; fi
  message="${label} is not ready yet because its configured verifier or reviewed files changed: $(printf '%s' "$anchor" | jq -r '.reason'). Ordinary work may continue."
  suggestion="Commit and review the verifier as a baseline before using it for completion evidence."
  attestation_risk_result_json warn warning RISK_ATTESTATION_UNTRUSTED "$message" "$suggestion" \
    "$risk" "$current_status" "$signals" "$check" "$anchor"
}

risk_evidence_result() {
  local contract="$1" check="$2" code="$3" risk="$4" current_status="$5"
  local signals="$6" config="$7" scope="${8:-worktree}" pending="${9:-[]}" spec origin timeout_seconds
  local timeout_info effective_timeout limited_by_total remaining
  local message suggestion anchor anchor_after target execution attestation value expected_commit missing label
  if [ "$check" = independent ]; then label="Independent verification"; else label="Human approval"; fi
  spec=$(printf '%s' "$contract" | jq -c --arg check "$check" '.checks[] | select(.name == $check)')
  origin=$(printf '%s' "$spec" | jq -r '.origin')
  if [ "$origin" != configured ]; then
    message="${label} is required before this ${risk}-risk task can be completed, but no verifier is configured."
    suggestion="Configure a trusted verify.${check} command in a reviewed baseline, provide the external evidence, and rerun agent-md verify."
    risk_result_json fail error "$code" "$message" "$suggestion" \
      "$risk" "$current_status" "$signals" "" "$check"
    return 0
  fi

  anchor=$(attestation_trust_anchor_json "$config" "$check")
  if [ "$(printf '%s' "$anchor" | jq -r '.eligible')" != true ]; then
    message="${label} cannot be accepted because its configured verifier is not trusted: $(printf '%s' "$anchor" | jq -r '.reason')."
    suggestion="Restore the reviewed verifier and declared files to their HEAD content, or configure a trusted external verifier. Use doctor for details."
    attestation_risk_result_json fail error RISK_ATTESTATION_UNTRUSTED "$message" "$suggestion" \
      "$risk" "$current_status" "$signals" "$check" "$anchor"
    return 0
  fi

  missing=$(attestation_missing_capabilities "$contract" "$check")
  if [ -n "$missing" ]; then
    message="${label} is required before completion, but a provider capability is unavailable: $(printf '%s' "$missing" | awk 'BEGIN { first=1 } { if (!first) printf ", "; printf "%s", $0; first=0 } END { print "" }')."
    suggestion="Install or expose the declared capability and rerun agent-md verify; agent-md will not install provider tools automatically."
    attestation_risk_result_json fail error VERIFY_UNAVAILABLE "$message" "$suggestion" \
      "$risk" "$current_status" "$signals" "$check" "$anchor"
    return 0
  fi

  target=$(attestation_current_target_json "$scope")
  if [ "$(printf '%s' "$target" | jq -r '.eligible')" != true ]; then
    message="${label} cannot cover the current work while operationally relevant changes are uncommitted."
    suggestion="Commit the reviewed operational change, obtain an attestation for that exact commit, and rerun verification."
    attestation_risk_result_json fail error RISK_ATTESTATION_UNBOUND "$message" "$suggestion" \
      "$risk" "$current_status" "$signals" "$check" "$anchor" "$target"
    return 0
  fi

  timeout_seconds=$(printf '%s' "$contract" | jq -r '.timeout_seconds // empty')
  timeout_info=$(completion_effective_timeout_json "$timeout_seconds")
  if [ "$(printf '%s' "$timeout_info" | jq -r '.available')" != true ]; then
    completion_risk_total_timeout_result_json "provider:${check}" "$check" \
      "$risk" "$current_status" "$signals" "$pending"
    return 0
  fi
  effective_timeout=$(printf '%s' "$timeout_info" | jq -r '.seconds // empty')
  limited_by_total=$(printf '%s' "$timeout_info" | jq -r '.limited_by_total')
  execution=$(attestation_execution_json "$anchor" "$effective_timeout") || {
    message="The '${check}' attestation verifier could not create diagnostic output storage."
    suggestion="Check temporary-directory permissions and rerun verification."
    attestation_risk_result_json fail error RISK_ATTESTATION_INVALID "$message" "$suggestion" \
      "$risk" "$current_status" "$signals" "$check" "$anchor" "$target"
    return 0
  }
  if [ "$limited_by_total" = true ] \
    && [ "$(printf '%s' "$execution" | jq -r '.exit_code')" -eq 124 ]; then
    completion_risk_total_timeout_result_json "provider:${check}" "$check" \
      "$risk" "$current_status" "$signals" "$pending" "$execution"
    return 0
  fi
  remaining=$(completion_deadline_remaining_seconds 2>/dev/null || true)
  if [ "$remaining" = 0 ]; then
    completion_risk_total_timeout_result_json "provider:${check}" "$check" \
      "$risk" "$current_status" "$signals" "$pending" "$execution"
    return 0
  fi
  anchor_after=$(attestation_trust_anchor_json "$config" "$check")
  if [ "$(printf '%s' "$anchor_after" | jq -r '.eligible')" != true ]; then
    message="The verify.${check} trust anchor changed while its attestation was being evaluated."
    suggestion="Restore the reviewed verifier and declared files to HEAD, then rerun verification without concurrent modification."
    attestation_risk_result_json fail error RISK_ATTESTATION_UNTRUSTED "$message" "$suggestion" \
      "$risk" "$current_status" "$signals" "$check" "$anchor_after" "$target" null "$execution"
    return 0
  fi
  if [ "$(printf '%s' "$execution" | jq -r '.exit_code')" -ne 0 ]; then
    message="${label} did not pass because the configured verifier exited nonzero."
    suggestion="Recover the external evidence for the current commit and rerun agent-md verify. Output text cannot override the exit status."
    attestation_risk_result_json fail error RISK_ATTESTATION_INVALID "$message" "$suggestion" \
      "$risk" "$current_status" "$signals" "$check" "$anchor" "$target" null "$execution"
    return 0
  fi

  attestation=$(printf '%s' "$execution" | jq -r '.stdout' \
    | jq -c -s 'if length == 1 and (.[0] | type) == "object" then .[0] else empty end' 2>/dev/null)
  if [ -z "$attestation" ] || [ "$(printf '%s' "$attestation" | jq -r '.status // empty')" != pass ]; then
    message="${label} did not produce valid structured evidence for the current commit."
    suggestion="Emit exactly one JSON object with status, kind, origin, and target for the current commit."
    attestation_risk_result_json fail error RISK_ATTESTATION_INVALID "$message" "$suggestion" \
      "$risk" "$current_status" "$signals" "$check" "$anchor" "$target" null "$execution"
    return 0
  fi

  value=$(printf '%s' "$attestation" | jq -r '.kind // empty')
  if [ "$value" != "$check" ]; then
    message="The '${check}' verifier emitted kind '${value:-missing}', which cannot satisfy '${check}'."
    suggestion="Return kind '${check}'; independent evidence and human approval are distinct requirements."
    attestation_risk_result_json fail error RISK_ATTESTATION_KIND_MISMATCH "$message" "$suggestion" \
      "$risk" "$current_status" "$signals" "$check" "$anchor" "$target" "$attestation" "$execution"
    return 0
  fi

  value=$(printf '%s' "$attestation" | jq -r '.origin // empty')
  case "$check:$value" in
    independent:ci|independent:reviewer|independent:human|independent:external-harness|independent:trusted-local-verifier|approval:human) ;;
    *)
      message="The '${check}' attestation origin '${value:-missing}' is not allowed for this requirement."
      suggestion="Use an allowed structured origin backed by the configured trust anchor."
      attestation_risk_result_json fail error RISK_ATTESTATION_ORIGIN_INVALID "$message" "$suggestion" \
        "$risk" "$current_status" "$signals" "$check" "$anchor" "$target" "$attestation" "$execution"
      return 0
      ;;
  esac

  expected_commit=$(printf '%s' "$target" | jq -r '.commit')
  value=$(printf '%s' "$attestation" | jq -r '.target.commit // empty')
  if [ -z "$value" ]; then
    message="The '${check}' attestation has no supported target.commit binding."
    suggestion="Bind the attestation to the exact full HEAD commit and rerun verification."
    attestation_risk_result_json fail error RISK_ATTESTATION_UNBOUND "$message" "$suggestion" \
      "$risk" "$current_status" "$signals" "$check" "$anchor" "$target" "$attestation" "$execution"
    return 0
  fi
  if [ "$value" != "$expected_commit" ]; then
    message="The '${check}' attestation targets a different commit and is stale for the current state."
    suggestion="Obtain fresh evidence bound to commit ${expected_commit}."
    attestation_risk_result_json fail error RISK_ATTESTATION_STALE "$message" "$suggestion" \
      "$risk" "$current_status" "$signals" "$check" "$anchor" "$target" "$attestation" "$execution"
    return 0
  fi

  message="${label} passed for commit ${expected_commit}."
  attestation_risk_result_json pass info VERIFY_PASSED "$message" "" \
    "$risk" "$current_status" "$signals" "$check" "$anchor" "$target" "$attestation" "$execution"
}

risk_summary_json() {
  local results="$1" risk="$2" current_status="$3" signals="$4" status
  status=$(printf '%s' "$results" | jq -r '
    if any(.[]; .status == "fail") then "fail"
    elif any(.[]; .status == "warn") then "warn"
    else "pass" end
  ')
  jq -cn --arg status "$status" --arg risk "$risk" --arg current_status "$current_status" \
    --argjson results "$results" \
    --argjson signals "$(printf '%s' "$signals" | jq -Rsc 'split("\n") | map(select(length > 0))')" '
      {status:$status, risk:(if $risk == "" then null else $risk end),
       current_status:$current_status, observed_signals:$signals, results:$results}
    '
}

# run_risk_contract <verification-summary> [worktree|staged] [completion|advisory] [resolved-control]
# Risk changes required evidence; it never claims that the implementation is
# safe. Final requirements apply only to Status: done at a completion boundary.
run_risk_contract() {
  local verification_summary="$1" scope="${2:-worktree}" boundary="${3:-completion}"
  local progress_content progress_error current_status=absent risk="" relevant_files relevant_status
  local signals="" underrated="" results='[]' result contract config runtime_configured runtime_passed
  local control="${4:-}" control_source control_valid downgrade downgrade_authority control_result
  local remaining pending_providers signals_status

  progress_content=$(state_file_snapshot memory/progress.md "$scope")
  if [ -n "$progress_content" ]; then
    if ! progress_error=$(validate_progress_content "$progress_content"); then
      result=$(policy_result_json fail error STATE_PROGRESS_INVALID "$progress_error" \
        "Restore the documented progress.md structure before claiming completion." memory/progress.md)
      results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
      risk_summary_json "$results" "" "invalid" ""
      return 0
    fi
    current_status=$(progress_status_from_content "$progress_content")
  fi

  [ -n "$control" ] || control=$(effective_control_requirements_json "$scope")
  control_source=$(printf '%s' "$control" | jq -r '.source')
  control_valid=$(printf '%s' "$control" | jq -r '.valid')
  risk=$(printf '%s' "$control" | jq -r '.effective.risk // empty')
  downgrade=$(printf '%s' "$control" | jq -r '.risk_downgrade')
  downgrade_authority=$(printf '%s' "$control" | jq -r '.downgrade_authority')

  remaining=$(completion_deadline_remaining_seconds 2>/dev/null || true)
  if [ "$remaining" = 0 ]; then
    result=$(completion_risk_total_timeout_result_json risk risk "$risk" "$current_status" "" '[]')
    results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
    risk_summary_json "$results" "$risk" "$current_status" ""
    return 0
  fi
  while IFS= read -r control_result; do
    [ -n "$control_result" ] || continue
    # Verification-contract errors are already present in the verification
    # summary; keep the control-specific diagnostics here.
    if [ "$(printf '%s' "$control_result" | jq -r '.code')" != CONFIG_INVALID ]; then
      results=$(printf '%s' "$results" | jq -c --argjson result "$control_result" '. + [$result]')
    fi
  done < <(printf '%s' "$control" | jq -c '.results[]')

  relevant_files=$(risk_changed_files "$scope")
  relevant_status=$?
  if [ "$relevant_status" -ne 0 ]; then
    if [ "$relevant_status" -eq 2 ]; then
      result=$(policy_result_json fail error CONFIG_INVALID "$AGENT_MD_STATE_ERROR" \
        "Fix the state classifier before evaluating Risk.")
      results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
      risk_summary_json "$results" "" "$current_status" ""
      return 0
    fi
  fi
  signals=$(risk_signals_for_files "$relevant_files" "$scope")
  signals_status=$?
  if [ "$signals_status" -eq 124 ]; then
    result=$(completion_risk_total_timeout_result_json risk risk "$risk" "$current_status" "" '[]')
    results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
    risk_summary_json "$results" "$risk" "$current_status" ""
    return 0
  fi

  remaining=$(completion_deadline_remaining_seconds 2>/dev/null || true)
  if [ "$remaining" = 0 ]; then
    result=$(completion_risk_total_timeout_result_json risk risk "$risk" "$current_status" "$signals" '[]')
    results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
    risk_summary_json "$results" "$risk" "$current_status" "$signals"
    return 0
  fi

  if [ -z "$risk" ]; then
    if [ "$current_status" = "done" ]; then
      result=$(risk_result_json fail error CONTROL_BASELINE_REQUIRED \
        "Completion cannot be accepted without a Git-bound Risk baseline." \
        "Create and review .project-control.toml with schema = 1 and an explicit risk, then establish it in Git." \
        "" "$current_status" "$signals" "$(project_control_path)" risk)
      results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
    elif [ -n "$relevant_files" ]; then
      result=$(risk_result_json warn warning RISK_NOT_DECLARED \
        "Operationally relevant work has no effective Risk; coding-agent-control will not silently assume low." \
        "Create .project-control.toml explicitly before claiming completion." \
        "" "$current_status" "$signals" "$relevant_files" risk)
      results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
    fi
    risk_summary_json "$results" "" "$current_status" "$signals"
    return 0
  fi

  if [ "$current_status" = "done" ] && [ "$control_source" = "none" ]; then
    if [ "$boundary" = completion ]; then
      result=$(risk_result_json fail error CONTROL_BASELINE_REQUIRED \
        "The Risk proposal is local working state and is not an established control baseline." \
        "Review and commit .project-control.toml before asking for completion acceptance." \
        "$risk" "$current_status" "$signals" "$(project_control_path)" risk-baseline)
    else
      result=$(risk_result_json warn warning CONTROL_BASELINE_REQUIRED \
        "The staged Risk is not yet an established Git-bound control baseline." \
        "Review and commit .project-control.toml before asking for completion acceptance." \
        "$risk" "$current_status" "$signals" "$(project_control_path)" risk-baseline)
    fi
    results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
  fi

  if [ "$control_valid" != true ]; then
    risk_summary_json "$results" "$risk" "$current_status" "$signals"
    return 0
  fi

  if [ "$downgrade" = "pending" ] && [ "$current_status" = "done" ]; then
    if [ "$downgrade_authority" = approval ]; then
      contract=$(printf '%s' "$verification_summary" | jq -c '.contract')
      config=$(toml_path)
      result=$(risk_evidence_result "$contract" approval \
        CONTROL_RISK_DOWNGRADE_PENDING "$risk" "$current_status" "$signals" "$config" "$scope" '[]')
      results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
      if [ "$(printf '%s' "$result" | jq -r '.status')" = pass ]; then
        risk=$(printf '%s' "$control" | jq -r '.proposal.risk')
        downgrade=authorized
      else
        risk_summary_json "$results" "$risk" "$current_status" "$signals"
        return 0
      fi
    else
      result=$(risk_result_json fail error CONTROL_RISK_DOWNGRADE_PENDING \
        "The completion claim proposes a lower Risk, but the previous Git-bound requirements remain effective." \
        "Establish the downgrade through human out-of-band review or an authority-separated approval bound to the resulting commit." \
        "$risk" "$current_status" "$signals" "$(project_control_path)" risk-downgrade-authority)
      results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
    fi
  fi

  if [ "$control_source" = legacy-progress ] && [ "$(printf '%s' "$control" | jq -r '.legacy')" = true ]; then
    if [ -n "$relevant_files" ]; then
      result=$(risk_result_json warn warning CONTROL_LEGACY_STATE \
        "Risk is still sourced from tracked legacy memory/progress.md." \
        "Migrate explicitly to .project-control.toml; no automatic migration is performed." \
        "$risk" "$current_status" "$signals" memory/progress.md control-baseline)
      results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
    fi
  fi

  underrated=$(risk_underrating_signals "$risk" "$signals")
  if [ -n "$underrated" ]; then
    result=$(risk_result_json warn warning RISK_POSSIBLY_UNDERRATED \
      "Declared Risk '${risk}' may be inconsistent with observed sensitive paths or operations." \
      "Review the declared Risk; signals are advisory and never rewrite it automatically." \
      "$risk" "$current_status" "$underrated" "$relevant_files" risk)
    results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
  fi

  # Missing provider tooling is diagnostic while work is active/verifying.
  # It becomes blocking only when Status: done claims the corresponding
  # high/critical guarantee. The core knows command capabilities, not providers.
  contract=$(printf '%s' "$verification_summary" | jq -c '.contract')
  if [ "$current_status" != "done" ] && [ "$(printf '%s' "$contract" | jq -r '.valid')" = true ]; then
    case "$risk" in
      high|critical)
        config=$(toml_path)
        result=$(risk_attestation_integrity_warning "$contract" independent \
          "$risk" "$current_status" "$signals" "$config")
        [ -z "$result" ] || results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
        result=$(risk_attestation_capability_warning "$contract" independent \
          "$risk" "$current_status" "$signals")
        [ -z "$result" ] || results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
        ;;
    esac
    if [ "$risk" = critical ]; then
      result=$(risk_attestation_integrity_warning "$contract" approval \
        "$risk" "$current_status" "$signals" "$config")
      [ -z "$result" ] || results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
      result=$(risk_attestation_capability_warning "$contract" approval \
        "$risk" "$current_status" "$signals")
      [ -z "$result" ] || results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
    fi
  fi

  if [ "$boundary" != completion ]; then
    if [ "$boundary" = advisory ] && [ "$current_status" = "done" ] \
      && [ "$(printf '%s' "$verification_summary" | jq -r '.status')" != fail ]; then
      contract=$(printf '%s' "$verification_summary" | jq -c '.contract')
      config=$(toml_path)
      case "$risk" in
        high|critical)
          result=$(risk_attestation_integrity_result "$contract" independent \
            "$risk" "$current_status" "$signals" "$config")
          [ -z "$result" ] || results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
          ;;
      esac
      if [ "$risk" = critical ]; then
        result=$(risk_attestation_integrity_result "$contract" approval \
          "$risk" "$current_status" "$signals" "$config")
        [ -z "$result" ] || results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
      fi
    fi
    risk_summary_json "$results" "$risk" "$current_status" "$signals"
    return 0
  fi

  if [ "$current_status" != "done" ] \
    || [ "$(printf '%s' "$verification_summary" | jq -r '.status')" = fail ]; then
    risk_summary_json "$results" "$risk" "$current_status" "$signals"
    return 0
  fi

  contract=$(printf '%s' "$verification_summary" | jq -c '.contract')
  config=$(toml_path)
  case "$risk" in
    medium|high|critical)
      runtime_configured=$(printf '%s' "$contract" | jq '[.checks[] | select((.name == "runtime" or .name == "smoke") and .origin != "not configured")] | length')
      runtime_passed=$(printf '%s' "$verification_summary" | jq '[.results[] | select((.check == "runtime" or .check == "smoke") and .status == "pass")] | length')
      if [ "$runtime_configured" -eq 0 ]; then
        result=$(risk_result_json warn warning RISK_RUNTIME_EVIDENCE_REQUIRED \
          "Risk '${risk}' has no declared runtime or smoke check; applicability cannot be determined automatically." \
          "Review runtime applicability and configure verify.runtime or verify.smoke when executable behavior is in scope." \
          "$risk" "$current_status" "$signals" "" runtime-or-smoke)
        results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
      elif [ "$runtime_passed" -eq 0 ]; then
        result=$(risk_result_json fail error RISK_RUNTIME_EVIDENCE_REQUIRED \
          "Risk '${risk}' declares applicable runtime/smoke verification, but none passed." \
          "Fix and rerun the configured runtime or smoke check before marking the task done." \
          "$risk" "$current_status" "$signals" "" runtime-or-smoke)
        results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
      fi
      ;;
  esac

  case "$risk" in
    high|critical)
      if [ "$risk" = critical ]; then pending_providers='["approval"]'; else pending_providers='[]'; fi
      result=$(risk_evidence_result "$contract" independent \
        RISK_INDEPENDENT_VERIFICATION_REQUIRED "$risk" "$current_status" "$signals" "$config" "$scope" "$pending_providers")
      results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
      if [ "$(printf '%s' "$result" | jq -r '.code')" = VERIFY_TOTAL_TIMEOUT ]; then
        risk_summary_json "$results" "$risk" "$current_status" "$signals"
        return 0
      fi
      ;;
  esac

  if [ "$risk" = critical ]; then
    result=$(risk_evidence_result "$contract" approval \
      RISK_HUMAN_APPROVAL_REQUIRED "$risk" "$current_status" "$signals" "$config" "$scope" '[]')
    results=$(printf '%s' "$results" | jq -c --argjson result "$result" '. + [$result]')
  fi

  risk_summary_json "$results" "$risk" "$current_status" "$signals"
}

combine_policy_summaries() {
  local first="$1" second="$2"
  jq -cn --argjson first "$first" --argjson second "$second" '
    ($first.results + $second.results) as $results |
    {
      status: (if any($results[]; .status == "fail") then "fail"
               elif any($results[]; .status == "warn") then "warn"
               else "pass" end),
      contract: $first.contract,
      risk: ($second.risk // null),
      current_status: ($second.current_status // null),
      observed_signals: ($second.observed_signals // []),
      results: $results
    }
  '
}

progress_transition_allowed() {
  local previous="$1" current="$2"
  [ "$previous" = "$current" ] && return 0
  case "${previous}:${current}" in
    planned:active|active:blocked|active:verifying|blocked:active|\
    verifying:active|verifying:done|done:planned|done:active) return 0 ;;
    *) return 1 ;;
  esac
}

state_file_snapshot() {
  local path="$1" scope="${2:-worktree}"
  if [ "$scope" = staged ]; then
    file_snapshot "$path" staged
  else
    file_snapshot "$path" worktree
  fi
}

validate_gotchas_content() {
  local content="$1"
  printf '%s\n' "$content" | awk '
    function trim(value) {
      gsub(/^[[:space:]]+|[[:space:]]+$/, "", value)
      return value
    }
    function fail(code, message) {
      if (!bad) print code "|" message
      bad = 1
    }
    function finish_item() {
      if (!in_item) return
      if (rule_count == 0) fail("STATE_GOTCHA_RULE_MISSING", "Gotcha " title " is missing a required Rule field.")
      else if (rule_count > 1) fail("STATE_GOTCHA_INVALID", "Gotcha " title " has multiple Rule fields.")
      else if (why_count != 1) fail("STATE_GOTCHA_INVALID", "Gotcha " title " must contain exactly one non-empty Why field.")
    }

    /^<!--/ { if ($0 !~ /-->/) in_comment = 1; next }
    in_comment { if ($0 ~ /-->/) in_comment = 0; next }

    /^# / {
      h1_count++
      if ($0 != "# Active Gotchas") fail("STATE_GOTCHA_INVALID", "The document must start with # Active Gotchas.")
      next
    }

    /^## / {
      finish_item()
      title = substr($0, 4)
      if (trim(title) == "") fail("STATE_GOTCHA_INVALID", "Gotcha headings must be non-empty.")
      in_item = 1
      item_count++
      rule_count = 0
      why_count = 0
      next
    }

    in_item && /^\*\*Rule(:\*\*|\*\*:)/ {
      value = $0
      sub(/^\*\*Rule:\*\*[[:space:]]*/, "", value)
      sub(/^\*\*Rule\*\*:[[:space:]]*/, "", value)
      rule_count++
      if (trim(value) == "") fail("STATE_GOTCHA_RULE_MISSING", "Gotcha " title " has an empty Rule field.")
      next
    }

    in_item && /^\*\*Why(:\*\*|\*\*:)/ {
      value = $0
      sub(/^\*\*Why:\*\*[[:space:]]*/, "", value)
      sub(/^\*\*Why\*\*:[[:space:]]*/, "", value)
      why_count++
      if (trim(value) == "") fail("STATE_GOTCHA_INVALID", "Gotcha " title " has an empty Why field.")
      next
    }

    !in_item && /^- / {
      fail("STATE_GOTCHA_RULE_MISSING", "Gotcha entries must use ## headings and include Rule and Why fields.")
    }

    END {
      finish_item()
      if (h1_count != 1) fail("STATE_GOTCHA_INVALID", "The document must contain exactly one # Active Gotchas heading.")
      exit (bad ? 1 : 0)
    }
  '
}

# state_enforcement_result [worktree|staged] — emits one structured result:
# the highest-priority Integrity failure, otherwise a Quality scope warning.
# Prints nothing when no action is needed.
state_enforcement_result() {
  local scope="${1:-worktree}"
  git rev-parse --is-inside-work-tree &>/dev/null || return 0

  local modified_files working_state_files relevant_files relevant_count progress_changed gotchas_changed
  local progress_content progress_error previous_content previous_status current_status
  local gotchas_content gotchas_error gotchas_code gotchas_message

  if ! load_effective_state_globs "$scope"; then
    policy_result_json \
      "fail" "error" "CONFIG_INVALID" \
      "$AGENT_MD_STATE_ERROR" \
      "Fix the enforcement configuration before finishing."
    return 0
  fi

  modified_files=$(changed_files "$scope")
  # Control and policy resolution use the requested Git snapshot, but progress
  # and gotchas are working state. Pre-commit must therefore inspect their local
  # worktree versions without requiring users to publish them in the index.
  working_state_files=$(changed_files worktree)

  gotchas_changed=$(printf '%s\n' "$working_state_files" | grep -c '^memory/gotchas\.md$' || true)
  gotchas_changed=${gotchas_changed:-0}
  if [ "$gotchas_changed" -gt 0 ]; then
    gotchas_content=$(state_file_snapshot memory/gotchas.md worktree)
    if [ -n "$gotchas_content" ] && ! gotchas_error=$(validate_gotchas_content "$gotchas_content"); then
      gotchas_code=${gotchas_error%%|*}
      gotchas_message=${gotchas_error#*|}
      policy_result_json \
        "fail" "error" "$gotchas_code" \
        "$gotchas_message" \
        "Keep only reusable gotchas and add non-empty Rule and Why fields." \
        "memory/gotchas.md"
      return 0
    fi
  fi

  [ -f "memory/progress.md" ] || return 0

  relevant_files=$(printf '%s\n' "$modified_files" | filter_effectively_relevant_files)
  relevant_count=$(printf '%s\n' "$relevant_files" | grep -c . || true)
  relevant_count=${relevant_count:-0}
  progress_changed=$(printf '%s\n' "$working_state_files" | grep -c '^memory/progress\.md$' || true)
  progress_changed=${progress_changed:-0}

  if [ "$relevant_count" -gt 0 ] || [ "$progress_changed" -gt 0 ]; then
    progress_content=$(state_file_snapshot memory/progress.md worktree)
    if ! progress_error=$(validate_progress_content "$progress_content"); then
      policy_result_json \
        "fail" "error" "STATE_PROGRESS_INVALID" \
        "$progress_error" \
        "Restore the documented progress.md structure before continuing." \
        "memory/progress.md"
      return 0
    fi

    if [ "$progress_changed" -gt 0 ]; then
      previous_content=$(git show HEAD:memory/progress.md 2>/dev/null || true)
      if [ -n "$previous_content" ] \
         && validate_progress_content "$previous_content" >/dev/null 2>&1; then
        previous_status=$(progress_status_from_content "$previous_content")
        current_status=$(progress_status_from_content "$progress_content")
        if ! progress_transition_allowed "$previous_status" "$current_status"; then
          policy_result_json \
            "warn" "warning" "STATE_TRANSITION_INVALID" \
            "The observed progress status change from ${previous_status} to ${current_status} is not a declared direct transition." \
            "Review the transition or capture the required intermediate operational state." \
            "memory/progress.md"
          return 0
        fi
      fi
    fi
  fi

  [ "$relevant_count" -eq 0 ] && return 0

  # Repos may gitignore memory/ (e.g. a global ~/.gitignore excluding it).
  # git diff/ls-files never sees those edits, so progress_changed would be
  # stuck at 0 forever once any relevant file changes. Fall back to mtime:
  # progress.md newer than every modified relevant file counts as updated.
  if [ "$progress_changed" -eq 0 ] && git check-ignore -q memory/progress.md 2>/dev/null; then
    local progress_mtime newest_source_mtime file file_mtime all_sources_exist staged_deletions
    progress_mtime=$(stat_mtime memory/progress.md)
    progress_mtime=${progress_mtime:-0}
    newest_source_mtime=0
    all_sources_exist=1
    staged_deletions=$(git diff --cached --name-only --no-renames --diff-filter=D -- 2>/dev/null)
    while IFS= read -r file; do
      [ -z "$file" ] && continue
      if [ ! -e "$file" ]; then
        # A deletion the index records has no file left to stat. It cannot
        # predate HEAD, so HEAD's commit time is the floor progress must meet.
        # A path missing only from the worktree is still unexplained.
        if ! printf '%s\n' "$staged_deletions" | grep -Fxq -- "$file"; then
          all_sources_exist=0
          continue
        fi
        file_mtime=$(git log -1 --format=%ct HEAD 2>/dev/null)
      else
        file_mtime=$(stat_mtime "$file")
      fi
      file_mtime=${file_mtime:-0}
      if [ "$file_mtime" -gt "$newest_source_mtime" ]; then
        newest_source_mtime=$file_mtime
      fi
    done <<EOF
$relevant_files
EOF
    if [ "$all_sources_exist" -eq 1 ] \
       && [ "$progress_mtime" -ge "$newest_source_mtime" ]; then
      progress_changed=1
    fi
  fi

  if [ "$progress_changed" -eq 0 ]; then
    local paths
    paths=$(printf '%s\n' "$relevant_files" | awk 'NR <= 10')
    policy_result_json \
      "fail" "error" "STATE_PROGRESS_STALE" \
      "${relevant_count} operationally relevant file(s) changed but memory/progress.md was not updated." \
      "Update memory/progress.md to reflect the current task state before finishing." \
      "$paths"
    return 0
  fi

  local task_scope_globs out_of_scope_files out_of_scope_count file
  task_scope_globs=$(progress_scope_from_content "$progress_content")
  [ -n "$task_scope_globs" ] || return 0

  out_of_scope_files=""
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    if ! path_matches_globs "$file" "$task_scope_globs"; then
      if [ -n "$out_of_scope_files" ]; then
        out_of_scope_files="${out_of_scope_files}
${file}"
      else
        out_of_scope_files="$file"
      fi
    fi
  done <<EOF
$relevant_files
EOF

  out_of_scope_count=$(printf '%s\n' "$out_of_scope_files" | grep -c . || true)
  out_of_scope_count=${out_of_scope_count:-0}
  if [ "$out_of_scope_count" -gt 0 ]; then
    policy_result_json \
      "warn" "warning" "QUALITY_OUT_OF_SCOPE_CHANGE" \
      "${out_of_scope_count} operationally relevant file(s) changed outside the declared task Scope." \
      "Review whether Scope or the implementation plan should be adjusted; Scope is not a safety boundary." \
      "$out_of_scope_files"
  fi
}

# state_enforcement_reason [worktree|staged] — backward-compatible human
# adapter used by Claude/Codex Stop hooks and the pre-commit fallback.
state_enforcement_reason() {
  local result result_status
  result=$(state_enforcement_result "${1:-worktree}")
  [ -n "$result" ] || return 0
  result_status=$(printf '%s' "$result" | jq -r '.status')
  [ "$result_status" = "fail" ] && policy_human_message "$result"
}

# Backward-compatible name used by existing Stop wrappers and downstream
# integrations copied from earlier agent-md releases.
progress_stale_reason() {
  state_enforcement_reason worktree
}

visual_contract_from_config() {
  local config="$1" required artifacts freshness toml_error
  local toml_cache_file toml_cache_records toml_cache_status
  toml_document_cache "$config"
  if ! toml_error=$(toml_validate "$config"); then
    jq -cn --arg error "Invalid ${config}: ${toml_error}." '{valid:false,error:$error}'
    return 0
  fi
  required=$(read_toml "$config" visual required)
  artifacts=$(read_toml "$config" visual artifacts_dir)
  freshness=$(read_toml "$config" visual freshness_seconds)
  required=${required:-false}
  artifacts=${artifacts:-.agent/visual}
  freshness=${freshness:-3600}
  if [ "$required" != true ] && [ "$required" != false ]; then
    jq -cn --arg error "Invalid ${config}: visual.required must be true or false." \
      '{valid:false,error:$error}'
    return 0
  fi
  case "$freshness" in
    ''|*[!0-9]*|0)
      jq -cn --arg error "Invalid ${config}: visual.freshness_seconds must be a positive integer." \
        '{valid:false,error:$error}'
      return 0
      ;;
  esac
  jq -cn --argjson required "$required" --arg artifacts "$artifacts" \
    --argjson freshness "$freshness" \
    '{valid:true,required:$required,artifacts_dir:$artifacts,freshness_seconds:$freshness}'
}

effective_visual_contract_json() {
  local scope="${1:-worktree}" config baseline_file proposal_file baseline proposal
  config=$(toml_path)
  baseline_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-baseline-visual.XXXXXX") || return 1
  proposal_file=$(mktemp "${TMPDIR:-/tmp}/agent-md-proposal-visual.XXXXXX") || {
    rm -f "$baseline_file"
    return 1
  }
  case "$config" in
    /*|*'..'*) : > "$baseline_file"; cp "$config" "$proposal_file" 2>/dev/null || : > "$proposal_file" ;;
    *) snapshot_to_temp "$config" head "$baseline_file"; snapshot_to_temp "$config" "$scope" "$proposal_file" ;;
  esac
  baseline=$(visual_contract_from_config "$baseline_file")
  proposal=$(visual_contract_from_config "$proposal_file")
  rm -f "$baseline_file" "$proposal_file"
  if [ "$(printf '%s' "$baseline" | jq -r '.valid')" != true ]; then printf '%s\n' "$baseline"; return 0; fi
  if [ "$(printf '%s' "$proposal" | jq -r '.valid')" != true ]; then printf '%s\n' "$proposal"; return 0; fi
  jq -cn --argjson baseline "$baseline" --argjson proposal "$proposal" '
    if $baseline.required then
      $baseline + {source:"baseline",baseline:$baseline,proposal:$proposal}
    else
      $proposal + {source:(if $proposal.required then "proposal" else "default/proposal" end),baseline:$baseline,proposal:$proposal}
    end
  '
}

# visual_evidence_ok <artifacts_dir> <freshness_seconds>
# Returns 0 when there's at least one fresh, non-empty markdown evidence
# file in <artifacts_dir> that mentions the filename of at least one
# fresh, non-empty image in the same directory. The markdown must also
# include the minimum verification fields agent-md asks for.
#
# This is deliberately opinionated — the agent must write prose about
# what it verified, not just drop a screenshot. A screenshot alone is
# a photo of something, not a verification claim.
visual_evidence_ok() {
  local dir="$1" fresh="$2"
  [ -d "$dir" ] || return 1
  local now
  now=$(date +%s)

  local md img img_name md_mtime img_mtime md_size img_size
  while IFS= read -r md; do
    [ -z "$md" ] && continue
    md_size=$(file_size "$md")
    [ "${md_size:-0}" -gt 0 ] || continue
    md_mtime=$(stat_mtime "$md")
    [ -z "$md_mtime" ] && continue
    [ $((now - md_mtime)) -le "$fresh" ] || continue
    grep -Eiq 'changed files?:' "$md" || continue
    grep -Eiq '(route|url):' "$md" || continue
    grep -Eiq 'viewport:' "$md" || continue
    grep -Eiq '(observed|result):' "$md" || continue

    while IFS= read -r img; do
      [ -z "$img" ] && continue
      img_size=$(file_size "$img")
      [ "${img_size:-0}" -gt 0 ] || continue
      img_mtime=$(stat_mtime "$img")
      [ -z "$img_mtime" ] && continue
      [ $((now - img_mtime)) -le "$fresh" ] || continue
      img_name=$(basename "$img")
      if grep -qF "$img_name" "$md" 2>/dev/null; then
        return 0
      fi
    done < <(find "$dir" -type f \( -name '*.png' -o -name '*.jpg' \
      -o -name '*.jpeg' -o -name '*.webp' -o -name '*.gif' \) 2>/dev/null)
  done < <(find "$dir" -type f -name '*.md' 2>/dev/null)

  return 1
}
