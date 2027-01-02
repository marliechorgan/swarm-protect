#!/bin/sh
# swarm-protect.sh shell | GUARD...: judge one tool call with these guards. hooks/hooks.json runs it before each call.
#
# It only starts the judge that answers: the compiled program beside this file when `setup.sh fast` put one here,
# else judge.py. Either refuses the call (exit 2, with the reason) or lets it go on. Neither approves a call or changes
# one: a call that goes on meets Claude Code's own permission rules, as if no hook were there.
#
# "shell" stands for the guards a shell command meets, named here and not in hooks.json for one reason: Claude Code puts
# the hook's whole command in front of a refusal and shows a person about 200 characters, so eight names hid the reason.
SHELL_GUARDS="command-guard.sh config-guard.sh egress-guard.sh git-guard.sh listen-bind-guard.sh icloud-walk-guard.sh credential-guard.sh data-guard.sh"

R="${0%/*}"
[ "$*" = shell ] && set -- $SHELL_GUARDS
# SWARM_PYTHON tells the compiled program which python3 may judge what is unusual about a call; "none" makes it refuse that.
if [ -f "$R/swarm-judge" ] && [ -s "$R/swarm-judge" ] && [ -x "$R/swarm-judge" ]; then
  SWARM_PYTHON="$(command -v python3 || echo none)" exec "$R/swarm-judge" "$@"
fi
exec python3 -I -S "$R/judge.py" "$@"
