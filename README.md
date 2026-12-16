# rex-durable

Save and restore [Rex](https://www.superlogical.com/rex) pane screens, tab names, and running commands across restarts and reboots.

![Rex command palette showing rex-durable Save Arrangement and Restore Arrangement actions](assets/command-palette.jpg)

When Rex restarts, it reopens your sessions, tabs, splits, and working directories as blank idle shells. rex-durable saves your running layout in the background and restores it on demand. It replays each pane's recent screen text above a dim divider, restores custom tab and pane names, and types each command back at the prompt without pressing Enter.

```text
Resume with -c (or command below):
agy --conversation=01234567-89ab-4cde-8f01-23456789abcd

my-app | main | v1.0.0 took 1m4s
 *
─── restored from 2026-12-16 03:50 ───
my-app | main | v1.0.0
 * just develop
```

Nothing starts automatically after a reboot. You check each tab and press Enter only in the panes you want to run.

## What gets restored

| Running in the pane | When you restore |
| --- | --- |
| Antigravity CLI (`agy`) chat | Replays screen, then types `agy <flags> --resume <id>` |
| [fx](https://fx.sh) chat | Replays screen, then types `fx <flags> --resume <id>` |
| Claude Code chat | Replays screen, then types `claude <flags> --resume <id>` |
| Codex chat | Replays screen, then types `codex resume <flags> <id>` |
| Devin chat | Replays screen, then types `devin -r <name> <flags>` |
| Droid chat | Replays screen, then types `droid <flags> --resume <id>` |
| Any other program | Replays screen, then types the command without running it |
| Plain shell | Replays screen and restores custom tab and pane names |

Chats started through wrappers such as `/usr/bin/command claude` or `agent-switch` still match. Commands use the bare program name so your shell functions and secret wrappers still run when you press Enter.

## Install

1. Clone the repository and run the installer:

```sh
git clone https://github.com/kumamaki/rex-durable.git
cd rex-durable
./install.sh --add-to-config
```

2. Disable Rex's automatic program resume in `~/.config/rex/init.lua` so rebooted panes stay at idle shells until you restore:

```lua
rex.set("resume.defaults", false)
require("rex_durable")
```

3. Reload your Rex config:

```sh
rex config reload
```

The installer copies `durable.lua` to `~/Library/Application Support/rex-durable/` on macOS (or `~/.local/share/rex-durable/` on Linux), starts the background saver service, and installs `rex_durable.lua` in your Rex config directory. Run `./install.sh` again after editing the repo to update the installed files. Pass `--no-service` to skip the background saver and use manual checkpoints only.

## Command palette

Open the Rex command palette and search for `arrangement` or `durable`.

To recover after a reboot:

1. Run `Restore Arrangement...`.
2. Pick a snapshot or named checkpoint. Each item shows its local timestamp and a summary of sessions, tabs, chats, and programs.
3. Choose how to handle sessions that Rex already reopened. `Fill idle tabs` is the usual choice right after a reboot.

Conflict modes:

- `Fill idle tabs`: replays saved screens into fresh idle panes, restores session/tab/pane names, types saved commands, and opens missing tabs. Busy panes and panes you already used stay untouched.
- `Merge missing tabs`: opens only the tabs missing from the live session.
- `Open alongside`: creates a separate `<name> (restored)` session.
- `Replace`: closes the live session (only if every pane is an idle shell) and recreates it.

Use `Save Arrangement...` to pin all sessions or one session under a custom name before making big changes.

## CLI

Run `durable.lua` directly from a shell or script:

```sh
S="$HOME/Library/Application Support/rex-durable/durable.lua"

rex do "$S" mode=status                                      # show recent saves and checkpoints
rex do "$S" mode=save                                        # save a snapshot now
rex do "$S" mode=checkpoint name=work session=Work           # pin one session
rex do "$S" mode=checkpoints snapshots=true                  # list checkpoints and auto-saves
rex do "$S" mode=restore from=work on_conflict=fill          # restore screens, names, and commands
rex do "$S" mode=reopen dry_run=true                         # preview what reopen would restore
rex do "$S" mode=reopen                                      # restore from the previous server save
```

Optional flags for `save`, `watch`, `restore`, and `reopen`:

- `programs=false`: restore chat resume commands only and skip other programs.
- `scrollback=false`: skip saving and replaying pane screen text.

## How it works and privacy

The background service runs `rex do durable.lua --all mode=watch`. It saves every 5 minutes and 30 seconds after layout, directory, or process-exit events. It never types into panes on its own.

- **Rolling history**: unchanged saves update the current snapshot in place. When you open or close a chat, program, or tab, rex-durable writes a new snapshot and keeps up to 10 distinct saves per server across the last 5 servers. Closing chats cleanly before a reboot leaves the earlier snapshot intact in the picker.
- **Display-only screen replay**: on save, rex-durable captures up to 150 lines (capped at 32 KiB) of styled VT text from each primary-screen pane and strips non-SGR escape sequences. On restore, it writes that text directly to the pane's PTY output device (`/dev/ttys*` on macOS, `/dev/pts/*` on Linux), not to shell stdin, so nothing executes and shell history stays clean.
- **Storage and boundaries**: snapshots, checkpoints, and `scrollback/` live under `~/Library/Application Support/rex-durable/` on macOS or `$XDG_STATE_HOME/rex-durable/` (`~/.local/state/rex-durable/`) on Linux. rex-durable sets `0700` permissions on `scrollback/` and deletes unreferenced files after pruning. It skips full-screen alternate-screen apps (such as `vim` or `htop`) and one-shot agent runs (`-p` / `--print`). Screen text can still hold whatever your terminal printed, so pass `scrollback=false` if you do not want scrollback saved on disk.

See `M.AGENTS` in [durable.lua](durable.lua) for how each coding agent's conversation ID and flags are detected from open files, command lines, and Rex OSC 7577 resume records.

## Uninstall

```sh
./uninstall.sh          # stop the service and remove installed scripts, keeping saves
./uninstall.sh --purge  # delete saved snapshots, checkpoints, and scrollback too
```

Remove `require("rex_durable")` from `~/.config/rex/init.lua` and run `rex config reload`.

## Development

```sh
test/e2e.sh         # unit tests and end-to-end tests on an isolated Rex server
test/e2e.sh --unit  # unit tests only
```

The test suite starts its own Rex server on a temporary socket with fake agent binaries in a temporary `HOME`. It never touches your running Rex server or real chats.

## License and credits

[MIT](LICENSE). Originally created by Pranit in [fazxes/rex-durable](https://github.com/fazxes/rex-durable).
