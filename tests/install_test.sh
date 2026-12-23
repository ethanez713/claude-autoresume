#!/usr/bin/env bash
# The installer against a throwaway HOME and a copy of the checkout: what it adds
# to settings.json, the status line and .bashrc, and everything it must leave
# alone. Run: tests/install_test.sh
set -u
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

pass=0; fail=0
is() { if [ "$2" = "$3" ]; then pass=$((pass+1)); printf '  ok   %s\n' "$1"
       else fail=$((fail+1)); printf '  FAIL %s (got %q, want %q)\n' "$1" "$2" "$3"; fi; }

checkout="$tmp/a checkout"
mkdir -p "$checkout" "$tmp/bin"
cp -r "$repo/bin" "$repo/lib" "$repo/mod" "$repo/install.sh" "$repo/config.example.sh" "$checkout/"
unset CLAUDE_DIR BASHRC CCAR_NO_ALIAS CCAR_STATE_JSON

new_home() { export HOME="$tmp/$1"; mkdir -p "$HOME/.claude" "$HOME/.local/bin"; }
run_installer() { PATH="$HOME/.local/bin:$PATH" "$checkout/install.sh" >"$tmp/out" 2>&1; }
settings() { python3 -c "import json,os; s=json.load(open(os.path.expanduser('~/.claude/settings.json'))); print($1)"; }

echo "an empty home"
new_home empty
run_installer
is "succeeds" "$?" 0
is "every hook command survives a space in the path" \
   "$(settings "s['hooks']['Stop'][0]['hooks'][0]['command']" | xargs -n1 | sed -n 1p)" "$checkout/bin/cc-busy-hook"
is "settings and state are private" \
   "$(stat -c %a "$HOME/.claude/settings.json" "$HOME/.claude/autoresume" "$HOME/.claude/autoresume/panes" | xargs)" "600 700 700"
is "the alias reaches cc-run through a space" \
   "$(bash -c "shopt -s expand_aliases; source '$HOME/.bashrc'; eval 'set -- '\"\${BASH_ALIASES[claude]}\"; printf %s \"\$1\"")" "$checkout/bin/cc-run"
is "cc-attach is linked" "$(readlink "$HOME/.local/bin/cc-attach")" "$checkout/bin/cc-attach"
before="$(cd "$HOME" && find . -type f -exec stat -c '%n %i %y' {} + | sort)"
run_installer
is "a second run writes nothing" "$(cd "$HOME" && find . -type f -exec stat -c '%n %i %y' {} + | sort)" "$before"

echo "a home with its own settings"
new_home own
mkdir "$HOME/dotfiles"
cat >"$HOME/dotfiles/settings.json" <<'JSON'
{"statusLine": "→ é", "hooks": {
  "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "mine"}]}],
  "Stop": [{"hooks": [{"type": "command", "command": "/old/place/bin/cc-busy-hook Stop", "timeout": 5}]}]}}
JSON
ln -s "$HOME/dotfiles/settings.json" "$HOME/.claude/settings.json"
printf 'alias claude="claude --verbose"\n' >"$HOME/.bashrc"
printf 'mine\n' >"$HOME/.local/bin/cc-attach"
run_installer
is "a linked settings.json stays a link" "$(readlink "$HOME/.claude/settings.json")" "$HOME/dotfiles/settings.json"
is "other keys keep their text" "$(grep -c '→ é' "$HOME/dotfiles/settings.json")" 1
is "the user's hook is kept beside ours" \
   "$(settings "[e['matcher'] for e in s['hooks']['PreToolUse']]")" "['Bash', 'AskUserQuestion|ExitPlanMode']"
is "a hook from a moved checkout is corrected, not doubled" \
   "$(settings "len(s['hooks']['Stop']), '/old/place' in str(s)")" "1 False"
is "the user's own claude alias is left alone" "$(cat "$HOME/.bashrc")" 'alias claude="claude --verbose"'
is "a file that is not ours is not replaced by a link" "$(cat "$HOME/.local/bin/cc-attach")" mine

echo "a settings.json that does not parse"
new_home broken
printf '{ "hooks": \n' >"$HOME/.claude/settings.json"
run_installer
is "is left as it was" "$(cat "$HOME/.claude/settings.json")" '{ "hooks": '

echo "the status line"
new_home line
cat >"$HOME/.claude/statusline.py" <<'PY'
import json, sys

def main():
    data = json.load(sys.stdin)
    print("bar")

if __name__ == "__main__":
    main()
PY
run_installer
render() { python3 "$HOME/.claude/statusline.py"; }
reading() { python3 -c "import json,os; d=json.load(open(os.path.expanduser('~/.claude/autoresume/state.json'))); print(d['used_percentage'], d['resets_at'])"; }
is "still renders" "$(echo '{"rate_limits": {"five_hour": {"used_percentage": 42, "resets_at": 1798000000}}}' | render)" bar
is "and records the usage" "$(reading)" "42 1798000000"
is "a session with no reading yet still renders" "$(echo '{}' | render)" bar
is "and keeps the last one" "$(reading)" "42 1798000000"
run_installer
is "is patched once" "$(grep -c '^def dump_rate_limits' "$HOME/.claude/statusline.py")" 1

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
