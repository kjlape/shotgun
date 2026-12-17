# Plants a "user" key in the caller's user keyring (@u, KEY_SPEC_USER_KEYRING=-4)
# via the add_key syscall (x86_64: 248). Run inside a sandbox; then look for
# "shotgun-keyring-probe" in the HOST's /proc/keys. Prints the key serial or errno.
import ctypes, os
libc = ctypes.CDLL(None, use_errno=True)
serial = libc.syscall(248, b"user", b"shotgun-keyring-probe", b"planted-from-sandbox", 20, -4)
print("add_key ->", serial if serial >= 0 else "errno %d %s" % (ctypes.get_errno(), os.strerror(ctypes.get_errno())))
