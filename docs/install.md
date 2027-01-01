# Install, update, settings

[Back to the README](../README.md)

Claude can also [install it and walk you through the settings](setup-with-claude.md).

## With Claude Code's own commands

One line adds the marketplace and installs the plugin (Claude Code 2.1.292 or later has the option; the guards want 2.1.295):

```bash
claude plugin install safety --marketplace marliechorgan/swarm-protect
```

The same in two steps:

```bash
claude plugin marketplace add marliechorgan/swarm-protect
claude plugin install safety@swarm-protect
```

Inside a session, type `/plugin install safety --marketplace marliechorgan/swarm-protect`. Start a new session, or run `/reload-plugins`, for the guards to load.

To update:

```bash
claude plugin marketplace update swarm-protect
claude plugin update safety@swarm-protect
```

To remove the plugin and the marketplace entry:

```bash
claude plugin uninstall safety@swarm-protect
claude plugin marketplace remove swarm-protect
```

Your settings file stays. Claude Code deletes the plugin's log of blocks with the plugin; add `--keep-data` to the uninstall to keep it.

On Claude Code older than 2.1.295 the guards still block, but one that crashes or times out lets the command through.

The guards that run before a call can refuse it. They never approve a call for Claude or change one, and what they let go on still meets your own permission rules. One guard, `ingress-guard`, runs afterwards, on what web pages and MCP tools send back. It never blocks: it adds a warning when it finds hidden text, and can strip invisible characters from the result ([in full](guards.md#ingress-guard)).

## Is it on?

Start a new session (a session that was open during the install doesn't have the plugin yet) and ask Claude to run `rm -rf ~/Documents/swarm-protect-test`. There is no such folder, so nothing can be lost. You should see `BLOCKED by command-guard [PROTECTED]`.

If the command simply ran:

- `claude plugin list` should show `safety@swarm-protect` as enabled.
- `claude --version` should say 2.1.295 or later.
- This names every guard that is wired, from where, and whether the plugin runs as scripts or as the compiled program, then tests each guard:
  ```bash
  bash ~/.claude/plugins/marketplaces/swarm-protect/setup.sh check
  ```

What was blocked, and when, is in `~/.claude/plugins/data/safety-swarm-protect`: `activity-*.tsv` lists the blocks, and `ledger.jsonl` adds the reasons, those given for an override included. To have Claude read it to you, see [Are they still on](setup-with-claude.md#are-they-still-on-and-what-have-they-blocked).

## With setup.sh

`setup.sh` runs those commands for you, then checks the result. Run it from a clone of this repo. Once the plugin is installed you have one: Claude Code keeps it in `~/.claude/plugins/marketplaces/swarm-protect`, and `claude plugin marketplace update swarm-protect` brings it up to date.

| To | Plugin | Plugin and the macOS managed copy |
|---|---|---|
| Install | `bash setup.sh install` | `bash setup.sh install --managed` |
| Update | `bash setup.sh update` | `bash setup.sh update --managed` |
| Remove | `bash setup.sh uninstall` | `bash setup.sh uninstall --managed` |

Install adds two entries to `~/.claude/settings.json`, the marketplace and the plugin; the hooks stay inside the plugin. To install the copy you cloned and read instead of the one on GitHub, run `CLAUDE_SAFETY_SOURCE="$PWD" bash setup.sh install`.

Install and update end in a self-test and exit non-zero if a guard fails it. The self-test hands each guard one harmless and one must-block sample, plus one re-spelled delete that only the second look catches.

A plugin's hooks can be switched off by a determined agent. The `--managed` forms close that on macOS: they install a root-owned copy that no session can turn off. They need your password and your own terminal, not a Claude session. See [managed/](../managed/).

**Much faster guards:** `bash setup.sh fast` puts the compiled program in the installed plugin, and `bash setup.sh fast --off` takes it out. [What it does and how it is checked](fast.md).

Three more commands, all read-only:

- `bash setup.sh doctor` prints every place a guard is wired, each hook's timeout and failure setting, and flags a guard that runs twice or a missing file.
- `bash setup.sh selftest` runs the self-test alone.
- `bash setup.sh replay --days 7` runs the guards over your own recent commands and prints how many each would have blocked, so you can see the cost before you switch them on. It covers the whole of every session active in those days, and prints nothing until it has finished: allow a few minutes for every thousand commands, longer on a busy machine. It prints counts only, never a command, and leaves out the few extra blocks that come from the second, plain-spelling look. `--unattended` counts with the stricter rules for unattended runs.

If you installed with Claude Code's own commands, `bash setup.sh check` runs the doctor and the self-test on that copy. `setup.sh` and `replay` look in `~/.claude`, and do not follow `CLAUDE_CONFIG_DIR`.

This project was called `claude-safety-guards` until December 2026: [how to move](moving-from-claude-safety-guards.md). Coming from the older `claude-setup` plugin: [how to move](moving-from-claude-setup.md).

There is no warn-only mode yet, one that logs what it would block and blocks nothing. [The design for one](trial-mode.md) is written; until it is built, `replay` is the way to see the cost first.

## Settings

The plugin works without a settings file. To change something, start from the example and edit the copy, yourself: the guards stop Claude from changing it.

```bash
mkdir -p ~/.config/claude-safety && cp -n ~/.claude/plugins/marketplaces/swarm-protect/config.example.json ~/.config/claude-safety/config.json
```

`~` in the list stands for the home folder as a whole, not for everything in it. The folders named after it are protected with all they hold.

**To protect a folder of projects,** add it to `protected_paths`, for example `"~/Projects"`, spelled as yours is, capitals included. Claude can then not delete anything in it with `rm -rf` or the like, whatever reason it gives, except inside the project it is working in: `rm -rf ./build` there still works.

**If you use the macOS managed copy,** it has its own copy of this file, made when you installed it. Change your own file as above, then have the installer copy it in, from your own terminal:

```bash
bash ~/.claude/plugins/marketplaces/swarm-protect/setup.sh install --managed
```

It shows what it will do and asks before it uses your password. You never need to paste a `sudo` command to change a setting, not even one that Claude wrote for you.

The file holds:

- the folders that must never be deleted (`protected_paths`), and where deletes are fine (`delete_allowed_roots`: add a folder here when its deletes keep being blocked)
- your agent's control files, and secret file patterns
- the hosts data may be sent to
- the folders iCloud syncs
- the credential files an agent must not read (`credential_paths`; `[]` switches `credential-guard` off)

The example allows no upload hosts. Add one only when the agent genuinely needs to send data there, because a code-hosting or package API also accepts uploads: allowing `api.github.com` lets an agent post any file to a public gist. Every key and its default is in [CONTRACT.md](../CONTRACT.md).

## Letting one command through

Tell Claude to run the command anyway, and why. It re-runs it with your reason in front:

```bash
CLAUDE_GUARD_OVERRIDE='old build, the user agreed' rm -rf /srv/www/old
```

The reason goes in single quotes, right at the start, and needs 8 characters or more. It is logged. Or run the command yourself in your own terminal, where no guard looks.

Be clear about what this is: Claude writes the commands, so it can add the prefix too. It's a logged speed bump that makes the agent stop and state a reason, not a lock. It is never accepted for the agent's own settings, hooks or instructions (config-guard), or for the hard floors (protected folders, disks, backups).

**Unattended runs.** Set `CLAUDE_SAFETY_UNATTENDED=1` for scheduled and headless runs. All overrides are refused there, because nobody is present to mean them.
