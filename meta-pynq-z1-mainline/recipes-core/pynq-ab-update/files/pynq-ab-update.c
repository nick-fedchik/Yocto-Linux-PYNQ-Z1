// SPDX-License-Identifier: MIT
/*
 * Atomic A/B slot manager and updater for PYNQ-Z1 SD Verified Boot.
 *
 * Subcommands:
 *   pynq-ab-update status
 *   pynq-ab-update install <rootfs.ext4> <signed-image.ub>
 *   pynq-ab-update commit
 *   pynq-ab-update rollback
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fs.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

#define BOOT_DEV   "/dev/mmcblk0p1"
#define SLOTA_DEV  "/dev/mmcblk0p2"
#define SLOTB_DEV  "/dev/mmcblk0p3"
#define BOOT_MNT   "/run/pynq-ab-boot"
#define CHUNK_SZ   (1024 * 1024)

struct uenv_state {
    char ethaddr[64];
    char active_slot;
    char try_slot;
};

static char detect_booted_slot(void)
{
    char cmdline[1024];
    int fd = open("/proc/cmdline", O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        perror("open /proc/cmdline");
        exit(1);
    }
    ssize_t n = read(fd, cmdline, sizeof(cmdline) - 1);
    close(fd);
    if (n <= 0) {
        fprintf(stderr, "Empty /proc/cmdline\n");
        exit(1);
    }
    cmdline[n] = '\0';
    if (strstr(cmdline, "root=/dev/mmcblk0p2") != NULL)
        return 'a';
    if (strstr(cmdline, "root=/dev/mmcblk0p3") != NULL)
        return 'b';
    fprintf(stderr, "Unsupported root= in /proc/cmdline: %s", cmdline);
    exit(1);
}

static void parse_uenv(const char *path, struct uenv_state *st)
{
    memset(st, 0, sizeof(*st));
    st->active_slot = 'a';
    st->try_slot = '\0';

    FILE *fp = fopen(path, "re");
    if (!fp)
        return;

    char line[256];
    while (fgets(line, sizeof(line), fp) != NULL) {
        size_t len = strcspn(line, "\r\n");
        line[len] = '\0';
        if (strncmp(line, "board_ethaddr=", 14) == 0) {
            snprintf(st->ethaddr, sizeof(st->ethaddr), "%s", line + 14);
        } else if (strncmp(line, "active_slot=", 12) == 0) {
            if (line[12] == 'a' || line[12] == 'b')
                st->active_slot = line[12];
        } else if (strncmp(line, "try_slot=", 9) == 0) {
            if (line[9] == 'a' || line[9] == 'b')
                st->try_slot = line[9];
        }
    }
    fclose(fp);
}

static void write_uenv_atomic(const char *mnt_dir, const struct uenv_state *st)
{
    char tmp_path[256], dst_path[256], buf[256];
    snprintf(tmp_path, sizeof(tmp_path), "%s/uEnv.txt.tmp", mnt_dir);
    snprintf(dst_path, sizeof(dst_path), "%s/uEnv.txt", mnt_dir);

    int n = 0;
    if (st->ethaddr[0] != '\0')
        n += snprintf(buf + n, sizeof(buf) - (size_t)n, "board_ethaddr=%s\n", st->ethaddr);
    n += snprintf(buf + n, sizeof(buf) - (size_t)n, "active_slot=%c\n", st->active_slot);
    if (st->try_slot == 'a' || st->try_slot == 'b')
        n += snprintf(buf + n, sizeof(buf) - (size_t)n, "try_slot=%c\n", st->try_slot);

    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) {
        perror("open uEnv.txt.tmp");
        exit(1);
    }
    if (write(fd, buf, (size_t)n) != n || fsync(fd) != 0) {
        perror("write/fsync uEnv.txt.tmp");
        close(fd);
        exit(1);
    }
    close(fd);

    if (rename(tmp_path, dst_path) != 0) {
        perror("rename uEnv.txt");
        exit(1);
    }
    int dfd = open(mnt_dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dfd >= 0) {
        fsync(dfd);
        close(dfd);
    }
}

static void mount_boot(int rw)
{
    if (mkdir(BOOT_MNT, 0700) != 0 && errno != EEXIST) {
        perror("mkdir " BOOT_MNT);
        exit(1);
    }

    FILE *fp = fopen("/proc/mounts", "re");
    if (fp) {
        char dev[128], mnt[256], fstype[64], opts[256];
        while (fscanf(fp, "%127s %255s %63s %255s %*d %*d", dev, mnt, fstype, opts) == 4) {
            if (strcmp(dev, BOOT_DEV) == 0) {
                fclose(fp);
                if (rw && strncmp(opts, "ro,", 3) == 0) {
                    if (mount(BOOT_DEV, mnt, NULL, MS_REMOUNT, NULL) != 0) {
                        perror("remount rw " BOOT_DEV);
                        exit(1);
                    }
                }
                if (mount(mnt, BOOT_MNT, NULL, MS_BIND, NULL) != 0) {
                    perror("bind mount " BOOT_MNT);
                    exit(1);
                }
                return;
            }
        }
        fclose(fp);
    }

    unsigned long flags = MS_NOEXEC | MS_NOSUID | MS_NODEV | (rw ? 0UL : MS_RDONLY);
    if (mount(BOOT_DEV, BOOT_MNT, "vfat", flags, NULL) != 0) {
        perror("mount " BOOT_DEV);
        exit(1);
    }
}

static void umount_boot(void)
{
    sync();
    if (umount(BOOT_MNT) != 0) {
        perror("umount " BOOT_MNT);
        exit(1);
    }
}

static void validate_ext4_and_fit(int ext4_fd, uint64_t ext4_sz, int fit_fd, uint64_t fit_sz, uint64_t part_sz)
{
    uint8_t sb[2];
    if (ext4_sz < 2048 || ext4_sz > part_sz) {
        fprintf(stderr, "Invalid ext4 size %llu (partition %llu)\n",
                (unsigned long long)ext4_sz, (unsigned long long)part_sz);
        exit(1);
    }
    if (pread(ext4_fd, sb, 2, 0x438) != 2 || sb[0] != 0x53 || sb[1] != 0xEF) {
        fprintf(stderr, "Input rootfs image is missing ext4 magic (0xEF53)\n");
        exit(1);
    }

    if (fit_sz < 4096 || fit_sz > (32ULL * 1024ULL * 1024ULL)) {
        fprintf(stderr, "Invalid FIT image size %llu\n", (unsigned long long)fit_sz);
        exit(1);
    }
    uint8_t *fit_buf = malloc((size_t)fit_sz);
    if (!fit_buf) {
        perror("malloc fit_buf");
        exit(1);
    }
    if (pread(fit_fd, fit_buf, (size_t)fit_sz, 0) != (ssize_t)fit_sz) {
        perror("pread fit");
        free(fit_buf);
        exit(1);
    }
    if (fit_buf[0] != 0xD0 || fit_buf[1] != 0x0D || fit_buf[2] != 0xFE || fit_buf[3] != 0xED) {
        fprintf(stderr, "Input FIT image is missing FDT magic (0xD00DFEED)\n");
        free(fit_buf);
        exit(1);
    }
    if (memmem(fit_buf, (size_t)fit_sz, "sha256,rsa2048", 14) == NULL) {
        fprintf(stderr, "Refusing unsigned FIT image (missing sha256,rsa2048 signature)\n");
        free(fit_buf);
        exit(1);
    }
    free(fit_buf);
}

static void copy_and_verify_stream(int src_fd, uint64_t sz, int dst_fd, int is_blk, const char *label)
{
    uint8_t *buf_a = malloc(CHUNK_SZ);
    uint8_t *buf_b = malloc(CHUNK_SZ);
    if (!buf_a || !buf_b) {
        perror("malloc");
        exit(1);
    }

    uint64_t off = 0;
    while (off < sz) {
        size_t chunk = (sz - off > CHUNK_SZ) ? CHUNK_SZ : (size_t)(sz - off);
        if (pread(src_fd, buf_a, chunk, (off_t)off) != (ssize_t)chunk) {
            perror("pread src");
            exit(1);
        }
        if (pwrite(dst_fd, buf_a, chunk, (off_t)off) != (ssize_t)chunk) {
            perror("pwrite dst");
            exit(1);
        }
        off += chunk;
    }
    if (fsync(dst_fd) != 0) {
        perror("fsync dst");
        exit(1);
    }
    if (is_blk) {
        (void)ioctl(dst_fd, BLKFLSBUF, 0);
    }
    (void)posix_fadvise(dst_fd, 0, 0, POSIX_FADV_DONTNEED);

    off = 0;
    while (off < sz) {
        size_t chunk = (sz - off > CHUNK_SZ) ? CHUNK_SZ : (size_t)(sz - off);
        if (pread(src_fd, buf_a, chunk, (off_t)off) != (ssize_t)chunk ||
            pread(dst_fd, buf_b, chunk, (off_t)off) != (ssize_t)chunk) {
            perror("pread verify");
            exit(1);
        }
        if (memcmp(buf_a, buf_b, chunk) != 0) {
            fprintf(stderr, "Read-back verification mismatch on %s at offset %llu!\n",
                    label, (unsigned long long)off);
            exit(1);
        }
        off += chunk;
    }
    free(buf_a);
    free(buf_b);
}

static int slot_target_is_bootable(const char *blk_dev, const char *fit_path)
{
    uint8_t sb[2];
    int pfd = open(blk_dev, O_RDONLY | O_CLOEXEC);
    if (pfd < 0)
        return 0;
    int ok_ext4 = (pread(pfd, sb, 2, 0x438) == 2 && sb[0] == 0x53 && sb[1] == 0xEF);
    close(pfd);
    if (!ok_ext4)
        return 0;

    uint8_t hdr[4];
    int ffd = open(fit_path, O_RDONLY | O_CLOEXEC);
    if (ffd < 0)
        return 0;
    int ok_fit = (pread(ffd, hdr, 4, 0) == 4 &&
                  hdr[0] == 0xD0 && hdr[1] == 0x0D && hdr[2] == 0xFE && hdr[3] == 0xED);
    close(ffd);
    return ok_fit;
}

int main(int argc, char **argv)
{
    if (geteuid() != 0) {
        fprintf(stderr, "pynq-ab-update must run as root (via sudo)\n");
        return 1;
    }
    if (argc < 2) {
        fprintf(stderr, "Usage: %s {status|install <rootfs.ext4> <image.ub>|commit|rollback}\n", argv[0]);
        return 2;
    }

    char booted = detect_booted_slot();
    char inactive = (booted == 'a') ? 'b' : 'a';
    const char *inactive_dev = (inactive == 'b') ? SLOTB_DEV : SLOTA_DEV;

    if (strcmp(argv[1], "status") == 0) {
        struct uenv_state st;
        mount_boot(0);
        parse_uenv(BOOT_MNT "/uEnv.txt", &st);
        umount_boot();
        printf("booted_slot=%c inactive_slot=%c active_slot=%c try_slot=%s\n",
               booted, inactive, st.active_slot,
               st.try_slot ? (st.try_slot == 'a' ? "a" : "b") : "none");
        return 0;
    }

    if (strcmp(argv[1], "install") == 0) {
        if (argc != 4) {
            fprintf(stderr, "Usage: %s install <rootfs.ext4> <signed-image.ub>\n", argv[0]);
            return 2;
        }
        int efd = open(argv[2], O_RDONLY | O_CLOEXEC);
        int ffd = open(argv[3], O_RDONLY | O_CLOEXEC);
        if (efd < 0 || ffd < 0) {
            perror("open update inputs");
            return 1;
        }
        struct stat est, fst;
        if (fstat(efd, &est) != 0 || fstat(ffd, &fst) != 0 ||
            !S_ISREG(est.st_mode) || !S_ISREG(fst.st_mode)) {
            fprintf(stderr, "Update inputs must be regular files\n");
            return 1;
        }

        mount_boot(0);
        struct uenv_state pre_st;
        parse_uenv(BOOT_MNT "/uEnv.txt", &pre_st);
        umount_boot();
        if (pre_st.try_slot != '\0' || pre_st.active_slot != booted) {
            fprintf(stderr, "Refusing install while try_slot=%c or active_slot=%c != booted_slot=%c (run commit or rollback first)\n",
                    pre_st.try_slot ? pre_st.try_slot : '-', pre_st.active_slot, booted);
            return 1;
        }

        int pfd = open(inactive_dev, O_RDWR | O_CLOEXEC);
        if (pfd < 0) {
            perror(inactive_dev);
            return 1;
        }
        uint64_t part_sz = 0;
        if (ioctl(pfd, BLKGETSIZE64, &part_sz) != 0) {
            perror("BLKGETSIZE64");
            return 1;
        }

        validate_ext4_and_fit(efd, (uint64_t)est.st_size, ffd, (uint64_t)fst.st_size, part_sz);
        copy_and_verify_stream(efd, (uint64_t)est.st_size, pfd, 1, inactive_dev);
        close(pfd);
        close(efd);

        mount_boot(1);
        struct uenv_state st;
        parse_uenv(BOOT_MNT "/uEnv.txt", &st);

        char fit_tmp[256], fit_dst[256];
        snprintf(fit_tmp, sizeof(fit_tmp), "%s/image_%c.ub.tmp", BOOT_MNT, inactive);
        snprintf(fit_dst, sizeof(fit_dst), "%s/image_%c.ub", BOOT_MNT, inactive);
        int bfd = open(fit_tmp, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (bfd < 0) {
            perror(fit_tmp);
            umount_boot();
            return 1;
        }
        copy_and_verify_stream(ffd, (uint64_t)fst.st_size, bfd, 0, fit_tmp);
        close(bfd);
        close(ffd);
        if (rename(fit_tmp, fit_dst) != 0) {
            perror("rename FIT");
            umount_boot();
            return 1;
        }

        st.active_slot = booted;
        st.try_slot = inactive;
        write_uenv_atomic(BOOT_MNT, &st);
        umount_boot();
        printf("Staged verified update into slot %c (%s + image_%c.ub); reboot to trial-boot\n",
               inactive, inactive_dev, inactive);
        return 0;
    }

    if (strcmp(argv[1], "commit") == 0) {
        mount_boot(1);
        struct uenv_state st;
        parse_uenv(BOOT_MNT "/uEnv.txt", &st);
        if (st.try_slot != '\0' && st.try_slot != booted) {
            umount_boot();
            fprintf(stderr, "Cannot commit: booted_slot=%c does not match pending try_slot=%c\n",
                    booted, st.try_slot);
            return 1;
        }
        st.active_slot = booted;
        st.try_slot = '\0';
        write_uenv_atomic(BOOT_MNT, &st);
        umount_boot();
        printf("Committed slot %c as active_slot\n", booted);
        return 0;
    }

    if (strcmp(argv[1], "rollback") == 0) {
        mount_boot(1);
        struct uenv_state st;
        parse_uenv(BOOT_MNT "/uEnv.txt", &st);
        if (st.try_slot != '\0' && booted == st.active_slot) {
            char cleared = st.try_slot;
            st.try_slot = '\0';
            write_uenv_atomic(BOOT_MNT, &st);
            umount_boot();
            printf("Cleared failed pending try_slot=%c; keeping active_slot=%c\n", cleared, booted);
            return 0;
        }
        char target_fit[256];
        snprintf(target_fit, sizeof(target_fit), "%s/image_%c.ub", BOOT_MNT, inactive);
        if (!slot_target_is_bootable(inactive_dev, target_fit)) {
            umount_boot();
            fprintf(stderr, "Refusing rollback: target slot %c (%s / image_%c.ub) is not provisioned\n",
                    inactive, inactive_dev, inactive);
            return 1;
        }
        st.active_slot = inactive;
        st.try_slot = '\0';
        write_uenv_atomic(BOOT_MNT, &st);
        umount_boot();
        printf("Set active_slot=%c for rollback on next reboot\n", inactive);
        return 0;
    }

    fprintf(stderr, "Unknown subcommand: %s\n", argv[1]);
    return 2;
}
