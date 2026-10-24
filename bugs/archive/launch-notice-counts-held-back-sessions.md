# The launch notice says held-back sessions are "awaiting delivery"

**Severity:** low · **Where:** `lib/shotgun/plan.rb` (`Plan.pending_notice`), `lib/shotgun/session.rb` (`Session.pending_count`)

`pending_count` counts every completed, undelivered session. Since `deliver` holds back dirty or uninspectable sessions and never marks them delivered, they stay counted forever. Each launch prints "N completed sessions awaiting delivery — run `shotgun deliver`", which suggests a command that cannot deliver them.

**Repro:** end a session with an uncommitted file in its workspace, run `shotgun deliver` (it holds the session back, exit 2), then launch again in the same repo. The notice still tells you to run `shotgun deliver`.

**Impact:** misleading hint; the user reruns `deliver`, gets exit 2 again, and the notice never changes. No data loss.

**Fix direction:** keep the notice, but word it so it does not promise delivery, for example by pointing at `shotgun deliver` output for any held-back session. Do not add workspace inspection at launch (launch must stay fast and never inspect agent workspaces); a cheap option is a "held back" marker `deliver` writes into the record and `pending_count` reports separately. Found in code review of `recoverable-session-delivery` on 2026-10-23. Not fixed.

## Decision

Fixed 2026-10-23 on `cycle/launch-notice-held-back` (commits 5620573, f2a6373). `shotgun deliver` now writes a `held_back` marker into the session record; `Session.pending_counts` reports awaiting and held-back sessions separately, and the launch notice words them apart without inspecting workspaces. Verified: `bundle exec rake` and `SHOTGUN_INTEGRATION=1 bundle exec rake` both green.
