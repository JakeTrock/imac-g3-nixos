/*
 * pmac-boot.c — Minimal standalone IEEE-1275 Open Firmware Linux ELF32 loader
 * for New World PowerMacs (iMac G3 DV PowerMac2,1 BootROM 3.2.4f1 & QEMU mac99).
 *
 * NOTE: On Apple New World Open Firmware 3.x, phandles and ihandles live above
 * 0xff800000 (>= 0x80000000), so NEVER test handles with signed `<= 0`!
 * Valid handles are any value other than 0 and 0xffffffffU.
 */
#include <stdint.h>
#include <stddef.h>

typedef uint32_t cell_t;
#define PROM_ERROR ((cell_t)0xffffffffU)
typedef int (*prom_entry_t)(void *);

static prom_entry_t prom;
static cell_t stdout_ih;
static cell_t chosen_ph;

struct prom_args {
  cell_t service;
  cell_t nargs;
  cell_t nret;
  cell_t args[10];
};

static cell_t call_prom(const char *service, int nargs, int nret, ...) {
  struct prom_args pa;
  pa.service = (cell_t)(uintptr_t)service;
  pa.nargs = (cell_t)nargs;
  pa.nret = (cell_t)nret;
  __builtin_va_list ap;
  __builtin_va_start(ap, nret);
  for (int i = 0; i < nargs; i++)
    pa.args[i] = __builtin_va_arg(ap, cell_t);
  for (int i = 0; i < nret; i++)
    pa.args[nargs + i] = 0;
  __builtin_va_end(ap);
  if (prom(&pa) < 0)
    return PROM_ERROR;
  return (nret > 0) ? pa.args[nargs] : 0;
}

static size_t slen(const char *s) {
  size_t n = 0;
  while (s[n]) n++;
  return n;
}

static void puts_of(const char *s) {
  if (stdout_ih != 0 && stdout_ih != PROM_ERROR)
    call_prom("write", 3, 1, stdout_ih, (cell_t)(uintptr_t)s, (cell_t)slen(s));
}

static void puthex(uint32_t v) {
  char buf[11] = "0x00000000";
  const char *h = "0123456789abcdef";
  for (int i = 9; i >= 2; i--) {
    buf[i] = h[v & 0xf];
    v >>= 4;
  }
  puts_of(buf);
}

static void mcopy(void *dst, const void *src, size_t n) {
  uint8_t *d = dst;
  const uint8_t *s = src;
  if ((((uintptr_t)d | (uintptr_t)s) & 3) == 0) {
    uint32_t *dw = (uint32_t *)d;
    const uint32_t *sw = (const uint32_t *)s;
    size_t words = n >> 2;
    for (size_t i = 0; i < words; i++) dw[i] = sw[i];
    d += words << 2;
    s += words << 2;
    n &= 3;
  }
  for (size_t i = 0; i < n; i++) d[i] = s[i];
}

static void mzero(void *dst, size_t n) {
  uint8_t *d = dst;
  while (((uintptr_t)d & 3) && n) { *d++ = 0; n--; }
  uint32_t *dw = (uint32_t *)d;
  size_t words = n >> 2;
  for (size_t i = 0; i < words; i++) dw[i] = 0;
  d += words << 2;
  n &= 3;
  for (size_t i = 0; i < n; i++) d[i] = 0;
}

static void sync_caches(uintptr_t start, size_t size) {
  uintptr_t end = start + size;
  for (uintptr_t p = start & ~31UL; p < end; p += 32)
    __asm__ volatile("dcbst 0,%0" :: "r"(p) : "memory");
  __asm__ volatile("sync" ::: "memory");
  for (uintptr_t p = start & ~31UL; p < end; p += 32)
    __asm__ volatile("icbi 0,%0" :: "r"(p) : "memory");
  __asm__ volatile("sync; isync" ::: "memory");
}

static uintptr_t claim_range(uintptr_t min_addr, size_t size, size_t align) {
  for (uintptr_t addr = min_addr; addr + size <= 0x18000000UL; addr += align) {
    cell_t res = call_prom("claim", 3, 1, (cell_t)addr, (cell_t)size, (cell_t)0);
    if (res != PROM_ERROR && (uintptr_t)res == addr)
      return addr;
  }
  return 0;
}

static int read_full_file(const char *devprefix, const char *devsuffix, const char *relpath,
                          uint8_t *dst, size_t max_sz, size_t *out_sz) {
  static char full[256];
  size_t p = 0;
  for (size_t i = 0; devprefix[i] && p + 2 < sizeof(full); i++)
    full[p++] = devprefix[i];
  const char *rp = (devsuffix[0] && relpath[0] == '\\') ? (relpath + 1) : relpath;
  for (size_t i = 0; rp[i] && p + 2 < sizeof(full); i++)
    full[p++] = rp[i];
  for (size_t i = 0; devsuffix[i] && p + 1 < sizeof(full); i++)
    full[p++] = devsuffix[i];
  full[p] = '\0';

  puts_of("[pmac-boot] open ");
  puts_of(full);
  puts_of(" ... ");

  cell_t ih = call_prom("open", 1, 1, (cell_t)(uintptr_t)full);
  if (ih == 0 || ih == PROM_ERROR) {
    puts_of("OPEN_ERR ih=");
    puthex(ih);
    puts_of("\r\n");
    return -1;
  }

  size_t total = 0;
  while (total < max_sz) {
    size_t chunk = max_sz - total;
    if (chunk > 0x100000UL) chunk = 0x100000UL;
    cell_t got_c = call_prom("read", 3, 1, ih, (cell_t)(uintptr_t)(dst + total), (cell_t)chunk);
    int32_t got = (int32_t)got_c;
    if (got <= 0)
      break;
    total += (size_t)got;
  }
  call_prom("close", 1, 0, ih);
  puthex((uint32_t)total);
  puts_of(" bytes\r\n");
  *out_sz = total;
  return (total > 0) ? 0 : -1;
}

static char devprefix[192];
static char devsuffix[64];

static void fail_fallback(const char *msg) {
  puts_of("\r\n[pmac-boot] ERROR: ");
  puts_of(msg);
  if (devprefix[0]) {
    static char fb_cmd[128];
    size_t fb_sz = 0;
    mzero(fb_cmd, sizeof(fb_cmd));
    if (read_full_file(devprefix, devsuffix, "\\grub\\fallback.txt", (uint8_t *)fb_cmd, sizeof(fb_cmd) - 1, &fb_sz) == 0) {
      while (fb_sz > 0 && (fb_cmd[fb_sz - 1] == '\n' || fb_cmd[fb_sz - 1] == '\r' || fb_cmd[fb_sz - 1] == ' '))
        fb_cmd[--fb_sz] = '\0';
      if (fb_sz > 0) {
        puts_of("[pmac-boot] Falling back to preserved Mac OS (");
        puts_of(fb_cmd);
        puts_of(")...\r\n");
        call_prom("interpret", 1, 1, (cell_t)(uintptr_t)fb_cmd);
      }
    }
  }
  puts_of("\r\n[pmac-boot] Entering Open Firmware prompt (hold Option on reboot for boot picker)...\r\n");
  call_prom("enter", 0, 0);
  call_prom("exit", 0, 0);
  for (;;) {}
}

struct elf32_ehdr {
  uint8_t  e_ident[16];
  uint16_t e_type, e_machine;
  uint32_t e_version, e_entry, e_phoff, e_shoff, e_flags;
  uint16_t e_ehsize, e_phentsize, e_phnum, e_shentsize, e_shnum, e_shstrndx;
};

struct elf32_phdr {
  uint32_t p_type, p_offset, p_vaddr, p_paddr, p_filesz, p_memsz, p_flags, p_align;
};

void _start_c(unsigned long r3, unsigned long r4, prom_entry_t r5) {
  (void)r3; (void)r4;
  prom = r5;
  chosen_ph = call_prom("finddevice", 1, 1, (cell_t)(uintptr_t)"/chosen");
  call_prom("getprop", 4, 1, chosen_ph, (cell_t)(uintptr_t)"stdout",
            (cell_t)(uintptr_t)&stdout_ih, (cell_t)sizeof(stdout_ih));

  puts_of("\r\n=== [pmac-boot] NixOS 25.11 IEEE-1275 Direct Loader ===\r\n");

  static char bootpath[256];
  mzero(bootpath, sizeof(bootpath));
  call_prom("getprop", 4, 1, chosen_ph, (cell_t)(uintptr_t)"bootpath",
            (cell_t)(uintptr_t)bootpath, (cell_t)(sizeof(bootpath) - 1));
  puts_of("[pmac-boot] bootpath=");
  puts_of(bootpath);
  puts_of("\r\n");

  mzero(devprefix, sizeof(devprefix));
  mzero(devsuffix, sizeof(devsuffix));
  int comma1 = -1, comma2 = -1;
  for (int i = 0; bootpath[i]; i++) {
    if (bootpath[i] == ',') {
      if (comma1 < 0) comma1 = i;
      else { comma2 = i; break; }
    }
  }
  if (comma1 <= 0 || (size_t)(comma1 + 2) >= sizeof(devprefix))
    fail_fallback("Could not parse device prefix from /chosen/bootpath");
  for (int i = 0; i <= comma1; i++)
    devprefix[i] = bootpath[i];
  devprefix[comma1 + 1] = '\0';
  if (comma2 > comma1) {
    size_t sp = 0;
    for (int i = comma2; bootpath[i] && sp + 1 < sizeof(devsuffix); i++)
      devsuffix[sp++] = bootpath[i];
    devsuffix[sp] = '\0';
  }

  /* 1. Read \grub\cmdline.txt */
  static char cmdline[1024];
  mzero(cmdline, sizeof(cmdline));
  size_t cmd_sz = 0;
  if (read_full_file(devprefix, devsuffix, "\\grub\\cmdline.txt", (uint8_t *)cmdline, sizeof(cmdline) - 1, &cmd_sz) < 0)
    fail_fallback("Failed to read \\grub\\cmdline.txt");
  while (cmd_sz > 0 && (cmdline[cmd_sz - 1] == '\n' || cmdline[cmd_sz - 1] == '\r' || cmdline[cmd_sz - 1] == ' '))
    cmdline[--cmd_sz] = '\0';
  cmdline[cmd_sz] = '\0';

  /* 2. Claim scratch + target regions well above OF (0..1.5M), load-base (8M), and pmac-boot (12M) */
  size_t raw_kmax = 30 * 1024 * 1024;
  uintptr_t raw_kbuf = claim_range(0x06000000UL, raw_kmax, 0x00100000UL); /* 96 MiB scratch */
  if (!raw_kbuf)
    fail_fallback("Failed to claim 30 MiB scratch buffer at >=96 MiB");

  size_t raw_ksz = 0;
  if (read_full_file(devprefix, devsuffix, "\\grub\\vmlinux", (uint8_t *)raw_kbuf, raw_kmax, &raw_ksz) < 0)
    fail_fallback("Failed to read \\grub\\vmlinux");

  const struct elf32_ehdr *eh = (const struct elf32_ehdr *)raw_kbuf;
  if (eh->e_ident[0] != 0x7f || eh->e_ident[1] != 'E' || eh->e_ident[2] != 'L' || eh->e_ident[3] != 'F')
    fail_fallback("vmlinux is not an ELF32 binary");
  uint32_t raw_entry = eh->e_entry;

  uint32_t min_p = 0xffffffffU, max_p = 0;
  for (uint16_t i = 0; i < eh->e_phnum; i++) {
    const struct elf32_phdr *ph = (const struct elf32_phdr *)(raw_kbuf + eh->e_phoff + i * eh->e_phentsize);
    if (ph->p_type != 1) continue;
    uint32_t p = ph->p_vaddr & ~0xc0000000UL;
    if (p < min_p) min_p = p;
    if (p + ph->p_memsz > max_p) max_p = p + ph->p_memsz;
  }
  size_t k_memsz = (max_p - min_p) + 0x00200000UL;
  uintptr_t k_load = claim_range(0x02000000UL, k_memsz, 0x01000000UL); /* 16 MiB aligned >= 32 MiB */
  if (!k_load)
    fail_fallback("Failed to claim memory for vmlinux at >=32 MiB");

  mzero((void *)k_load, k_memsz);
  for (uint16_t i = 0; i < eh->e_phnum; i++) {
    const struct elf32_phdr *ph = (const struct elf32_phdr *)(raw_kbuf + eh->e_phoff + i * eh->e_phentsize);
    if (ph->p_type != 1) continue;
    uint32_t off = (ph->p_vaddr & ~0xc0000000UL) - min_p;
    mcopy((void *)(k_load + off), (const void *)(raw_kbuf + ph->p_offset), ph->p_filesz);
  }
  call_prom("release", 2, 0, (cell_t)raw_kbuf, (cell_t)raw_kmax);

  /* 3. Claim & load \grub\initrd above vmlinux */
  size_t initrd_max = 24 * 1024 * 1024;
  uintptr_t initrd_base = claim_range((k_load + k_memsz + 0x00400000UL) & ~0x000fffffUL, initrd_max, 0x00100000UL);
  if (!initrd_base)
    fail_fallback("Failed to claim memory for initrd");
  size_t initrd_sz = 0;
  if (read_full_file(devprefix, devsuffix, "\\grub\\initrd", (uint8_t *)initrd_base, initrd_max, &initrd_sz) < 0)
    fail_fallback("Failed to read \\grub\\initrd");

  /* 4. Set /chosen bootargs */
  puts_of("[pmac-boot] cmdline=");
  puts_of(cmdline);
  puts_of("\r\n");
  call_prom("setprop", 4, 1, chosen_ph, (cell_t)(uintptr_t)"bootargs",
            (cell_t)(uintptr_t)cmdline, (cell_t)(cmd_sz + 1));

  uintptr_t k_entry = k_load + ((raw_entry & ~0xc0000000UL) - min_p);
  puts_of("[pmac-boot] Jumping to Linux at ");
  puthex((uint32_t)k_entry);
  puts_of(" initrd=");
  puthex((uint32_t)initrd_base);
  puts_of(" size=");
  puthex((uint32_t)initrd_sz);
  puts_of("\r\n");

  sync_caches(k_load, k_memsz);

  typedef void (*kentry_fn)(unsigned long, unsigned long, prom_entry_t, unsigned long, unsigned long);
  ((kentry_fn)k_entry)((unsigned long)initrd_base, (unsigned long)initrd_sz, prom, 0, 0);
  fail_fallback("Kernel unexpectedly returned");
}

__asm__(
  ".section .text.start,\"ax\"\n"
  ".globl _start\n"
  "_start:\n"
  "  b _start_c\n"
);
