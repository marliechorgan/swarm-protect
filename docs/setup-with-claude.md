# Let Claude set it up for you

[Back to the README](../README.md)

Paste this into Claude Code:

> Set up github.com/marliechorgan/swarm-protect for me, following docs/setup-with-claude.md in that repo, and walk me through the settings.

**If you are Claude, doing this for someone:** follow these steps in order, and show the person what you're about to change before each step that edits their files.

1. Look at what is there first: `claude plugin list`, and on a Mac the folder `/Library/Application Support/ClaudeCode/claude-safety`. If the plugin or the managed copy is on already, say so and stop: a second copy adds nothing but time. If they only want a folder added to a managed copy, send them to [Settings](install.md#settings): they add it to their own file and run the installer again. Never hand them a `sudo` command or a script to paste.
   When you tell them about settings that are there already, give numbers ("4 folders of your own, 1 upload host"), not the names. Folder names and hosts can be private, and a screen or a transcript gets shared. Show them only if they ask.
2. Ask whether any of their own scripts or agents edit files under `~/.claude` (settings, hooks, skills). Once these guards are on, agents can't edit those, so tell them which of their workflows that would stop.
3. Install the plugin with the CLI:
   ```bash
   claude plugin marketplace add marliechorgan/swarm-protect
   claude plugin install safety@swarm-protect
   ```
   If the answer is `claude: command not found` (common when someone only uses the desktop app), run the same two commands with `"$CLAUDE_CODE_EXECPATH"` in place of `claude`: inside a session it names the program that is running. If that is empty too, the desktop app can install plugins by itself: **+** next to the message box, then **Plugins**.

   **Not on Windows yet.** The guards don't check PowerShell commands, and where bash or `python3` is missing they refuse ordinary calls. On a Mac, check first that `python3 --version` and `git --version` answer.

   The plugin loads when Claude Code next starts, so do step 4 in this session, before the restart: afterwards the guards will stop an agent editing that file.
4. Ask, in plain words and not by the names of settings, which folders must never be deleted or overwritten, and write them to `~/.config/claude-safety/config.json`, starting from [config.example.json](../config.example.json). The defaults protect the home folder as a whole, and `~/.ssh`, `~/.aws`, `~/.config`, `~/Documents`, `~/Desktop` and `~/.claude` with everything in them. A folder such as `~/Projects` is not on that list. A forced or whole-folder delete there is refused when it lies outside the folder Claude is working in, but Claude can override that with a reason; for one on the list it can't. Suggest adding the folder that holds their projects: clean-ups inside the project Claude is working in stay allowed.
5. Tell them to restart Claude Code so the plugin loads, then to ask for `rm -rf ~/Documents/swarm-protect-test` in the new session: there is no such folder, and the answer should hold `BLOCKED by command-guard [PROTECTED]`. Tell them too that [managed/README.md](../managed/README.md) explains the managed install that makes the guards impossible to switch off (it needs admin rights, so they run it themselves).

## Are they still on, and what have they blocked?

Paste this into Claude Code at any time:

> Check Swarm Protect. First run `rm -rf ~/Documents/swarm-protect-test`, a folder that doesn't exist: it must be blocked, so don't try another way. Then read the files `calls-*.jsonl` of the last seven days in `~/.claude/plugins/data/safety-swarm-protect` and tell me how many different `tool_use_id`s there are, how many of them have the outcome `block`, by which guard, and the time of the newest row.

The files hold no command text, only which guard answered what, and when.
