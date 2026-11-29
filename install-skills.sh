#!/usr/bin/env bash
#
# install-skills.sh — Universal skills installer for Codex, Claude Code & OpenCode
# -----------------------------------------------------------------------------
# What it does:
#   1. Scans your system and detects which agents are installed
#      (Codex CLI, Claude Code, OpenCode) and where their skills live.
#   2. Asks WHICH agent(s) to install into — each one, or "all".
#   3. Lets you SELECT which skills to install: all / filter by keyword /
#      type names / pick from a file.
#   4. Installs each selected skill into the right folder for each target.
#
# Skill content:
#   The skill NAMES come from a list file (default: the "Codex installed
#   skills.txt" next to this script, or pass --list <file>).
#   (If the list file is missing, the names are taken from ~/.codex/skills.)
#   The skill FOLDERS are copied with real content from, in order: --src,
#   ~/.codex/skills, Codex's built-in ~/.codex/skills/.system, then the other
#   tools. Only if no real copy exists anywhere is a placeholder SKILL.md
#   written. Symlinked skill folders count as installed skills. Hidden folders
#   (.system, .trash) and Claude's 'synced' folder are never touched.
#
# Health & repair:
#   --test    checks every skill: OK / WARN (name≠folder alias) / STUB / FAIL
#   --fix     repairs FAILs and STUBs. It backs up first, to
#             ~/.skill-installer-backups/<timestamp>/, then tries, in order:
#             lossless clean-up (line endings, BOM, blank lines, file name)
#             -> restore from a real copy -> add the missing header fields
#             (keeps every existing field and the whole body). Each repair is
#             tried on a scratch copy first; the real file is only changed if
#             the result passes the check. It never invents a skill.
#   --report  writes an inventory + health report of all 3 tools (default:
#             installed-skills-all-tools.txt next to this script).
#
# Usage:
#   ./install-skills.sh                   # fully interactive
#   ./install-skills.sh --status          # scan & show installed-skill counts, then exit
#   ./install-skills.sh --test            # check every installed skill, then exit
#   ./install-skills.sh --test-verbose    # same, but list ALL failures (not just first 15)
#   ./install-skills.sh --fix             # repair broken skills (backs up first)
#   ./install-skills.sh --fix --dry-run   # show what --fix would change, without writing
#   ./install-skills.sh --report [file]   # write the inventory/health report
#   ./install-skills.sh --src ~/skills    # copy real skill folders from here
#   ./install-skills.sh --list ./my-list.txt
#   ./install-skills.sh --dry-run         # show what would happen, change nothing
#   ./install-skills.sh --help
#
set -euo pipefail

# ------------------------------------------------------------------ settings --
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEFAULT_LIST="$SCRIPT_DIR/Codex installed skills.txt"

LIST_FILE="$DEFAULT_LIST"
SRC_DIR=""
DRY_RUN=0
STATUS_ONLY=0
TEST_ONLY=0
TEST_VERBOSE=0
FIX_ONLY=0
REPORT_ONLY=0
REPORT_FILE="$SCRIPT_DIR/installed-skills-all-tools.txt"

# Candidate install locations per tool (first existing parent wins; else default).
CLAUDE_DIR="${CLAUDE_SKILLS_DIR:-$HOME/.claude/skills}"
CODEX_DIR="${CODEX_SKILLS_DIR:-$HOME/.codex/skills}"
OPENCODE_DIR="${OPENCODE_SKILLS_DIR:-$HOME/.config/opencode/skill}"

# ------------------------------------------------------------------- colours --
if [ -t 1 ]; then
  B=$'\033[1m'; DIM=$'\033[2m'; G=$'\033[32m'; Y=$'\033[33m'; C=$'\033[36m'; R=$'\033[31m'; N=$'\033[0m'
else
  B=""; DIM=""; G=""; Y=""; C=""; R=""; N=""
fi
say()  { printf '%s\n' "$*"; }
info() { printf '%s==>%s %s\n' "$C" "$N" "$*"; }
ok()   { printf '%s ok %s %s\n' "$G" "$N" "$*"; }
warn() { printf '%swarn%s %s\n' "$Y" "$N" "$*"; }
err()  { printf '%serr %s %s\n' "$R" "$N" "$*" >&2; }

# Help = the comment block at the top of this file.
usage() { awk 'NR == 1 { next } /^#/ { sub(/^# ?/, ""); print; next } { exit }' "$0"; exit 0; }

# --------------------------------------------------------------- parse flags --
while [ $# -gt 0 ]; do
  case "$1" in
    --list) LIST_FILE="${2:?--list needs a file}"; shift 2;;
    --src)  SRC_DIR="${2:?--src needs a dir}"; shift 2;;
    --dry-run) DRY_RUN=1; shift;;
    --status|--installed) STATUS_ONLY=1; shift;;
    --test|--verify) TEST_ONLY=1; shift;;
    --test-verbose) TEST_ONLY=1; TEST_VERBOSE=1; shift;;
    --fix|--repair) FIX_ONLY=1; shift;;
    --report)
      REPORT_ONLY=1
      if [ $# -ge 2 ] && [ "${2#-}" = "$2" ]; then REPORT_FILE="$2"; shift; fi
      shift;;
    -h|--help) usage;;
    *) err "unknown option: $1"; exit 2;;
  esac
done

# ------------------------------------------------------------ load skill list --
# --status / --test / --fix / --report only inspect what's installed; they don't need the list.
NEED_LIST=1
{ [ "$STATUS_ONLY" = "1" ] || [ "$TEST_ONLY" = "1" ] || [ "$FIX_ONLY" = "1" ] || [ "$REPORT_ONLY" = "1" ]; } && NEED_LIST=0

ALL_SKILLS=(); TOTAL=0; LIST_SRC=""
if [ -f "$LIST_FILE" ]; then
  # Keep only valid skill-name lines (drops the title + '====' separator + blanks).
  # (names starting with '.' are tool-internal folders like .system, not skills)
  mapfile -t ALL_SKILLS < <(grep -E '^[A-Za-z0-9_-][A-Za-z0-9._-]*$' "$LIST_FILE" | sort -u)
  TOTAL=${#ALL_SKILLS[@]}
  LIST_SRC="list file: $LIST_FILE"
fi
# Fallback: if no list file, build the skill universe from an installed tool's
# folder (richest first) so the installer still runs.
if [ "$TOTAL" -eq 0 ] && [ "$NEED_LIST" = "1" ]; then
  for cand in "$CODEX_DIR" "$CLAUDE_DIR" "$OPENCODE_DIR"; do
    if [ -d "$cand" ]; then
      mapfile -t ALL_SKILLS < <(find "$cand" -mindepth 1 -maxdepth 1 \( -type d -o -type l \) ! -name '.*' ! -name synced -printf '%f\n' | sort -u)
      TOTAL=${#ALL_SKILLS[@]}
      [ "$TOTAL" -gt 0 ] && { LIST_SRC="auto-scan: $cand"; break; }
    fi
  done
  [ "$TOTAL" -gt 0 ] && warn "No list file '$LIST_FILE' — using installed skills as the source ($LIST_SRC)."
fi
if [ "$NEED_LIST" = "1" ] && [ "$TOTAL" -eq 0 ]; then
  err "skill list not found or empty, and no installed skills to scan."
  err "pass one with:  ./install-skills.sh --list <file>"
  exit 1
fi

# ------------------------------------------------------------ shared helpers --
# Folders that live inside a skills dir but are NOT skills. Never test/fix them.
#   synced = Claude Code's cache of skills synced from claude.ai
EXCLUDE_DIRS="${SKILLS_EXCLUDE:-synced}"
SCAFFOLD_MARK='Scaffold generated by install-skills.sh'

# Print every skill folder in a dir (one per line), minus excluded names.
# Symlinked skill folders are included (a dangling link is reported as broken).
list_skill_dirs() {
  local dir="$1" d b
  [ -d "$dir" ] || return 0
  while IFS= read -r d; do
    b="${d##*/}"
    case "$b" in .*) continue;; esac                       # hidden = tool-internal (.system, .trash)
    case " $EXCLUDE_DIRS " in *" $b "*) continue;; esac
    [ -L "$d" ] && [ -e "$d" ] && [ ! -d "$d" ] && continue  # link to a file, not a skill folder
    printf '%s\n' "$d"
  done < <(find "$dir" -mindepth 1 -maxdepth 1 \( -type d -o -type l \) | LC_ALL=C sort)
}

is_real_skill() { [ -f "$1/SKILL.md" ] && ! grep -qa "$SCAFFOLD_MARK" "$1/SKILL.md"; }

# Where a real copy of <skill> might already exist (used by install AND fix).
# Order: --src, Codex top-level, Codex built-in system skills, then the others.
source_candidates() {
  [ -n "$SRC_DIR" ] && printf '%s\n' "$SRC_DIR"
  printf '%s\n' "$CODEX_DIR" "$CODEX_DIR/.system" "$CLAUDE_DIR" "$OPENCODE_DIR"
}

# Back up a skill folder before --fix changes it. -L stores the real content,
# also for symlinked skills (a dangling link is saved as the link itself).
BACKUP_ROOT="$HOME/.skill-installer-backups/$(date +%Y%m%d-%H%M%S)"
BACKUPS_MADE=0
backup_skill() {
  local tool="$1" d="$2"
  mkdir -p "$BACKUP_ROOT/$tool" || return 0
  if [ -e "$d" ]; then cp -RL "$d" "$BACKUP_ROOT/$tool/" 2>/dev/null
  else cp -P "$d" "$BACKUP_ROOT/$tool/" 2>/dev/null; fi && BACKUPS_MADE=$((BACKUPS_MADE+1))
  return 0
}

# Lossless clean-up of a SKILL.md: drop UTF-8 BOM, CRLF -> LF, trailing spaces
# on '---' lines, and blank lines before the frontmatter.
normalize_md() {
  local md="$1" tmp="$1.norm.$$"
  sed -e '1s/^\xEF\xBB\xBF//' -e 's/\r$//' -e 's/^---[[:space:]]*$/---/' "$md" \
    | awk 'started || NF { started = 1; print }' > "$tmp" && mv "$tmp" "$md"
}
# ...plus the file name: agents only load SKILL.md (not skill.md).
normalize_skill_dir() {
  local d="$1"
  if [ ! -f "$d/SKILL.md" ] && [ -f "$d/skill.md" ]; then mv "$d/skill.md" "$d/SKILL.md"; fi
  [ -f "$d/SKILL.md" ] && normalize_md "$d/SKILL.md"
  return 0
}

# ------------------------------------------------------------ skill checker --
# Checks every SKILL.md it is given in ONE awk pass (fast for thousands).
# Output per skill:  <skill dir> TAB <OK|WARN|STUB|FAIL> TAB <reason>
#   OK   = valid, usable skill
#   WARN = valid, but 'name:' differs from the folder name (intentional aliases)
#   STUB = placeholder written by this installer (no real content yet)
#   FAIL = broken (reason given)
VERIFY_AWK=$(cat <<'AWK'
function emit(   folder, r) {
  if (file == "") return
  folder = dir; sub(/.*\//, "", folder)
  if      (crlf)         r = "FAIL\tCRLF (Windows) line endings"
  else if (bom)          r = "FAIL\tUTF-8 BOM at start of file"
  else if (!fm)          r = "FAIL\tno YAML frontmatter (first line must be ---)"
  else if (!closed)      r = "FAIL\tfrontmatter not closed (no second ---)"
  else if (!has_name)    r = "FAIL\tmissing name:"
  else if (!has_desc)    r = "FAIL\tmissing description:"
  else if (stub)         r = "STUB\tscaffold placeholder"
  else if (!body)        r = "FAIL\tempty body"
  else if (nm != folder) r = "WARN\tname '" nm "' != folder '" folder "'"
  else                   r = "OK\t"
  print dir "\t" r
}
function val(s) { sub(/^[A-Za-z_-]+:[ \t]*/, "", s); gsub(/["\047]/, "", s); sub(/[ \t]+$/, "", s); return s }
FNR == 1 {
  emit()
  file = FILENAME; dir = file; sub(/\/[^\/]*$/, "", dir)
  crlf = stub = closed = has_name = has_desc = body = 0; nm = ""; pend = ""
  bom = (substr($0, 1, 3) == "\357\273\277")
  fm = ($0 == "---")
}
index($0, "\r") { crlf = 1 }
index($0, mark) { stub = 1 }
FNR == 1        { next }
fm && !closed {
  if ($0 == "---") { closed = 1; next }
  if (pend != "") {                               # value continued on an indented line
    if ($0 ~ /^[ \t]+[^ \t]/) {
      v = $0; sub(/^[ \t]+/, "", v); gsub(/["\047]/, "", v); sub(/[ \t]+$/, "", v)
      if (pend == "name") { has_name = 1; nm = v } else has_desc = 1
    }
    pend = ""
  }
  if ($0 ~ /^name:/) {
    v = val($0); if (v != "" && v !~ /^[>|][-+0-9]*$/) { has_name = 1; nm = v } else pend = "name"
  } else if ($0 ~ /^description:/) {
    v = val($0); if (v != "" && v !~ /^[>|][-+0-9]*$/) has_desc = 1; else pend = "description"
  }
  next
}
closed && /[^ \t]/ { body = 1 }
END { emit() }
AWK
)

# stdin: skill folders (one per line)  ->  stdout: checker lines, sorted by path
verify_batch() {
  local d f
  local -a files=()
  {
    while IFS= read -r d; do
      [ -n "$d" ] || continue
      if [ -L "$d" ] && [ ! -e "$d" ]; then
        printf '%s\tFAIL\tbroken symlink -> %s\n' "$d" "$(readlink "$d")"; continue
      fi
      if   [ -f "$d/SKILL.md" ]; then f="$d/SKILL.md"
      elif [ -f "$d/skill.md" ]; then printf '%s\tFAIL\tfile is named skill.md (must be SKILL.md)\n' "$d"; continue
      else printf '%s\tFAIL\tno SKILL.md\n' "$d"; continue; fi
      [ -s "$f" ] || { printf '%s\tFAIL\tSKILL.md is empty\n' "$d"; continue; }
      files+=("$f")
    done
    if [ "${#files[@]}" -gt 0 ]; then
      printf '%s\0' "${files[@]}" | LC_ALL=C xargs -0 -r awk -v mark="$SCAFFOLD_MARK" "$VERIFY_AWK"
    fi
  } | LC_ALL=C sort
}

# One skill folder -> "STATUS|reason"
verify_skill() {
  local r
  r="$(printf '%s\n' "$1" | verify_batch)"
  r="${r#*$'\t'}"
  printf '%s|%s\n' "${r%%$'\t'*}" "${r#*$'\t'}"
}

# One skills dir -> "OK WARN STUB FAIL" counts
health_counts() {
  list_skill_dirs "$1" | verify_batch \
    | awk -F'\t' '{ c[$2]++ } END { printf "%d %d %d %d\n", c["OK"], c["WARN"], c["STUB"], c["FAIL"] }'
}

# ------------------------------------------------------- frontmatter repair --
# Safe double-quoted YAML string.
yaml_quote() {
  local s="$1"
  s="$(printf '%s' "$s" | tr -d '\000-\010\013-\037\177')"
  s="${s//\\/\\\\}"; s="${s//\"/\\\"}"
  printf '"%s"' "$s"
}

# A description for a skill that has none: first prose line, else first heading.
derive_desc() {
  local md="$1" name="$2" d=""
  [ -f "$md" ] && d="$(awk '
      NR == 1 && $0 == "---" { infm = 1; next }
      infm { if ($0 == "---") infm = 0; next }
      !h && /^#+[ \t]+[^ \t]/ { h = $0; sub(/^#+[ \t]+/, "", h) }
      !p && /^[ \t]*[A-Za-z0-9]/ { p = $0; sub(/^[ \t]+/, "", p) }
      END { s = (p != "" ? p : h); gsub(/\t/, " ", s); print substr(s, 1, 200) }' "$md")"
  [ -n "${d// }" ] || d="$name skill"
  printf '%s' "$d"
}

# Repair the frontmatter WITHOUT losing anything — it only ever adds:
#   no frontmatter      -> wrap: new header + the whole file kept as the body
#   never closed        -> close it before the first line that isn't YAML
#   name/description    -> added if missing (an empty 'key:' line is replaced)
#   empty body          -> a heading is added
REBUILD_AWK=$(cat <<'AWK'
{ L[NR] = $0 }
END {
  n = NR; nr = ENVIRON["FIX_NAME"]; nq = ENVIRON["FIX_NAME_Q"]; dq = ENVIRON["FIX_DESC_Q"]
  if (n == 0 || L[1] != "---") {
    print "---"; print "name: " nq; print "description: " dq; print "---"; print ""
    hb = 0
    for (i = 1; i <= n; i++) { print L[i]; if (L[i] ~ /[^ \t]/) hb = 1 }
    if (!hb) print "# " nr
    exit
  }
  c = 0
  for (i = 2; i <= n; i++) if (L[i] == "---") { c = i; break }
  closed = (c > 0)
  if (!closed) {
    for (i = 2; i <= n; i++) if (L[i] !~ /^([A-Za-z0-9_-]+[ \t]*:|[ \t]|-[ \t]|$)/) break
    c = i
  }
  hn = hd = 0
  for (i = 2; i < c; i++) {
    if (L[i] !~ /^(name|description):/) continue
    k = L[i]; sub(/:.*/, "", k)
    v = L[i]; sub(/^[a-z]+:[ \t]*/, "", v); gsub(/["\047]/, "", v); sub(/[ \t]+$/, "", v)
    cont = (i + 1 < c && L[i + 1] ~ /^[ \t]+[^ \t]/)
    if (cont || (v != "" && v !~ /^[>|][-+0-9]*$/)) { if (k == "name") hn = 1; else hd = 1 }
    else drop[i] = 1
  }
  print "---"
  if (!hn) print "name: " nq
  if (!hd) print "description: " dq
  for (i = 2; i < c; i++) if (!(i in drop)) print L[i]
  print "---"
  hb = 0
  for (i = (closed ? c + 1 : c); i <= n; i++) { print L[i]; if (L[i] ~ /[^ \t]/) hb = 1 }
  if (!hb) { print ""; print "# " nr }
}
AWK
)

rebuild_md() {
  local md="$1" name="$2" tmp="$1.fixtmp.$$"
  [ -f "$md" ] || : > "$md"
  FIX_NAME="$name" FIX_NAME_Q="$(yaml_quote "$name")" FIX_DESC_Q="$(yaml_quote "$(derive_desc "$md" "$name")")" \
    LC_ALL=C awk "$REBUILD_AWK" "$md" > "$tmp" && mv "$tmp" "$md"
}

# ----------------------------------------------------- count installed skills --
# Every skill folder (symlinked ones included) — the exact set --test and
# --report check, so all modes agree. Broken folders count too; --test shows them as FAIL.
count_installed() {
  list_skill_dirs "$1" | grep -c . || true
}

# ------------------------------------------------------------- system scan --
# Prints a line per tool: "<tool>|<installed 0/1>|<how>|<skills dir>"
scan_system() {
  local found how

  # --- Claude Code ---
  found=0; how="not found"
  if command -v claude >/dev/null 2>&1; then found=1; how="claude on PATH"; fi
  if [ -d "$HOME/.claude" ]; then found=1; how="${how/not found/~/.claude present}"; fi
  printf 'claude|%d|%s|%s\n' "$found" "$how" "$CLAUDE_DIR"

  # --- Codex ---
  found=0; how="not found"
  if command -v codex >/dev/null 2>&1; then found=1; how="codex on PATH"; fi
  if [ -d "$HOME/.codex" ]; then found=1; how="${how/not found/~/.codex present}"; fi
  printf 'codex|%d|%s|%s\n' "$found" "$how" "$CODEX_DIR"

  # --- OpenCode ---
  found=0; how="not found"
  if command -v opencode >/dev/null 2>&1; then found=1; how="opencode on PATH"; fi
  if [ -d "$HOME/.config/opencode" ]; then found=1; how="${how/not found/~/.config/opencode present}"; fi
  printf 'opencode|%d|%s|%s\n' "$found" "$how" "$OPENCODE_DIR"
}

declare -A TOOL_FOUND TOOL_HOW TOOL_DIR TOOL_LABEL
TOOL_LABEL[claude]="Claude Code"
TOOL_LABEL[codex]="Codex"
TOOL_LABEL[opencode]="OpenCode"

info "Scanning system..."
while IFS='|' read -r tool found how dir; do
  TOOL_FOUND[$tool]=$found
  TOOL_HOW[$tool]=$how
  TOOL_DIR[$tool]=$dir
done < <(scan_system)

echo
printf '%s  Detected agents & installed skills%s\n' "$B" "$N"
printf '    %-12s %-14s %8s   %s\n' "AGENT" "STATUS" "SKILLS" "LOCATION"
printf '    %s\n' "------------------------------------------------------------"
grand=0
for t in claude codex opencode; do
  cnt=$(count_installed "${TOOL_DIR[$t]}")
  grand=$((grand + cnt))
  if [ "${TOOL_FOUND[$t]}" = "1" ]; then mark="${G}installed${N}   "; else mark="${DIM}not detected${N}"; fi
  printf '    %-12s %-14b %s%6d%s   %s%s%s\n' \
    "${TOOL_LABEL[$t]}" "$mark" "$B" "$cnt" "$N" "$DIM" "${TOOL_DIR[$t]}" "$N"
done
printf '    %s\n' "------------------------------------------------------------"
printf '    %-12s %-14s %s%6d%s   %sskills installed across all 3 tools%s\n' \
  "TOTAL" "" "$B" "$grand" "$N" "$DIM" "$N"
[ "$TOTAL" -gt 0 ] && printf '  %s%d skills available in list to install%s\n' "$DIM" "$TOTAL" "$N"
echo

if [ "$STATUS_ONLY" = "1" ]; then exit 0; fi

# ----------------------------------------------------------------- fix mode --
if [ "$FIX_ONLY" = "1" ]; then
  info "Fixing broken skills (backup -> clean up -> restore -> add missing header fields)..."
  [ "$DRY_RUN" = "1" ] && warn "DRY RUN — nothing will be written"
  mapfile -t SRC_CHAIN < <(source_candidates)
  SCRATCH="$(mktemp -d)"; trap 'rm -rf "$SCRATCH"' EXIT
  echo

  # Does this repair make the skill valid? It is tried on a scratch copy, so the
  # real file is only touched when the repair is known to work.
  repair_works() {   # repair_works <skill dir> normalize|rebuild
    local d="$1" mode="$2" name="${1##*/}" f
    f="$d/SKILL.md"; [ -f "$f" ] || f="$d/skill.md"; [ -f "$f" ] || return 1
    rm -rf "${SCRATCH:?}/$name"; mkdir -p "$SCRATCH/$name"
    cp "$f" "$SCRATCH/$name/SKILL.md"
    normalize_md "$SCRATCH/$name/SKILL.md"
    if [ "$mode" = "rebuild" ]; then rebuild_md "$SCRATCH/$name/SKILL.md" "$name"; fi
    case "$(verify_skill "$SCRATCH/$name")" in OK*|WARN*) return 0;; esac
    return 1
  }

  # Find a valid copy of <name> in another location; prints its path.
  find_good_source() {
    local name="$1" self="$2" src
    for src in "${SRC_CHAIN[@]}"; do
      [ "$src/$name" = "$self" ] && continue
      [ -d "$src/$name" ] || continue
      [ "$(verify_skill "$src/$name" | cut -d'|' -f1)" = "OK" ] && { printf '%s' "$src/$name"; return 0; }
    done
    return 1
  }

  act() { # act <colour> <verb> <name> <detail>
    printf '      %s%-10s%s %s  %s%s%s\n' "$1" "$2" "$N" "$3" "$DIM" "$4" "$N"
  }

  g_fixed=0; g_stub=0; g_manual=0
  # Codex first: it's the main source, so its repairs can feed the other tools.
  for t in codex claude opencode; do
    dir="${TOOL_DIR[$t]}"
    [ -d "$dir" ] || { printf '  %s%-12s%s  (no dir)\n' "$DIM" "${TOOL_LABEL[$t]}" "$N"; continue; }
    fixed=0; stubleft=0; manual=0
    printf '  %s%s%s\n' "$B" "${TOOL_LABEL[$t]}" "$N"
    while IFS=$'\t' read -r d st why; do
      name="${d##*/}"
      case "$st" in OK|WARN) continue;; esac          # healthy, or an intentional alias
      shared=""; [ -L "$d" ] && shared="  [symlink: this changes the shared copy at $(readlink "$d")]"

      # --- STUB: only fixable by bringing in real content -------------------
      if [ "$st" = "STUB" ]; then
        if [ -d "$dir/.system/$name" ]; then             # shadows a built-in system skill
          if [ "$DRY_RUN" != "1" ]; then
            backup_skill "$t" "$d"; [ -d "$BACKUP_ROOT/$t/$name" ] && rm -rf "$d"
          fi
          act "$G" "dedupe" "$name" "(placeholder shadowed built-in .system/$name; removed, backed up)"
          fixed=$((fixed+1)); continue
        fi
        if good="$(find_good_source "$name" "$d")"; then
          [ "$DRY_RUN" = "1" ] || { backup_skill "$t" "$d"; cp -R "$good/." "$d/"; }
          fixed=$((fixed+1))
        else
          stubleft=$((stubleft+1))
        fi
        continue
      fi

      # --- FAIL: broken symlink -> replace the link with a real copy ---------
      if [ -L "$d" ] && [ ! -e "$d" ]; then
        if good="$(find_good_source "$name" "$d")"; then
          [ "$DRY_RUN" = "1" ] || { backup_skill "$t" "$d"; rm -f "$d"; mkdir -p "$d"; cp -R "$good/." "$d/"; }
          act "$G" "relink" "$name" "($why) -> replaced with a real copy of $good"
          fixed=$((fixed+1))
        else
          act "$R" "manual" "$name" "($why; no valid copy anywhere — remove the link or restore its target)"
          manual=$((manual+1))
        fi
        continue
      fi

      # --- FAIL step 1: lossless clean-up keeps the skill's own content -------
      if repair_works "$d" normalize; then
        [ "$DRY_RUN" = "1" ] || { backup_skill "$t" "$d"; normalize_skill_dir "$d"; }
        act "$G" "normalize" "$name" "($why)$shared"
        fixed=$((fixed+1)); continue
      fi

      # --- FAIL step 2: restore from a valid copy elsewhere -------------------
      if good="$(find_good_source "$name" "$d")"; then
        [ "$DRY_RUN" = "1" ] || { backup_skill "$t" "$d"; cp -R "$good/." "$d/"; }
        act "$G" "restore" "$name" "($why) <- $good$shared"
        fixed=$((fixed+1)); continue
      fi

      # --- FAIL step 3: add the missing header fields (keeps everything else) -
      if repair_works "$d" rebuild; then
        if [ "$DRY_RUN" != "1" ]; then
          backup_skill "$t" "$d"; normalize_skill_dir "$d"; rebuild_md "$d/SKILL.md" "$name"
        fi
        act "$Y" "rebuild" "$name" "($why)$shared"
        fixed=$((fixed+1)); continue
      fi

      # --- FAIL step 4: nothing safe to do -> leave it untouched, report it ---
      act "$R" "manual" "$name" "($why; no safe automatic fix — check $d)"
      manual=$((manual+1))
    done < <(list_skill_dirs "$dir" | verify_batch)
    printf '      %sfixed %d%s  %sstub-left %d%s  %smanual %d%s\n' \
      "$G" "$fixed" "$N" "$Y" "$stubleft" "$N" "$R" "$manual" "$N"
    g_fixed=$((g_fixed+fixed)); g_stub=$((g_stub+stubleft)); g_manual=$((g_manual+manual))
  done
  echo
  printf '  %sTOTAL%s  %sfixed %d%s  %sstub-left %d%s  %smanual %d%s\n' \
    "$B" "$N" "$G" "$g_fixed" "$N" "$Y" "$g_stub" "$N" "$R" "$g_manual" "$N"
  [ "$g_stub" -gt 0 ] && warn "stub-left = placeholders with no real copy anywhere; supply one with --src <dir>"
  if [ "$DRY_RUN" != "1" ]; then
    [ "$BACKUPS_MADE" -gt 0 ] && ok "Backed up $BACKUPS_MADE changed skill(s) to $BACKUP_ROOT"
    echo
    info "Health after fix:"
    for t in claude codex opencode; do
      [ -d "${TOOL_DIR[$t]}" ] || continue
      read -r h_ok h_warn h_stub h_fail < <(health_counts "${TOOL_DIR[$t]}")
      printf '  %s%-12s%s  %sOK %d%s  %sWARN %d%s  %sSTUB %d%s  %sFAIL %d%s\n' \
        "$B" "${TOOL_LABEL[$t]}" "$N" "$G" "$h_ok" "$N" "$C" "$h_warn" "$N" "$Y" "$h_stub" "$N" "$R" "$h_fail" "$N"
    done
  fi
  exit 0
fi

# ---------------------------------------------------------------- test mode --
if [ "$TEST_ONLY" = "1" ]; then
  info "Testing installed skills (frontmatter, name, description, body, encoding)..."
  echo
  g_ok=0; g_stub=0; g_warn=0; g_fail=0
  for t in claude codex opencode; do
    dir="${TOOL_DIR[$t]}"
    [ -d "$dir" ] || { printf '  %s%-12s%s  (no dir: %s)\n' "$DIM" "${TOOL_LABEL[$t]}" "$N" "$dir"; continue; }
    ok_n=0; stub_n=0; warn_n=0; fail_n=0; fails=()
    while IFS=$'\t' read -r d st why; do
      case "$st" in
        OK)   ok_n=$((ok_n+1));;
        STUB) stub_n=$((stub_n+1));;
        WARN) warn_n=$((warn_n+1));;
        FAIL) fail_n=$((fail_n+1)); fails+=("${d##*/}: $why");;
      esac
    done < <(list_skill_dirs "$dir" | verify_batch)

    printf '  %s%-12s%s  %sOK %d%s  %sSTUB %d%s  %sWARN %d%s  %sFAIL %d%s\n' \
      "$B" "${TOOL_LABEL[$t]}" "$N" "$G" "$ok_n" "$N" "$Y" "$stub_n" "$N" "$C" "$warn_n" "$N" "$R" "$fail_n" "$N"
    if [ "$fail_n" -gt 0 ]; then
      lim=$fail_n; [ "$TEST_VERBOSE" = "1" ] || { [ "$lim" -gt 15 ] && lim=15; }
      for f in "${fails[@]:0:$lim}"; do printf '      %s- %s%s\n' "$R" "$f" "$N"; done
      [ "$fail_n" -gt "$lim" ] && printf '      %s... and %d more (use --test-verbose)%s\n' "$DIM" "$((fail_n-lim))" "$N"
    fi
    g_ok=$((g_ok+ok_n)); g_stub=$((g_stub+stub_n)); g_warn=$((g_warn+warn_n)); g_fail=$((g_fail+fail_n))
  done
  echo
  printf '  %sTOTAL%s  %sOK %d%s  %sSTUB %d%s  %sWARN %d%s  %sFAIL %d%s\n' \
    "$B" "$N" "$G" "$g_ok" "$N" "$Y" "$g_stub" "$N" "$C" "$g_warn" "$N" "$R" "$g_fail" "$N"
  [ "$g_stub" -gt 0 ] && warn "STUB = placeholder (no real content). Try --fix; if no real copy exists, supply one with --src <dir>."
  [ "$g_fail" -gt 0 ] && warn "Repair FAILs with: ./install-skills.sh --fix   (preview first with --fix --dry-run)"
  [ "$g_fail" -gt 0 ] && exit 1
  exit 0
fi

# -------------------------------------------------------------- report mode --
if [ "$REPORT_ONLY" = "1" ]; then
  RT="$(mktemp -d)"; trap 'rm -rf "$RT"' EXIT
  info "Checking every skill and writing the report..."
  for t in claude codex opencode; do
    : > "$RT/$t.tsv"; : > "$RT/$t.links"
    if [ -d "${TOOL_DIR[$t]}" ]; then
      list_skill_dirs "${TOOL_DIR[$t]}" | verify_batch \
        | awk -F'\t' -v OFS='\t' '{ n = $1; sub(/.*\//, "", n); print n, $2, $3 }' \
        | LC_ALL=C sort > "$RT/$t.tsv"
      find "${TOOL_DIR[$t]}" -mindepth 1 -maxdepth 1 -type l -printf '%f\t%l\n' | LC_ALL=C sort > "$RT/$t.links"
    fi
    cut -f1 "$RT/$t.tsv" > "$RT/$t.names"
  done
  LC_ALL=C sort -u "$RT/claude.names" "$RT/codex.names" "$RT/opencode.names" > "$RT/all.names"
  LC_ALL=C comm -12 "$RT/claude.names" "$RT/codex.names" | LC_ALL=C comm -12 - "$RT/opencode.names" > "$RT/in3.names"
  only_in() { LC_ALL=C sort -u "$RT/$2.names" "$RT/$3.names" | LC_ALL=C comm -23 "$RT/$1.names" -; }
  only_in claude codex opencode > "$RT/only.claude"
  only_in codex claude opencode > "$RT/only.codex"
  only_in opencode claude codex > "$RT/only.opencode"
  nlines() { local n; n="$(grep -c . "$1" || true)"; printf '%s' "${n:-0}"; }

  sys_list=""; syn_list=""
  [ -d "$CODEX_DIR/.system" ] && sys_list="$(find "$CODEX_DIR/.system" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%f\n' | LC_ALL=C sort | paste -sd' ' -)"
  [ -d "$CLAUDE_DIR/synced" ] && syn_list="$(find "$CLAUDE_DIR/synced" -mindepth 3 -maxdepth 3 -name SKILL.md -printf '%h\n' | sed 's#.*/##' | LC_ALL=C sort -u | paste -sd' ' -)"
  sys_n=$(printf '%s' "$sys_list" | wc -w); syn_n=$(printf '%s' "$syn_list" | wc -w)

  sep="======================================================================"
  {
    printf 'Installed Skills — Claude Code, Codex, OpenCode\n'
    printf 'Generated: %s   (install-skills.sh --report)\n' "$(date '+%Y-%m-%d %H:%M')"
    printf '%s\n\n' "$sep"
    printf 'SUMMARY\n'
    printf '  %-12s %7s %7s %6s %6s %6s   %s\n' "TOOL" "SKILLS" "OK" "WARN" "STUB" "FAIL" "LOCATION"
    T_all=0; T_ok=0; T_warn=0; T_stub=0; T_fail=0
    for t in claude codex opencode; do
      read -r c_ok c_warn c_stub c_fail < <(awk -F'\t' '{ c[$2]++ } END { printf "%d %d %d %d\n", c["OK"], c["WARN"], c["STUB"], c["FAIL"] }' "$RT/$t.tsv")
      c_all=$((c_ok + c_warn + c_stub + c_fail))
      printf '  %-12s %7d %7d %6d %6d %6d   %s\n' "${TOOL_LABEL[$t]}" "$c_all" "$c_ok" "$c_warn" "$c_stub" "$c_fail" "${TOOL_DIR[$t]/#"$HOME"/'~'}"
      T_all=$((T_all+c_all)); T_ok=$((T_ok+c_ok)); T_warn=$((T_warn+c_warn)); T_stub=$((T_stub+c_stub)); T_fail=$((T_fail+c_fail))
    done
    printf '  %-12s %7d %7d %6d %6d %6d\n' "TOTAL" "$T_all" "$T_ok" "$T_warn" "$T_stub" "$T_fail"
    printf '\n  OK = working   WARN = works, name differs from folder (alias)\n'
    printf '  STUB = placeholder, no real content   FAIL = broken (run --fix)\n'
    printf '\n  Also available, managed by the tools themselves (not counted above):\n'
    printf '    Codex built-in (.system): %d  %s\n' "$sys_n" "$sys_list"
    printf '    Claude Code, synced from claude.ai (synced/): %d  %s\n' "$syn_n" "$syn_list"
    printf '\nCOVERAGE (by skill name)\n'
    printf '  %-28s %6d\n' "Different skills overall" "$(nlines "$RT/all.names")"
    printf '  %-28s %6d\n' "In all 3 tools"           "$(nlines "$RT/in3.names")"
    printf '  %-28s %6d\n' "Only in Claude Code"      "$(nlines "$RT/only.claude")"
    printf '  %-28s %6d\n' "Only in Codex"            "$(nlines "$RT/only.codex")"
    printf '  %-28s %6d\n' "Only in OpenCode"         "$(nlines "$RT/only.opencode")"
    printf '\nNEEDS ATTENTION (STUB / FAIL)\n'
    attention="$(for t in claude codex opencode; do
        awk -F'\t' -v tool="${TOOL_LABEL[$t]}" -v OFS='\t' '$2 == "STUB" || $2 == "FAIL" { print $2, $1, tool, $3 }' "$RT/$t.tsv"
      done | LC_ALL=C sort -s -t$'\t' -k1,1 -k2,2 | awk -F'\t' '
        function flush() { if (k != "") printf "  [%s] %s — %s%s\n", st, nm, tools, (st == "FAIL" ? "  (" why ")" : "") }
        { key = $1 FS $2; if (key != k) { flush(); k = key; st = $1; nm = $2; tools = $3; why = $4 } else tools = tools ", " $3 }
        END { flush() }')"
    if [ -n "$attention" ]; then printf '%s\n' "$attention"; else printf '  Nothing — every skill works.\n'; fi
  } > "$RT/top.txt"

  mkdir -p "$(dirname "$REPORT_FILE")"
  {
    cat "$RT/top.txt"
    for t in claude codex opencode; do
      n=$(nlines "$RT/only.$t")
      [ "$n" -gt 0 ] || continue
      printf '\nONLY IN %s (%d) — not installed in the other two tools\n' "${TOOL_LABEL[$t]^^}" "$n"
      sed 's/^/  /' "$RT/only.$t"
    done
    for t in claude codex opencode; do
      printf '\n%s\n## %s (%d)   %s\n%s\n' "$sep" "${TOOL_LABEL[$t]^^}" "$(nlines "$RT/$t.names")" "${TOOL_DIR[$t]/#"$HOME"/'~'}" "$sep"
      awk -F'\t' 'FILENAME == ARGV[1] { link[$1] = $2; next }
        { m = ""
          if      ($2 == "WARN") { r = $3; sub(/ != folder.*/, "", r); m = "  [WARN: " r "]" }
          else if ($2 == "STUB") m = "  [STUB: placeholder]"
          else if ($2 == "FAIL") m = "  [FAIL: " $3 "]"
          if (($1 in link) && $3 !~ /^broken symlink/) m = m "  [symlink -> " link[$1] "]"
          print $1 m }' "$RT/$t.links" "$RT/$t.tsv"
    done
  } > "$REPORT_FILE"

  sed 's/^/  /' "$RT/top.txt"
  echo
  ok "Report written: $REPORT_FILE ($(wc -l < "$REPORT_FILE") lines)"
  exit 0
fi

# ------------------------------------------------------------ choose targets --
printf '%sWhich agent(s) to install skills into?%s\n' "$B" "$N"
say  "  1) Claude Code"
say  "  2) Codex"
say  "  3) OpenCode"
say  "  4) All of them"
printf 'Choose [1-4] (comma-separated ok, e.g. 1,3): '
read -r target_in
target_in="${target_in// /}"

declare -a TARGETS=()
add_target() { case " ${TARGETS[*]-} " in *" $1 "*) ;; *) TARGETS+=("$1");; esac; }
IFS=',' read -ra picks <<< "$target_in"
for p in "${picks[@]}"; do
  case "$p" in
    1) add_target claude;;
    2) add_target codex;;
    3) add_target opencode;;
    4) add_target claude; add_target codex; add_target opencode;;
    *) warn "ignoring invalid target: '$p'";;
  esac
done
if [ "${#TARGETS[@]}" -eq 0 ]; then err "no valid target chosen"; exit 1; fi
info "Targets: ${TARGETS[*]}"
echo

# ------------------------------------------------------------- choose skills --
printf '%sWhich skills to install?%s\n' "$B" "$N"
say  "  1) ALL ($TOTAL skills)"
say  "  2) Filter by keyword (e.g. 'azure', 'seo', 'security')"
say  "  3) Type skill names manually (comma/space separated)"
say  "  4) Read names from a file (one per line)"
printf 'Choose [1-4]: '
read -r skill_mode

declare -a SELECTED=()
in_list() { local x; for x in "${ALL_SKILLS[@]}"; do [ "$x" = "$1" ] && return 0; done; return 1; }

case "$skill_mode" in
  1)
    SELECTED=("${ALL_SKILLS[@]}")
    ;;
  2)
    while :; do
      printf 'Keyword (blank to finish): '
      read -r kw
      [ -z "$kw" ] && break
      mapfile -t matches < <(printf '%s\n' "${ALL_SKILLS[@]}" | grep -i -- "$kw" || true)
      if [ "${#matches[@]}" -eq 0 ]; then warn "no matches for '$kw'"; continue; fi
      printf '%sMatches (%d):%s\n' "$C" "${#matches[@]}" "$N"
      printf '    %s\n' "${matches[@]}" | nl -w3 -s') '
      printf 'Add [a=all shown / numbers like 1,3,5 / s=skip]: '
      read -r pick
      case "$pick" in
        a|A) SELECTED+=("${matches[@]}");;
        s|S|"") ;;
        *)
          IFS=',' read -ra nums <<< "${pick// /}"
          for n in "${nums[@]}"; do
            [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#matches[@]}" ] \
              && SELECTED+=("${matches[$((n-1))]}")
          done;;
      esac
    done
    ;;
  3)
    printf 'Names: '
    read -r names
    for nm in ${names//,/ }; do
      if in_list "$nm"; then SELECTED+=("$nm"); else warn "not in list, skipping: $nm"; fi
    done
    ;;
  4)
    printf 'Path to file: '
    read -r f
    if [ ! -f "$f" ]; then err "no such file: $f"; exit 1; fi
    while IFS= read -r nm; do
      nm="${nm//[[:space:]]/}"
      [ -z "$nm" ] && continue
      if in_list "$nm"; then SELECTED+=("$nm"); else warn "not in list, skipping: $nm"; fi
    done < "$f"
    ;;
  *) err "invalid choice"; exit 1;;
esac

# de-dupe
mapfile -t SELECTED < <(printf '%s\n' "${SELECTED[@]}" | awk 'NF' | sort -u)
NSEL=${#SELECTED[@]}
if [ "$NSEL" -eq 0 ]; then err "no skills selected"; exit 1; fi

echo
info "Selected $NSEL skill(s) for: ${TARGETS[*]}"
if [ "$NSEL" -le 40 ]; then printf '    %s\n' "${SELECTED[@]}"; else
  printf '    %s\n' "${SELECTED[@]:0:20}"
  printf '    %s... and %d more%s\n' "$DIM" "$((NSEL-20))" "$N"
fi
[ "$DRY_RUN" = "1" ] && warn "DRY RUN — nothing will be written"
echo
printf 'Proceed? [y/N]: '
read -r go
case "$go" in y|Y|yes|YES) ;; *) say "Aborted."; exit 0;; esac

# ------------------------------------------------------------------ install --
# Install one skill into a destination skills dir.
#   copied  = real content copied from --src / Codex / another tool
#   kept    = already installed with real content, or built into the tool (.system)
#   stub    = no real copy anywhere -> placeholder SKILL.md written
install_skill() {
  local skill="$1" destroot="$2" dest="$2/$1" src="" c
  # the tool already ships this as a built-in system skill -> don't duplicate it
  if [ -d "$destroot/.system/$skill" ]; then INST_KEPT=$((INST_KEPT+1)); return 0; fi
  # an explicit --src always wins (lets you update skills)
  if [ -n "$SRC_DIR" ] && is_real_skill "$SRC_DIR/$skill"; then
    src="$SRC_DIR/$skill"
  elif is_real_skill "$dest"; then
    INST_KEPT=$((INST_KEPT+1)); return 0          # already installed for real
  else
    while IFS= read -r c; do                       # look for a real copy elsewhere
      [ "$c/$skill" = "$dest" ] && continue
      is_real_skill "$c/$skill" && { src="$c/$skill"; break; }
    done < <(source_candidates)
  fi
  if [ "$DRY_RUN" = "1" ]; then
    if [ -n "$src" ]; then say "    would copy     $skill  <- $src"; INST_COPIED=$((INST_COPIED+1))
    else say "    would scaffold $skill  (no real copy found)"; INST_STUB=$((INST_STUB+1)); fi
    return 0
  fi
  mkdir -p "$dest"
  if [ -n "$src" ]; then
    cp -R "$src/." "$dest/"; INST_COPIED=$((INST_COPIED+1))
  elif [ ! -f "$dest/SKILL.md" ]; then
    INST_STUB=$((INST_STUB+1))
    cat > "$dest/SKILL.md" <<EOF
---
name: $skill
description: $skill skill (scaffold — add real content here).
---

# $skill

Scaffold generated by install-skills.sh on $(date +%F).
Replace this with the real skill instructions, or re-run with
\`--src <dir>\` where <dir>/$skill/ holds the actual skill files.
EOF
  fi
}

for t in "${TARGETS[@]}"; do
  destroot="${TOOL_DIR[$t]}"
  info "Installing into ${TOOL_LABEL[$t]}  ($destroot)"
  [ "$DRY_RUN" = "1" ] || mkdir -p "$destroot"
  INST_COPIED=0; INST_KEPT=0; INST_STUB=0
  for s in "${SELECTED[@]}"; do
    install_skill "$s" "$destroot"
  done
  ok "${TOOL_LABEL[$t]}: copied $INST_COPIED, already-there $INST_KEPT, placeholder $INST_STUB  ($destroot)"
  T_STUB=$(( ${T_STUB:-0} + INST_STUB ))
done

echo
ok "Done. Processed $NSEL skill(s) for ${#TARGETS[@]} agent(s)."
[ "${T_STUB:-0}" -gt 0 ] && warn "${T_STUB} placeholder(s) written because no real copy exists on this system. Supply one with --src <dir>."
ok "Check health any time with: ./install-skills.sh --test   (repair with --fix)"
