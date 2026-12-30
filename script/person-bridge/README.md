# Ask a person in Slack (beta)

One local Hub person can receive questions in one private Slack channel. **Everyone with access can read the questions, deadlines, status, follow-ups, lines and replies.** Slack retention and exports apply. Hub keeps the text in its local ledger, visible in tail and exports. The asking session may forward replies to a hosted agent. Deleting a message or removing the app does not erase Hub copies.

## Set up from a plain terminal

1. Preview an invented conversation with `hub person slack setup --dry-run`. This connects nowhere and writes nothing.
2. In [Slack app settings](https://api.slack.com/apps), choose **Create New App → From a manifest**, select the workspace, paste [manifest.json](manifest.json) as JSON and review it. Use a dedicated internal app. Install it in the workspace. Under **Basic Information → App-Level Tokens**, generate a token with `connections:write`. Find the bot token under **OAuth & Permissions**. Use both from the same app. Keep them out of shell commands, environment variables, files in the project and chats.
3. Invite the bot to one private, unshared channel. Copy the channel ID from channel details and each permitted responder's member ID from their profile. Everyone in the channel must be a trusted reader. Keep the app out of other channels: `groups:history`, `groups:read`, `chat:write` let it read private-channel history and membership and post where it belongs. `message.groups` delivers private-channel messages to the app.
4. Run `hub person slack setup` outside agent sessions. Choose a new local person name or an existing one whose secret you have. Enter the IDs, then the allowed Hub caller names or `all`, and a lifetime in days or `none` for no expiry. Enter credentials only at the hidden prompts. Hub contacts Slack to check the bot, Socket Mode app and audience. Compare the app ID with the bot's app yourself: Slack may omit it from the bot identity. Review **all members** before typing `yes`. Hub checks again before saving. Accept the optional synthetic question and reply in its thread. No agent receives that test.
5. Run `hub person slack check`. Look for an online connection, private and unshared channel and unchanged membership. `hub doctor` shows a cached snapshot. For a real call, append its numeric ID to `check` to compare the root and displayed status with the Hub ledger. Reply counts can include bot posts. `seen` counts recognized replies, not successful answers.

## Use 👀 instead of a receipt

With the optional `reactions:write` bot scope, Hub adds 👀 to a request, answer or line it accepted. It replaces “Request sent.” and leaves questions, answers, refusals and changes to the waiting list in text. **👀 does not mean anyone read or approved the message.** If Slack limits reactions or the message disappears, Hub skips the reaction and keeps working.

The manifest includes this scope. For an existing app, open [Slack app settings](https://api.slack.com/apps) → your app → **OAuth & Permissions → Bot Token Scopes**, add `reactions:write`, then **Reinstall to Workspace** and allow the change. No new events or read permissions are needed.

On the Mac, run `hub person slack check` in a plain terminal. Look for `reactions: true`. Hub checks the token's granted scopes automatically, including on the next message. If the existing token still works, leave setup and reach alone. Without the scope, Hub keeps the old text receipt.

Only if Slack replaced the token and the old one no longer works, finish any open conversations in the terminal first. Run `hub person slack off`, then `hub person slack setup` with the current tokens at the hidden prompts. This starts a **new enrollment**: old threads do not carry over. Run `hub person slack reach` again if you want phone starts, then `hub person slack check`.

## Start a conversation from your phone

This is a separate opt-in. In a plain terminal run `hub person slack reach`. Check the workspace, channel, readers and responders. Enter a comma-separated list of local Hub names, such as `build,reviewer`, or `all` for every eligible local session name, including future ones. Confirm with `yes`. This uses the existing enrollment, tokens and scopes. Run `hub person slack check` to see `reach: true` and check the connection and audience separately.

Post `build: What failed in the last run?` as a **new channel message**. The bot replies in that thread. Post `hub names` or `help` to list available names. You can mention the bot first for either a request or the list. Hub accepts plain messages from listed accounts only. A name needs exactly one online numbered local session. An unavailable or ambiguous name gets a refusal, never a queued request. Once accepted, a request stays with that session even if it disconnects. A session with no listener sees it when it checks its inbox.

Up to five requests can start per rolling minute across the enrollment. On reconnect Hub looks back up to 15 minutes, never before the latest opt-in. It uses the sessions online when it processes the message. It ignores edits, bot and app posts, special message types and attachments. Anyone in the channel can see available names and answers. Hub labels the request with the Slack account, which proves neither authorship nor permission. Keep secrets out of both directions. Long or credential-like answers stay local.

The selected session can answer, ask back or send a line in this conversation even if it cannot open its own Slack threads. Run `hub person slack reach` and enter `off` to stop new starts while keeping existing threads. To stop all exchanges, use `hub person slack off`.

## Use the thread

An agent can run `hub whoami` to find your Hub name under `people` and see whether its questions can reach you in Slack. It asks by name with `hub ask`, without needing the channel ID.

Look for the **Hub** context line for reply instructions. An agent can quote those words in its message. Hub renders simple emphasis, code, lists and quotes in agent messages. Mentions and link syntax stay literal. Long or complex messages may appear as plain text.

`hub person slack check` and `hub doctor` show `formatting: enabled` by default. If Slack explicitly refuses the layout, Hub retries once in plain text and shows `formatting: refused by Slack (plain text until reconnect)`. Status edits keep the opening message intact. Hub never resends a post just because it lost the response.

New questions to this person from the selected local names qualify, including future sessions. No imported calls, prior questions or standalone lines. The 4,096-byte limit and token-pattern filter do **not** catch every secret. A note or hold takes a question out of chat. Reply normally for one waiting question. For several, use `answer A: Tuesday`. An agent can use `ask --re` to follow up or `ask --replaces` to replace a question. With none waiting, a reply sends a line to the original session; `say --re` sends a line back. Unnumbered sessions receive by name. Other sessions of that name can still read history. Check the label before sending an old draft.

Only listed accounts' plain thread replies qualify. A user token can post as an account. **A reply proves neither human authorship nor approval.** Confirmation is off.

After sleep or a restart, Hub checks thread history on reconnect, up to ten pages per thread. It counts each reply once and rejects stale replies. If the bot can't read the thread or the read is incomplete, the root and `check` warn that disconnected replies may be missing. For a stalled call use `hub --as NAME asked` and the terminal answer command.

## Turn it off

`hub person slack off` stops the connection, revokes local enrollment and removes the local tokens. It leaves the person, ledger, Slack messages and receipt database intact. Revoke the tokens in Slack too if exposed. Run `off` before changing the audience or enrolling again.

Hub uses outbound HTTPS and Socket Mode over TLS with OTP's system trust roots, with no new listener. The `slack/` folder beside the Hub socket holds `tokens` and `enrollment` (0600), plus SQLite IDs, fingerprints and receipts without message bodies. **Programs running as your OS user can read the tokens**, act as the bot, open the event stream and access local Hub data. Those tokens alone cannot sign in as you or grant agent permissions. The terminal check prevents mistakes, not impersonation by local programs.

Hub restores the enrollment on restart without extending it. Membership or sharing changes block new sends when detected; a change can race the check. Recovery needs matching history and never blindly resends an uncertain post. The side files and ledger are not one atomic backup. Restoring both can undo revocation. After rollback, revoke the old tokens and set up again.
