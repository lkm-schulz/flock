#!/bin/bash
# Installs the HerdrView hooks into the Claude Code user settings.
#
# Usage: install-hooks.sh [--dry-run] [--settings PATH] [--statusline-command COMMAND]
#   --dry-run                 print the change as a unified diff; the settings file stays unchanged
#   --settings PATH           settings file to change; default ~/.claude/settings.json
#   --statusline-command CMD  original statusline command to wrap; default the current statusLine.command
#
# Effect on the settings file:
#   hooks.PermissionRequest  entry running hooks/herdr-view-hook.py (dialogs answered from HerdrView)
#   hooks.MessageDisplay     entry running hooks/herdr-view-stream.py (streamed assistant text)
#   hooks.PreCompact         entry running hooks/herdr-view-event.py (compaction start)
#   hooks.PostCompact        entry running hooks/herdr-view-event.py (compaction end)
#   hooks.SessionStart       entry running hooks/herdr-view-event.py (session of a Herdr pane after /clear, /resume, restart)
#   statusLine.command       hooks/herdr-view-statusline.sh wrapping the original command, whose output stays visible
# Earlier HerdrView entries are replaced, so a second run changes nothing and a moved checkout gets updated paths.
# A statusLine command that already runs herdr-view-statusline.sh is rewritten with the current script path and keeps
# the command it wraps.
# Other settings keep their values; jq rewrites the file with two-space indentation.
# Before writing, the script copies the old file to <settings>.herdr-view.bak.
# A symlinked settings file stays a symlink: the script writes the file it points to.
set -euo pipefail

dry_run=0
settings="$HOME/.claude/settings.json"
statusline_override=""
has_override=0
while [ $# -gt 0 ]; do
    case $1 in
        --dry-run) dry_run=1 ;;
        --settings) settings=${2:?--settings needs a path}; shift ;;
        --statusline-command) statusline_override=${2?--statusline-command needs a command}; has_override=1; shift ;;
        *) echo "install-hooks.sh: unknown argument: $1" >&2; exit 2 ;;
    esac
    shift
done

jq=$(command -v jq || true)
[ -x /usr/bin/jq ] && jq=/usr/bin/jq
if [ -z "$jq" ]; then
    echo "install-hooks.sh: jq not found; install it with 'brew install jq'" >&2
    exit 1
fi

hooks_dir=$(cd "$(dirname "$0")/../hooks" && pwd)
for script in herdr-view-hook.py herdr-view-stream.py herdr-view-event.py herdr-view-statusline.sh; do
    if [ ! -f "$hooks_dir/$script" ]; then
        echo "install-hooks.sh: $hooks_dir/$script missing" >&2
        exit 1
    fi
done

if [ -f "$settings" ]; then
    current=$(cat "$settings")
else
    current='{}'
fi
if ! old=$(printf '%s' "$current" | "$jq" . 2>&1); then
    echo "install-hooks.sh: $settings is no valid JSON: $old" >&2
    exit 1
fi

# Shell quoting: wraps in single quotes, each embedded quote as '\''; `word` matches one such quoted word.
read -r -d '' program <<'JQ' || true
def quote: "'" + gsub("'"; "'\\''") + "'";
def unquote: .[1:-1] | gsub("'\\\\''"; "'");
def word: "'(?:[^']|'\\\\'')*'";
def ours: (.command // "") | test("herdr-view-(hook|stream|event)\\.py");
# `entry` holds the matcher: PermissionRequest matches tool names; MessageDisplay, PreCompact, PostCompact and
# SessionStart have none (SessionStart then runs for every source).
def install(event; script; entry; extra):
    .hooks[event] = (
        [.hooks[event][]? | .hooks = [(.hooks // [])[] | select(ours | not)] | select(.hooks | length > 0)]
        + [entry + {hooks: [{type: "command", command: ("python3 -I " + ("\($hooks)/" + script | quote))} + extra]}]
    );
(.hooks //= {})
| install("PermissionRequest"; "herdr-view-hook.py"; {matcher: "*"}; {timeout: 3600})
| install("MessageDisplay"; "herdr-view-stream.py"; {}; {})
| install("PreCompact"; "herdr-view-event.py"; {}; {})
| install("PostCompact"; "herdr-view-event.py"; {}; {})
| install("SessionStart"; "herdr-view-event.py"; {}; {})
| (.statusLine.command // "") as $original
| (if $has_override == 1 then $override
   elif ($original | test("herdr-view-statusline\\.sh")) then
     ($original | capture("^" + word + "(?: (?<wrapped>" + word + "))?$")
       // error("statusLine.command runs herdr-view-statusline.sh in an unknown form: \($original)"))
     | .wrapped // "" | if . == "" then "" else unquote end
   else $original end) as $wrapped
| .statusLine.type = "command"
| .statusLine.command = ("\($hooks)/herdr-view-statusline.sh" | quote)
    + (if $wrapped == "" then "" else " " + ($wrapped | quote) end)
JQ
new=$(printf '%s' "$current" | "$jq" --arg hooks "$hooks_dir" --arg override "$statusline_override" \
    --argjson has_override "$has_override" "$program")

if [ "$old" = "$new" ]; then
    echo "$settings already has the HerdrView hooks."
    exit 0
fi

if [ "$dry_run" = 1 ]; then
    diff -u --label "$settings" --label "$settings (with HerdrView hooks)" <(printf '%s\n' "$old") <(printf '%s\n' "$new") || true
    exit 0
fi

mkdir -p "$(dirname "$settings")"
if [ -f "$settings" ]; then
    cp -p "$settings" "$settings.herdr-view.bak"
fi
# Renaming onto a symlink would replace the link with a regular file, so the rename targets the resolved file.
target=$settings
[ -L "$settings" ] && target=$(readlink -f "$settings")
tmp="$target.herdr-view.tmp"
printf '%s\n' "$new" >"$tmp"
mv -f "$tmp" "$target"
echo "Installed the HerdrView hooks into $settings (previous version: $settings.herdr-view.bak)."
