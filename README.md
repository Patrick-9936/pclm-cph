# CVE-2026-143204 — OPPO PCLM50 (kernel 4.19.157) KernelSU root

Port of **CVE-2026-143204** ("Use-After-Rebirth", TCP out-of-order-queue
use-after-free) to Android 12 / kernel `4.19.157-perf+` (arm64), plus a
KernelSU LKM late-load adapted for this kernel.

Starting from the `shell` context (uid 2000, SELinux Enforcing) the chain

1. leaks the KASLR slide from the trace ring (no bug needed — `sched_blocked_reason` is readable),
2. triggers CVE-2026-143204 to get a dangling `sk_buff` OOO tree node and a **root_gate**
   (proven when the child's `tcp_disconnect` frees the shared skb and the parent's
   OOO queue goes empty),
3. reclaims the freed slot with a forged `sk_buff` whose `destructor = sock_rmem_free`
   and `sk = target - 0x118`, giving an arbitrary 32-bit subtract primitive
   (`target -= truesize`),
4. uses it to flip `selinux_state.enforcing` (Permissive), `sig_enforce` (module signature
   check off), and its own `cred->cap_effective` to `0xffffffff`,
5. calls `finit_module()` on a KernelSU 4.19 backport (`scripts/build_kernelsu_419.sh`)
   which hands off to `ksud`/`sucompat` — `/system/bin/su` gives uid 0.

> For research / educational use only, on your own device.
> A missed purge can corrupt the slab and panic/reboot the device; the exploit
> parks (never closes) its sockets after a hit and must not be killed.

## Files

| file | description |
| --- | --- |
| `src/pclm50_143204.c` | user-space exploit: KASLR leak, NLATTR slow-BPF race, root_gate purge, fake `sk_buff` spray, cred leak via perf, `finit_module` handoff |
| `src/ksu_patch_memory_419.c` | KernelSU `hook/arm64/patch_memory.c` fixed for 4.19 (`phys_from_virt()` via kernel `virt_to_phys()`; 4.19 uses `pmd_sect`/`pud_sect`, not `pmd_leaf`) |
| `scripts/build_kernelsu_419.sh` | patches + builds KernelSU (upstream `fdd2012`, 2026-12-12) as a 4.19 LKM (`kernel_offsets.json` has the struct offsets it targets) |
| `scripts/kernel_offsets.json` | `struct sk_buff` / `cred` / `sock` / `selinux_state` offsets for this kernel build |

## Target constants (link-time; add the KASLR slide)

| symbol | offset from `_text` (`0xffffff8008080000`) |
| --- | --- |
| `selinux_state` | `0x02f14000` |
| `sig_enforce` | `0x0244b420` |
| `pid_max` | `0x0243c320` |
| `sock_rmem_free` | `0x01199d08` |
| `prepare_creds` range | `0x0006eb28..0x0006ec88` |

`sk_buff`: `sk` @0x18, `destructor` @0x60, `head` @0xe0, `truesize` @0xf0,
`users` @0xf4, `fclone_ref` @0xf8, fake slots at `k*512 + 248` inside a 16 KiB
frag page (`SPRAY_HDR=3392`, `SPRAY_LEN=19776`); `sock.sk_rmem_alloc` @0x118;
`cred.cap_effective` @0x38 (`cred+0x38`, high word `cred+0x3c`).

The offsets are specific to this kernel image. For another build, re-derive them
from the target's `vmlinux` / `kallsyms` and the kernel headers.

## Build

User-space (static, aarch64):

```sh
NDK=${ANDROID_NDK_HOME:-$HOME/Android/Sdk/ndk/28.2.13676358}
$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/clang \
  --target=aarch64-linux-android30 -static -O2 -pthread \
  -o pclm50_143204 src/pclm50_143204.c
```

KernelSU module: run `scripts/build_kernelsu_419.sh` on a Linux x86_64 build host
with the 4.19 kernel tree prepared at `/root/aosp/kernel/msm-4.19` (`O=/root/aosp/out`).
Environment: `KSU_SRC` = KernelSU checkout (upstream `fdd2012`; default
`./third_party/KernelSU`), `KALLSYMS_DUMP` = `kallsyms` dump of the target
kernel image used for the undefined-symbol check.

## Run

On the device (kernel `4.19.157-perf+`, arm64, 8 CPUs):

1. push `pclm50_143204` and run as `shell` (uid 2000):
   `pclm50_143204 pwn <run_id> <max_attempts>`
   It runs stages `selinux_perm` → `sig_enforce_off` → cred leak → `cap_effective`
   and then `ksu_handoff`: it restores `pid_max`, installs
   `/data/adb/ksu/lib/android12-4.19_kernelsu.ko` / `/data/adb/ksud`, sets
   `console_loglevel=1`, calls `finit_module(..., "allow_shell=1")`, and tests
   `/system/bin/su -c id`.
2. Before the handoff, place in `/data/local/tmp/ksuwork/`:
   - `ksu-patched.ko` — KernelSU module patched with the leaked slide
     (`ko_patch ksu-raw.ko ksu-patched.ko syms.txt <slide> 4.19.157-perf+`, `MISSING=0`),
   - `ksud-official` — matching `ksud`.
3. Success: `has_kernelsu_in_modules=1` and the su log shows `uid=0`.

Modes: `slide` (KASLR slide only), `perm` / `sig` / `caproot` (single stage),
`pwn` (full chain).

Notes:

- Each hit leaves the process parked with its sockets open; never `kill` a parked
  worker (closing a morphed socket can panic the kernel).
- `klog_streamer_thread` sends kernel printk over TCP to localhost (adb reverse)
  or a LAN host for diagnostics — edit the host list for your network.

## Credits

- **[Hyunwoo Kim (@v4bel) / UAR](https://github.com/V4bel/UAR)** — discovery and
  public disclosure of CVE-2026-143204; the race / guard layout in
  `src/pclm50_143204.c` follows the UAR approach.
- **[KernelSU](https://github.com/tiann/KernelSU)** (GPL-3.0) — the kernel module
  and `ksud` loaded at the end of the chain.
- **[pclm50-recovery-research](https://github.com/O-My-PCCCCCCCCCC/pclm50-recovery-research)**
  — 4.19 kernel tree build notes for this device.

## License

[AGPL-3.0](LICENSE).
