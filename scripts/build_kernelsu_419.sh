#!/bin/bash
set -e
K=/root/aosp/kernel/msm-4.19
O=/root/aosp/out
SRC=${KSU_SRC:-$PWD/third_party/KernelSU}
KS=/root/ksu-work

rm -rf "$KS"
cp -a "$SRC" "$KS"
rm -rf "$KS/.git"

# Build unifdef host tool for UAPI sanitization
if [ ! -x "$O/scripts/unifdef" ]; then
  gcc -O2 "$K/scripts/unifdef.c" -o "$O/scripts/unifdef"
fi
# unifdef expects scripts/unifdef relative to cwd when running headers_install.sh -> run from $O

rm -rf /root/ksu-uapi
mkdir -p /root/ksu-uapi/linux /root/ksu-uapi/asm-generic /root/ksu-uapi/asm

cd "$O"
# Sanitize include/uapi/linux -> linux
mapfile -t LNX < <(ls "$K/include/uapi/linux/"*.h 2>/dev/null | xargs -n1 basename)
if [ ${#LNX[@]} -gt 0 ]; then
  bash "$K/scripts/headers_install.sh" /root/ksu-uapi/linux "$K/include/uapi/linux" "${LNX[@]}"
fi
mapfile -t AG < <(ls "$K/include/uapi/asm-generic/"*.h 2>/dev/null | xargs -n1 basename)
if [ ${#AG[@]} -gt 0 ]; then
  bash "$K/scripts/headers_install.sh" /root/ksu-uapi/asm-generic "$K/include/uapi/asm-generic" "${AG[@]}"
fi
mapfile -t AASM < <(ls "$K/arch/arm64/include/uapi/asm/"*.h 2>/dev/null | xargs -n1 basename)
if [ ${#AASM[@]} -gt 0 ]; then
  bash "$K/scripts/headers_install.sh" /root/ksu-uapi/asm "$K/arch/arm64/include/uapi/asm" "${AASM[@]}"
fi
# Copy generated uapi wrappers (asm/unistd.h etc.)
for g in "$O/arch/arm64/include/generated/uapi/asm/"*.h; do
  [ -f "$g" ] && cp -L "$g" /root/ksu-uapi/asm/ || true
done
# Remove non-uapi internal leftovers if any
ls -la /root/ksu-uapi/linux/unistd.h /root/ksu-uapi/linux/types.h /root/ksu-uapi/asm/unistd.h
grep -n "compiler_types" /root/ksu-uapi/linux/stddef.h || echo "stddef sanitized OK"
if [ ! -f /root/ksu-uapi/linux/mount.h ]; then
  echo '#include <linux/fs.h>' > /root/ksu-uapi/linux/mount.h
fi
# Some asm headers include <asm-generic/...> - present. Also asm/byteorder.h, posix_types.h may be generated wrappers.

python3 - <<'PY'
import pathlib, re
KS = pathlib.Path("/root/ksu-work")
K = KS / "kernel"

# Shared forced-include compat header
compat_h = K / "compat_419.h"
compat_h.write_text('''#ifndef __KSU_COMPAT_419_H
#define __KSU_COMPAT_419_H
#include <linux/version.h>
#include <linux/sched.h>
#include <linux/sched/task.h>
#include <linux/sched/signal.h>
#include <linux/init_task.h>
#include <linux/cred.h>
#include <linux/hashtable.h>

#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 5, 0)
#include <linux/string.h>
static inline ssize_t ksu_strscpy_pad(char *dest, const char *src, size_t count)
{
    ssize_t n = strlcpy(dest, src, count);
    if (count > 0 && n < (ssize_t)count)
        memset(dest + n, 0, count - n);
    return n;
}
#define strscpy_pad ksu_strscpy_pad
#endif

#ifndef TWA_RESUME
#define TWA_RESUME true
#endif

#ifndef fallthrough
#define fallthrough __attribute__((__fallthrough__))
#endif

#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 9, 0)
#include "ss/hashtab.h"
#ifndef symtab_search
#define symtab_search(s, name) hashtab_search((s)->table, name)
#endif
#endif

#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 8, 0)
#include "objsec.h"
#ifndef selinux_cred
#define selinux_cred(c) ((struct task_security_struct *)((c)->security))
#endif
#endif

#endif
''', encoding="utf-8")

def edit(rel, fn, must_change=True):
    p = K / rel
    s = p.read_text(encoding="utf-8")
    s2 = fn(s)
    if s2 != s:
        p.write_text(s2, encoding="utf-8")
        print("patched", rel)
    else:
        print("UNCHANGED", rel)
        if must_change:
            raise RuntimeError("no change for " + rel)

# Kbuild
def fkbuild(s):
    s = s.replace("kernelsu-objs += infra/btf_parser.o", "# btf_parser removed for 4.19 non-BTF\n")
    s = s.replace("ccflags-y += -DKSU_VERSION=$(KSU_VERSION)", "ccflags-y += -DKSU_VERSION=35171")
    # ReSukiSU v4.2.0-rc3 manager (com.resukisu.resukisu, versionCode 35171):
    # v2 signer cert 0x377 / d3469712...1df64, package name checked by throne_tracker.
    s = s.replace("KSU_PACKAGE_NAME ?= me.weishu.kernelsu", "KSU_PACKAGE_NAME ?= com.resukisu.resukisu")
    s = s.replace("KSU_EXPECTED_SIZE ?= 0x033b", "KSU_EXPECTED_SIZE ?= 0x377")
    s = s.replace("KSU_EXPECTED_HASH ?= c371061b19d8c7d7d6133c6a9bafe198fa944e50c1b31c9d8daa8d7f1fc2d2d6",
                  "KSU_EXPECTED_HASH ?= d3469712b6214462764a1d8d3e5cbe1d6819a0b629791b9f4101867821f1df64")
    s = s.replace("KSU_UAPI_INC := $(objtree)/usr/include", "KSU_UAPI_INC := /root/ksu-uapi")
    s = s.replace("ccflags-y += -I$(KSU_KERNEL_DIR) -I$(KSU_KERNEL_DIR)/include",
                  "ccflags-y += -I/root/ksu-work/kernel -I/root/ksu-work -I/root/ksu-work/kernel/include -I$(KSU_KERNEL_DIR) -I$(KSU_KERNEL_DIR)/include")
    s += "\nccflags-y += -include /root/ksu-work/kernel/compat_419.h\n"
    s += "ccflags-y += -Wno-unused-result -Wno-declaration-after-statement -Wno-incompatible-pointer-types -Wno-implicit-fallthrough\n"
    return s
edit("Kbuild", fkbuild)

# Installed ReSukiSU v4.2.0-rc3 manager reports getManagerUAPIVersion() == 4
# (libkernelsu.so: mov w0,#4).  Upstream fdd2012 is UAPI 7; the command set
# used by the 4.x manager is ABI-identical, so report 4 to pass the manager's
# isKernelUAPIMatched() gate.
p_uapi = KS / "uapi" / "supercall.h"
s_uapi = p_uapi.read_text(encoding="utf-8")
assert "KERNEL_SU_UAPI_VERSION = 7;" in s_uapi
p_uapi.write_text(s_uapi.replace("KERNEL_SU_UAPI_VERSION = 7;", "KERNEL_SU_UAPI_VERSION = 4;", 1), encoding="utf-8")
print("patched uapi/supercall.h: KERNEL_SU_UAPI_VERSION 7 -> 4 (ReSukiSU manager UAPI)")

# init.c MODULE_IMPORT_NS
def finit(s):
    old = """#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 13, 0)
MODULE_IMPORT_NS("VFS_internal_I_am_really_a_filesystem_and_am_NOT_a_driver");
MODULE_IMPORT_NS("ANDROID_GKI_VFS_internal_I_am_really_a_filesystem_and_am_NOT_a_driver");
#else
MODULE_IMPORT_NS(VFS_internal_I_am_really_a_filesystem_and_am_NOT_a_driver);
#endif"""
    new = """#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 13, 0)
MODULE_IMPORT_NS("VFS_internal_I_am_really_a_filesystem_and_am_NOT_a_driver");
MODULE_IMPORT_NS("ANDROID_GKI_VFS_internal_I_am_really_a_filesystem_and_am_NOT_a_driver");
#endif"""
    assert old in s
    return s.replace(old, new)
edit("core/init.c", finit)

# app_profile.c filter_count
edit("policy/app_profile.c", lambda s: s.replace("    atomic_set(&current->seccomp.filter_count, 0);",
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 9, 0)\n    atomic_set(&current->seccomp.filter_count, 0);\n#endif"))

# 4.19 has no seccomp_filter_release(struct task_struct *); the old filter is
# simply left with its refcount (one leaked filter per root-profile escape).
def fappprofile(s):
    old_decl = "void seccomp_filter_release(struct task_struct *tsk);"
    assert old_decl in s
    s = s.replace(old_decl,
        "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 0, 0)\n" + old_decl + "\n#endif", 1)
    old_call = "    seccomp_filter_release(fake);"
    assert old_call in s
    s = s.replace(old_call,
        "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 0, 0)\n" + old_call +
        "\n#else\n    /* 4.19: no seccomp_filter_release(); filter is intentionally leaked */\n#endif", 1)
    return s
edit("policy/app_profile.c", fappprofile)

# patch_memory.c
edit("hook/arm64/patch_memory.c", lambda s: s.replace("ret = (int)copy_to_kernel_nofault(map, src, len);",
    "#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 8, 0)\n    ret = (int)probe_kernel_write(map, src, len);\n#else\n    ret = (int)copy_to_kernel_nofault(map, src, len);\n#endif"))

# supercall.c
def fsuper(s):
    s = s.replace('#include "supercall/internal.h"', '#include "supercall/internal.h"\n#include "hook/syscall_hook.h"')
    a = s.index("static int reboot_handler_pre")
    b = s.index("void __exit ksu_supercalls_exit(void)")
    new_block = """static syscall_fn_t ksu_orig_sys_reboot;

static long __nocfi ksu_sys_reboot_supercall(const struct pt_regs *regs)
{
    int magic1 = (int)PT_REGS_SYSCALL_PARM1(regs);
    int magic2 = (int)PT_REGS_PARM2(regs);
    unsigned long arg4 = (unsigned long)PT_REGS_SYSCALL_PARM4(regs);

    if (magic1 == KSU_INSTALL_MAGIC1 && magic2 == KSU_INSTALL_MAGIC2) {
        struct ksu_install_fd_tw *tw = kzalloc(sizeof(*tw), GFP_KERNEL);
        if (!tw)
            return -ENOMEM;
        tw->outp = (int __user *)arg4;
        tw->cb.func = ksu_install_fd_tw_func;
        if (task_work_add(current, &tw->cb, TWA_RESUME)) {
            kfree(tw);
            return -ENOMEM;
        }
        return 0;
    }
    if (ksu_orig_sys_reboot)
        return ksu_orig_sys_reboot(regs);
    return -ENOSYS;
}

void __init ksu_supercalls_init(void)
{
    ksu_supercall_dump_commands();
    ksu_syscall_table_hook(__NR_reboot, ksu_sys_reboot_supercall, &ksu_orig_sys_reboot);
    pr_info("supercall: __NR_reboot syscall table hook installed\\n");
}

"""
    s = s[:a] + new_block + s[b:]
    old_exit = """void __exit ksu_supercalls_exit(void)
{
    unregister_kprobe(&reboot_kp);"""
    assert old_exit in s
    return s.replace(old_exit, """void __exit ksu_supercalls_exit(void)
{
    ksu_syscall_table_unhook(__NR_reboot);""")
edit("supercall/supercall.c", fsuper)

# ksud_integration.c
def fksud(s):
    m = re.search(r'static struct kprobe input_event_kp = \{.*?\n\};', s, re.S)
    assert m
    s = s.replace(m.group(0), "#ifdef CONFIG_KPROBES\n" + m.group(0) + "\n#endif")
    s = s.replace("""    ret = register_kprobe(&input_event_kp);
    pr_info("ksud: input_event_kp: %d\\n", ret);""",
"""#ifdef CONFIG_KPROBES
    ret = register_kprobe(&input_event_kp);
    pr_info("ksud: input_event_kp: %d\\n", ret);
#else
    (void)ret;
#endif""")
    s = s.replace("""    unregister_kprobe(&input_event_kp);""",
"""#ifdef CONFIG_KPROBES
    unregister_kprobe(&input_event_kp);
#endif""")
    s = s.replace("strncpy_from_user_nofault(", "strncpy_from_unsafe_user(")
    s = s.replace("if (!copy_from_user_nofault(&size, st_size_ptr, sizeof(long)))",
                  "if (!copy_from_user(&size, st_size_ptr, sizeof(long)))")
    s = s.replace("if (!copy_to_user_nofault(st_size_ptr, &new_size, sizeof(long)))",
                  "if (!copy_to_user(st_size_ptr, &new_size, sizeof(long)))")
    return s
edit("runtime/ksud_integration.c", fksud)

edit("hook/syscall_hook.h", lambda s: s.replace("extern syscall_fn_t *ksu_syscall_table;",
    "extern syscall_fn_t *ksu_syscall_table;\nlong ksu_call_orig_syscall(int nr, const struct pt_regs *regs);"))

edit("hook/arm64/syscall_hook.c", lambda s: s.replace("// Direct syscall table patching: overwrite syscall_table[nr]",
"""
long ksu_call_orig_syscall(int nr, const struct pt_regs *regs)
{
    for (int i = 0; i < hooked_count; i++) {
        if (hooked_entries[i].nr == nr && hooked_entries[i].orig)
            return hooked_entries[i].orig(regs);
    }
    if (ksu_syscall_table && nr >= 0 && nr < __NR_syscalls)
        return ksu_syscall_table[nr](regs);
    return -ENOSYS;
}

// Direct syscall table patching: overwrite syscall_table[nr]""", 1))

edit("feature/sucompat.c", lambda s: s
     .replace("ksu_syscall_table[orig_nr](regs)", "ksu_call_orig_syscall(orig_nr, (const struct pt_regs *)regs)")
     .replace("ksu_syscall_table[__NR_execveat](regs)", "ksu_call_orig_syscall(__NR_execveat, (const struct pt_regs *)regs)")
     .replace("strncpy_from_user_nofault(", "strncpy_from_unsafe_user(")
     .replace("#include <linux/pgtable.h>", "#include <linux/mm.h>\n#include <asm/pgtable.h>"))

edit("hook/syscall_event_bridge.c", lambda s: s.replace("ksu_syscall_table[orig_nr](regs)", "ksu_call_orig_syscall(orig_nr, regs)"))
edit("preinit/preinit.c", lambda s: s.replace("ksu_syscall_table[orig_nr](regs)", "ksu_call_orig_syscall(orig_nr, (const struct pt_regs *)regs)"))
edit("sulog/event.c", lambda s: s
     .replace("strncpy_from_user_nofault(", "strncpy_from_unsafe_user(")
     .replace("#include <linux/minmax.h>", "#include <linux/kernel.h>"))

# kernel_umount.c
edit("feature/kernel_umount.c", lambda s: s.replace(
    "extern int path_umount(struct path *path, int flags);",
    "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 9, 0)\nextern int path_umount(struct path *path, int flags);\n#endif")
    .replace("""static void ksu_umount_mnt(const char *mnt, struct path *path, int flags)
{
    int err = path_umount(path, flags);
    if (err) {
        pr_info("umount %s failed: %d\\n", mnt, err);
    }
}""", """static void ksu_umount_mnt(const char *mnt, struct path *path, int flags)
{
#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 9, 0)
    int err = path_umount(path, flags);
    if (err) {
        pr_info("umount %s failed: %d\\n", mnt, err);
    }
#else
    (void)mnt; (void)path; (void)flags;
#endif
}"""))

# selinux_hide.c -> no-op stubs (default disabled feature)
(K / "feature/selinux_hide.c").write_text('''#include "feature/selinux_hide.h"
void ksu_selinux_hide_init(void) {}
void ksu_selinux_hide_exit(void) {}
void ksu_selinux_hide_drop_backup_if_unused(void) {}
void ksu_selinux_hide_handle_second_stage(void) {}
void ksu_selinux_hide_handle_post_fs_data(void) {}
''', encoding="utf-8")
print("wrote stub selinux_hide.c")

(K / "infra/su_mount_ns.c").write_text('''#include <linux/types.h>
#include "infra/su_mount_ns.h"
void setup_mount_ns(int32_t ns_mode)
{
    (void)ns_mode;
}
''', encoding="utf-8")

(K / "infra/seccomp_cache.c").write_text('''#include "infra/seccomp_cache.h"
void ksu_seccomp_clear_cache(struct seccomp_filter *filter, int nr)
{
    (void)filter; (void)nr;
}
void ksu_seccomp_allow_cache(struct seccomp_filter *filter, int nr)
{
    (void)filter; (void)nr;
}
''', encoding="utf-8")

# file_wrapper.c exact block wrap
def ffilewrap(s):
    old_iopoll = s[s.index("#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 1, 0)\nstatic int ksu_wrapper_iopoll"):]
    old_iopoll = old_iopoll[:old_iopoll.index("#endif", old_iopoll.index("#else")) + len("#endif")]
    assert "ksu_wrapper_iopoll" in old_iopoll and "ksu_wrapper_iterate" not in old_iopoll
    s = s.replace(old_iopoll, "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 3, 0)\n" + old_iopoll + "\n#endif")

    r0 = s.find("static loff_t ksu_wrapper_remap_file_range")
    r1 = s.find("static int ksu_wrapper_fadvise", r0)
    assert r0 > 0 and r1 > r0
    s = s[:r0] + "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 15, 0)\n" + s[r0:r1] + "#endif\n\n" + s[r1:]

    s = s.replace("    p->ops.iopoll = fp->f_op->iopoll ? ksu_wrapper_iopoll : NULL;",
                  "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 3, 0)\n    p->ops.iopoll = fp->f_op->iopoll ? ksu_wrapper_iopoll : NULL;\n#endif")
    s = s.replace("    p->ops.remap_file_range = fp->f_op->remap_file_range ? ksu_wrapper_remap_file_range : NULL;",
                  "#if LINUX_VERSION_CODE >= KERNEL_VERSION(5, 15, 0)\n    p->ops.remap_file_range = fp->f_op->remap_file_range ? ksu_wrapper_remap_file_range : NULL;\n#endif")
    s = s.replace("    error = security_inode_init_security_anon(inode, &qname, context_inode);",
                  "#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 6, 0)\n    error = 0;\n#else\n    error = security_inode_init_security_anon(inode, &qname, context_inode);\n#endif")
    return s
edit("infra/file_wrapper.c", ffilewrap)

# pkg_observer.c
def fpkgobs(s):
    a = s.index("static int ksu_handle_inode_event")
    b = s.index("static void ksu_free_mark", a)
    old_handler = s[a:b]
    new_handler = """#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 15, 0)
static int ksu_handle_inode_event(struct fsnotify_group *group, struct inode *inode, u32 mask, const void *data,
                                  int data_type, const unsigned char *file_name, u32 cookie,
                                  struct fsnotify_iter_info *iter_info)
{
    if (!file_name)
        return 0;
    if (mask & FS_ISDIR)
        return 0;
    if (strlen((const char *)file_name) == 13 && !memcmp(file_name, "packages.list", 13)) {
        pr_info("packages.list detected: %d\\n", mask);
        ksu_defer_track_throne();
    }
    return 0;
}
#else
""" + old_handler + "#endif\n"
    s = s[:a] + new_handler + s[b:]
    s = s.replace("""    .handle_inode_event = ksu_handle_inode_event,""",
"""#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 15, 0)
    .handle_event = ksu_handle_inode_event,
#else
    .handle_inode_event = ksu_handle_inode_event,
#endif""")
    return s
edit("manager/pkg_observer.c", fpkgobs)

# selinux/inode.c & selinux.c
edit("selinux/inode.c", lambda s: s.replace("    return selinux_inode(inode);",
    "#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 8, 0)\n    return (struct inode_security_struct *)inode->i_security;\n#else\n    return selinux_inode(inode);\n#endif"))
print("selinux.c handled by compat_419.h")

# sepolicy.h shim
edit("selinux/sepolicy.h", lambda s: s
     .replace('#include <linux/types.h>', '#include <linux/types.h>\n#include <linux/version.h>')
     .replace('#include "ss/policydb.h"', '''#include "ss/policydb.h"

#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 4, 0)
#include "ss/services.h"
#include "ss/sidtab.h"
struct selinux_policy {
    struct policydb policydb;
    struct sidtab *sidtab;
    u32 latest_granting;
};
#endif'''))

# sepolicy.c
def fsepolicy(s):
    s = s.replace('#include <linux/version.h>', '#include <linux/version.h>\n#include <linux/flex_array.h>')

    a = s.index("static bool remove_avtab_node(struct policydb *db, struct avtab_node *node)\n{")
    b = s.index("static bool add_rule(struct policydb *db,", a)
    new_rem = """static bool remove_avtab_node(struct policydb *db, struct avtab_node *node)
{
    int i;
#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 8, 0)
    for (i = 0; i < db->te_avtab.nslot; i++) {
        struct avtab_node *prev = NULL, *n = flex_array_get_ptr(db->te_avtab.htable, i);
        for (; n; prev = n, n = n->next) {
            if (n != node)
                continue;
            if (prev)
                prev->next = n->next;
            else
                flex_array_put_ptr(db->te_avtab.htable, i, n->next, GFP_KERNEL | __GFP_ZERO);
            if (db->te_avtab.nel > 0)
                db->te_avtab.nel--;
            if (n->key.specified & AVTAB_XPERMS)
                kfree(n->datum.u.xperms);
            n->next = NULL;
            kfree(n);
            return true;
        }
    }
    return false;
#else
    struct avtab_node *n, *prev;
    for (i = 0; i < db->te_avtab.nslot; i++) {
        prev = NULL;
        for (n = db->te_avtab.htable[i]; n; prev = n, n = n->next) {
            if (n != node)
                continue;
            if (prev) prev->next = n->next;
            else db->te_avtab.htable[i] = n->next;
            if (db->te_avtab.nel > 0) db->te_avtab.nel--;
            if (n->key.specified & AVTAB_XPERMS) kfree(n->datum.u.xperms);
            n->next = NULL;
            kfree(n);
            return true;
        }
    }
    return false;
#endif
}

"""
    s = s[:a] + new_rem + s[b:]

    m = None
    for mm in re.finditer(r'static bool add_filename_trans\([^;{]*\)\s*\{', s):
        m = mm
        break
    assert m, "add_filename_trans def not found"
    a = m.start()
    b = s.index("static bool add_genfscon", a)
    # find definition start of add_genfscon (skip prototype)
    for mm in re.finditer(r'static bool add_genfscon\([^;{]*\)\s*\{', s):
        if mm.start() > a:
            b = mm.start()
            break
    new_ft = """static bool add_filename_trans(struct policydb *db, const char *s, const char *t, const char *c, const char *d,
                               const char *o)
{
#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 8, 0)
    struct type_datum *src = symtab_search(&db->p_types, s);
    struct type_datum *tgt = symtab_search(&db->p_types, t);
    struct class_datum *cls = symtab_search(&db->p_classes, c);
    struct type_datum *def = symtab_search(&db->p_types, d);
    if (!src || !tgt || !cls || !def)
        return false;
    struct filename_trans key = { .stype = src->value, .ttype = tgt->value, .tclass = (u16)cls->value, .name = (char *)o };
    struct filename_trans_datum *trans = (struct filename_trans_datum *)hashtab_search(db->filename_trans, &key);
    if (trans) {
        trans->otype = def->value;
        return true;
    }
    struct filename_trans *nk = kzalloc(sizeof(*nk), GFP_KERNEL);
    trans = kzalloc(sizeof(*trans), GFP_KERNEL);
    if (!nk || !trans) {
        kfree(nk); kfree(trans);
        return false;
    }
    *nk = key;
    nk->name = kstrdup(o, GFP_KERNEL);
    trans->otype = def->value;
    if (!nk->name || hashtab_insert(db->filename_trans, nk, trans) != 0) {
        kfree(nk->name); kfree(nk); kfree(trans);
        return false;
    }
    return true;
#else
    (void)db; (void)s; (void)t; (void)c; (void)d; (void)o;
    return false;
#endif
}

"""
    s = s[:a] + new_ft + s[b:]

    for mm in re.finditer(r'static bool add_type\(struct policydb \*db, const char \*type_name, bool attr\)\s*\{', s):
        a = mm.start()
        break
    for mm in re.finditer(r'static bool set_type_state\([^;{]*\)\s*\{', s):
        if mm.start() > a:
            b = mm.start()
            break
    new_at = """static bool add_type(struct policydb *db, const char *type_name, bool attr)
{
#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 9, 0)
    struct type_datum *type = symtab_search(&db->p_types, type_name);
    if (type) {
        return true;
    }
    unsigned int oldn = db->p_types.nprim;
    unsigned int i;
    u32 value = oldn + 1;

    type = kzalloc(sizeof(struct type_datum), GFP_KERNEL);
    if (!type) return false;
    type->primary = 1;
    type->value = value;
    type->attribute = attr;
    char *key = kstrdup(type_name, GFP_KERNEL);
    if (!key) { kfree(type); return false; }

    struct flex_array *old_attr = db->type_attr_map_array;
    struct flex_array *old_tvs = db->type_val_to_struct_array;
    struct flex_array *old_vtn = db->sym_val_to_name[SYM_TYPES];

    struct flex_array *new_attr = flex_array_alloc(sizeof(struct ebitmap), value, GFP_KERNEL);
    struct flex_array *new_tvs = flex_array_alloc(sizeof(struct type_datum *), value, GFP_KERNEL);
    struct flex_array *new_vtn = flex_array_alloc(sizeof(char *), value, GFP_KERNEL);
    if (!new_attr || !new_tvs || !new_vtn ||
        flex_array_prealloc(new_attr, 0, value, GFP_KERNEL | __GFP_ZERO) ||
        flex_array_prealloc(new_tvs, 0, value, GFP_KERNEL | __GFP_ZERO) ||
        flex_array_prealloc(new_vtn, 0, value, GFP_KERNEL | __GFP_ZERO)) {
        if (new_attr) flex_array_free(new_attr);
        if (new_tvs) flex_array_free(new_tvs);
        if (new_vtn) flex_array_free(new_vtn);
        kfree(key); kfree(type);
        return false;
    }
    for (i = 0; i < oldn; i++) {
        struct ebitmap *se = flex_array_get(old_attr, i);
        struct type_datum *st = flex_array_get_ptr(old_tvs, i);
        char *sn = flex_array_get_ptr(old_vtn, i);
        if (se) flex_array_put(new_attr, i, se, GFP_KERNEL);
        flex_array_put_ptr(new_tvs, i, st, GFP_KERNEL);
        flex_array_put_ptr(new_vtn, i, sn, GFP_KERNEL);
    }
    struct ebitmap *ne = flex_array_get(new_attr, value - 1);
    ebitmap_init(ne);
    ebitmap_set_bit(ne, value - 1, 1);
    flex_array_put_ptr(new_tvs, value - 1, type, GFP_KERNEL);
    flex_array_put_ptr(new_vtn, value - 1, key, GFP_KERNEL);

    if (symtab_insert(&db->p_types, key, type)) {
        flex_array_free(new_attr); flex_array_free(new_tvs); flex_array_free(new_vtn);
        kfree(key); kfree(type);
        return false;
    }
    db->p_types.nprim = value;
    db->type_attr_map_array = new_attr;
    db->type_val_to_struct_array = new_tvs;
    db->sym_val_to_name[SYM_TYPES] = new_vtn;
    flex_array_free(old_attr);
    flex_array_free(old_tvs);
    flex_array_free(old_vtn);

    for (i = 0; i < db->p_roles.nprim; ++i) {
        ebitmap_set_bit(&db->role_val_to_struct[i]->types, value - 1, 1);
    }
    return true;
#else
    u32 value = ++db->p_types.nprim;
    type = (struct type_datum *)kzalloc(sizeof(struct type_datum), GFP_KERNEL);
    if (!type) return false;
    type->primary = 1;
    type->value = value;
    type->attribute = attr;
    char *key = kstrdup(type_name, GFP_KERNEL);
    if (!key) { kfree(type); return false; }
    if (symtab_insert(&db->p_types, key, type)) { kfree(key); kfree(type); return false; }
    struct ebitmap *na = ksu_kvrealloc(db->type_attr_map_array, value * sizeof(struct ebitmap), (value - 1) * sizeof(struct ebitmap));
    struct type_datum **nt = ksu_kvrealloc(db->type_val_to_struct, value * sizeof(struct type_datum *), (value - 1) * sizeof(struct type_datum *));
    char **nv = ksu_kvrealloc(db->sym_val_to_name[SYM_TYPES], value * sizeof(char *), (value - 1) * sizeof(char *));
    if (!na || !nt || !nv) return false;
    db->type_attr_map_array = na;
    db->type_val_to_struct = nt;
    db->sym_val_to_name[SYM_TYPES] = nv;
    ebitmap_init(&na[value - 1]);
    ebitmap_set_bit(&na[value - 1], value - 1, 1);
    nt[value - 1] = type;
    nv[value - 1] = key;
    for (int i = 0; i < db->p_roles.nprim; ++i) ebitmap_set_bit(&db->role_val_to_struct[i]->types, value - 1, 1);
    return true;
#endif
}

"""
    s = s[:a] + new_at + s[b:]

    old_sattr = "    struct ebitmap *sattr = &db->type_attr_map_array[type->value - 1];\n    ebitmap_set_bit(sattr, attr->value - 1, 1);"
    new_sattr = """#if LINUX_VERSION_CODE < KERNEL_VERSION(5, 9, 0)
    struct ebitmap *sattr = (struct ebitmap *)flex_array_get(db->type_attr_map_array, type->value - 1);
    if (sattr)
        ebitmap_set_bit(sattr, attr->value - 1, 1);
#else
    struct ebitmap *sattr = &db->type_attr_map_array[type->value - 1];
    ebitmap_set_bit(sattr, attr->value - 1, 1);
#endif"""
    assert old_sattr in s
    s = s.replace(old_sattr, new_sattr)

    s = s.replace("len = old_pol->policydb.len + (size_t)old_pol->policydb.p_types.nprim * (sizeof(u32) + sizeof(u64));",
                  "len = old_pol->policydb.len + (size_t)old_pol->policydb.p_types.nprim * (sizeof(u32) + sizeof(u64)) + 262144;")
    s = s.replace("#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 18, 0)\n    // https://android-review",
                  "#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 4, 0) && LINUX_VERSION_CODE < KERNEL_VERSION(6, 18, 0)\n    // https://android-review")
    return s
edit("selinux/sepolicy.c", fsepolicy)

# rules.c
def frules(s):
    s = s.replace("struct selinux_policy *backup_sepolicy;", """struct selinux_policy *backup_sepolicy;
#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 4, 0)
static DEFINE_MUTEX(ksu_419_policy_lock);
static struct selinux_policy *ksu_419_dup_live(void)
{
    struct selinux_policy tmp, *dup;
    memset(&tmp, 0, sizeof(tmp));
    read_lock_irq(&selinux_state.ss->policy_rwlock);
    memcpy(&tmp.policydb, &selinux_state.ss->policydb, sizeof(struct policydb));
    tmp.latest_granting = selinux_state.ss->latest_granting;
    dup = ksu_dup_sepolicy(&tmp);
    read_unlock_irq(&selinux_state.ss->policy_rwlock);
    return dup;
}
static u32 ksu_419_commit(struct selinux_policy *pol, struct policydb **old_db_out)
{
    struct policydb *old_db = kmalloc(sizeof(*old_db), GFP_KERNEL);
    u32 seqno;
    if (!old_db) {
        kfree(pol);
        *old_db_out = NULL;
        return 0;
    }
    write_lock_irq(&selinux_state.ss->policy_rwlock);
    memcpy(old_db, &selinux_state.ss->policydb, sizeof(struct policydb));
    memcpy(&selinux_state.ss->policydb, &pol->policydb, sizeof(struct policydb));
    memset(&pol->policydb, 0, sizeof(struct policydb));
    seqno = ++selinux_state.ss->latest_granting;
    pol->latest_granting = seqno;
    write_unlock_irq(&selinux_state.ss->policy_rwlock);
    kfree(pol);
    *old_db_out = old_db;
    return seqno;
}
static void ksu_419_free_old_db(struct policydb *old_db)
{
    if (!old_db) return;
    synchronize_rcu();
    policydb_destroy(old_db);
    kfree(old_db);
}
#endif""", 1)

    a = s.index("void apply_kernelsu_rules()")
    end_apply = s.index("\n}\n", a) + 3
    apply_419 = s[a:end_apply]
    apply_419 = apply_419.replace("mutex_lock(&selinux_state.policy_mutex);", "mutex_lock(&ksu_419_policy_lock);")
    apply_419 = apply_419.replace("old_pol = rcu_dereference_protected(selinux_state.policy, lockdep_is_held(&selinux_state.policy_mutex));",
                                  "old_pol = ksu_419_dup_live();\n    if (!old_pol || IS_ERR(old_pol)) { old_pol = NULL; goto out_unlock; }")
    apply_419 = apply_419.replace("if (!ksu_set_original_types(db, &old_pol->policydb, pol->latest_granting))",
                                  "if (0 && !ksu_set_original_types(db, &old_pol->policydb, pol->latest_granting))")
    old_commit1 = """    rcu_assign_pointer(selinux_state.policy, pol);
    synchronize_rcu();
    ksu_destroy_sepolicy(old_pol);

    reset_avc_cache(pol->latest_granting);
out_unlock:
    mutex_unlock(&selinux_state.policy_mutex);"""
    new_commit1 = """    {
        struct policydb *old_db = NULL;
        u32 seq = ksu_419_commit(pol, &old_db);
        ksu_destroy_sepolicy(old_pol);
        ksu_419_free_old_db(old_db);
        if (seq) reset_avc_cache(seq);
    }
    goto out_unlock;
out_unlock:
    mutex_unlock(&ksu_419_policy_lock);"""
    assert old_commit1 in apply_419
    apply_419 = apply_419.replace(old_commit1, new_commit1)
    s = s[:a] + apply_419 + s[end_apply:]

    h0 = s.index("int handle_sepolicy(void __user *user_data, u64 data_len)")
    h1 = s.index("\n}\n", h0) + 3
    hblk = s[h0:h1]
    hblk = hblk.replace("mutex_lock(&selinux_state.policy_mutex);", "mutex_lock(&ksu_419_policy_lock);")
    hblk = hblk.replace("old_pol = rcu_dereference_protected(selinux_state.policy, lockdep_is_held(&selinux_state.policy_mutex));",
                        "old_pol = ksu_419_dup_live();\n    if (!old_pol || IS_ERR(old_pol)) { ret = -ENOMEM; goto out_unlock; }")
    old_commit2 = """    pol->latest_granting = old_pol->latest_granting + 1;
    if (!ksu_advance_original_types(db, &old_pol->policydb, old_pol->latest_granting, pol->latest_granting))
        pr_warn("failed to carry original type metadata, use backup lookups\\n");

    rcu_assign_pointer(selinux_state.policy, pol);
    synchronize_rcu();
    ksu_destroy_sepolicy(old_pol);

    reset_avc_cache(pol->latest_granting);
    ret = success_cmd_count;
    goto out_unlock;

out_drop_new_policy:
    ksu_destroy_sepolicy(pol);
out_unlock:
    mutex_unlock(&selinux_state.policy_mutex);"""
    new_commit2 = """    if (0 && !ksu_advance_original_types(db, &old_pol->policydb, old_pol->latest_granting, pol->latest_granting))
        pr_warn("failed to carry original type metadata, use backup lookups\\n");

    {
        struct policydb *old_db = NULL;
        u32 seq = ksu_419_commit(pol, &old_db);
        ksu_destroy_sepolicy(old_pol);
        ksu_419_free_old_db(old_db);
        if (seq) reset_avc_cache(seq);
    }
    ret = success_cmd_count;
    goto out_unlock;

out_drop_new_policy:
    ksu_destroy_sepolicy(pol);
    ksu_destroy_sepolicy(old_pol);
out_unlock:
    mutex_unlock(&ksu_419_policy_lock);"""
    assert old_commit2 in hblk
    hblk = hblk.replace(old_commit2, new_commit2)
    s = s[:h0] + hblk + s[h1:]
    return s
edit("selinux/rules.c", frules)

# syscall_hook_manager.c
def fmanager(s):
    wrappers = """
static long __nocfi ksu_direct_setresuid(const struct pt_regs *r) { return ksu_hook_setresuid(__NR_setresuid, r); }
static long __nocfi ksu_direct_execve(const struct pt_regs *r) { return ksu_hook_execve(__NR_execve, r); }
static long __nocfi ksu_direct_execveat(const struct pt_regs *r) { return ksu_hook_execveat(__NR_execveat, r); }
static long __nocfi ksu_direct_newfstatat(const struct pt_regs *r) { return ksu_hook_newfstatat(__NR_newfstatat, r); }
static long __nocfi ksu_direct_faccessat(const struct pt_regs *r) { return ksu_hook_faccessat(__NR_faccessat, r); }

"""
    s = s.replace("void __init ksu_syscall_hook_manager_init(void)", wrappers + "void __init ksu_syscall_hook_manager_init(void)", 1)
    a = s.index("    // Register syscall hooks via dispatcher")
    b = s.index("    ksu_setuid_hook_init();", a)
    new_mid = """#ifdef __aarch64__
    ksu_syscall_table_hook(__NR_setresuid, ksu_direct_setresuid, NULL);
    ksu_syscall_table_hook(__NR_execve, ksu_direct_execve, NULL);
    ksu_syscall_table_hook(__NR_execveat, ksu_direct_execveat, NULL);
    ksu_syscall_table_hook(__NR_newfstatat, ksu_direct_newfstatat, NULL);
    ksu_syscall_table_hook(__NR_faccessat, ksu_direct_faccessat, NULL);
    ksu_mark_running_process_locked();
#else
    ksu_register_syscall_hook(__NR_setresuid, ksu_hook_setresuid);
    ksu_register_syscall_hook(__NR_execve, ksu_hook_execve);
    ksu_register_syscall_hook(__NR_execveat, ksu_hook_execveat);
    ksu_register_syscall_hook(__NR_newfstatat, ksu_hook_newfstatat);
    ksu_register_syscall_hook(__NR_faccessat, ksu_hook_faccessat);
#ifdef CONFIG_HAVE_SYSCALL_TRACEPOINTS
    ret = register_trace_prio_sys_enter(ksu_sys_enter_handler, NULL, INT_MIN);
    if (ret) {
        pr_err("hook_manager: failed to register sys_enter tracepoint: %d\\n", ret);
    } else {
        pr_info("hook_manager: sys_enter tracepoint registered\\n");
    }
#endif
#endif

"""
    s = s[:a] + new_mid + s[b:]
    a = s.index("void __exit ksu_syscall_hook_manager_exit(void)")
    tail_end = s.index("\n}\n", a) + 3
    full_exit = """void __exit ksu_syscall_hook_manager_exit(void)
{
#ifdef __aarch64__
    ksu_syscall_table_unhook(__NR_setresuid);
    ksu_syscall_table_unhook(__NR_execve);
    ksu_syscall_table_unhook(__NR_execveat);
    ksu_syscall_table_unhook(__NR_newfstatat);
    ksu_syscall_table_unhook(__NR_faccessat);
    ksu_syscall_hook_exit();
#else
#ifdef CONFIG_HAVE_SYSCALL_TRACEPOINTS
    unregister_trace_sys_enter(ksu_sys_enter_handler, NULL);
    tracepoint_synchronize_unregister();
#endif
    ksu_unregister_syscall_hook(__NR_setresuid);
    ksu_unregister_syscall_hook(__NR_execve);
    ksu_unregister_syscall_hook(__NR_execveat);
    ksu_unregister_syscall_hook(__NR_newfstatat);
    ksu_unregister_syscall_hook(__NR_faccessat);
    ksu_syscall_hook_exit();
#endif
    ksu_sucompat_exit();
    ksu_setuid_hook_exit();
}
"""
    s = s[:a] + full_exit + s[tail_end:]
    return s
edit("hook/syscall_hook_manager.c", fmanager)

# 4.19 UAPI has no clone3/clone_args; disable the 5.x preinit runner blob.
def fpreinit(s):
    s = s.replace("kernelsu-objs += preinit/preinit.o", "# preinit disabled on 4.19\n# kernelsu-objs += preinit/preinit.o")
    s = s.replace("kernelsu-objs += preinit/blob.o", "# kernelsu-objs += preinit/blob.o")
    s += "\nccflags-y += -DKSU_NO_PREINIT\n"
    return s
edit("Kbuild", fpreinit, must_change=False)
PY

cd "$K"
make -k O="$O" ARCH=arm64 CC=clang LD=ld.lld CLANG_TRIPLE=aarch64-linux-gnu- CROSS_COMPILE=/usr/bin/aarch64-linux-gnu- M="$KS/kernel" CONFIG_KSU=m KERNELRELEASE=4.19.157-perf+ modules -j$(nproc) > /tmp/ksu_build_v3.log 2>&1 || true
echo "=== ERRORS ==="
grep -E 'error:|fatal error:|Error [0-9]|undefined reference' /tmp/ksu_build_v3.log | head -60
echo "=== KO CHECK ==="
ls -la "$KS/kernel/kernelsu.ko" 2>&1 || true
if [ -f "$KS/kernel/kernelsu.ko" ]; then
  readelf -sW "$KS/kernel/kernelsu.ko" | awk '$7 == "UND" && $8 != "" {print $8}' | sort -u > /tmp/ksu_und.txt
  echo "UND count: $(wc -l < /tmp/ksu_und.txt)"
  python3 - <<'PY'
import struct, subprocess
# Load kallsyms names from kptools dump via file read (mounted /mnt/c)
names = set()
for line in open(__import__("os").environ.get("KALLSYMS_DUMP", "kallsyms_dump.out"), errors="ignore"):
    p = line.split()
    if len(p) == 3:
        try:
            int(p[0], 16)
            names.add(p[2])
        except Exception:
            pass
und = [l.strip() for l in open("/tmp/ksu_und.txt") if l.strip()]
missing = [u for u in und if u not in names]
print("UND total:", len(und), "not in kallsyms:", len(missing))
print("MISSING SYMBOLS:", missing)
PY
fi
