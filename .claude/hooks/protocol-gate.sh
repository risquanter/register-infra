#!/usr/bin/env bash
# PreToolUse gate enforcing the register-infra working protocol.
#
# Dispatched on tool_name from the hook's stdin JSON.
#
# Bash — three denials, in this order:
#   (a) Any command referencing the protocol machinery: the approval token
#       (.claude/protocol/), this hook (.claude/hooks/), the approval script
#       (.claude/bin/), or the hook wiring (.claude/settings.json). All of it
#       is user-owned. The agent reads these files with the Read tool, which is
#       not gated, and never writes or runs them.
#   (b) Any command that downloads or installs a third-party artifact. Nothing
#       enters this machine, this repository or the cluster without the user
#       running it. Covers the language package managers, the system package
#       managers, coursier, a fetched script piped into a shell, Helm chart
#       downloads, a manifest applied from a URL, and `mise use`.
#       Not covered, deliberately: `terraform init` and `mise install`, which
#       resolve only what the committed lockfiles (.terraform.lock.hcl,
#       mise.lock) already pin.
#   (c) Any command that would WRITE into the gated region (infra/, tests/,
#       scripts/, .github/workflows/, mise.toml, mise.lock, .sops.yaml) or into
#       a file inventory (docs/plans/PLAN-*-INVENTORY.md). File writes through
#       Bash never reach the checks further down, so allowing them would make
#       those checks optional. Edits go through Edit/Write, where the check
#       runs; inventories are written only by the user, through
#       .claude/bin/approve-inventory.
#       Detection is heuristic: it catches carelessness, not a determined
#       bypass. It looks for a redirection whose target is in the gated region,
#       an in-place file command, or an interpreter running inline code that
#       writes. A read-only command can therefore be denied by mistake; the
#       answer is to ask, not to reshape the command.
#
#   (b) and (c) each embed the command verbatim in the denial, because the
#   agent is required to hand it back to the user as a copy-pasteable block and
#   stop. Each has its own one-shot exemption file, created by the user from
#   their own terminal; they are separate so approving a batched edit can never
#   also approve a download. Using one removes it and appends the command to
#   the override log.
#
# Edit/Write/NotebookEdit — three categories.
#
#   Writable by the agent: .claude/protocol/pending, the agent's proposal of an
#   inventory amendment. It authorizes nothing. .claude/bin/approve-inventory
#   reads it, shows it to the user and applies it only on the user's "y".
#
#   Never writable by the agent, whatever the token says: the rest of the
#   protocol machinery under .claude/ (the skills and rules directories
#   excepted, which are documentation) and every file inventory. These files
#   decide what the agent may write, and an agent that can edit its own
#   authorization can authorize anything.
#
#   This denial is NOT absolute, and must not be relied on as though it were.
#   It inspects the text of a command before a shell parses it, so a command
#   that builds a protected path at runtime is not matched. What it provides is
#   prevention against careless self-authorization, plus the guarantee that any
#   circumvention had to be deliberate. Inventories are tracked by git, which
#   supplies the evidence.
#
#   Gated by the inventory: the gated region above. The token must name an
#   approved plan document, and the edited file must be listed in that plan's
#   file inventory. Approval is plan-scoped: the token binds to one plan's
#   declared file set, so an unplanned file is denied even while a plan is
#   approved. That denial is the escalation trigger: stop, present, wait.
#
#   Where the inventory lives: a document beside the plan, named after it —
#   docs/plans/PLAN-<name>.md is paired with docs/plans/PLAN-<name>-INVENTORY.md.
#   The pairing is a string transform, so there is one naming rule. An approved
#   plan with no inventory document authorizes nothing, and says so.
#
#   Matching rule: only bullet lines ("- ...") in the inventory document
#   authorize a file, and only a whole path token on such a line. Its heading,
#   its paragraphs and any table grant nothing, even when they name the path.
#
# The user approves a plan from their own terminal through
# .claude/bin/approve-inventory, which appends one repo-relative plan path per
# line to the token. Closing a plan deletes its line; the infra-dev skill's
# "Closing a plan" block does that and archives the plan.

set -euo pipefail

# Fail closed. This hook can only BLOCK a call in two ways: print the deny JSON
# and exit 0, or exit 2. Any other exit is treated as a non-blocking error and
# the tool call proceeds. So every way this script can stop early ends at exit
# 2, or a malfunction would silently allow the edit.
gate_error() {
  echo "protocol-gate: $1 — blocking the call rather than allowing it." >&2
  exit 2
}
trap 'gate_error "internal error at line $LINENO"' ERR

command -v jq >/dev/null 2>&1 || gate_error "jq is not available"

# Both sides of every path comparison are normalized the same way, so that a
# trailing slash, a "." or a ".." segment cannot make a gated path look
# ungated. readlink -m resolves a path that does not exist yet, which is the
# normal case for a file a plan is about to create.
ROOT="${CLAUDE_PROJECT_DIR:-$(pwd)}"
ROOT="$(readlink -m -- "$ROOT")" || gate_error "the project root does not resolve"
TOKEN="$ROOT/.claude/protocol/approved"
BASH_OVERRIDE="$ROOT/.claude/protocol/bash-edit-approved"
INSTALL_OVERRIDE="$ROOT/.claude/protocol/install-approved"
OVERRIDE_LOG="$ROOT/.claude/protocol/override-log"

deny() {
  jq -n --arg reason "$1" \
    '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$reason}}'
  exit 0
}

# in_gated_region <repo-relative path>
in_gated_region() {
  case "$1" in
    infra/*|tests/*|scripts/*|.github/workflows/*|mise.toml|mise.lock|.sops.yaml) return 0 ;;
    *) return 1 ;;
  esac
}

# is_inventory <repo-relative path>
is_inventory() {
  case "$1" in
    docs/plans/PLAN-*-INVENTORY.md) return 0 ;;
    *) return 1 ;;
  esac
}

# bullet_grants <inventory> <path>
#
# True when a bullet line in the inventory carries the path as a WHOLE
# whitespace-delimited token, once markdown punctuation is stripped from each
# end. Substring containment is not enough: a bullet naming infra.yaml.bak must
# not authorize infra.yaml. Every token on the line is considered, so a bullet
# may carry several paths and trailing prose.
bullet_grants() {
  awk -v want="$2" '
    /^[[:space:]]*- / {
      line = $0
      sub(/^[[:space:]]*-[[:space:]]+/, "", line)
      n = split(line, parts, /[[:space:]]+/)
      for (i = 1; i <= n; i++) {
        p = parts[i]
        gsub(/^[`("*]+/, "", p)
        gsub(/[`)"*,;:.]+$/, "", p)
        if (p == want) { found = 1; exit }
      }
    }
    END { exit(found ? 0 : 1) }
  ' "$1"
}

# consume <override-file> <kind> <detail> <command>
consume() {
  local file="$1" kind="$2" detail="$3" cmd="$4" note
  note="$(head -c 400 "$file" 2>/dev/null | tr '\n' ' ' || true)"
  rm -f "$file"
  {
    printf '%s consumed the one-shot %s approval\n' "$(date -Is)" "$kind"
    printf '  approved for : %s\n' "${note:-(no note given)}"
    printf '  detected     : %s\n' "$detail"
    printf '  command      : %s\n\n' "$cmd"
  } >> "$OVERRIDE_LOG" 2>/dev/null || true
}

INPUT="$(cat)"
TOOL="$(jq -r '.tool_name // empty' <<<"$INPUT")"

if [ "$TOOL" = "Bash" ]; then
  CMD="$(jq -r '.tool_input.command // empty' <<<"$INPUT")"

  # --- (a) the protocol machinery is user-owned -----------------------------
  case "$CMD" in
    *".claude/protocol"*|*".claude/bin"*|*".claude/hooks"*|*".claude/settings.json"*)
      deny "Blocked: the working-protocol machinery is user-owned — the approval token (.claude/protocol/), this hook (.claude/hooks/), the approval script (.claude/bin/), and the hook wiring (.claude/settings.json). Only the user creates, refreshes, runs, or removes any of it.

This refusal is final for its effect. Hand the user the exact command and stop, and do not reach the same effect with another tool. For later calls, chosen before the call: these files are read with the Read tool, and an inventory amendment is written to .claude/protocol/pending with the Write tool."
      ;;
  esac

  # --- (b) third-party downloads -------------------------------------------
  INSTALL=""
  SEP='(^|[;&|(`[:space:]])'

  if grep -qE "${SEP}(pip3?[[:space:]]+[^;|&]*install|python3?[[:space:]]+-m[[:space:]]+pip[[:space:]]+[^;|&]*install|pipx[[:space:]]+install|uv[[:space:]]+pip[[:space:]]+[^;|&]*install|uv[[:space:]]+add)([[:space:]]|$)" <<<"$CMD"; then
    INSTALL="a Python package install"
  elif grep -qE "${SEP}(npm[[:space:]]+(install|i|add|update)|npx|yarn[[:space:]]+add|pnpm[[:space:]]+add|bun[[:space:]]+add)([[:space:]]|$)" <<<"$CMD"; then
    INSTALL="a JavaScript package install or npx download"
  elif grep -qE "${SEP}(cargo[[:space:]]+(install|add)|gem[[:space:]]+install|go[[:space:]]+(get|install))([[:space:]]|$)" <<<"$CMD"; then
    INSTALL="a Rust, Ruby, or Go package install"
  elif grep -qE "${SEP}(apt(-get)?[[:space:]]+[^;|&]*install|apk[[:space:]]+add|dnf[[:space:]]+[^;|&]*install|yum[[:space:]]+[^;|&]*install|brew[[:space:]]+install)([[:space:]]|$)" <<<"$CMD"; then
    INSTALL="a system package install"
  elif grep -qE "${SEP}(cs|coursier)[[:space:]]+install([[:space:]]|$)" <<<"$CMD"; then
    INSTALL="a coursier install"
  elif grep -qE "${SEP}(curl|wget)[^|]*\|[[:space:]]*(sudo[[:space:]]+)?(ba|z|k|da|a)?sh([[:space:]]|$)" <<<"$CMD"; then
    INSTALL="a fetched script piped into a shell"
  elif grep -qE "${SEP}helm[[:space:]]+(repo[[:space:]]+add|pull|fetch|dependency[[:space:]]+(update|build)|dep[[:space:]]+(update|build))([[:space:]]|$)" <<<"$CMD"; then
    INSTALL="a Helm chart or repository download"
  elif grep -qE "${SEP}helm[[:space:]]+(install|upgrade|template)[^;|&]*(oci://|--repo[[:space:]=]|https?://)" <<<"$CMD"; then
    INSTALL="a Helm command that fetches a remote chart"
  elif grep -qE "${SEP}kubectl[[:space:]]+(apply|create|replace)[^;|&]*-(f|-filename)[[:space:]=]*https?://" <<<"$CMD"; then
    INSTALL="a manifest applied from a URL"
  elif grep -qE "${SEP}mise[[:space:]]+use([[:space:]]|$)" <<<"$CMD"; then
    INSTALL="a mise tool adoption"
  fi

  if [ -n "$INSTALL" ]; then
    if [ -f "$INSTALL_OVERRIDE" ]; then
      consume "$INSTALL_OVERRIDE" "install" "$INSTALL" "$CMD"
    else
      deny "Blocked: this command downloads or installs a third-party artifact. Detected $INSTALL.

Nothing is installed on this machine, into this repository or into the cluster except by the user running it themselves.

Hand the command below back to the user verbatim, as a copy-pasteable block. Say what it is for, what it would pull in, and why it is needed. Then STOP and wait.

  $CMD

The user either runs it in their own terminal, or grants a ONE-SHOT exemption:

  mkdir -p .claude/protocol && printf '%s\n' '<what was approved>' > .claude/protocol/install-approved

Do not retry, do not reshape the command, and do not look for another route to the same download."
    fi
  fi

  # --- (c) writes into the gated region ------------------------------------
  # The repository's own absolute path contains "register-infra/", which must
  # not read as the gated "infra/". So the root prefix is stripped first, and a
  # region name only counts when nothing that could be part of a path segment
  # precedes it.
  REL_CMD="${CMD//"$ROOT"\//}"
  B='(^|[^A-Za-z0-9_.-])'
  if ! grep -qE "${B}(infra/|tests/|scripts/|\.github/workflows/|mise\.toml|mise\.lock|\.sops\.yaml|docs/plans/PLAN-[^[:space:]]*-INVENTORY\.md)" <<<"$REL_CMD"; then
    exit 0
  fi

  WRITE=""

  # A redirection whose TARGET is in the gated region. Only the target is
  # tested, so reading a gated file into the scratchpad stays allowed.
  while IFS= read -r TGT; do
    [ -n "$TGT" ] || continue
    TGT="${TGT#./}"
    if in_gated_region "$TGT" || is_inventory "$TGT"; then
      WRITE="a redirection into '$TGT'"
      break
    fi
  done <<<"$(grep -oE '(^|[^0-9&<>])>>?[[:space:]]*[^[:space:];|&<>()]+' <<<"$REL_CMD" \
             | sed -E 's/^.*>>?[[:space:]]*//' || true)"

  # A command whose job is to modify, move, or delete files in place.
  # terraform fmt rewrites files unless it runs with -check.
  if [ -z "$WRITE" ] && grep -qE "${SEP}(sed[[:space:]]+[^;|&]*--?[A-Za-z]*i|perl[[:space:]]+[^;|&]*-[A-Za-z]*i|tee|cp|mv|rm|rsync|dd|truncate|shred|patch|ln|mkdir|touch|chmod|git[[:space:]]+(checkout|restore|apply|mv|rm|clean|stash))([[:space:]]|$)" <<<"$REL_CMD"; then
    WRITE="an in-place file command"
  fi
  if [ -z "$WRITE" ] \
     && grep -qE "${SEP}terraform[[:space:]]+([^;|&]*[[:space:]])?fmt([[:space:]]|$)" <<<"$REL_CMD" \
     && ! grep -qE -- '-check' <<<"$REL_CMD"; then
    WRITE="terraform fmt, which rewrites files"
  fi

  # An interpreter running inline code (heredoc, -c or -e) carrying a write
  # construct. This is the route that batches many edits into one call.
  if [ -z "$WRITE" ] \
     && grep -qE "${SEP}(python3?|perl|ruby|node|php)([[:space:]]|$)" <<<"$REL_CMD" \
     && grep -qE '<<|open\(|\.write\(|writeFile|writelines|Path\(' <<<"$REL_CMD"; then
    WRITE="an interpreter running inline code that writes files"
  fi

  [ -n "$WRITE" ] || exit 0

  # The one-shot Bash-write exemption covers the gated region only. A file
  # inventory decides what the agent may write, so no exemption reaches one.
  if ! grep -qE "docs/plans/PLAN-[^[:space:]]*-INVENTORY\.md" <<<"$REL_CMD"; then
    if [ -f "$BASH_OVERRIDE" ]; then
      consume "$BASH_OVERRIDE" "Bash write" "$WRITE" "$CMD"
      exit 0
    fi
  fi

  deny "Blocked: this Bash command would write into the gated region (infra/, tests/, scripts/, .github/workflows/, mise.toml, mise.lock, .sops.yaml) or into a file inventory (docs/plans/PLAN-*-INVENTORY.md). Detected $WRITE.

Bash file writes never reach the file-inventory check that gates Edit/Write, so allowing them would make that check optional. This refusal is final for its effect: do not now make the same change with Edit or Write. A gated file is changed with Edit or Write only when that tool is chosen before the call. Deleting, moving or renaming a gated file is handed to the user.

A file inventory is never written by the agent at all, by any route. To have paths added to one, write the amendment block with the Write tool to .claude/protocol/pending, show the same block in the chat, and let the user run .claude/bin/approve-inventory. The one-shot exemption below does not cover inventories.

Hand the command below back to the user verbatim, as a copy-pasteable block, together with what it does, the exact list of files it touches, and why it is needed. Then STOP and wait.

  $CMD

The user either runs it themselves, or grants a ONE-SHOT exemption:

  mkdir -p .claude/protocol && printf '%s\n' '<what was approved>' > .claude/protocol/bash-edit-approved

The exemption lifts the tool restriction only, never the plan: every file must still be a bullet in the approved plan's file inventory.

Do not retry and do not reshape the command. If this is a false positive on a read-only command, say so and ask."
fi

FILE="$(jq -r '.tool_input.file_path // .tool_input.notebook_path // empty' <<<"$INPUT")"
[ -n "$FILE" ] || exit 0
case "$FILE" in
  /*) ABS="$FILE" ;;
  *)  ABS="$ROOT/$FILE" ;;
esac
ABS="$(readlink -m -- "$ABS")" || gate_error "the edited path does not resolve"

case "$ABS" in
  "$ROOT"/*) REL="${ABS#"$ROOT"/}" ;;
  *) exit 0 ;;
esac

# Never writable, whatever the token says, except the agent's proposal
# .claude/protocol/pending. .claude/skills/ and .claude/rules/ are excepted:
# both are documentation, and the hook reads nothing from either.
case "$REL" in
  .claude/protocol/pending)
    exit 0
    ;;
  .claude/skills/*|.claude/rules/*)
    ;;
  .claude/*)
    deny "Blocked: '$REL' is part of the working-protocol machinery, which the agent never writes. That covers the approval token (.claude/protocol/), the gate itself (.claude/hooks/), the approval script (.claude/bin/), and the hook wiring (.claude/settings.json). The one exception is .claude/protocol/pending, the agent's proposal of an inventory amendment.

Reading these files is fine — the Read tool is not gated. To change one, present the exact edit to the user and stop."
    ;;
esac

if is_inventory "$REL"; then
  PLANMATE="${REL%-INVENTORY.md}.md"
  deny "Blocked: '$REL' is a file inventory. It is the list this gate reads to decide which files the agent may edit, so the agent never writes it — not to add a path, not to correct one, not to reformat it.

To have paths added, write this block with the Write tool to .claude/protocol/pending and show the same block in the chat:

  $PLANMATE
  <one repo-relative path per line; 'new: <path>' for a file the plan creates>

Then stop. The user runs .claude/bin/approve-inventory, which shows the block again and applies it only when the user answers y."
fi

in_gated_region "$REL" || exit 0

if [ ! -f "$TOKEN" ]; then
  deny "Blocked: '$REL' is in the gated region and no plan is approved (the token .claude/protocol/approved is absent). Present the quality-gated plan document and wait. On approval, write the plan path and its file list with the Write tool to .claude/protocol/pending, show the same block in the chat, and stop; the user runs .claude/bin/approve-inventory, which shows it again and applies it only on y."
fi

MISSING=""
# Every token line the loop looked at, with what was found there. The denial
# prints it, so "the token names a different plan" and "the right plan does not
# list this file" are distinguishable from the message alone.
CONSULTED=""
# "|| [ -n "$LINE" ]": still process a final token line that lacks a
# trailing newline (read returns nonzero there but does fill LINE).
while IFS= read -r LINE || [ -n "$LINE" ]; do
  LINE="${LINE%%#*}"
  LINE="$(echo "$LINE" | xargs 2>/dev/null || true)"
  [ -n "$LINE" ] || continue
  case "$LINE" in /*) PLAN="$LINE" ;; *) PLAN="$ROOT/$LINE" ;; esac
  case "$LINE" in
    *-INVENTORY.md)
      MISSING="$LINE"
      CONSULTED="$CONSULTED
  - $LINE — this is an inventory document. The token names the PLAN; the
    inventory beside it is found from that name."
      continue
      ;;
  esac
  if [ ! -f "$PLAN" ]; then
    MISSING="$LINE"
    CONSULTED="$CONSULTED
  - $LINE — named by the token, but there is no such file
    (resolved to $PLAN)"
    continue
  fi
  SIDECAR="${PLAN%.md}-INVENTORY.md"
  if [ ! -f "$SIDECAR" ]; then
    MISSING="$LINE"
    CONSULTED="$CONSULTED
  - $LINE — the plan exists, but it has no inventory document
    (expected ${SIDECAR#"$ROOT"/})"
    continue
  fi
  if bullet_grants "$SIDECAR" "$REL"; then
    exit 0
  fi
  CONSULTED="$CONSULTED
  - $LINE — inventory read (${SIDECAR#"$ROOT"/}); no bullet line contains this path"
done < "$TOKEN"

if [ -n "$MISSING" ]; then
  deny "Blocked: the approval token names '$MISSING', which does not authorize anything. Ask the user to point the token at the approved plan document.

Plans the token named, and what each gave:$CONSULTED"
fi

deny "Blocked: '$REL' is not a bullet entry in the file inventory of the approved plan(s) named by the token.

Plans the token named, and what each gave:$CONSULTED

If the plan listed above is not the one that covers this file, the token points at the wrong plan and the user has to repoint it. If it is the right plan and the work turns out to need this file, state what the work set out to do, what it requires, and the path to add, then ask to extend the inventory. If the plan's approach is wrong, that is a Decision Required."
