// SPDX-License-Identifier: AGPL-3.0-only
//
// Guest-side compatibility shim for kernels before 5.8. systemd 256+ resolves paths through chase(),
// which needs a mount id in statx results. On these kernels statx does not provide one and proot has no
// name_to_handle_at; systemd then fails with EUNATCH ("Protocol driver not attached") while reading its
// sysusers/tmpfiles configuration. Fill the mount id from the filesystem device number when the kernel
// or proot did not. This is intentionally process-local and only changes statx results that the caller
// explicitly requested.
//
// Built for the distribution's glibc and installed in /etc/ld.so.preload by the rootfs builder.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/stat.h>
#include <sys/syscall.h>

#ifndef STATX_MNT_ID
#define STATX_MNT_ID 0x1000U
#endif
#ifndef STATX_MNT_ID_UNIQUE
#define STATX_MNT_ID_UNIQUE 0x4000U
#endif
#ifndef SYS_statx
#define SYS_statx 291
#endif

static void messagent_fill_mount_id(unsigned int request, struct statx *out) {
  unsigned int wanted = request & (STATX_MNT_ID | STATX_MNT_ID_UNIQUE);
  if (out == NULL || wanted == 0) return;
  if ((out->stx_mask & (STATX_MNT_ID | STATX_MNT_ID_UNIQUE)) != 0) return;
  out->stx_mnt_id =
      (((uint64_t)out->stx_dev_major << 32) | (uint64_t)out->stx_dev_minor) + 1;
  out->stx_mask |= wanted;
}

int statx(int dirfd, const char *pathname, int flags, unsigned int mask,
          struct statx *statxbuf) {
  static int (*next)(int, const char *, int, unsigned int, struct statx *);
  if (next == NULL) next = dlsym(RTLD_NEXT, "statx");
  if (next == NULL) {
    errno = ENOSYS;
    return -1;
  }
  int result = next(dirfd, pathname, flags, mask, statxbuf);
  if (result == 0) messagent_fill_mount_id(mask, statxbuf);
  return result;
}

long syscall(long number, ...) {
  static long (*next)(long, ...);
  va_list args;
  long values[6];

  va_start(args, number);
  for (int i = 0; i < 6; i++) values[i] = va_arg(args, long);
  va_end(args);

  if (next == NULL) next = dlsym(RTLD_NEXT, "syscall");
  long result =
      next(number, values[0], values[1], values[2], values[3], values[4], values[5]);
  if (number == SYS_statx && result == 0) {
    messagent_fill_mount_id((unsigned int)values[3], (struct statx *)values[4]);
  }
  return result;
}
