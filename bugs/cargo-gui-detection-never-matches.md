# Cargo GUI detection never matches a real `Cargo.toml`

**Severity:** medium · **Where:** `lib/shotgun/scan.rb:48`

The regex expects quoted dependency names (`"gtk"`), but Cargo keys are bare (`gtk = "0.18"`).

**Repro:** a fixture with `[dependencies]\ngtk = "0.18"` gives `has_gui_markers=false`.

**Impact:** Rust gtk/iced/egui/slint apps are detected as `repo` and get no Wayland socket.

**Fix:** match bare keys (e.g. `^\s*(gtk|iced|egui|eframe|slint|...)\s*=`, plus `[dependencies.gtk]` tables), and add a Cargo test.
