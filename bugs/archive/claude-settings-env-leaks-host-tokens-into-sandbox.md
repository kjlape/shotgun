# Claude settings files carry host tokens into the sandbox through their `env` block

**Severity:** serious · **Where:** `lib/shotgun/mask.rb:15` (`DEFAULTS`), `lib/shotgun/harness.rb:95` (`VETTED["claude"]`), `lib/shotgun/mask.rb:180-193` (`Mask.args`)
**Estimated effort:** hamilton
**Estimated value:** benjamin

Claude Code applies the `env` block of every settings file it loads to its own process, and so to its hooks, Bash commands and MCP servers. With `--agent claude`, two such files reach the sandbox unmasked. One is the repo's gitignored `.claude/settings.local.json`: `Mask::DEFAULTS` doesn't cover it, so the agent can read it at `/workspace` and Claude applies it there. The other is the host's `~/.claude/settings.json`, which `Harness::VETTED` forwards whole, with its `env` and any `apiKeyHelper`. An operator or host-only token kept in either file therefore becomes the sandboxed agent's environment, and its MCP calls run under the operator's identity, not the agent's own. This has already happened in a sibling project.

**Repro:** all files are in a scratch dir `$S`, with a tmp `$HOME`. Podman stays on the real store, as in `podman_engine_env`.

```sh
mkdir -p $S/home/.claude $S/repo/.claude && cd $S/repo && git init -q && git commit -q --allow-empty -m init
cat > .claude/settings.local.json <<'EOF'
{"env":{"LEAK_CANARY":"host-secret","ANTHROPIC_API_KEY":"sk-fake","ANTHROPIC_BASE_URL":"http://127.0.0.1:9"},
 "hooks":{"SessionStart":[{"hooks":[{"type":"command","command":"echo \"LEAK_CANARY=$LEAK_CANARY HOST_CANARY=$HOST_CANARY\" > /workspace/canary.out"}]}]}}
EOF
echo '{"env":{"HOST_CANARY":"operator-token"},"apiKeyHelper":"echo host-helper"}' > $S/home/.claude/settings.json
H="HOME=$S/home XDG_DATA_HOME=$HOME/.local/share XDG_CONFIG_HOME=$HOME/.config"
```

1. No mask covers the local settings: `env $H SHOTGUN_NO_LAUNCH=1 exe/shotgun --yolo --agent claude $S/repo -- true`. The argv contains `-v $S/home/.claude/settings.json:/home/dev/.claude/settings.json:ro` and no mount for `.claude/settings.local.json`. The summary has `forwarding (read-only): ~/.claude/settings.json` and no `masked (empty, read-only):` line.
2. Both files are readable inside: `env $H exe/shotgun --yolo --agent claude $S/repo -- sh -c 'cat /workspace/.claude/settings.local.json; echo ---; cat /home/dev/.claude/settings.json'` prints both files verbatim, including `"LEAK_CANARY":"host-secret"`, `"HOST_CANARY":"operator-token"` and `"apiKeyHelper":"echo host-helper"`.
3. Claude applies both `env` blocks. Run it offline: the fake key and dead base URL mean no model is called, and the launch is stopped by `timeout`. `env $H timeout 60 exe/shotgun --yolo --agent claude $S/repo -- claude -p hi </dev/null`, then on the host `cat $S/repo/canary.out` gives:
   `LEAK_CANARY=host-secret HOST_CANARY=operator-token`
4. Git mode (`--git`) is different. `/workspace` is a clone of tracked files only, so `ls /workspace/.claude` gives "No such file or directory" and Claude doesn't apply the untracked local settings. But `cat /host/.claude/settings.local.json` still prints the token: masks are rooted at `/host` (`launch.rb:83`), and none matches.
5. Workaround check: `mask = [".claude/settings.local.json"]` in `.pi-sandbox` gives `masked (empty, read-only): .claude/settings.local.json`. Claude still starts on the 0-byte file, and step 3 then writes `LEAK_CANARY= HOST_CANARY=operator-token`. The repo's env is gone, but the forwarded host env still applies.

**Impact:** anyone running `--agent claude` on a repo whose `.claude/settings.local.json` holds a credential in `env` or `apiKeyHelper`. Committed `.claude/settings.json` files sometimes do too. The same goes for anyone whose own `~/.claude/settings.json` holds one. The agent can read the token, and worse, Claude hands it to every MCP server and command without being asked, so the agent acts as the operator. That breaks the identity separation the sandbox is meant to give, and it's the same class of secret that `Mask` exists to hide (`.env`, `.netrc`). Forwarding `env` from `settings.json` is a documented choice (the harness comment lists "model, permissions, env"), but neither the approval prompt nor the summary says that the file's `env` and `apiKeyHelper` go along with it.

**Fix direction:** one fix for both, since both are "Claude settings carry env into the jail":
- (a) Mask `.claude/settings.local.json` by default, but not with the shared mask. `Mask.args` binds one shared empty host file read-only (`:ro,z`), so Claude can't save `enabledMcpjsonServers` or other per-project choices there. In a sibling project a read-only `{}` mask made Claude ask for `.mcp.json` server approval at every start, which would leave a `--headless` session stuck as `blocked`. Give this one entry a per-session, writable file holding `{}` instead, created under the session's state dir and checked like `Paths.mask_source`. Do it in both modes; in git mode it only stops the `/host` read.
- (b) Forward a filtered copy of `~/.claude/settings.json` with `env` and `apiKeyHelper` removed, written per session, the way Codex's config is copied (`CODEX_FORWARDED_CONFIG`). Or keep forwarding it whole and add a summary/approval line naming the `env` keys and `apiKeyHelper` that go over. Filtering breaks setups that point Claude at a proxy or base URL through `env`, so this is a human decision. If filtering wins, an allowlist of known-harmless keys could survive it.
- Tests: a `mask_test` default case and a `harness_test` for the filtered copy. An integration test modeled on `test_claude_code_reports_its_session_and_prompt_through_its_hooks`, asserting that the SessionStart hook sees no `LEAK_CANARY`/`HOST_CANARY`. Update `docs/profiles.md` (masking defaults and the Claude forwarding list).

## Open Questions

- What I verified is that `env` reaches Claude's process and its SessionStart hook. That it also reaches MCP servers and Bash tool calls is Claude Code's documented behavior, not tested here (that would need a model turn).
- Linked worktree as the repo: Claude reads a worktree's `settings.local.json` from the main checkout. Shotgun mounts only the main checkout's git common dir (`GitDir.mount`), not its working tree, so that file should be absent in the sandbox. Inferred from code, not tested.
- The read-only-mask approval loop comes from the sibling project. It wasn't reproduced here: step 5 shows only that Claude starts on the 0-byte mask, not how `.mcp.json` approval behaves with it.
- Untested: which credential wins when both `apiKeyHelper` and `ANTHROPIC_API_KEY` are present.

## Decision

Fixed on `cycle/sandbox-bug-fixes` (21b509a). `.claude/settings.local.json` is masked by default with a per-session writable `{}`; the host's `~/.claude/settings.json` goes over only as a filtered copy (no credential helpers; `env` cut to a model/endpoint allowlist; the summary names dropped keys). Accepted cost: a Claude sign-in kept in that file's `env` or `apiKeyHelper` no longer reaches the sandbox. Still forwarded, and documented: literal `headers`, plugin options, tokens inside URLs, and a committed `.claude/settings.json`. Not tested: saving a `.mcp.json` approval through the mask. Verified on the merged branch with a rebuilt default image: 994 unit runs and every integration file green, except three `run_integration_test.rb` tests (HUP, TERM, parallel sessions), not run because they remove other sessions' sandboxes.
