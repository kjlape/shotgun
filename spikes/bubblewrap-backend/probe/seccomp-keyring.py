# Writes a seccomp BPF program (for bwrap --seccomp FD) that makes the kernel
# keyring syscalls fail with ENOSYS, as podman's default profile does
# (add_key 248, request_key 249, keyctl 250 on x86_64). One-probe answer to the
# keyring finding, not a seccomp design: usage  python3 seccomp-keyring.py OUT.bpf
import ctypes, os, sys
s = ctypes.CDLL("libseccomp.so.2")
s.seccomp_init.restype = ctypes.c_void_p
ALLOW, ERRNO = 0x7fff0000, 0x00050000
ctx = s.seccomp_init(ALLOW)
for nr in (248, 249, 250):
    assert s.seccomp_rule_add(ctypes.c_void_p(ctx), ERRNO | 38, nr, 0) == 0
fd = os.open(sys.argv[1], os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
assert s.seccomp_export_bpf(ctypes.c_void_p(ctx), fd) == 0
os.close(fd)
