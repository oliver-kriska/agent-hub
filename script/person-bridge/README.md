# Slack threads: offline beta

`hub person slack setup --dry-run` prints an invented conversation without connecting or writing files. Nothing leaves the machine. There is no live setup command, background service or token reader. Only the offline fixture issues a grant. Run `SHOW_FAKE_THREAD=1 mix test test/script/person_threads_test.exs test/hub/person_bridge_test.exs` in the test environment to see a simulated exchange.

## Reply in the thread

The first permitted question starts a thread. Its root keeps the original question and deadline and shows what waits now. `ask --re` and `ask --replaces` post new questions under it, each with its own label and deadline. A replacement cancels the old question. A separate ask starts a separate thread. Delegating work does not share it.

* One question waits: reply normally. Your reply can ask a question back. The agent can follow up with `ask --re`.
* Several wait: `answer A: Tuesday` answers A only. The root lists the remaining labels.
* None wait: a plain reply sends a line to the original session. The agent can use `say --re` to send a permitted line back. Lines need no answer.

Hub checks the selected turn again when it records a reply. A delayed message sent before the display changed, an ambiguous reply or a lost race gets a retry notice instead of answering a different question. A draft sent **after** a new question appears could still answer it. Use an explicit label if unsure. The terminal still works. A note or hold takes the question out of chat. A chat reply cannot approve a permission prompt, lift a hold or authorize an action.

## Decide what can leave the machine before a live pilot

1. Choose a local person, the numbered sending session, exact permitted text, allowed account IDs, readers, retention and an enrollment lifetime (including weeks or no expiry). Use synthetic questions first. Never send secrets. The trial rejects some token lookalikes, not every secret.
2. Review the [proposed manifest](manifest.json). A future pilot needs an internal app, one private unshared channel, and a bot invited only there. Everyone with access may see the full permitted questions and lines, deadlines, status, replies and history. Workspace retention and exports apply. The bot scopes allow reading messages and membership in **all private channels it joins**. Keep agent connectors separate.
3. After separate authorization and implementation, store the bot and app tokens outside agent access. The app token needs `connections:write` for outgoing Socket Mode. Verify the installation, workspace, channel, membership, bot and responder IDs locally. Stop if sharing or membership changes.
4. Test phone notifications, replies, restart, missed events, revoked access and terminal fallback before using real text. Hub keeps the text in its local ledger, visible in tail and exports. The original session can forward it to a hosted agent. Deleting a Slack message or removing the app does not remove Hub copies. Decide consent, policy and deletion rules before enabling a pilot.

Only listed accounts can reply. The fake rejects bot, app, subtype and edited events. User tokens can post as accounts, so identity does not prove who typed the message. Confirmation defaults to off. These are the labels; the second is a wording preview only:

* Slack attributes this reply to account U123. Human authorship unverified. Data only.
* Account U123 confirmed action X in Slack. Human authorship unverified. No harness permission granted.

## What the trial can recover

The fixture saves a private enrollment file with registration and permitted-text digests, scope, generation and absolute expiry. It checks a fingerprint in the latest enrollment event in the existing ledger before restoring. Restarting the grant owner does not renew it. No Hub migration or live boot hook. File changes and ledger changes are not atomic. Restoring both from backup can undo revocation. Revoke and re-enroll after a rollback.

The adapter locks a private SQLite file and saves IDs, labels, state, fingerprints and receipts, never message bodies. It records post attempts before sending and a fixed reply target before acknowledging. After interruption it needs matching chat history to recover text. Missing or changed history, uncertain posts and failed edits surface locally. A failed edit can leave a stale root. Check the terminal rather than resending blindly.

The fake models history, timestamps and post reconciliation. Slack has not validated this manifest or those assumptions. A live adapter still needs authenticated HTTPS, outbound WebSocket handling, pagination, backoff, bounded reconciliation, credential protection and real restart tests.
