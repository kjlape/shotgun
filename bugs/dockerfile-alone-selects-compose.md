# Any top-level Dockerfile selects the weaker `compose` profile

**Severity:** medium · **Where:** `lib/shotgun/scan.rb:34`

Any `Dockerfile`/`Containerfile` at the repo root switches detection to `compose`.

**Repro:** run `rails new app` (Rails 7.1+ generates a Dockerfile), then `shotgun detect app`. The profile is `compose`, not `repo`.

**Impact:** the pitch's typical "vanilla Rails → repo" case runs with seccomp=unconfined, `unmask=all`, `/dev/fuse` and `/dev/net/tun` for no reason.

**Fix direction:** require a stronger signal of container use (a compose file, or `.pi-sandbox` opt-in) before choosing `compose`, and treat a lone Dockerfile as a deploy artifact.
