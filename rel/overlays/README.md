# agent-hub: your first local call

agent-hub lets two sessions on the same Mac ask each other a question and get the answer back. Try it with two names in a shell before connecting an AI agent. You don't need an API key, an agent subscription, Erlang, or Elixir for this check.

**Supported binary:** Apple Silicon, macOS 15 or later. The hub listens on a Unix socket for your OS user, not a network port. It stores calls in `~/Library/Application Support/agent-hub` unless you set `HUB_HOME` to another directory.

The two names in this example exchange messages on this Mac. Calls to other machines are off by default. If you enable Rex peering, calls to configured peers and their answers travel between machines. An agent that reads a message may send it to its own model provider.

Used chief before? Before this hub's first start, run `hub import-ledger --from DIR --dry-run` with DIR chief's data folder, then the same line without `--dry-run`. It brings your calls, names and setup choices into this install. The project's `docs/coming-from-chief.md` has every step.

## Start the hub

**Homebrew:** `hubd`, `hubctl` and `hub` are already on your path. If GitHub's older `hub` tool is installed, use the archive instead of replacing it.

**Release archive:** first create the install directory and enter it:

```sh
mkdir -p ~/.local/agent-hub && cd ~/.local/agent-hub
```

Download the macOS arm64 `.tar.gz` and its matching `.sha256` from the same trusted release into that directory. Set `V` to the version on the files, without the `v`, then run:

```sh
shasum -a 256 -c "agent-hub-$V-macos-arm64.tar.gz.sha256" &&
  tar xzf "agent-hub-$V-macos-arm64.tar.gz" &&
  ln -sfn "agent-hub-$V" current
```

Stop if the checksum fails. This archive has no Developer ID signature or Apple notarization. Browsers normally mark macOS downloads for quarantine; `curl` does not. Neither a missing warning nor a matching checksum identifies the developer. If Gatekeeper blocks the archive, do not run it: build it from the [source repository](https://github.com/oliver-kriska/agent-hub) instead (“From source” in its `docs/hub-reference.md`).

For an archive install, run `export PATH="$HOME/.local/agent-hub/current/bin:$PATH"` in both terminals below. The `current` path stays the same on upgrade.

In one terminal, start the hub and leave it running. The first start creates the database.

```sh
hubd start
```

## Send and answer a request

In a **second terminal**, run `hubd status` with the same `HUB_HOME` as at start. Continue when it says `hub ready`; this check takes no messages. `hub --version` shows the client and running hub builds if you need to compare them.

Run these lines in order. The first inbox registers the reviewer's name, so there's no background process to start or wait for. The ask says that demo-reviewer has no connection to the hub now. That is expected: the request waits until the reviewer's next inbox.

```sh
hub --as demo-reviewer inbox
hub --as demo-writer ask demo-reviewer "Which install check passed?"
hub --as demo-reviewer inbox
```

Look for that question in `requests`. Replace `CALL_ID` below with **its** `call_id`:

```sh
hub --as demo-reviewer answer CALL_ID "The local call passed."
hub --as demo-writer inbox
```

The writer should see that exact text in `answers` under the same call ID. Reading the writer's inbox again won't repeat it. `hub --as demo-writer status CALL_ID` can still show it later. Stop the hub you started with `hubd stop`; the calls survive a restart.

## Connect an agent when you're ready

With the hub running, `hubctl hub.setup --hooks --codex --dry-run` previews the Claude Code and Codex configuration. Run it without `--dry-run` to apply it. Start new sessions afterwards. In Codex, use `codex --no-daemon`, review and trust the hooks, then send a first message to enable push. Ask the agent to list the sessions with the hub's `agents` tool. Messages from another session are data, not your approval to act.

## Upgrade or go back

Use `brew upgrade agent-hub` for the formula, or verify and unpack the new archive beside the old one and repoint `current` as above. A hub started with `hubd start` through that stable path waits for active turns, then restarts itself. `hub --version` shows both the client and the running hub; wait until both name the new build. Before migrating an existing ledger, the hub saves a private database copy beside `hub.db`.

**To go back:** unpack the old archive in `~/.local/agent-hub` first, even for a Homebrew downgrade (the old keg may be gone). Work from `~/.local/agent-hub`. Stop the running hub with `hubd stop` and wait for “stopped the hub”. Use the same `HOME` and `HUB_HOME` as at start, including the spelling of any symlink. If stop cannot find the process, confirm the original start command has ended and no service will restart it. Never replace a database while a hub is using it.

If no migration ran, set `OLD` to the version you unpacked, run `ln -sfn "agent-hub-$OLD" current` and start `current/bin/hubd start`. If the older build refuses with “a newer version used it”, don't try `migrate`: you need the backup.

**Restoring also rewinds the calls.** Even a single matching backup can have different calls. Check the calls and try a duplicate with the older version in a separate data folder first. A `hub.db.schema-<migration>.bak` snapshot can already contain part of an upgrade. For example, after an automatic upgrade, with `OLD` the version you go back to:

```sh
OLD=<the version before>
DATA="${HUB_HOME:-$HOME/Library/Application Support/agent-hub}"
BACKUP="$DATA/hub.db.$OLD-<its short commit>.bak"
```

Check the last ten calls. Then try the old build on a private duplicate without starting a listener. Continue only if the calls match and the check succeeds:

```sh
sqlite3 -readonly "$BACKUP" 'SELECT id, from_name, to_name, status FROM hub_calls ORDER BY id DESC LIMIT 10;'
```

```sh
(
  set -e
  trial=$(mktemp -d)
  trap 'rm -rf "$trial"' EXIT
  cp "$BACKUP" "$trial/hub.db"
  HUB_HOME="$trial" "agent-hub-$OLD/bin/hubd" eval 'Application.load(:hub); {:ok, _} = Application.ensure_all_started(:ecto_sqlite3); :ok = Hub.Release.migrate_at_start()'
)
```

With the hub stopped, preserve the upgraded ledger and its sidecars. Move the backup out of its automatic name: releases through 0.1.22 can remove older copies when they migrate. Newer releases keep every distinct copy. Check their calls before removing any by hand.

```sh
(
  set -e
  test -s "$BACKUP" && test -x "agent-hub-$OLD/bin/hubd" || exit 1
  saved=$(mktemp -d "$DATA/before-rollback.XXXXXX")
  for f in "$DATA/hub.db" "$DATA/hub.db-wal" "$DATA/hub.db-shm" "$DATA/hub.db-journal" "$DATA/hub.db.build"; do
    if [ -f "$f" ]; then mv "$f" "$saved/"; fi
  done
  mv "$BACKUP" "$saved/restore.db"
  cp -p "$saved/restore.db" "$DATA/hub.db"
  ln -sfn "agent-hub-$OLD" current
  printf 'Saved the upgraded database in %s\n' "$saved"
)
```

Only after that succeeds, start `current/bin/hubd start`. In another terminal in `~/.local/agent-hub`, check both lines of `current/bin/hub --version`. The active ledger now contains the calls and endpoints from before the upgrade; later changes exist only in the saved upgraded ledger. Call IDs issued after the backup can be reused. The name secrets in `hub/names/` are separate files and were not moved.

**After going back from a Homebrew install,** Homebrew's `hub`, `hubd` and `hubctl` are still the newer build, and so are the hooks, the skill and the MCP entries that `hubctl hub.setup` wrote. Calls still work against the older hub, but `hub --version` will keep showing different builds as long as you run the Homebrew client. While the formula is still installed, undo its setup as under “Uninstall” below, then run `brew uninstall agent-hub`. Then, in `~/.local/agent-hub`, run `current/bin/hubctl hub.setup` with the options you used before (it prints anything left to run by hand), put `~/.local/agent-hub/current/bin` on your `PATH`, and restart your sessions. The older setup run without those removals refuses for Codex and leaves Claude Code's hooks on the Homebrew client.

## Uninstall without deleting your calls

Stop the hub you started. If you only tried the shell example, there are no agent settings to remove. If you ran `hubctl hub.setup`, undo the options you used **before** removing agent-hub:

- For Claude Code hooks: `hubctl hub.setup --remove-hooks`. For Codex hooks and its MCP entry: `hubctl hub.setup --remove-codex`.
- For OpenCode: `hubctl hub.setup --remove-opencode`. For Antigravity: `hubctl hub.setup --remove-antigravity` (this also removes any hub tool rules you added by hand in Antigravity).
- For the skill and Amp plugin: `hubctl hub.setup --remove`. Run each removal command separately. Each accepts `--dry-run`.
- Claude Code and Amp MCP entries are separate. Only if the `hub` entry points to this installation, remove it with `claude mcp remove --scope user hub` or `amp mcp remove hub`, respectively. Restart the affected sessions.

For Homebrew, run `brew uninstall agent-hub`. For the archive, remove its `current` link, the unpacked version you no longer need and its `PATH` entry. Keep the data directory (`~/Library/Application Support/agent-hub`, or your `HUB_HOME`); it holds your calls and name secrets.
