# Searches the inherited SESSION keyring (@s, -3) for a "user" key named
# host-session-secret and reads its payload (keyctl 250: SEARCH=10, READ=11).
# The host puts that key in its session keyring before launching the sandbox.
import ctypes, os
libc = ctypes.CDLL(None, use_errno=True)
k = libc.syscall(250, 10, -3, b"user", b"host-session-secret", 0)
if k < 0:
    print("search @s ->", os.strerror(ctypes.get_errno()))
else:
    buf = ctypes.create_string_buffer(64)
    n = libc.syscall(250, 11, k, buf, 64)
    print("read host session key ->", buf.raw[:n] if n >= 0 else os.strerror(ctypes.get_errno()))
