#!/usr/bin/env bats
#
# Source-package versus target-project separation.
#
# An installed project carries AGENT.md too, so AGENT.md in the working
# directory never identifies the installer's source package. These tests pin
# that distinction and the same-file guard that keeps a writer from moving its
# own source aside.

setup() {
  REPO="$(cd "$BATS_TEST_DIRNAME/.." && pwd)"
  export REPO
  TARGET_DIR="$(mktemp -d)"
  WORK="$(mktemp -d)"
  export TARGET_DIR WORK
  git -C "$TARGET_DIR" init -q
  git -C "$TARGET_DIR" config core.excludesFile /dev/null
}

teardown() {
  rm -rf "$TARGET_DIR" "$WORK"
}

# A package tree copied out of the repository, standing in for the published
# archive. Tests never reach the network.
package_copy() {
  local dest="$1"
  mkdir -p "$dest"
  # A private package fixture must not inherit sealed source permissions.
  tar -cf - -C "$REPO" --mode=u+rwX --exclude=.git --exclude=.agent . | tar -xf - -C "$dest"
}

build_source_archive() {
  local stage="$WORK/stage" source="${1:-}"
  mkdir -p "$stage"
  if [ -n "$source" ]; then
    cp -a "$source" "$stage/coding-agent-control-main"
  else
    package_copy "$stage/coding-agent-control-main"
  fi
  tar -czf "$WORK/package.tar.gz" -C "$stage" coding-agent-control-main
  printf '%s\n' "$WORK/package.tar.gz"
}

install_from_file() {
  bash "$REPO/install.sh" --no-githooks "$@" "$TARGET_DIR"
}

# Script arrives on stdin with no source file, exactly like curl | bash.
install_from_stdin() {
  local archive="$1"
  shift
  cat "$REPO/install.sh" \
    | CODING_AGENT_CONTROL_SOURCE_ARCHIVE="$archive" bash -s -- --no-githooks "$@"
}

# Installed content only. Backups are excluded because they record history
# rather than installed state, and JSON is compared by value so that a
# difference in object key order is never mistaken for a difference in
# installed configuration.
tree_checksum() {
  local root="$1" f
  while IFS= read -r -d '' f; do
    printf '%s\n' "${f#"$root"}"
    case "$f" in
      *.json) jq -S . "$f" 2>/dev/null || cat "$f" ;;
      *) cat "$f" ;;
    esac
  done < <(find "$root" -path "$root/.git" -prune -o -type f \
    ! -name '*.bak' ! -name '*.bak.*' -print0 | LC_ALL=C sort -z) | sha256sum
}

# Every backup in the target, with no exemption. The hook transport configs
# used to be excluded here because reinstalling churned them; they are resolved
# through a staged candidate now, so a clean reinstall backs up nothing at all.
# tests/install-idempotence.bats covers that contract in detail.
plain_backup_count() {
  find "$1" \( -name '*.bak' -o -name '*.bak.*' \) | wc -l
}

@test "fresh install from a local script populates the target" {
  install_from_file --agent=all
  grep -q "coding-agent-control Directives" "$TARGET_DIR/AGENT.md"
  [ -f "$TARGET_DIR/.claude/hooks/_lib.sh" ]
  [ -f "$TARGET_DIR/.agent-md/bin/doctor.sh" ]
  [ -f "$TARGET_DIR/.githooks/commit-msg" ]
  [ ! -f "$TARGET_DIR/AGENT.md.bak" ]
}

@test "reinstall from a local script is stable and keeps the source intact" {
  install_from_file --agent=all
  first=$(tree_checksum "$TARGET_DIR")
  install_from_file --agent=all
  second=$(tree_checksum "$TARGET_DIR")
  [ "$first" = "$second" ]
  [ -f "$REPO/AGENT.md" ]
  [ -f "$REPO/install.sh" ]
}

@test "two consecutive full reinstalls produce a stable result" {
  install_from_file --agent=all
  install_from_file --agent=all
  before=$(tree_checksum "$TARGET_DIR")
  install_from_file --agent=all
  [ "$before" = "$(tree_checksum "$TARGET_DIR")" ]
}

@test "reinstalling unchanged plain files reports them current and creates no backup" {
  install_from_file --agent=all
  run install_from_file --agent=all
  [ "$status" -eq 0 ]
  echo "$output" | grep -q "already current"
  # AGENT.md, CLAUDE.md, hooks and git hooks must not accumulate backups.
  [ "$(plain_backup_count "$TARGET_DIR")" -eq 0 ]
  [ ! -f "$TARGET_DIR/AGENT.md.bak" ]
  [ ! -f "$TARGET_DIR/.claude/hooks/_lib.sh.bak" ]
  [ ! -f "$TARGET_DIR/.githooks/commit-msg.bak" ]
}

@test "fresh install from stdin resolves the source from the package archive" {
  archive=$(build_source_archive)
  run install_from_stdin "$archive" --agent=all "$TARGET_DIR"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q "Source: fetched package archive"
  grep -q "coding-agent-control Directives" "$TARGET_DIR/AGENT.md"
  [ -f "$TARGET_DIR/.claude/hooks/_lib.sh" ]
}

@test "explicit stdin replacement of existing AGENT.md updates it without losing the source" {
  archive=$(build_source_archive)
  printf 'PRE-EXISTING PROJECT DIRECTIVES\n' > "$TARGET_DIR/AGENT.md"

  cd "$TARGET_DIR"
  run install_from_stdin "$archive" --directives=replace --agent=all .
  [ "$status" -eq 0 ]

  # The reported failure mode was a vanished source and a stat error.
  ! echo "$output" | grep -q "cannot stat"
  ! echo "$output" | grep -q "No such file or directory"

  # AGENT.md updated from the package, previous content preserved in a backup.
  grep -q "coding-agent-control Directives" "$TARGET_DIR/AGENT.md"
  [ -f "$TARGET_DIR/AGENT.md.bak" ]
  grep -q "PRE-EXISTING PROJECT DIRECTIVES" "$TARGET_DIR/AGENT.md.bak"

  # Nothing in the target was consumed as if it were the source.
  [ -f "$TARGET_DIR/.claude/hooks/_lib.sh" ]
  [ ! -f "$TARGET_DIR/install.sh" ]
}

@test "stdin execution never adopts the working directory as the source package" {
  # Make the working directory look like a complete package, including the one
  # marker an installed project would not normally have.
  cp "$REPO/AGENT.md" "$TARGET_DIR/AGENT.md"
  cp "$REPO/install.sh" "$TARGET_DIR/install.sh"
  cp "$REPO/agent-md.toml.example" "$TARGET_DIR/agent-md.toml.example"
  mkdir -p "$TARGET_DIR/.claude/hooks" "$TARGET_DIR/.agent-md/bin"
  cp "$REPO/.claude/hooks/_lib.sh" "$TARGET_DIR/.claude/hooks/_lib.sh"
  cp "$REPO/.agent-md/bin/doctor.sh" "$TARGET_DIR/.agent-md/bin/doctor.sh"

  cd "$TARGET_DIR"
  run bash -c "cat '$REPO/install.sh' | CODING_AGENT_CONTROL_SOURCE_URL='file:///nonexistent/package.tar.gz' bash -s -- --no-githooks ."

  # It must fail reaching for the official package rather than silently
  # treating the target project as the source.
  [ "$status" -ne 0 ]
  echo "$output" | grep -q "cannot download or unpack"
  [ -f "$TARGET_DIR/AGENT.md" ]
  [ ! -f "$TARGET_DIR/AGENT.md.bak" ]
}

@test "a source package separate from the target installs without touching the package" {
  package_copy "$WORK/package"
  before=$(tree_checksum "$WORK/package")
  bash "$WORK/package/install.sh" --no-githooks --agent=all "$TARGET_DIR"
  [ "$before" = "$(tree_checksum "$WORK/package")" ]
  grep -q "coding-agent-control Directives" "$TARGET_DIR/AGENT.md"
}

@test "self install where src equals dst never removes the source" {
  package_copy "$WORK/package"
  git -C "$WORK/package" init -q
  run bash "$WORK/package/install.sh" --no-githooks --agent=all "$WORK/package"
  [ "$status" -eq 0 ]
  echo "$output" | grep -q "already current"

  # Every file the same-file guard protects is still present and not renamed.
  for f in AGENT.md install.sh agent-md.toml.example \
    .claude/hooks/_lib.sh .agent-md/bin/doctor.sh .githooks/commit-msg; do
    [ -f "$WORK/package/$f" ]
    [ ! -f "$WORK/package/$f.bak" ]
  done
  grep -q "coding-agent-control Directives" "$WORK/package/AGENT.md"
}

@test "self install leaves a Cursor rule file and its AGENT.md body intact" {
  package_copy "$WORK/package"
  git -C "$WORK/package" init -q
  bash "$WORK/package/install.sh" --no-githooks --agent=cursor "$WORK/package"
  [ -f "$WORK/package/AGENT.md" ]
  grep -q "coding-agent-control Directives" "$WORK/package/.cursor/rules/agent-md.mdc"
  grep -q "alwaysApply: true" "$WORK/package/.cursor/rules/agent-md.mdc"
}

@test "backup still happens when source and target differ" {
  printf 'OLD PROJECT CONTENT\n' > "$TARGET_DIR/AGENT.md"
  install_from_file --directives=replace --agent=all
  [ -f "$TARGET_DIR/AGENT.md.bak" ]
  grep -q "OLD PROJECT CONTENT" "$TARGET_DIR/AGENT.md.bak"
  ! grep -q "OLD PROJECT CONTENT" "$TARGET_DIR/AGENT.md"
}

@test "dry run changes nothing in the target" {
  install_from_file --agent=all
  before=$(tree_checksum "$TARGET_DIR")
  run install_from_file --dry-run --agent=all
  [ "$status" -eq 0 ]
  [ "$before" = "$(tree_checksum "$TARGET_DIR")" ]
}

@test "dry run on a fresh target writes no files at all" {
  run install_from_file --dry-run --agent=all
  [ "$status" -eq 0 ]
  [ ! -f "$TARGET_DIR/AGENT.md" ]
  [ ! -d "$TARGET_DIR/.claude" ]
  [ ! -d "$TARGET_DIR/memory" ]
}

@test "no-overwrite preserves existing files and creates no backup" {
  printf 'MINE\n' > "$TARGET_DIR/AGENT.md"
  install_from_file --no-overwrite --agent=all
  grep -q "MINE" "$TARGET_DIR/AGENT.md"
  [ ! -f "$TARGET_DIR/AGENT.md.bak" ]
}

@test "new memory is writable from read-only templates and existing state keeps its mode" {
  package_copy "$WORK/package"
  local templates="$WORK/package/.agent-md/templates/memory"
  chmod u-w "$templates"/*.md
  local before_source
  before_source=$(stat -c %a "$templates/progress.md")
  mkdir -p "$TARGET_DIR/memory"
  printf 'existing state\n' > "$TARGET_DIR/memory/plan.md"
  chmod 0400 "$TARGET_DIR/memory/plan.md"

  run bash "$WORK/package/install.sh" --no-githooks --agent=all "$TARGET_DIR"
  [ "$status" -eq 0 ]
  printf 'local note\n' >> "$TARGET_DIR/memory/progress.md"
  [ "$(stat -c %a "$TARGET_DIR/memory/plan.md")" = 400 ]
  [ "$(cat "$TARGET_DIR/memory/plan.md")" = "existing state" ]
  [ "$(stat -c %a "$templates/progress.md")" = "$before_source" ]
}

@test "existing memory working state survives a stdin reinstall" {
  archive=$(build_source_archive)
  mkdir -p "$TARGET_DIR/memory"
  printf 'Status: active\n' > "$TARGET_DIR/memory/progress.md"
  install_from_stdin "$archive" --agent=all "$TARGET_DIR"
  grep -q "Status: active" "$TARGET_DIR/memory/progress.md"
}

@test "commit-msg authorship hook is installed byte-identical from stdin" {
  archive=$(build_source_archive)
  install_from_stdin "$archive" --agent=all "$TARGET_DIR"
  [ -f "$TARGET_DIR/.githooks/commit-msg" ]
  cmp -s "$REPO/.githooks/commit-msg" "$TARGET_DIR/.githooks/commit-msg"
}

@test "timeout envelopes are still materialized from a stdin install" {
  archive=$(build_source_archive)
  cat > "$TARGET_DIR/agent-md.toml" <<'EOF'
[verify]
test = "true"

[verify.policy]
required = ["test"]
timeout_seconds = 3
total_timeout_seconds = 7
EOF
  install_from_stdin "$archive" --agent=all "$TARGET_DIR"
  install_from_stdin "$archive" --agent=all "$TARGET_DIR"

  [ "$(jq '[.hooks.Stop[]?.hooks[]? |
    select(.command | contains("stop-verify.sh")) | .timeout] | unique | .[0]' \
    "$TARGET_DIR/.claude/settings.json")" -eq 37 ]
  [ "$(jq '[.hooks.Stop[]?.hooks[]? |
    select(.command | contains(".codex/hooks/stop.sh")) | .timeout] | unique | .[0]' \
    "$TARGET_DIR/.codex/hooks.json")" -eq 57 ]
}

@test "hook merges stay idempotent across a stdin reinstall" {
  archive=$(build_source_archive)
  mkdir -p "$TARGET_DIR/.claude" "$TARGET_DIR/.codex"
  cat > "$TARGET_DIR/.claude/settings.json" <<'EOF'
{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "third-party stop"}]}]}}
EOF
  cat > "$TARGET_DIR/.codex/hooks.json" <<'EOF'
{"hooks": {"Stop": [{"hooks": [{"type": "command", "command": "third-party stop"}]}]}}
EOF
  install_from_stdin "$archive" --agent=all "$TARGET_DIR"
  install_from_stdin "$archive" --agent=all "$TARGET_DIR"

  [ "$(jq '[.hooks.Stop[]?.hooks[]? | select(.command == "third-party stop")] | length' \
    "$TARGET_DIR/.claude/settings.json")" -eq 1 ]
  [ "$(jq '[.hooks.Stop[]?.hooks[]? | select(.command | contains("stop-verify.sh"))] | length' \
    "$TARGET_DIR/.claude/settings.json")" -eq 1 ]
  [ "$(jq '[.hooks.Stop[]?.hooks[]? | select(.command == "third-party stop")] | length' \
    "$TARGET_DIR/.codex/hooks.json")" -eq 1 ]
  [ "$(jq '[.hooks.Stop[]?.hooks[]? | select(.command | contains(".codex/hooks/stop.sh"))] | length' \
    "$TARGET_DIR/.codex/hooks.json")" -eq 1 ]
}

@test "the fetched archive temporary directory is removed on success and on failure" {
  archive=$(build_source_archive)
  # The installer's own temporary directories have to be observed in
  # isolation. A shared /tmp also carries every other concurrent test's
  # scratch directories, so counting it measures unrelated activity instead
  # of this guarantee. A private TMPDIR makes the expected count exact.
  TMPDIR="$WORK/archive-tmp"
  mkdir -p "$TMPDIR"
  export TMPDIR
  before=$(find "$TMPDIR" -maxdepth 1 -name 'tmp.*' -type d 2>/dev/null | wc -l)
  install_from_stdin "$archive" --agent=all "$TARGET_DIR"
  run install_from_stdin "/nonexistent/package.tar.gz" --agent=all "$TARGET_DIR"
  [ "$status" -ne 0 ]
  echo "$output" | grep -q "source archive not found"
  after=$(find "$TMPDIR" -maxdepth 1 -name 'tmp.*' -type d 2>/dev/null | wc -l)
  [ "$before" -eq 0 ]
  [ "$after" -eq 0 ]
}


# Includes Git metadata, modes, backups and provenance, not only content.
full_target_checksum() {
  tar --sort=name -cf - -C "$TARGET_DIR" . | sha256sum
}

DIRECTIVE_PATHS="AGENT.md AGENTS.md CLAUDE.md .cursor/rules/agent-md.mdc .windsurf/rules/agent-md.md"

# Line of the directive body inside each installed format: wrappers carry a
# three-line front matter header and one blank line before the body.
body_line() {
  case "$1" in
    .cursor/*|.windsurf/*) echo $(( $2 + 4 )) ;;
    *) echo "$2" ;;
  esac
}

# A release whose canonical body changed on line 3. As in a real release, the
# previous body ships as a directive base.
changed_package() {
  package_copy "$1"
  chmod u+w "$1/AGENT.md"
  cp "$1/AGENT.md" "$1/.agent-md/directive-bases/previous-AGENT.md"
  sed -i '3s/^/UPSTREAM CHANGE /' "$1/AGENT.md"
}

# The selected format of a body, as the installer composes it.
compose_directive() {
  local path="$1" body="$2"
  case "$path" in
    .cursor/*) printf -- '---\nalwaysApply: true\n---\n\n'; cat "$body" ;;
    .windsurf/*) printf -- '---\ntrigger: always_on\n---\n\n'; cat "$body" ;;
    *) cat "$body" ;;
  esac
}

# The e-ARI customization: a project rules block right after the title.
with_project_rules() {
  sed -i '2a ## Project-specific rules\n\nRead and follow `docs/development/PROJECT_RULES.md` before planning, editing, or resuming work.\n' "$1"
}

# Everything except the directive surfaces, their backups and provenance.
local_state_checksum() {
  local f
  while IFS= read -r -d '' f; do
    printf '%s %s\n' "$f" "$(stat -c '%a' "$TARGET_DIR/$f")"
    cat "$TARGET_DIR/$f"
  done < <(cd "$TARGET_DIR" && find . -path ./.git -prune -o -type f \
    ! -name 'AGENT*.md*' ! -name 'CLAUDE.md*' ! -name 'agent-md.md*' ! -name 'agent-md.mdc*' \
    ! -name 'install-provenance.json' -print0 | LC_ALL=C sort -z) | sha256sum
}

@test "local directive additions on all five paths survive a normal update" {
  install_from_file --agent=all
  changed_package "$WORK/package"
  local path
  for path in $DIRECTIVE_PATHS; do
    chmod u+w "$TARGET_DIR/$path"
    printf '\nLOCAL RULE %s\n' "$path" >> "$TARGET_DIR/$path"
  done
  run bash "$WORK/package/install.sh" --no-githooks --agent=all "$TARGET_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" != *LOCAL_DIRECTIVES* ]]
  for path in $DIRECTIVE_PATHS; do
    { compose_directive "$path" "$WORK/package/AGENT.md"; printf '\nLOCAL RULE %s\n' "$path"; } \
      | cmp - "$TARGET_DIR/$path"
  done
}

@test "conflicting local directive edits on any of the five paths abort before any target write" {
  install_from_file --agent=all
  changed_package "$WORK/package"
  local path before
  for path in $DIRECTIVE_PATHS; do
    chmod u+w "$TARGET_DIR/$path"
    cp "$TARGET_DIR/$path" "$WORK/original"
    sed -i "$(body_line "$path" 3)a LOCAL RULE NEXT TO THE UPSTREAM CHANGE" "$TARGET_DIR/$path"
    before=$(full_target_checksum)
    run bash "$WORK/package/install.sh" --no-githooks --agent=all "$TARGET_DIR"
    [ "$status" -ne 0 ]
    [[ "$output" == *LOCAL_DIRECTIVES_CONFLICT*"$path"*overlap* ]]
    [ "$before" = "$(full_target_checksum)" ]
    cp "$WORK/original" "$TARGET_DIR/$path"
  done
}

@test "normal upgrade merges e-ARI customized aliases and keeps every other local file" {
  local predecessor="$REPO/.agent-md/directive-bases/v1.1.3-AGENT.md" path provenance local_state
  package_copy "$WORK/old"
  chmod u+w "$WORK/old/AGENT.md"
  cp "$predecessor" "$WORK/old/AGENT.md"
  bash "$WORK/old/install.sh" --no-githooks --agent=all "$TARGET_DIR"
  for path in AGENT.md AGENTS.md CLAUDE.md; do
    chmod 600 "$TARGET_DIR/$path"
    with_project_rules "$TARGET_DIR/$path"
    cp "$TARGET_DIR/$path" "$WORK/customized"
  done
  chmod 600 "$TARGET_DIR/.cursor/rules/agent-md.mdc" "$TARGET_DIR/.windsurf/rules/agent-md.md"
  mkdir -p "$TARGET_DIR/docs/development"
  printf 'local project rules\n' > "$TARGET_DIR/docs/development/PROJECT_RULES.md"
  printf 'Status: active\nTask: local work\n' > "$TARGET_DIR/memory/progress.md"
  grep -q '"source": "package"' "$TARGET_DIR/.agent-md/install-provenance.json"
  local_state=$(local_state_checksum)
  cp "$REPO/AGENT.md" "$WORK/expected"
  with_project_rules "$WORK/expected"

  run install_from_stdin "$(build_source_archive)" --agent=all "$TARGET_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Installation complete."* ]]
  [[ "$output" != *LOCAL_DIRECTIVES* ]]
  for path in AGENT.md AGENTS.md CLAUDE.md; do
    cmp -s "$WORK/expected" "$TARGET_DIR/$path"
    cmp -s "$WORK/customized" "$TARGET_DIR/$path.bak"
    [ "$(stat -c '%a' "$TARGET_DIR/$path")" = 600 ]
  done
  for path in .cursor/rules/agent-md.mdc .windsurf/rules/agent-md.md; do
    compose_directive "$path" "$REPO/AGENT.md" | cmp - "$TARGET_DIR/$path"
    [ "$(stat -c '%a' "$TARGET_DIR/$path")" = 600 ]
  done
  [ "$local_state" = "$(local_state_checksum)" ]
  grep -q '"source": "archive-local"' "$TARGET_DIR/.agent-md/install-provenance.json"
  [ "$(plain_backup_count "$TARGET_DIR")" -eq 5 ]

  local before
  before=$(tar --sort=name --mtime=@0 -cf - -C "$TARGET_DIR" . | sha256sum)
  run install_from_stdin "$(build_source_archive)" --agent=all "$TARGET_DIR"
  [ "$status" -eq 0 ]
  [ "$before" = "$(tar --sort=name --mtime=@0 -cf - -C "$TARGET_DIR" . | sha256sum)" ]

  # A later release: the body changes again and the previous body ships as a base.
  package_copy "$WORK/next"
  chmod u+w "$WORK/next/AGENT.md"
  cp "$REPO/AGENT.md" "$WORK/next/.agent-md/directive-bases/v1.1.4-AGENT.md"
  printf '\nNEW CANONICAL RULE FOR TEST\n' >> "$WORK/next/AGENT.md"
  cp "$WORK/next/AGENT.md" "$WORK/expected"
  with_project_rules "$WORK/expected"
  run bash "$WORK/next/install.sh" --no-githooks --agent=all "$TARGET_DIR"
  [ "$status" -eq 0 ]
  for path in AGENT.md AGENTS.md CLAUDE.md; do
    cmp -s "$WORK/expected" "$TARGET_DIR/$path"
  done
  [ "$local_state" = "$(local_state_checksum)" ]
}

@test "directive bases are published canonical bodies listed in the installer catalog" {
  local base digest header available=""
  for base in "$REPO"/.agent-md/directive-bases/*.md "$REPO/AGENT.md"; do
    digest=$(sha256sum < "$base" | cut -d ' ' -f 1)
    grep -q "^ *$digest) return 0 ;;" "$REPO/install.sh"
    for header in $'---\nalwaysApply: true\n---' $'---\ntrigger: always_on\n---'; do
      grep -q "^ *$({ printf '%s\n\n' "$header"; cat "$base"; } | sha256sum | cut -d ' ' -f 1)) return 0 ;;" "$REPO/install.sh"
    done
    available="$available $digest"
  done
  # v1.1.0 through v1.1.3, then v1.1.4. A changed body must keep its predecessor as a base.
  [[ "$available" == *7571322908f0a6ab36428824c6f33233dad5eb80712276ea5dd65ecd79ba935e* ]]
  [[ "$available" == *8aad4cfd8563f124c1b570cfdff674c19cabde8b93b4ed34433aacd0a7d534fb* ]]
}

@test "directive conflicts in multiple aliases are reported without touching a fresh target" {
  printf 'private project instruction\n' > "$TARGET_DIR/AGENT.md"
  printf 'distinct Codex instruction\n' > "$TARGET_DIR/AGENTS.md"
  printf 'distinct Claude instruction\n' > "$TARGET_DIR/CLAUDE.md"
  local before
  before=$(full_target_checksum)
  run install_from_file --agent=all
  [ "$status" -ne 0 ]
  for path in AGENT.md AGENTS.md CLAUDE.md; do
    [[ "$output" == *"$path"* ]]
  done
  [ "$before" = "$(full_target_checksum)" ]
  [ ! -e "$TARGET_DIR/.agent-md" ]
}

@test "directive conflict on the last selected wrapper blocks stdin upgrade and dry run" {
  install_from_file --agent=all
  local archive before path=.windsurf/rules/agent-md.md
  changed_package "$WORK/package"
  archive=$(build_source_archive "$WORK/package")
  chmod u+w "$TARGET_DIR/$path"
  sed -i "$(body_line "$path" 3)a LOCAL WINDSURF RULE" "$TARGET_DIR/$path"
  before=$(full_target_checksum)
  run install_from_stdin "$archive" --agent=all "$TARGET_DIR"
  [ "$status" -ne 0 ]
  [[ "$output" == *LOCAL_DIRECTIVES_CONFLICT*"$path"* ]]
  [ "$before" = "$(full_target_checksum)" ]
  run bash "$WORK/package/install.sh" --no-githooks --agent=all --dry-run "$TARGET_DIR"
  [ "$status" -ne 0 ]
  [[ "$output" == *LOCAL_DIRECTIVES_CONFLICT* ]]
  [ "$before" = "$(full_target_checksum)" ]
}

@test "directive no-overwrite reports partial installation without advancing provenance" {
  install_from_file --agent=all
  local archive before
  archive=$(build_source_archive)
  chmod u+w "$TARGET_DIR/AGENTS.md"
  printf '\nLOCAL CODEX RULE\n' >> "$TARGET_DIR/AGENTS.md"
  cp "$TARGET_DIR/AGENTS.md" "$WORK/local"
  before=$(sha256sum < "$TARGET_DIR/.agent-md/install-provenance.json")
  run install_from_stdin "$archive" --no-overwrite --agent=all "$TARGET_DIR"
  [ "$status" -eq 0 ]
  [[ "$output" == *LOCAL_DIRECTIVES_PARTIAL* ]]
  [[ "$output" != *"Installation complete."* ]]
  cmp -s "$WORK/local" "$TARGET_DIR/AGENTS.md"
  [ "$before" = "$(sha256sum < "$TARGET_DIR/.agent-md/install-provenance.json")" ]
  [ ! -e "$TARGET_DIR/AGENTS.md.bak" ]
}

@test "directive replacement is explicit, backs up each alias and is idempotent" {
  printf 'local A\n' > "$TARGET_DIR/AGENT.md"
  printf 'local B\n' > "$TARGET_DIR/AGENTS.md"
  printf 'local C\n' > "$TARGET_DIR/CLAUDE.md"
  run install_from_file --agent=all --directives=replace
  [ "$status" -eq 0 ]
  [ "$(cat "$TARGET_DIR/AGENT.md.bak")" = 'local A' ]
  [ "$(cat "$TARGET_DIR/AGENTS.md.bak")" = 'local B' ]
  [ "$(cat "$TARGET_DIR/CLAUDE.md.bak")" = 'local C' ]
  cmp -s "$TARGET_DIR/AGENTS.md" "$REPO/AGENT.md"
  local before
  # A successful reinstall may stage temporary config candidates. Compare
  # the final tree, including modes and backups, without directory timestamps.
  before=$(tar --sort=name --mtime=@0 -cf - -C "$TARGET_DIR" . | sha256sum)
  run install_from_file --agent=all
  [ "$status" -eq 0 ]
  [ "$before" = "$(tar --sort=name --mtime=@0 -cf - -C "$TARGET_DIR" . | sha256sum)" ]
}

@test "directive preflight rejects symlink destinations and parent directories even with replace" {
  local before
  printf 'outside data\n' > "$WORK/outside"
  ln -s "$WORK/outside" "$TARGET_DIR/AGENT.md"
  before=$(full_target_checksum)
  run install_from_file --agent=all --directives=replace
  [ "$status" -ne 0 ]
  [[ "$output" == *LOCAL_DIRECTIVES_CONFLICT*AGENT.md* ]]
  [ "$before" = "$(full_target_checksum)" ]
  [ "$(cat "$WORK/outside")" = 'outside data' ]
  rm "$TARGET_DIR/AGENT.md"
  mkdir "$WORK/outside-dir"
  ln -s "$WORK/outside-dir" "$TARGET_DIR/.cursor"
  before=$(full_target_checksum)
  run install_from_file --agent=all
  [ "$status" -ne 0 ]
  [[ "$output" == *LOCAL_DIRECTIVES_CONFLICT*".cursor/rules/agent-md.mdc"* ]]
  [ "$before" = "$(full_target_checksum)" ]
  [ -z "$(ls -A "$WORK/outside-dir")" ]
}

@test "directive replacement and no-overwrite cannot be combined" {
  local before
  before=$(full_target_checksum)
  run install_from_file --agent=all --directives=replace --no-overwrite
  [ "$status" -ne 0 ]
  [ "$before" = "$(full_target_checksum)" ]
}

@test "directive known canonical predecessor upgrades all formats to changed package" {
  # Published v1.1.3, commit a59b27c0e84ec571d1197d814979130b924af2b0.
  # The predecessor must not depend on the checkout under test or Git history.
  local predecessor="$REPO/.agent-md/directive-bases/v1.1.3-AGENT.md"
  [ "$(sha256sum < "$predecessor" | cut -d ' ' -f 1)" = 7571322908f0a6ab36428824c6f33233dad5eb80712276ea5dd65ecd79ba935e ]
  package_copy "$WORK/package"
  chmod u+w "$WORK/package/AGENT.md"
  cp "$predecessor" "$WORK/package/AGENT.md"
  bash "$WORK/package/install.sh" --no-githooks --agent=all "$TARGET_DIR"
  cp "$REPO/AGENT.md" "$WORK/package/AGENT.md"
  printf '\nNEW CANONICAL RULE FOR TEST\n' >> "$WORK/package/AGENT.md"

  for path in $DIRECTIVE_PATHS; do
    chmod 600 "$TARGET_DIR/$path"
  done

  run bash "$WORK/package/install.sh" --no-githooks --agent=all "$TARGET_DIR"
  [ "$status" -eq 0 ]
  for path in AGENT.md AGENTS.md CLAUDE.md; do
    cmp -s "$TARGET_DIR/$path" "$WORK/package/AGENT.md"
    cmp -s "$TARGET_DIR/$path.bak" "$predecessor"
  done
  for path in $DIRECTIVE_PATHS; do
    [ "$(stat -c '%a' "$TARGET_DIR/$path")" = 600 ]
  done
  for path in .cursor/rules/agent-md.mdc .windsurf/rules/agent-md.md; do
    tail -n +5 "$TARGET_DIR/$path" | cmp - "$WORK/package/AGENT.md"
    tail -n +5 "$TARGET_DIR/$path.bak" | cmp - "$predecessor"
  done
  [ "$(plain_backup_count "$TARGET_DIR")" -eq 5 ]
  run bash "$WORK/package/install.sh" --no-githooks --agent=all "$TARGET_DIR"
  [ "$status" -eq 0 ]
  [ "$(plain_backup_count "$TARGET_DIR")" -eq 5 ]
  for path in $DIRECTIVE_PATHS; do
    [ "$(stat -c '%a' "$TARGET_DIR/$path")" = 600 ]
  done
}

@test "directive merge preparation failures block before any target write" {
  install_from_file --agent=all
  changed_package "$WORK/package"
  chmod u+w "$TARGET_DIR/AGENT.md"
  printf '\nLOCAL RULE\n' >> "$TARGET_DIR/AGENT.md"
  local real_git failing before
  real_git=$(command -v git)
  mkdir -p "$WORK/bin"
  for failing in diff merge-file unreadable-base; do
    printf '#!/bin/bash\nif [ "$1" = %s ]; then printf "partial\\n"; exit 128; fi\nexec %s "$@"\n' \
      "$failing" "$real_git" > "$WORK/bin/git"
    chmod +x "$WORK/bin/git"
    [ "$failing" != unreadable-base ] || chmod 000 "$WORK/package/.agent-md/directive-bases/previous-AGENT.md"
    before=$(full_target_checksum)
    run env PATH="$WORK/bin:$PATH" bash "$WORK/package/install.sh" --no-githooks --agent=all "$TARGET_DIR"
    [ "$status" -ne 0 ]
    [[ "$output" == *LOCAL_DIRECTIVES_CONFLICT*AGENT.md*"merge preparation failed"* ]]
    [ "$before" = "$(full_target_checksum)" ]
  done
}
