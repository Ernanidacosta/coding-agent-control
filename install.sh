#!/bin/bash
# install.sh — coding-agent-control installer
#
# Usage:
#   ./install.sh                                    # current dir, auto-detect agents
#   ./install.sh /path/to/project                   # specific target, all agents
#   ./install.sh --agent=claude /path/to/project    # Claude Code only
#   ./install.sh --agent=codex,cursor .             # multiple specific
#   ./install.sh --no-githooks /path/to/project     # skip git-hooks fallback
#   ./install.sh --dry-run .                        # show what would change
#   ./install.sh --no-overwrite .                   # create what is missing, never replace
#   ./install.sh --directives=replace .              # explicitly replace local directives, with backups
#   ./install.sh --claude-settings=merge .          # default: idempotent hook merge
#   ./install.sh --claude-settings=replace .        # back up + overwrite
#   ./install.sh --codex-hooks=skip .               # leave an existing .codex/hooks.json unchanged
#   ./install.sh --ref=v1.1.5 .                     # install that release tag (or full commit SHA)
#
# Or via curl (from inside your project dir); the same command installs and updates:
#   curl -fsSL https://raw.githubusercontent.com/Ernanidacosta/coding-agent-control/main/install.sh | bash
#
# Without --ref, piped execution looks up the latest release and runs that
# release's own installer with --ref=<its tag>, so installer and package always
# come from one tag. --ref always fetches that GitHub archive, even when run
# from a local package. Neither falls back to another ref on failure.
#
# Agents supported: claude, codex, cursor, windsurf, all (default)
#
# Defaults (safe by design):
#   --agent=all
#   Canonical historical directives are refreshed. Local additions to a published
#     canonical body are merged into the update. Unknown directives, edited or
#     removed canonical lines, and additions next to updated lines block
#     installation before target writes. Explicit replacement requires
#     --directives=replace; backups remain an additional safeguard.
#     --no-overwrite keeps existing files and reports retained divergent directives.
#   The source package is the directory of this script when it is run from a
#     real file that carries the package markers; piped execution (curl|bash)
#     always fetches the official archive instead of reusing the target.
#   Claude and Codex hook configs are merged by default. Third-party
#     handlers stay in place; coding-agent-control handlers are refreshed without
#     duplication. Explicit skip and replace modes remain available.
#   skip, replace and --no-overwrite all decide what happens to a host config
#     that ALREADY EXISTS. On a target that has none, the file is created
#     complete either way, carrying this project's effective Stop timeout.
#     Whenever one of those choices stops the installer from writing, it says
#     so and reports any Stop envelope it therefore could not synchronize.
#   memory/ files are never overwritten (user state).
#   .githooks/ (pre-commit + commit-msg) is installed but NOT activated on
#     curl|bash. You get a printed command to activate it manually.
#   .agent/ is auto-added to .gitignore (hook scratch + visual evidence).
#   .agent-md/install-provenance.json records which source was installed. It is
#     operational metadata, not a receipt, attestation or integrity proof.

set -e

AGENT="all"
TARGET=""
GITHOOKS="ask"
DRY_RUN=0
NO_OVERWRITE=0
DIRECTIVES_POLICY=safe
DIRECTIVES_PARTIAL=0
CLAUDE_SETTINGS="merge"
CODEX_HOOKS="merge"
REF=""
REF_GIVEN=0

for ARG in "$@"; do
  case $ARG in
    --agent=*)     AGENT="${ARG#*=}" ;;
    --ref=*)       REF="${ARG#*=}"; REF_GIVEN=1 ;;
    --githooks)    GITHOOKS="yes" ;;
    --no-githooks) GITHOOKS="no" ;;
    --dry-run)     DRY_RUN=1 ;;
    --no-overwrite) NO_OVERWRITE=1 ;;
    --directives=*) DIRECTIVES_POLICY="${ARG#*=}" ;;
    --claude-settings=*) CLAUDE_SETTINGS="${ARG#*=}" ;;
    --codex-hooks=*) CODEX_HOOKS="${ARG#*=}" ;;
    --help|-h)
      sed -n '2,24p' "$0"; exit 0 ;;
    *)
      [ -z "$TARGET" ] && TARGET="$ARG"
      ;;
  esac
done

case "$DIRECTIVES_POLICY" in
  safe|replace) ;;
  *) echo "Error: --directives must be safe|replace" >&2; exit 1 ;;
esac
if [ "$DIRECTIVES_POLICY" = replace ] && [ "$NO_OVERWRITE" -eq 1 ]; then
  echo "Error: --directives=replace cannot be combined with --no-overwrite" >&2
  exit 1
fi

case "$CLAUDE_SETTINGS" in
  skip|replace|merge) ;;
  *) echo "Error: --claude-settings must be skip|replace|merge (got '$CLAUDE_SETTINGS')"; exit 1 ;;
esac

case "$CODEX_HOOKS" in
  skip|replace|merge) ;;
  *) echo "Error: --codex-hooks must be skip|replace|merge (got '$CODEX_HOOKS')"; exit 1 ;;
esac

# A ref names one GitHub archive. Its shape is checked before anything is
# fetched, and it never shares the decision with another source override:
# picking a winner silently would install something the caller did not name.
if [ "$REF_GIVEN" -eq 1 ]; then
  case "$REF" in
    ''|-*|/*|*/|*.|*..*|*//*|*.lock|*[!A-Za-z0-9._/-]*)
      echo "Error: --ref must be a release tag or a full commit SHA (got '$REF')"; exit 1 ;;
  esac
  if [ -n "${CODING_AGENT_CONTROL_SOURCE_ARCHIVE:-}" ]; then
    echo "Error: --ref cannot be combined with CODING_AGENT_CONTROL_SOURCE_ARCHIVE; choose one source"; exit 1
  fi
  if [ -n "${CODING_AGENT_CONTROL_SOURCE_URL:-}" ]; then
    echo "Error: --ref cannot be combined with CODING_AGENT_CONTROL_SOURCE_URL; choose one source"; exit 1
  fi
fi

TARGET="${TARGET:-.}"

if [ ! -d "$TARGET" ]; then
  echo "Error: target directory does not exist: $TARGET"; exit 1
fi

# Validate agent list early (don't silently skip unknown names)
VALID_AGENTS="claude codex cursor windsurf all auto"
for A in $(echo "$AGENT" | tr ',' ' '); do
  if ! echo " $VALID_AGENTS " | grep -q " $A "; then
    echo "Error: unknown agent '$A'. Valid: $VALID_AGENTS"; exit 1
  fi
done

# --- Locate source package ---
# An already-installed project also carries AGENT.md, so the presence of
# AGENT.md never proves a directory is the installer's source package. Identity
# is decided by the files only the package ships, and the package directory is
# adopted only when this script is running from a real file inside it. Piped
# execution (curl | bash) has no source file, so it always fetches the archive
# instead of mistaking the target project for the package.
#
# Every run classifies its source for the install provenance:
#   package        this script's own package directory
#   archive-local  CODING_AGENT_CONTROL_SOURCE_ARCHIVE
#   github-ref     --ref, a tag or full commit SHA archive on GitHub
#   url            CODING_AGENT_CONTROL_SOURCE_URL
# With none of these, the latest release's own installer runs with --ref.
GITHUB_ARCHIVE_BASE=https://github.com/Ernanidacosta/coding-agent-control/archive
SOURCE_ARCHIVE_FILE="${CODING_AGENT_CONTROL_SOURCE_ARCHIVE:-}"
if [ "$REF_GIVEN" -eq 1 ]; then
  INSTALL_SOURCE_KIND="github-ref"
  # A full SHA names a commit. Anything else is requested as a tag through
  # refs/tags/, so a branch of the same name can never be installed instead.
  if printf '%s' "$REF" | grep -Eq '^[0-9a-f]{40}$'; then
    SOURCE_ARCHIVE_URL="$GITHUB_ARCHIVE_BASE/$REF.tar.gz"
  else
    SOURCE_ARCHIVE_URL="$GITHUB_ARCHIVE_BASE/refs/tags/$REF.tar.gz"
  fi
elif [ -n "$SOURCE_ARCHIVE_FILE" ]; then
  INSTALL_SOURCE_KIND="archive-local"
  SOURCE_ARCHIVE_URL=""
elif [ -n "${CODING_AGENT_CONTROL_SOURCE_URL:-}" ]; then
  INSTALL_SOURCE_KIND=url
  SOURCE_ARCHIVE_URL="$CODING_AGENT_CONTROL_SOURCE_URL"
else
  INSTALL_SOURCE_KIND=latest-release
  SOURCE_ARCHIVE_URL=""
fi
ARCHIVE_COMMIT=""
PACKAGE_MARKERS="install.sh AGENT.md .claude/hooks/_lib.sh .agent-md/bin/doctor.sh agent-md.toml.example"

is_source_package() {
  local dir="$1" marker
  [ -n "$dir" ] && [ -d "$dir" ] || return 1
  for marker in $PACKAGE_MARKERS; do
    [ -f "$dir/$marker" ] || return 1
  done
  return 0
}

INSTALL_TMPDIR=""
INSTALL_HOOK_CANDIDATE=""
cleanup_install_tmpdir() {
  # Only ever removes a directory this script created with mktemp -d, and
  # leaves the caller's exit status untouched.
  if [ -n "$INSTALL_HOOK_CANDIDATE" ] && [ -f "$INSTALL_HOOK_CANDIDATE" ]; then
    rm -f "$INSTALL_HOOK_CANDIDATE"
  fi
  if [ -n "$INSTALL_TMPDIR" ] && [ -d "$INSTALL_TMPDIR" ]; then
    rm -rf "$INSTALL_TMPDIR"
  fi
}
trap cleanup_install_tmpdir EXIT

fetch_source_package() {
  # Assigns SCRIPT_DIR directly. Returning the path on stdout would mix it with
  # the progress lines printed here.
  local archive extracted dir
  command -v tar >/dev/null 2>&1 || { echo "Error: tar is required to unpack the source package"; exit 1; }
  INSTALL_TMPDIR=$(mktemp -d) || { echo "Error: cannot create a temporary directory for the source package"; exit 1; }
  if [ -n "$SOURCE_ARCHIVE_FILE" ]; then
    [ -f "$SOURCE_ARCHIVE_FILE" ] || { echo "Error: source archive not found: $SOURCE_ARCHIVE_FILE"; exit 1; }
    echo "▸ Unpacking coding-agent-control source archive..."
    archive="$SOURCE_ARCHIVE_FILE"
  else
    command -v curl >/dev/null 2>&1 || { echo "Error: curl is required to download the source package"; exit 1; }
    echo "▸ Downloading coding-agent-control..."
    archive="$INSTALL_TMPDIR/package.tar.gz"
    # Download to a file rather than piping into tar: a piped curl failure is
    # hidden behind tar's exit status.
    if ! curl -fsSL "$SOURCE_ARCHIVE_URL" -o "$archive"; then
      echo "Error: cannot download or unpack $SOURCE_ARCHIVE_URL"
      if [ "$INSTALL_SOURCE_KIND" = github-ref ]; then
        echo "  ref '$REF' was not obtained; no fallback to another ref is attempted"
      fi
      exit 1
    fi
  fi
  # git archive, which GitHub uses, embeds the commit it was made from. That is
  # what the archive declares about itself, recorded as such; nothing here
  # verifies it.
  if command -v git >/dev/null 2>&1 && command -v gzip >/dev/null 2>&1; then
    ARCHIVE_COMMIT=$(gzip -dc "$archive" 2>/dev/null | git get-tar-commit-id 2>/dev/null || true)
    printf '%s' "$ARCHIVE_COMMIT" | grep -Eq '^[0-9a-f]{40}$' || ARCHIVE_COMMIT=""
  fi
  tar -xzf "$archive" -C "$INSTALL_TMPDIR" \
    || { echo "Error: cannot unpack the coding-agent-control source archive"; exit 1; }
  extracted=""
  if is_source_package "$INSTALL_TMPDIR"; then
    extracted="$INSTALL_TMPDIR"
  else
    for dir in "$INSTALL_TMPDIR"/*; do
      if is_source_package "$dir"; then extracted="$dir"; break; fi
    done
  fi
  [ -n "$extracted" ] || { echo "Error: the fetched archive is not a complete coding-agent-control package"; exit 1; }
  SCRIPT_DIR="$extracted"
}

LATEST_RELEASE_URL=https://github.com/Ernanidacosta/coding-agent-control/releases/latest
RELEASE_INSTALLER_BASE=https://raw.githubusercontent.com/Ernanidacosta/coding-agent-control/refs/tags

# GitHub redirects the latest-release page to that release's tag page, so the
# tag is read from where the redirect ends, without the API or a token. The
# release's own installer then does the whole install from its own tag.
run_latest_release_installer() {
  local page tag installer
  command -v curl >/dev/null 2>&1 || { echo "Error: curl is required to find the latest release"; exit 1; }
  echo "▸ Looking up the latest coding-agent-control release..."
  page=$(curl -fsSL -o /dev/null -w '%{url_effective}' "$LATEST_RELEASE_URL") || page=""
  tag="${page#https://github.com/Ernanidacosta/coding-agent-control/releases/tag/}"
  case "$tag" in
    "$page"|''|-*|.*|*.|*..*|*.lock|*[!A-Za-z0-9._-]*)
      echo "Error: cannot resolve the latest coding-agent-control release from $LATEST_RELEASE_URL"
      echo "  nothing was installed and no fallback is attempted; pin a release with --ref=<tag>"
      exit 1 ;;
  esac
  echo "▸ Latest release: $tag"
  INSTALL_TMPDIR=$(mktemp -d) || { echo "Error: cannot create a temporary directory for the installer"; exit 1; }
  installer="$INSTALL_TMPDIR/install.sh"
  if ! curl -fsSL "$RELEASE_INSTALLER_BASE/$tag/install.sh" -o "$installer"; then
    echo "Error: cannot download $RELEASE_INSTALLER_BASE/$tag/install.sh"
    echo "  nothing was installed and no fallback is attempted"
    exit 1
  fi
  local status=0
  bash "$installer" "$@" "--ref=$tag" || status=$?
  exit "$status"
}

SCRIPT_DIR=""
INSTALL_SOURCE_MODE="package"
if [ "$REF_GIVEN" -eq 0 ] && [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  if SCRIPT_CANDIDATE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd 2>/dev/null)"; then
    :
  else
    SCRIPT_CANDIDATE=""
  fi
  if is_source_package "$SCRIPT_CANDIDATE"; then
    SCRIPT_DIR="$SCRIPT_CANDIDATE"
  fi
fi

if [ -n "$SCRIPT_DIR" ]; then
  if [ -n "$SOURCE_ARCHIVE_FILE" ] || [ -n "${CODING_AGENT_CONTROL_SOURCE_URL:-}" ]; then
    echo "  ! CODING_AGENT_CONTROL_SOURCE_* is ignored: this script runs from its own package"
  fi
  INSTALL_SOURCE_KIND=package
  REF=""
  SOURCE_ARCHIVE_URL=""
elif [ "$INSTALL_SOURCE_KIND" = latest-release ]; then
  run_latest_release_installer "$@"
else
  INSTALL_SOURCE_MODE="archive"
  fetch_source_package
fi

if ! is_source_package "$SCRIPT_DIR"; then
  echo "Error: cannot locate a complete coding-agent-control source package in $SCRIPT_DIR"
  exit 1
fi

if ! command -v jq &>/dev/null; then
  echo "  ! jq not found. Hooks require jq for JSON parsing; install jq before relying on enforcement."
fi

# Shared timing constants keep installer materialization aligned with runtime
# preflight. Sourcing the library defines functions only; it performs no hook
# or verification action.
if [ -f "$SCRIPT_DIR/.claude/hooks/_lib.sh" ]; then
  # shellcheck source=.claude/hooks/_lib.sh
  # shellcheck disable=SC1091
  . "$SCRIPT_DIR/.claude/hooks/_lib.sh"
fi

# Detect curl|bash (stdin not a tty). We use this to keep defaults safe.
NON_INTERACTIVE=0
[ ! -t 0 ] && NON_INTERACTIVE=1

# Resolve which agents to install for
if [ "$AGENT" = "all" ] || [ "$AGENT" = "auto" ]; then
  AGENT_LIST="claude codex cursor windsurf"
else
  AGENT_LIST=$(echo "$AGENT" | tr ',' ' ')
fi

echo "▸ Installing coding-agent-control directives → $TARGET"
if [ "$INSTALL_SOURCE_MODE" = archive ]; then
  case "$INSTALL_SOURCE_KIND" in
    github-ref) echo "▸ Source: fetched package archive (github-ref $REF)" ;;
    *) echo "▸ Source: fetched package archive ($INSTALL_SOURCE_KIND)" ;;
  esac
else
  echo "▸ Source: $SCRIPT_DIR"
fi
echo "▸ Target agents: $AGENT_LIST"
[ "$DRY_RUN" -eq 1 ] && echo "▸ DRY RUN — no files will be changed"
echo ""

# --- Helpers ---
skip_existing() {
  # Return 0 if we should SKIP (file exists and --no-overwrite)
  if [ "$NO_OVERWRITE" -eq 1 ] && [ -e "$1" ]; then
    echo "  · skip (exists)    $(basename "$1")"
    return 0
  fi
  return 1
}

backup_if_exists() {
  [ "$DRY_RUN" -eq 1 ] && return 0
  if [ -f "$1" ] && [ ! -L "$1" ]; then
    # Avoid clobbering an existing *.bak
    local BAK="$1.bak"
    local N=1
    while [ -e "$BAK" ] || [ -L "$BAK" ]; do BAK="$1.bak.$N"; N=$((N + 1)); done
    mv "$1" "$BAK"
    echo "  ! backed up $(basename "$1") → $(basename "$BAK")"
  fi
}

# Same-file guard. `-ef` compares device and inode, so it recognizes an
# identical file reached through a different path, a symlink, or a hard link.
# Backing up a destination that IS the source would move the source away and
# leave nothing to copy, so every writer consults this first.
same_file() {
  [ -e "$1" ] && [ -e "$2" ] && [ "$1" -ef "$2" ]
}

report_same_file() {
  echo "  · already current  $1 (source is the target file)"
}

copy_file() {
  # src, dst, label
  local src="$1" dst="$2" label="$3"
  skip_existing "$dst" && return 0
  if same_file "$src" "$dst"; then
    report_same_file "$label"
    return 0
  fi
  if [ ! -f "$src" ]; then
    echo "Error: installer source file is missing: $src"
    exit 1
  fi
  # Reinstalling an unchanged file must not manufacture another backup.
  if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
    echo "  · already current  $label"
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "  → would write     $label"
    return 0
  fi
  backup_if_exists "$dst"
  cp "$src" "$dst"
  echo "  ✓ $label"
}

copy_with_agent_body() {
  # dst, label, format
  local dst="$1" label="$2" format="$3" body="$SCRIPT_DIR/AGENT.md" staged
  skip_existing "$dst" && return 0
  if same_file "$body" "$dst"; then
    report_same_file "$label"
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "  → would write     $label"
    return 0
  fi
  mkdir -p "$(dirname "$dst")"
  # Compose into a temporary file first: a redirection straight onto $dst would
  # truncate it before AGENT.md is read if the two ever resolved to one file.
  staged=$(mktemp)
  if ! compose_directive "$format" "$body" > "$staged"; then
    rm -f "$staged"
    echo "Error: cannot compose $label" >&2
    exit 1
  fi
  install_staged_file "$staged" "$dst" "$label"
}

install_staged_file() {
  # staged, dst, label. Moves the staged file into place.
  local staged="$1" dst="$2" label="$3" mode_bits
  if [ -f "$dst" ] && cmp -s "$staged" "$dst"; then
    rm -f "$staged"
    echo "  · already current  $label"
    return 0
  fi
  # New local rules remain private; replacing an existing regular file keeps
  # the mode its owner chose, just like the hook transport configurations.
  if [ -f "$dst" ] && [ ! -L "$dst" ]; then
    mode_bits=$(stat -c '%a' "$dst" 2>/dev/null || stat -f '%Lp' "$dst" 2>/dev/null) \
      || { rm -f "$staged"; echo "Error: cannot read mode of $dst" >&2; exit 1; }
    chmod "$mode_bits" "$staged" \
      || { rm -f "$staged"; echo "Error: cannot preserve mode of $dst" >&2; exit 1; }
  fi
  backup_if_exists "$dst"
  mv "$staged" "$dst"
  echo "  ✓ $label"
}

# --- Hook transport configuration ---
#
# Claude settings.json and Codex hooks.json are installed through a staged
# candidate. The candidate is resolved completely — merged with what is already
# installed, then materialized with the target's effective Stop envelope —
# before the installed file is read for comparison or moved aside.
#
# The order matters. Merging straight onto the target imports the *package's*
# Stop timeout, which materialization then has to recompute from the *target's*
# completion budget. Comparing the post-merge file against the target therefore
# always differed, so every reinstall took a backup, wrote the package
# envelope, and recomputed the target envelope right back: one new .bak per run
# holding byte-identical content. Resolving the candidate first makes the
# comparison answer the only question worth asking — does the effective result
# change?

hook_config_merge() {
  # existing, package, out. Command strings identify the handlers owned by
  # coding-agent-control. Existing copies of those handlers are refreshed; every
  # other top-level key, event, group, and handler is preserved byte-for-byte
  # at the JSON-value level. Releases before v1.0.0-rc4 wrote the Claude
  # handlers with $CLAUDE_PROJECT_DIR unquoted; that spelling is still owned,
  # so an upgrade replaces it instead of keeping it beside the quoted one.
  local existing="$1" package="$2" out="$3"
  jq -s '
    .[0] as $existing | .[1] as $agent_md |

    def commands($groups):
      [$groups[]?.hooks[]?.command // empty] |
      . + [.[] | select(startswith("\"$CLAUDE_PROJECT_DIR\"/")) |
        "$CLAUDE_PROJECT_DIR/" + ltrimstr("\"$CLAUDE_PROJECT_DIR\"/")];

    def remove_owned($groups; $owned):
      [$groups[]? |
        . as $group |
        if ($group | has("hooks")) then
          ($group.hooks | map(
            select((.command // "") as $command |
              ($owned | index($command)) == null)
          )) as $remaining |
          if ($remaining | length) > 0
          then $group * {hooks: $remaining}
          else empty
          end
        else $group
        end
      ];

    (($existing * ($agent_md | del(.hooks)))) as $result |
    (((($existing.hooks // {}) | keys) +
      (($agent_md.hooks // {}) | keys)) | unique) as $events |
    $result |
    .hooks = reduce $events[] as $event ({};
      (commands($agent_md.hooks[$event] // [])) as $owned |
      .[$event] = (
        remove_owned($existing.hooks[$event] // []; $owned) +
        ($agent_md.hooks[$event] // [])
      )
    )
  ' "$existing" "$package" > "$out" 2>/dev/null
}

hook_config_equivalent() {
  # Object key order carries no meaning in these configs; handler array order
  # does, and `jq -S` sorts keys while leaving arrays alone. Canonicalizing for
  # the comparison only keeps the persisted file in its authored order, so a
  # pure reordering never manufactures a backup and a real edit always does.
  # A file that will not parse is never declared equivalent.
  local a="$1" b="$2" canonical_a canonical_b
  [ -f "$a" ] && [ -f "$b" ] || return 1
  cmp -s "$a" "$b" && return 0
  canonical_a=$(jq -S . "$a" 2>/dev/null) || return 1
  canonical_b=$(jq -S . "$b" 2>/dev/null) || return 1
  [ "$canonical_a" = "$canonical_b" ]
}

INSTALL_COMPLETION_CONTEXT=""
INSTALL_COMPLETION_CONTEXT_STATE=""

install_completion_budget_seconds() {
  # Resolve the target's effective completion budget once per run with the same
  # core resolver used at runtime, including legacy derived and explicit total
  # budgets. Both the value and the reason it is unavailable are cached so each
  # host reports one consistent diagnosis.
  if [ -z "$INSTALL_COMPLETION_CONTEXT_STATE" ]; then
    if ! command -v completion_evaluation_context_json >/dev/null 2>&1; then
      INSTALL_COMPLETION_CONTEXT_STATE=missing
    elif ! INSTALL_COMPLETION_CONTEXT=$(
      cd "$TARGET" || exit 1
      AGENT_MD_TOML=agent-md.toml completion_evaluation_context_json worktree host
    ); then
      INSTALL_COMPLETION_CONTEXT_STATE=unresolved
    elif ! printf '%s' "$INSTALL_COMPLETION_CONTEXT" | jq -e \
      '.contract.valid and .control.valid and .budget.valid and .budget.bounded' >/dev/null; then
      INSTALL_COMPLETION_CONTEXT_STATE=invalid
    else
      INSTALL_COMPLETION_CONTEXT_STATE=ok
    fi
  fi
  [ "$INSTALL_COMPLETION_CONTEXT_STATE" = ok ] || return 1
  printf '%s' "$INSTALL_COMPLETION_CONTEXT" | jq -r '.budget.seconds'
}

INSTALL_STOP_ENVELOPE_NOTE=""
materialize_stop_timeout() {
  # candidate, host. Rewrites the staged candidate so the Stop handler carries
  # the envelope this target resolves to. The package ships its own envelope;
  # leaving it in place would install one project's budget into another.
  # Failure leaves the candidate as it is and is reported, never silently
  # downgraded.
  local candidate="$1" host="$2" total reserve desired needle updated child_needle child_desired
  INSTALL_STOP_ENVELOPE_NOTE=""
  case "$host" in
    claude) needle='.claude/hooks/stop-verify.sh' ;;
    codex) needle='.codex/hooks/stop.sh' ;;
    *) return 1 ;;
  esac
  command -v jq >/dev/null 2>&1 || return 0
  if ! total=$(install_completion_budget_seconds); then
    case "$INSTALL_COMPLETION_CONTEXT_STATE" in
      missing)
        echo "  ! shared budget resolver unavailable — ${host} Stop timeout left unchanged" ;;
      invalid)
        echo "  ! completion budget is invalid — runtime verification remains fail-closed" ;;
    esac
    return 0
  fi
  reserve=$(completion_host_reservation_seconds "$host")
  desired=$((total + reserve))
  child_needle="$needle"
  if [ "$host" = claude ]; then child_needle='.claude/hooks/subagent-lifecycle.sh'; fi
  child_desired=$((total + $(completion_host_reservation_seconds "$host" SubagentStop)))
  updated=$(mktemp)
  if jq --arg needle "$needle" --arg child_needle "$child_needle" --argjson child_desired "$child_desired" --argjson desired "$desired" '
    def set_owned_timeout: map(
      .hooks |= map(
        if ((.command // "") | contains($needle)) then .timeout = $desired else . end
      )
    );
    .hooks.Stop |= set_owned_timeout |
    if .hooks.SubagentStop != null then
      .hooks.SubagentStop |= map(.hooks |= map(
        if ((.command // "") | contains($child_needle)) then .timeout = $child_desired else . end
      )) else . end
  ' "$candidate" > "$updated"; then
    mv "$updated" "$candidate"
    INSTALL_STOP_ENVELOPE_NOTE="${host} Stop timeout (${desired}s = ${total}s core + ${reserve}s reserved)"
  else
    rm -f "$updated"
    echo "  ! could not materialize ${host} Stop timeout — runtime preflight will fail closed"
  fi
  return 0
}

warn_unsynchronized_envelope() {
  # host. Called when a user policy told the installer to leave an existing
  # host config alone. Declining to write also means declining to synchronize
  # the Stop envelope, and staying quiet would let the run read as "installed
  # and compatible" when the installer never made it so. Only a real mismatch
  # is reported; an envelope that already matches stays silent.
  local host="$1" total reserve desired installed
  command -v jq >/dev/null 2>&1 || return 0
  total=$(install_completion_budget_seconds) || return 0
  reserve=$(completion_host_reservation_seconds "$host")
  desired=$((total + reserve))
  installed=$(completion_host_timeout_seconds "$host" "$TARGET" 2>/dev/null) || installed=""
  if [ -z "$installed" ]; then
    echo "    ! ${host} Stop timeout not synchronized by your policy — this project needs ${desired}s and none is resolvable"
  elif [ "$installed" -ne "$desired" ]; then
    echo "    ! ${host} Stop timeout not synchronized by your policy — installed ${installed}s, this project needs ${desired}s"
  fi
}

install_hook_config() {
  # src, dst, label, mode, host.
  local src="$1" dst="$2" label="$3" mode="$4" host="$5"
  local candidate outcome mode_bits

  if same_file "$src" "$dst"; then
    report_same_file "$label"
    return 0
  fi
  if [ ! -f "$src" ]; then
    echo "Error: installer source file is missing: $src"
    exit 1
  fi

  # Stage beside the destination so the final mv is a same-filesystem rename
  # and the target is never left partially written. A dry run may reach here
  # before the directory exists, and never moves anything, so it falls back to
  # the ordinary temp area.
  if [ -d "$(dirname "$dst")" ]; then
    candidate=$(mktemp "$(dirname "$dst")/.$(basename "$dst").install.XXXXXX")
  else
    candidate=$(mktemp)
  fi
  INSTALL_HOOK_CANDIDATE="$candidate"
  if [ ! -f "$dst" ]; then
    # Nothing installed yet, so there is nothing for skip or --no-overwrite to
    # protect: both govern replacing a file that already exists. The package
    # file is the candidate and it is finished like any other write, because a
    # config created half-configured is not what either flag asks for.
    cp "$src" "$candidate"
    outcome=""
  else
    if [ "$NO_OVERWRITE" -eq 1 ]; then
      rm -f "$candidate"
    INSTALL_HOOK_CANDIDATE=""
      echo "  · skip (exists)    $label"
      warn_unsynchronized_envelope "$host"
      return 0
    fi
    case "$mode" in
      skip)
        rm -f "$candidate"
    INSTALL_HOOK_CANDIDATE=""
        echo "  · $label exists — not touched"
        warn_unsynchronized_envelope "$host"
        return 0
        ;;
      replace)
        cp "$src" "$candidate"
        outcome="replaced, backup kept"
        ;;
      merge)
        if ! command -v jq >/dev/null 2>&1; then
          rm -f "$candidate"
    INSTALL_HOOK_CANDIDATE=""
          echo "  ! jq required to merge $label — existing file left unchanged"
          return 0
        fi
        if ! hook_config_merge "$dst" "$src" "$candidate"; then
          rm -f "$candidate"
    INSTALL_HOOK_CANDIDATE=""
          echo "  ! merge failed for $label — existing file left unchanged"
          return 0
        fi
        outcome="merged; third-party hooks preserved"
        ;;
    esac
  fi

  materialize_stop_timeout "$candidate" "$host"

  if hook_config_equivalent "$candidate" "$dst"; then
    rm -f "$candidate"
    INSTALL_HOOK_CANDIDATE=""
    echo "  · already current  $label"
    [ -z "$INSTALL_STOP_ENVELOPE_NOTE" ] || echo "  · $INSTALL_STOP_ENVELOPE_NOTE"
    return 0
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    rm -f "$candidate"
    INSTALL_HOOK_CANDIDATE=""
    if [ -z "$outcome" ]; then
      echo "  → would write     $label"
    else
      echo "  → would write     $label ($outcome)"
    fi
    [ -z "$INSTALL_STOP_ENVELOPE_NOTE" ] || echo "  → would set       $INSTALL_STOP_ENVELOPE_NOTE"
    return 0
  fi

  # mktemp creates the candidate 0600. Every other installed file arrives
  # through cp, which follows the umask, so an existing file keeps the mode the
  # project gave it and a new one gets the ordinary default instead of
  # inheriting a mode private to whoever ran the installer.
  if [ -f "$dst" ]; then
    mode_bits=$(stat -c '%a' "$dst" 2>/dev/null || stat -f '%Lp' "$dst" 2>/dev/null || echo "")
  else
    mode_bits=$(printf '%o' "$((0666 & ~0$(umask)))")
  fi
  [ -z "$mode_bits" ] || chmod "$mode_bits" "$candidate"
  backup_if_exists "$dst"
  mv "$candidate" "$dst"
  INSTALL_HOOK_CANDIDATE=""
  if [ -z "$outcome" ]; then
    echo "  ✓ $label"
  else
    echo "  ✓ $label ($outcome)"
  fi
  [ -z "$INSTALL_STOP_ENVELOPE_NOTE" ] || echo "  ✓ $INSTALL_STOP_ENVELOPE_NOTE"
}

# Exact historical bytes only. Provenance, a familiar title, or matching
# aliases cannot establish that a user's directives are safe to replace.
# Keep this catalog from published release bytes, separately for each format.
# When a release changes AGENT.md, the previous body moves to
# .agent-md/directive-bases/ so customized copies of it can still be merged.
canonical_directive_digest() {
  local format="$1" digest="$2"
  case "$format" in
    plain)
      case "$digest" in
        # v1.0.0, v1.0.0-rc3, v1.0.0-rc4
        9a35be1b1e8730ade82a4bbeaa7e1bd8d5a9302b6a05a68e16c8d54183624693) return 0 ;;
        # v1.0.0-rc1, v1.0.0-rc2
        d3e4206f0a4b6b038fd5f0fb84d8ad1a89780d0229ee12e7190d9950e8a87728) return 0 ;;
        # v1.0.1, v1.0.1-rc1, v1.0.2, v1.0.2-rc1
        fcb76e2cf412b20f1d34f3da9fb88eddf6460f50350a3abd9655e753ec5d920e) return 0 ;;
        # v1.1.0, v1.1.0-rc1, v1.1.0-rc2, v1.1.1, v1.1.2, v1.1.3
        7571322908f0a6ab36428824c6f33233dad5eb80712276ea5dd65ecd79ba935e) return 0 ;;
        # v1.1.4
        8aad4cfd8563f124c1b570cfdff674c19cabde8b93b4ed34433aacd0a7d534fb) return 0 ;;
      esac
      ;;
    cursor)
      case "$digest" in
        # v1.0.0, v1.0.0-rc3, v1.0.0-rc4
        8025236bd4f6ba5b78515f46f5117c59adbee657563cc67f619a7e4b5b36b2fa) return 0 ;;
        # v1.0.0-rc1, v1.0.0-rc2
        cd3fd4240c1a713a6c2ab8a2467bd3c8c7af140b9bc91b0c6bc87a92bb038959) return 0 ;;
        # v1.0.1, v1.0.1-rc1, v1.0.2, v1.0.2-rc1
        e202d9c53c01363de50f97e570bae2e13cd8de664325d0d7451973af0dea5431) return 0 ;;
        # v1.1.0, v1.1.0-rc1, v1.1.0-rc2, v1.1.1, v1.1.2, v1.1.3
        879a0db29ac61af30300d66b1f7f3fdce9480bac75d99e355a2bb70644cd1095) return 0 ;;
        # v1.1.4
        d7351883870cdef5b82ac6ce369b0baf52e1c06a0d8d34edcab0a36996df0c28) return 0 ;;
      esac
      ;;
    windsurf)
      case "$digest" in
        # v1.0.0, v1.0.0-rc3, v1.0.0-rc4
        559e539a7e4ea1d1b68cec3c2c40c3afa1f980b7a52fd16c204e9f50079a4aff) return 0 ;;
        # v1.0.0-rc1, v1.0.0-rc2
        4d42e05da136e809ec5f2988fb90eb5dbe1c18714d8cb4661b34a0ef11a6c033) return 0 ;;
        # v1.0.1, v1.0.1-rc1, v1.0.2, v1.0.2-rc1
        81bc33237c41e553b8c2b57526feb85c26792ad680403d7546169f7783e8414d) return 0 ;;
        # v1.1.0, v1.1.0-rc1, v1.1.0-rc2, v1.1.1, v1.1.2, v1.1.3
        a39d9ae6e07392ae723a90aa55b6b6d4d1742195e6031b9d149760e2ab966812) return 0 ;;
        # v1.1.4
        a86417a362d283aa1123000cc9ebed42a57225025a0e583d05736644ec26dc30) return 0 ;;
      esac
      ;;
  esac
  return 1
}

# Local additions to a published canonical body are carried into the update by
# a three-way merge. A base qualifies only when the local file keeps every one
# of its lines, in order; the closest qualifying body is the base and a tie is
# ambiguous. Provenance plays no part. Results are prepared here, before any
# target write, and installed by install_directive.
DIRECTIVE_MERGE_DIR=""
DIRECTIVE_MERGE_REASON=""
DIRECTIVE_MERGED_PATHS=""

compose_directive() {
  # format, body. Fails when any part cannot be written.
  case "$1" in
    cursor) printf '%s\n\n' "$CURSOR_DIRECTIVE_HEADER" || return 1 ;;
    windsurf) printf '%s\n\n' "$WINDSURF_DIRECTIVE_HEADER" || return 1 ;;
  esac
  cat "$2"
}

directive_merge_slot() {
  # path. Where the prepared merge result for that path is kept.
  printf '%s/%s\n' "$DIRECTIVE_MERGE_DIR" "$(printf '%s' "$1" | tr '/' '_')"
}

# Runs where errexit is suppressed, so every step checks its own status and
# any unexpected failure rejects the merge instead of accepting partial output.
merge_preparation_failed() {
  DIRECTIVE_MERGE_REASON="merge preparation failed: $1"
  return 1
}

directive_merge_prepare() {
  # path, format, dst
  local path="$1" format="$2" dst="$3" work body digest numstat added deleted rest
  local best="" best_added="" tied=0 status
  if ! command -v git >/dev/null 2>&1; then
    DIRECTIVE_MERGE_REASON="local directives; git is required to merge them"
    return 1
  fi
  if [ -z "$DIRECTIVE_MERGE_DIR" ]; then
    if [ -z "$INSTALL_TMPDIR" ]; then
      INSTALL_TMPDIR=$(mktemp -d) || { merge_preparation_failed "cannot create a temporary directory"; return 1; }
    fi
    DIRECTIVE_MERGE_DIR="$INSTALL_TMPDIR/directive-merge"
  fi
  if ! mkdir -p "$DIRECTIVE_MERGE_DIR" || ! work=$(mktemp -d "$DIRECTIVE_MERGE_DIR/work.XXXXXX"); then
    merge_preparation_failed "cannot create a temporary directory"
    return 1
  fi
  for body in "$SCRIPT_DIR/AGENT.md" "$SCRIPT_DIR/.agent-md/directive-bases/"*.md; do
    [ -f "$body" ] || continue
    compose_directive "$format" "$body" > "$work/candidate" \
      || { merge_preparation_failed "cannot read ${body#"$SCRIPT_DIR"/}"; return 1; }
    if [ "$body" != "$SCRIPT_DIR/AGENT.md" ]; then
      digest=$(verification_receipt_sha256_stream < "$work/candidate") \
        || { merge_preparation_failed "cannot hash ${body#"$SCRIPT_DIR"/}"; return 1; }
      canonical_directive_digest "$format" "$digest" || continue
    fi
    status=0
    numstat=$(git diff --no-index --numstat -- "$work/candidate" "$dst") || status=$?
    if [ "$status" -eq 0 ] && [ -z "$numstat" ]; then
      added=0 deleted=0
    elif [ "$status" -eq 1 ] && [ "$(printf '%s\n' "$numstat" | wc -l)" -eq 1 ]; then
      read -r added deleted rest <<< "$numstat" || { merge_preparation_failed "cannot read git diff output"; return 1; }
      if ! [[ "$added" =~ ^[0-9]+$ && "$deleted" =~ ^[0-9]+$ ]]; then
        merge_preparation_failed "unexpected git diff output"
        return 1
      fi
    else
      merge_preparation_failed "git diff exited $status"
      return 1
    fi
    [ "$deleted" -eq 0 ] || continue
    if [ -z "$best" ] || [ "$added" -lt "$best_added" ]; then
      mv -f "$work/candidate" "$work/base" || { merge_preparation_failed "cannot stage the base"; return 1; }
      best="$body" best_added="$added" tied=0
    elif [ "$added" -eq "$best_added" ]; then
      status=0
      cmp -s "$work/candidate" "$work/base" || status=$?
      case "$status" in
        0) ;;
        1) tied=1 ;;
        *) merge_preparation_failed "cannot compare bases"; return 1 ;;
      esac
    fi
  done
  if [ -z "$best" ]; then
    DIRECTIVE_MERGE_REASON="local or unrecognized directives; they do not keep a published canonical body intact"
    return 1
  fi
  if [ "$tied" -eq 1 ]; then
    DIRECTIVE_MERGE_REASON="local directives with an ambiguous canonical base"
    return 1
  fi
  compose_directive "$format" "$SCRIPT_DIR/AGENT.md" > "$work/new" \
    || { merge_preparation_failed "cannot read AGENT.md"; return 1; }
  : > "$work/merged" || { merge_preparation_failed "cannot stage the merge result"; return 1; }
  status=0
  git merge-file -p -q "$dst" "$work/base" "$work/new" > "$work/merged" || status=$?
  # git merge-file reports the number of conflicts, capped at 127; larger values are errors.
  if [ "$status" -ge 1 ] && [ "$status" -le 127 ]; then
    DIRECTIVE_MERGE_REASON="local additions overlap the update"
    return 1
  fi
  [ "$status" -eq 0 ] || { merge_preparation_failed "git merge-file exited $status"; return 1; }
  mv -f "$work/merged" "$(directive_merge_slot "$path")" \
    || { merge_preparation_failed "cannot stage the merge result"; return 1; }
  DIRECTIVE_MERGED_PATHS="$DIRECTIVE_MERGED_PATHS|$path|"
}

# All checks precede the first target write, including Git metadata.
# Parent symlinks and non-directory parents must not redirect writes elsewhere.
directive_preflight() {
  local path="$1" format="$2" dst parent digest
  dst="$TARGET/$path"
  parent="${path%/*}"
  if [ "$parent" != "$path" ]; then
    while :; do
      if [ -L "$TARGET/$parent" ] || { [ -e "$TARGET/$parent" ] && [ ! -d "$TARGET/$parent" ]; }; then
        printf '  LOCAL_DIRECTIVES_CONFLICT: %s (unsafe parent: %s)\n' "$path" "$parent" >&2
        return 1
      fi
      [[ "$parent" == */* ]] || break
      parent="${parent%/*}"
    done
  fi
  if [ -L "$dst" ] || { [ -e "$dst" ] && { [ ! -f "$dst" ] || [ ! -r "$dst" ]; }; }; then
    printf '  LOCAL_DIRECTIVES_CONFLICT: %s (unsafe or unreadable destination)\n' "$path" >&2
    return 1
  fi
  [ -e "$dst" ] || return 0

  case "$format" in
    plain) cmp -s "$dst" "$SCRIPT_DIR/AGENT.md" && return 0 ;;
    cursor) cmp -s "$dst" <(printf '%s\n\n' "$CURSOR_DIRECTIVE_HEADER"; cat "$SCRIPT_DIR/AGENT.md") && return 0 ;;
    windsurf) cmp -s "$dst" <(printf '%s\n\n' "$WINDSURF_DIRECTIVE_HEADER"; cat "$SCRIPT_DIR/AGENT.md") && return 0 ;;
  esac

  if [ "$NO_OVERWRITE" -eq 1 ]; then
    DIRECTIVES_PARTIAL=1
    printf '  LOCAL_DIRECTIVES_PARTIAL: %s (existing directives retained)\n' "$path"
    return 0
  fi
  if [ "$DIRECTIVES_POLICY" = replace ]; then
    printf '  ! explicit replacement requested: %s (backup retained)\n' "$path"
    return 0
  fi
  if digest=$(verification_receipt_sha256_stream < "$dst") && canonical_directive_digest "$format" "$digest"; then
    return 0
  fi
  directive_merge_prepare "$path" "$format" "$dst" && return 0
  printf '  LOCAL_DIRECTIVES_CONFLICT: %s (%s)\n' "$path" "$DIRECTIVE_MERGE_REASON" >&2
  return 1
}

CURSOR_DIRECTIVE_HEADER=$'---\nalwaysApply: true\n---'
WINDSURF_DIRECTIVE_HEADER=$'---\ntrigger: always_on\n---'

directive_conflicts=0
directive_preflight AGENT.md plain || directive_conflicts=1
if echo " $AGENT_LIST " | grep -qE " (codex|cursor|windsurf) "; then
  directive_preflight AGENTS.md plain || directive_conflicts=1
fi
if echo " $AGENT_LIST " | grep -q " claude "; then
  directive_preflight CLAUDE.md plain || directive_conflicts=1
fi
if echo " $AGENT_LIST " | grep -q " cursor "; then
  directive_preflight .cursor/rules/agent-md.mdc cursor || directive_conflicts=1
fi
if echo " $AGENT_LIST " | grep -q " windsurf "; then
  directive_preflight .windsurf/rules/agent-md.md windsurf || directive_conflicts=1
fi
if [ "$directive_conflicts" -ne 0 ]; then
  echo "UPDATE BLOCKED: LOCAL_DIRECTIVES_CONFLICT" >&2
  echo "No project files were changed. Existing instructions and installation are intact." >&2
  echo "Local additions to a published canonical body are merged automatically; the files" >&2
  echo "above edit or remove canonical lines, or add lines where the update changes them." >&2
  echo "Reconcile those local instructions before retrying. For regular files only," >&2
  echo "use --directives=replace if you explicitly intend to replace them with backups." >&2
  echo "Unsafe paths must be resolved separately; replacement does not override that check." >&2
  exit 1
fi

install_directive() {
  # path, label, format
  local path="$1" label="$2" format="$3" dst="$TARGET/$1" merged
  case "$DIRECTIVE_MERGED_PATHS" in
    *"|$path|"*)
      # Preflight accepted this file only as a merge: never fall back to the canonical body.
      merged=$(directive_merge_slot "$path")
      if [ ! -f "$merged" ]; then
        echo "Error: the prepared merge for $path is missing; $path was not changed" >&2
        exit 1
      fi
      if [ "$DRY_RUN" -eq 1 ]; then
        echo "  → would merge     $label (local additions kept)"
        return 0
      fi
      install_staged_file "$merged" "$dst" "$label (local additions kept)"
      return 0
      ;;
  esac
  # An existing alias is replaced through a staged file so that its mode is kept.
  if [ "$format" = plain ] && { [ ! -f "$dst" ] || [ -L "$dst" ]; }; then
    copy_file "$SCRIPT_DIR/AGENT.md" "$dst" "$label"
  else
    copy_with_agent_body "$dst" "$label" "$format"
  fi
}

# --- Master file ---
install_directive AGENT.md "AGENT.md" plain

# --- Agent-specific instruction files ---
if echo " $AGENT_LIST " | grep -qE " (codex|cursor|windsurf) "; then
  install_directive AGENTS.md "AGENTS.md        (Codex / Cursor / Windsurf)" plain
fi

for TOOL in $AGENT_LIST; do
  case "$TOOL" in
    claude)
      install_directive CLAUDE.md "CLAUDE.md        (Claude Code)" plain
      ;;
    codex)
      if [ "$DRY_RUN" -eq 0 ]; then
        mkdir -p "$TARGET/.codex/hooks" "$TARGET/.agents/skills"
      fi
      install_hook_config "$SCRIPT_DIR/.codex/hooks.json" "$TARGET/.codex/hooks.json" ".codex/hooks.json" "$CODEX_HOOKS" codex
      for H in "$SCRIPT_DIR/.codex/hooks/"*.sh; do
        [ -f "$H" ] || continue
        copy_file "$H" "$TARGET/.codex/hooks/$(basename "$H")" ".codex/hooks/$(basename "$H")"
      done
      if [ "$DRY_RUN" -eq 0 ]; then
        chmod +x "$TARGET/.codex/hooks/"*.sh 2>/dev/null || true
      fi

      # Codex wrappers intentionally reuse the host-neutral policies under
      # .claude/hooks. A Codex-only installation still needs those scripts,
      # but does not need or install Claude settings.
      if ! echo " $AGENT_LIST " | grep -q " claude "; then
        [ "$DRY_RUN" -eq 0 ] && mkdir -p "$TARGET/.claude/hooks"
        for H in _lib.sh block-destructive.sh truncation-check.sh \
          stop-verify.sh state-enforcement.sh sensory-reminder.sh; do
          copy_file "$SCRIPT_DIR/.claude/hooks/$H" "$TARGET/.claude/hooks/$H" ".claude/hooks/$H (shared core)"
        done
        if [ "$DRY_RUN" -eq 0 ]; then
          chmod +x "$TARGET/.claude/hooks/"*.sh 2>/dev/null || true
        fi
      fi
      for S in "$SCRIPT_DIR/.agents/skills/"*; do
        [ -d "$S" ] || continue
        SKILL_NAME=$(basename "$S")
        [ "$DRY_RUN" -eq 0 ] && mkdir -p "$TARGET/.agents/skills/$SKILL_NAME"
        for F in "$S"/*; do
          [ -f "$F" ] || continue
          copy_file "$F" "$TARGET/.agents/skills/$SKILL_NAME/$(basename "$F")" ".agents/skills/$SKILL_NAME/$(basename "$F")"
        done
      done
      ;;
    cursor)
      install_directive .cursor/rules/agent-md.mdc ".cursor/rules/agent-md.mdc (Cursor)" cursor
      ;;
    windsurf)
      install_directive .windsurf/rules/agent-md.md ".windsurf/rules/agent-md.md (Windsurf)" windsurf
      ;;
  esac
done

# --- Claude Code hooks ---
if echo " $AGENT_LIST " | grep -q " claude "; then
  [ "$DRY_RUN" -eq 0 ] && mkdir -p "$TARGET/.claude/hooks"

  # settings.json handling is explicit and non-destructive. Merge is the
  # default so coding-agent-control works on first install without replacing manually
  # wired third-party hooks.
  SETTINGS_SRC="$SCRIPT_DIR/.claude/settings.json"
  SETTINGS_DST="$TARGET/.claude/settings.json"
  if [ -f "$SETTINGS_SRC" ]; then
    install_hook_config "$SETTINGS_SRC" "$SETTINGS_DST" ".claude/settings.json" "$CLAUDE_SETTINGS" claude
  fi

  if [ "$DRY_RUN" -eq 0 ]; then
    for H in "$SCRIPT_DIR/.claude/hooks/"*.sh; do
      [ -f "$H" ] || continue
      copy_file "$H" "$TARGET/.claude/hooks/$(basename "$H")" ".claude/hooks/$(basename "$H")"
    done
    chmod +x "$TARGET/.claude/hooks/"*.sh 2>/dev/null || true
    HOOK_COUNT=$(find "$TARGET/.claude/hooks" -maxdepth 1 -name '*.sh' 2>/dev/null | wc -l | tr -d ' ')
    echo "  ✓ .claude/hooks/   (${HOOK_COUNT} hooks)"
  else
    echo "  → would write     .claude/hooks/*.sh"
  fi
fi

# --- Memory system (never overwrite user's state) ---
MEMORY_TEMPLATE_DIR="$SCRIPT_DIR/.agent-md/templates/memory"
if [ ! -d "$MEMORY_TEMPLATE_DIR" ]; then
  # Compatibility for source archives produced before templates were
  # separated from this repository's own operational state.
  MEMORY_TEMPLATE_DIR="$SCRIPT_DIR/memory"
fi
if [ "$DRY_RUN" -eq 0 ]; then
  mkdir -p "$TARGET/memory"
  for F in agents.md plan.md progress.md verify.md gotchas.md; do
    if [ ! -f "$TARGET/memory/$F" ] && [ -f "$MEMORY_TEMPLATE_DIR/$F" ] \
      && ! same_file "$MEMORY_TEMPLATE_DIR/$F" "$TARGET/memory/$F"; then
      cp "$MEMORY_TEMPLATE_DIR/$F" "$TARGET/memory/$F"
      # New local working state must be editable even from a sealed source.
      chmod u+w "$TARGET/memory/$F"
    fi
  done
  echo "  ✓ memory/          (local working state; existing files preserved)"
else
  echo "  → would populate  memory/ (only missing files)"
fi

# Local working state and host wiring stay untracked by default. Git's local
# exclude never hides paths already in the index from Phase A source identity.
if [ "$DRY_RUN" -eq 0 ] && git -C "$TARGET" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  GIT_DIR=$(git -C "$TARGET" rev-parse --absolute-git-dir 2>/dev/null || true)
  if [ -n "$GIT_DIR" ]; then
    LOCAL_EXCLUDE="$GIT_DIR/info/exclude"
    mkdir -p "$(dirname "$LOCAL_EXCLUDE")"
    LOCAL_MARKER='# local working state added by coding-agent-control'
    if ! grep -qF "$LOCAL_MARKER" "$LOCAL_EXCLUDE" 2>/dev/null; then
      printf '\n%s\n' "$LOCAL_MARKER" >> "$LOCAL_EXCLUDE"
    fi
    for LOCAL_STATE_PATH in /memory/agents.md /memory/plan.md /memory/progress.md /memory/verify.md /memory/gotchas.md; do
      grep -qxF "$LOCAL_STATE_PATH" "$LOCAL_EXCLUDE" 2>/dev/null \
        || printf '%s\n' "$LOCAL_STATE_PATH" >> "$LOCAL_EXCLUDE"
    done
    LOCAL_MARKER='# local host wiring added by coding-agent-control'
    if ! grep -qF "$LOCAL_MARKER" "$LOCAL_EXCLUDE" 2>/dev/null; then
      printf '%s\n' "$LOCAL_MARKER" >> "$LOCAL_EXCLUDE"
    fi
    for LOCAL_STATE_PATH in \
      '/.claude/settings.json' '/.claude/settings.json.bak*' \
      '/.codex/hooks.json' '/.codex/hooks.json.bak*' \
      '/.cursor/rules/agent-md.mdc' '/.cursor/rules/agent-md.mdc.bak*' \
      '/.windsurf/rules/agent-md.md' '/.windsurf/rules/agent-md.md.bak*'; do
      grep -qxF "$LOCAL_STATE_PATH" "$LOCAL_EXCLUDE" 2>/dev/null \
        || printf '%s\n' "$LOCAL_STATE_PATH" >> "$LOCAL_EXCLUDE"
    done
    echo "  ✓ local Git exclude (working memory and host wiring stay unversioned by default)"
  fi
fi

# --- compatibility helper scripts (.agent-md) ---
if [ "$DRY_RUN" -eq 0 ]; then
  mkdir -p "$TARGET/.agent-md/bin"
  if [ -f "$SCRIPT_DIR/.agent-md/README.md" ]; then
    copy_file "$SCRIPT_DIR/.agent-md/README.md" "$TARGET/.agent-md/README.md" ".agent-md/README.md"
  fi
  for F in "$SCRIPT_DIR/.agent-md/bin/"*; do
    [ -f "$F" ] || continue
    DST="$TARGET/.agent-md/bin/$(basename "$F")"
    copy_file "$F" "$DST" ".agent-md/bin/$(basename "$F")"
  done
  chmod +x "$TARGET/.agent-md/bin/"*.sh 2>/dev/null || true
  echo "  ✓ .agent-md/bin/   (plain helper scripts)"
else
  echo "  → would write     .agent-md/bin/*"
fi

# --- Install provenance (.agent-md/install-provenance.json) ---
# Only facts this run can state: the source kind, the ref it was asked for, the
# URL it fetched and the commit the archive declares. No timestamp, so the same
# install writes the same bytes. It is operational metadata, never a receipt,
# attestation or trust anchor, and it cannot show that installed files still
# match the package.
PROVENANCE_REL=.agent-md/install-provenance.json

provenance_safe_url() {
  # A URL is persisted only when it plainly carries no credentials: no
  # userinfo, query or fragment, and nothing that would need JSON escaping.
  case "$1" in
    *@*|*\?*|*#*|*\"*|*\\*|*[[:space:]]*|*[[:cntrl:]]*) return 1 ;;
    https://*|http://*|file://*) printf '%s\n' "$1" ;;
    *) return 1 ;;
  esac
}

provenance_json_value() {
  # Every value is validated before it gets here, so none needs escaping.
  if [ -n "$1" ]; then printf '"%s"' "$1"; else printf 'null'; fi
}

provenance_json() {
  local url
  url=$(provenance_safe_url "$SOURCE_ARCHIVE_URL") || url=""
  printf '{\n'
  printf '  "schema": 1,\n'
  printf '  "project": "coding-agent-control",\n'
  printf '  "source": "%s",\n' "$INSTALL_SOURCE_KIND"
  printf '  "ref": %s,\n' "$(provenance_json_value "$REF")"
  printf '  "source_url": %s,\n' "$(provenance_json_value "$url")"
  printf '  "archive_commit": %s\n' "$(provenance_json_value "$ARCHIVE_COMMIT")"
  printf '}\n'
}

provenance_summary() {
  # file. Reads the installer's own fixed layout; anything else is reported
  # as unrecognized rather than guessed at.
  local source ref
  source=$(sed -n 's/^  "source": "\([a-z-]*\)",$/\1/p' "$1" | head -n 1)
  ref=$(sed -n 's/^  "ref": "\([^"]*\)",$/\1/p' "$1" | head -n 1)
  if [ -z "$source" ]; then
    printf 'unrecognized provenance\n'
  else
    printf '%s %s\n' "$source" "${ref:--}"
  fi
}

PROVENANCE_TARGET_SUMMARY="$INSTALL_SOURCE_KIND ${REF:--}"
PROVENANCE_DST="$TARGET/$PROVENANCE_REL"
if [ "$DIRECTIVES_PARTIAL" -eq 1 ]; then
  echo "  ! LOCAL_DIRECTIVES_PARTIAL: provenance not advanced; divergent directives retained"
elif same_file "$SCRIPT_DIR" "$TARGET"; then
  echo "  · provenance not recorded (target is the source package)"
elif [ "$DRY_RUN" -eq 1 ]; then
  echo "  → would record     $PROVENANCE_REL ($PROVENANCE_TARGET_SUMMARY)"
elif ! skip_existing "$PROVENANCE_DST"; then
  PROVENANCE_STAGED=$(mktemp "$TARGET/.agent-md/.install-provenance.XXXXXX")
  INSTALL_HOOK_CANDIDATE="$PROVENANCE_STAGED"
  provenance_json > "$PROVENANCE_STAGED"
  if [ -f "$PROVENANCE_DST" ] && cmp -s "$PROVENANCE_STAGED" "$PROVENANCE_DST"; then
    rm -f "$PROVENANCE_STAGED"
    echo "  · already current  $PROVENANCE_REL"
  else
    if [ -f "$PROVENANCE_DST" ]; then
      echo "  · installed: $(provenance_summary "$PROVENANCE_DST") → target: $PROVENANCE_TARGET_SUMMARY"
    else
      echo "  · installed: no provenance recorded → target: $PROVENANCE_TARGET_SUMMARY"
    fi
    # The previous record is installer-owned and summarized above; the
    # project's own history keeps it if the project versions it.
    chmod "$(printf '%o' "$((0666 & ~0$(umask)))")" "$PROVENANCE_STAGED"
    mv "$PROVENANCE_STAGED" "$PROVENANCE_DST"
    echo "  ✓ $PROVENANCE_REL ($PROVENANCE_TARGET_SUMMARY)"
  fi
  INSTALL_HOOK_CANDIDATE=""
fi

# --- Config template (never overwrite a real agent-md.toml) ---
if [ -f "$SCRIPT_DIR/agent-md.toml.example" ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "  → would write     agent-md.toml.example"
  elif [ ! -f "$TARGET/agent-md.toml" ]; then
    if same_file "$SCRIPT_DIR/agent-md.toml.example" "$TARGET/agent-md.toml.example"; then
      report_same_file "agent-md.toml.example"
    elif cmp -s "$SCRIPT_DIR/agent-md.toml.example" "$TARGET/agent-md.toml.example"; then
      echo "  · already current  agent-md.toml.example"
    else
      cp "$SCRIPT_DIR/agent-md.toml.example" "$TARGET/agent-md.toml.example"
      echo "  ✓ agent-md.toml.example  (copy to agent-md.toml to declare verify commands)"
    fi
  else
    echo "  · agent-md.toml already present — not touched"
  fi
fi

if [ -f "$TARGET/.project-control.toml" ]; then
  echo "  · .project-control.toml already present — not touched"
elif [ "$DRY_RUN" -eq 1 ]; then
  echo "  → project control  create .project-control.toml explicitly before completion"
else
  echo "  · project control not created automatically — declare Risk explicitly before completion"
fi

# --- .gitignore seeding for hook scratch state ---
# Hooks write to .agent/ for scratch state and visual evidence artifacts.
# None of that is source — keep it out of commits.
if [ "$DRY_RUN" -eq 0 ]; then
  GI="$TARGET/.gitignore"
  # shellcheck disable=SC2016
  MARKER='# added by agent-md installer'
  if [ ! -f "$GI" ]; then
    printf '%s\n' "$MARKER" > "$GI"
  elif ! grep -qF "$MARKER" "$GI"; then
    printf '\n%s\n' "$MARKER" >> "$GI"
  fi
  if ! grep -q '^\.agent/$' "$GI"; then
    if [ -f "$GI" ]; then
      printf '.agent/\n' >> "$GI"
    else
      printf '%s\n.agent/\n' "$MARKER" > "$GI"
    fi
    echo "  ✓ .gitignore       (added .agent/)"
  fi
fi

# --- Universal git hook fallback ---
IN_GIT=0
if git -C "$TARGET" rev-parse --is-inside-work-tree &>/dev/null; then IN_GIT=1; fi

if [ "$IN_GIT" -eq 1 ]; then
  if [ "$DRY_RUN" -eq 0 ]; then
    # Cursor/Windsurf rely on the universal pre-commit fallback. Install
    # the shared classifier even when neither Claude nor Codex was chosen.
    if ! echo " $AGENT_LIST " | grep -qE " (claude|codex) "; then
      mkdir -p "$TARGET/.claude/hooks"
      copy_file "$SCRIPT_DIR/.claude/hooks/_lib.sh" "$TARGET/.claude/hooks/_lib.sh" ".claude/hooks/_lib.sh (shared state core)"
      chmod +x "$TARGET/.claude/hooks/_lib.sh"
    fi
    mkdir -p "$TARGET/.githooks"
    for H in pre-commit commit-msg; do
      copy_file "$SCRIPT_DIR/.githooks/$H" "$TARGET/.githooks/$H" ".githooks/$H"
      chmod +x "$TARGET/.githooks/$H"
    done
  fi

  # Another tool may already own the hooks path (Husky, a team hook manager,
  # a global hook directory). Replacing it would silently disable that chain,
  # so only an unset path is ever written.
  EXISTING_HOOKS_PATH=$(git -C "$TARGET" config --get core.hooksPath 2>/dev/null || true)
  case "$EXISTING_HOOKS_PATH" in
    '') HOOKS_PATH_STATE='unset' ;;
    .githooks|.githooks/|./.githooks|./.githooks/|"$TARGET/.githooks"|"$TARGET/.githooks/") HOOKS_PATH_STATE=githooks ;;
    *) HOOKS_PATH_STATE=conflict ;;
  esac

  if [ "$GITHOOKS" = "ask" ] && [ "$HOOKS_PATH_STATE" = unset ]; then
    if [ "$NON_INTERACTIVE" -eq 1 ]; then
      # Safe default for curl|bash: do NOT auto-activate repository git hooks.
      GITHOOKS="no"
    else
      printf "▸ Activate .githooks/ now (pre-commit + commit-msg, run on every git commit)? [y/N] "
      read -r REPLY
      REPLY="${REPLY:-N}"
      case "$REPLY" in Y|y|yes|Yes) GITHOOKS="yes" ;; *) GITHOOKS="no" ;; esac
    fi
  fi

  if [ "$HOOKS_PATH_STATE" = githooks ]; then
    echo "  ✓ .githooks/       (already active — core.hooksPath=.githooks)"
  elif [ "$HOOKS_PATH_STATE" = conflict ]; then
    echo "  ! .githooks/       installed, NOT activated: core.hooksPath is already set to '$EXISTING_HOOKS_PATH'"
    echo "    → git config was not changed; coding-agent-control never replaces or merges another hook chain."
    echo "    → to keep that chain, call .githooks/pre-commit and .githooks/commit-msg from it;"
    echo "      to switch instead, review it first and run: git config core.hooksPath .githooks"
  elif [ "$GITHOOKS" = "yes" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
      echo "  → would activate  .githooks/ (core.hooksPath=.githooks)"
    else
      (cd "$TARGET" && git config core.hooksPath .githooks)
      echo "  ✓ .githooks/       (active — core.hooksPath=.githooks)"
    fi
  else
    echo "  ✓ .githooks/       (installed, NOT active)"
    echo "    → enable with:   git config core.hooksPath .githooks"
  fi
fi

# --- Git visibility of critical files ---
# A global, repository or local ignore rule keeps a file out of every commit:
# the policy and Risk record then stay local proposals and the tooling never
# reaches another clone. Report each rule; never edit ignore rules here.
if [ "$IN_GIT" -eq 1 ]; then
  CRITICAL_PATHS="AGENT.md agent-md.toml .project-control.toml .agent-md/bin/verify.sh .claude/hooks/_lib.sh .githooks/pre-commit"
  echo " $AGENT_LIST " | grep -q " claude " && CRITICAL_PATHS="$CRITICAL_PATHS CLAUDE.md"
  echo " $AGENT_LIST " | grep -qE " (codex|cursor|windsurf) " && CRITICAL_PATHS="$CRITICAL_PATHS AGENTS.md"
  echo " $AGENT_LIST " | grep -q " codex " && CRITICAL_PATHS="$CRITICAL_PATHS .codex/hooks/stop.sh"
  LOCAL_EXCLUDE_PATH=$(git -C "$TARGET" rev-parse --git-path info/exclude 2>/dev/null || true)
  IGNORED_PATHS=""
  # shellcheck disable=SC2086 # CRITICAL_PATHS is a fixed list of plain paths.
  while IFS=$'\t' read -r IGNORE_RULE IGNORED_PATH; do
    [ -n "$IGNORED_PATH" ] || continue
    [[ "$IGNORE_RULE" =~ ^(.*):([0-9]+):(.*)$ ]] || continue
    IGNORE_SOURCE=${BASH_REMATCH[1]}
    IGNORE_PATTERN=${BASH_REMATCH[3]}
    # A negated pattern that matches re-includes the path.
    case "$IGNORE_PATTERN" in '!'*) continue ;; esac
    case "$IGNORE_SOURCE" in
      .git/info/exclude|"$LOCAL_EXCLUDE_PATH") IGNORE_SCOPE="repository-local exclude, this clone only" ;;
      /*) IGNORE_SCOPE="global/host ignore" ;;
      *) IGNORE_SCOPE="repository .gitignore" ;;
    esac
    echo "  ! ignored by Git    $IGNORED_PATH ($IGNORE_SCOPE: $IGNORE_SOURCE:${BASH_REMATCH[2]}: $IGNORE_PATTERN)"
    IGNORED_PATHS="$IGNORED_PATHS $IGNORED_PATH"
  done < <(git -C "$TARGET" check-ignore -v -- $CRITICAL_PATHS 2>/dev/null || true)
  if [ -n "$IGNORED_PATHS" ]; then
    echo "    → Ignore rules were not changed. An ignored file never reaches a commit: a policy or"
    echo "      Risk record stays a local proposal, and the tooling is missing from other clones."
    echo "    → Review each rule, then add the files you mean to version deliberately:"
    echo "      git add -f$IGNORED_PATHS"
  fi
fi

echo ""
if [ "$DIRECTIVES_PARTIAL" -eq 1 ]; then
  echo "LOCAL_DIRECTIVES_PARTIAL: not a complete upgrade; review the retained instructions."
  [ "$DRY_RUN" -eq 0 ] || echo "Dry run: no project files changed."
  exit 0
elif [ "$DRY_RUN" -eq 1 ]; then
  echo "▸ Dry run complete. No files changed."
else
  echo "▸ Installation complete."
fi
echo ""
echo "Next steps:"
echo "  1. (Recommended) Run: $TARGET/.agent-md/bin/doctor.sh"
echo "  2. Start your agent and work normally — no CI, gh, or memory provider is required"
echo "  3. (Optional) Copy agent-md.toml.example to agent-md.toml when you want explicit project checks"
echo "  4. (Optional) Review $TARGET/AGENT.md before adding project-specific directives"
NEXT_STEP=5
if [ "$IN_GIT" -eq 1 ] && [ "$GITHOOKS" = "no" ] && [ "$HOOKS_PATH_STATE" = unset ]; then
  echo "  ${NEXT_STEP}. (Optional) Enable universal hooks: git config core.hooksPath .githooks"
  NEXT_STEP=$((NEXT_STEP + 1))
fi
if echo " $AGENT_LIST " | grep -q " codex "; then
  echo "  ${NEXT_STEP}. (Codex) Confirm hook support with: codex features list"
  echo "     Then open codex in this project, trust it, and review the hooks with /hooks:"
  echo "     Codex skips untrusted or unreviewed hooks without a sign. Rerun doctor to check."
fi
