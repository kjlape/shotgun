# Duplicate key in `.pi-sandbox` crashes with a stack trace

**Severity:** medium · **Where:** `lib/shotgun/override.rb:22`

Only `TomlRB::ParseError` is rescued. A duplicate key raises `TomlRB::ValueOverwriteError`, which is a sibling class, not a subclass.

**Repro:** add `profile = "repo"` twice to `.pi-sandbox`, then run `shotgun detect`. You get a raw Ruby backtrace instead of a `shotgun:` usage error with exit code 2.

**Fix:** rescue `TomlRB::Error`.
