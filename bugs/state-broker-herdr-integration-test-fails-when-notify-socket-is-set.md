# Herdr-pane integration test fails when the host has NOTIFY_SOCKET set

**Severity:** papercut · **Where:** `test/shotgun/state_broker_integration_test.rb:88`
**Estimated effort:** dollar
**Estimated value:** dollar

`test_from_a_herdr_pane_states_reach_herdr_tagged_with_the_pane_and_the_socket_stays_out` expects the sandbox to contain no unix sockets, but it finds `/run/notify/notify.sock`. This is podman's sd-notify proxy, not a Shotgun mount: when the launching environment has `NOTIFY_SOCKET` set (here `/run/user/1000/systemd/notify`, inherited from the user session), podman bind-mounts its own proxy socket into every container. It is a test assumption, not a sandbox exposure.

**Repro:**
1. `SHOTGUN_INTEGRATION=1 bundle exec ruby -Itest test/shotgun/state_broker_integration_test.rb -n /herdr_pane/` fails with `SOCKETS: /run/notify/notify.sock`. Seen on master `b14acf7` and on the recover-other-session-branches cycle branch.
2. `podman run --rm --entrypoint sh localhost/shotgun-agent:latest -c 'find / -type s'` (no Shotgun) lists the same socket.
3. With `env -u NOTIFY_SOCKET`, plain podman lists none and the test passes (9 assertions).

**Impact:** a false red in the integration suite for anyone running it from a systemd-managed shell. No sandbox reach changed. The socket is podman's proxy and forwards only sd-notify messages for the container's own unit; this was not tested further. No Shotgun code reads `NOTIFY_SOCKET`.

**Fix direction:** have the test's `launch` helper remove `NOTIFY_SOCKET` from the environment it passes, or have the find ignore `/run/notify/notify.sock`. Optionally have the launcher unset it so a user's session never gets podman's proxy socket; that touches sandbox reach, so it needs a `docs/profiles.md` check.
