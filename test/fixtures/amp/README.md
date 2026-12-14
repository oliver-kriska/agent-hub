# Amp stream fixture

`done.jsonl` is one resumed Amp thread turn ending in `result/success`, in the shape and the
event order Amp CLI `0.0.1793995239-gedfe82` prints: `system/init`, `user`, `assistant`
(text in `message.content[]`) and `result/success`. Its folder, prompt, MCP server names and
thread ID are made up; it holds no credentials.

`test/support/fake_amp.sh` prints it for `threads continue SID --execute --stream-json`
(the command `Hub.Adapter.AmpThread` runs), with every `session_id` set to SID, and exits 2
for anything else. It is the test config's `amp_bin`; tests that need other Amp behaviour
write their own fake (test/hub/hub_test.exs, "Amp thread endpoints").
