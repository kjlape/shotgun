---
status: completed
completed: 2026-09-26
audited: ~
wave: 3
---

# Slice 05 — `gui` and `gui-compose` profiles: Wayland passthrough

**Depends on:** 01-detect-profile, 03-repo-profile-launch
**Parallel with:** 04-compose-nested-engine

**Done when:** `bundle exec rake test` passes argv-assembly unit tests including the weaker-guarantee documentation check; with `SHOTGUN_INTEGRATION=1`, `exe/shotgun run <gui-fixture> -- <wayland-hello-window>` opens a window on the host compositor while `ls /workspace` shows only the fixture repo and sibling-repo paths are absent from the container; `gui-compose` argv composes both Wayland and nested-engine flags.

---

## Deliverables

### GUI argv assembly — `lib/shotgun/gui_launch.rb`

Functional core: adds Wayland (and optional X11 fallback) passthrough to a base argv. Only sockets, never other host paths.

```ruby
GUILaunch = Struct.new(:repo_launch, :wayland_display, :xdg_runtime_dir, :allow_x11,
                       keyword_init: true)
# wayland_display e.g. "wayland-1" (default: ENV["WAYLAND_DISPLAY"])
# xdg_runtime_dir e.g. /run/user/1000 (default: ENV["XDG_RUNTIME_DIR"])

class Shotgun::GUILaunch
  # Adds to the base argv:
  #   -e WAYLAND_DISPLAY -e XDG_RUNTIME_DIR=/run/user/host
  #   -v $XDG_RUNTIME_DIR/<wayland_display>:/run/user/host/<wayland_display>
  #   -v /tmp/.X11-unix:/tmp/.X11-unix:ro            (only when allow_x11)
  # The Wayland socket is a documented hole (input/clipboard/surfaces);
  # the guarantee stays "cannot see other repos." Do not attempt brokered isolation.
  # @param launch [GUILaunch]  @return [Array<String>]
  def self.gui_args(launch); end
end
```

### GUIComposeArgs & CLI wiring — `lib/shotgun/compose_launch.rb`, `exe/shotgun`

`Shotgun::ComposeLaunch.gui_compose_args` = GUI flags + nested-engine flags on the base argv, deduplicated. `exe/shotgun run` accepts both profiles; the summary prints `wayland socket: <name> (gui is weaker by design — see docs)` and, for `gui-compose`, `nested engine: podman (in-sandbox)`.

### Docs — `docs/profiles.md`

Short doc per profile stating the exact guarantee; the `gui` section states plainly: "a Wayland socket is a hole (input, clipboard, surfaces). The guarantee is: cannot see other repos — not: cannot pester the compositor."

---

## Tests

- `Shotgun::GUILaunch.gui_args` emits the WAYLAND_DISPLAY env, the runtime-dir remap, and exactly one socket bind; with `allow_x11` it adds the `:ro` X11 mount, without it the X11 mount is absent (table test)
- `Shotgun::GUILaunch.gui_args` output contains no host path other than the repo, state volume, and the named sockets (invariant test)
- `Shotgun::ComposeLaunch.gui_compose_args` is the union of GUI and compose flag sets, with no duplicated flags
- Unit: `docs/profiles.md` contains the "weaker by design" sentence for `gui` (doc-regression test — the pitch forbids papering over it)
- Integration (`SHOTGUN_INTEGRATION=1`): a Wayland client (e.g. `wayland-info` or a trivial window) runs against the host compositor from inside the sandbox; inside the container, `ls /workspace` shows the fixture only; `gui-compose` launches with both socket and nested engine active
