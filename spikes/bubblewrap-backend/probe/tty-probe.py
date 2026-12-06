# Q3.4: drives bwrap-argv.sh repo under a real pty, like a terminal would:
# resize the window (TIOCSWINSZ on the master → kernel SIGWINCH to the tty's
# foreground process group), then type Ctrl-C, then (second run) send EOF.
#   python3 tty-probe.py [extra bwrap-argv.sh options…]
import os, pty, sys, time, fcntl, termios, struct, select
here = os.path.dirname(os.path.abspath(__file__))
inner = 'trap "echo got-WINCH size=\\$(stty size)" WINCH; trap "echo got-INT; exit 130" INT; echo ready size=$(stty size); while :; do sleep 0.1; done'
def drive(extra, action):
    pid, fd = pty.fork()
    if pid == 0:
        os.execv(os.path.join(here, "bwrap-argv.sh"), ["bwrap-argv.sh", "repo", *extra, "--", "bash", "-c", inner if action != "eof" else "cat; echo cat-saw-EOF"])
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 24, 80, 0, 0))
    out = b""; t0 = time.time(); stage = 0
    while time.time() - t0 < 8:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try: out += os.read(fd, 4096)
            except OSError: break
        if action == "int":
            if stage == 0 and b"ready" in out:
                fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", 50, 132, 0, 0)); stage = 1; ts = time.time()
            elif stage == 1 and time.time() - ts > 1:
                os.write(fd, b"\x03"); stage = 2
        elif action == "eof" and stage == 0 and time.time() - t0 > 1.5:
            os.write(fd, b"hello\n\x04"); stage = 1
    try: _, st = os.waitpid(pid, os.WNOHANG)
    except ChildProcessError: st = None
    lines = [l for l in out.decode(errors="replace").splitlines() if not l.startswith("argv:")]
    print(f"[{' '.join(extra) or 'default (--new-session)'}] {action}: " + " | ".join(l.strip() for l in lines if l.strip()) + f"  (wait status {st})")
for extra in ([], ["--no-new-session"]):
    drive(extra, "int"); drive(extra, "eof")
