/*
 * syslinux-mac: installs the bundled SYSLINUX BIOS version onto a FAT partition from macOS.
 *
 * Copyright (C) 2026 USB Image Writer contributors
 * Based on syslinux-4.07/mtools/syslinux.c, Copyright 1998-2008 H. Peter Anvin,
 * Copyright 2010 Intel Corporation.
 *
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation, Inc., 53 Temple Place Ste 330,
 * Boston MA 02111-1307, USA; either version 2 of the License, or
 * (at your option) any later version; incorporated herein by reference.
 *
 * It is linked with the unmodified upstream libinstaller and libfat sources
 * from the matching Syslinux release archive (see vendor/SOURCES.md).
 *
 * Differences from the upstream mtools installer: macOS cannot run mtools, so
 * the app writes LDLINUX.SYS through the mounted FAT volume (content from
 * "emit"), unmounts it, and then runs "install" with the raw device already
 * open on standard input (the descriptor comes from /usr/libexec/authopen or,
 * for tests, a disk image the user owns). The block map, patching and boot
 * sector steps are the same as upstream.
 *
 * Usage:
 *   syslinux-mac emit                  write LDLINUX.SYS content (image + empty ADV) to stdout
 *   syslinux-mac mbr                   write the 440-byte SYSLINUX MBR boot code to stdout
 *   syslinux-mac install BYTE_OFFSET   patch LDLINUX.SYS and the FAT boot sector; stdin = device (O_RDWR)
 */
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <sys/types.h>

#include "syslinux.h"
#include "syslxint.h"
#include "syslxfs.h"
#include "setadv.h"
#include "libfat.h"

static off_t partition_offset;

static void die(const char *message)
{
    fprintf(stderr, "syslinux-mac: %s\n", message);
    exit(1);
}

static void die_errno(const char *what)
{
    fprintf(stderr, "syslinux-mac: %s: %s\n", what, strerror(errno));
    exit(1);
}

static void read_at(int fd, void *buf, size_t count, off_t offset)
{
    size_t done = 0;
    while (done < count) {
        ssize_t n = pread(fd, (char *)buf + done, count - done, offset + done);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            die_errno("read");
        done += n;
    }
}

static void write_at(int fd, const void *buf, size_t count, off_t offset)
{
    size_t done = 0;
    while (done < count) {
        ssize_t n = pwrite(fd, (const char *)buf + done, count - done, offset + done);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            die_errno("write");
        done += n;
    }
}

static void write_all(int fd, const void *buf, size_t count)
{
    size_t done = 0;
    while (done < count) {
        ssize_t n = write(fd, (const char *)buf + done, count - done);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            die_errno("write");
        done += n;
    }
}

/* libfat reads whole sectors relative to the start of the partition. */
static int fat_read(intptr_t fd, void *buf, size_t secsize, libfat_sector_t sector)
{
    read_at((int)fd, buf, secsize, partition_offset + ((off_t)sector << SECTOR_SHIFT));
    return (int)secsize;
}

static int install(int fd)
{
    static unsigned char sectbuf[SECTOR_SIZE];
    unsigned char filesect[SECTOR_SIZE];
    const char *err;
    struct libfat_filesystem *fs;
    libfat_sector_t s, *sectors;
    int32_t cluster;
    int ldlinux_sectors, nsectors = 0, patched, patch_sectors, i;

    read_at(fd, sectbuf, SECTOR_SIZE, partition_offset);
    if ((err = syslinux_check_bootsect(sectbuf, NULL)))
        die(err);

    /* Block map of LDLINUX.SYS in the root directory */
    ldlinux_sectors = (syslinux_ldlinux_len + 2 * ADV_SIZE + SECTOR_SIZE - 1) >> SECTOR_SHIFT;
    sectors = calloc(ldlinux_sectors, sizeof *sectors);
    if (!sectors)
        die("out of memory");
    fs = libfat_open(fat_read, fd);
    if (!fs)
        die("cannot read the FAT file system");
    cluster = libfat_searchdir(fs, 0, "LDLINUX SYS", NULL);
    if (cluster <= 0)
        die("LDLINUX.SYS not found in the root directory");
    s = libfat_clustertosector(fs, cluster);
    while (s && nsectors < ldlinux_sectors) {
        sectors[nsectors++] = s;
        s = libfat_nextsector(fs, s);
    }
    libfat_close(fs);
    if (nsectors < ldlinux_sectors)
        die("LDLINUX.SYS is shorter than expected");

    /* The file on disk must be exactly what "emit" produced before we patch it */
    read_at(fd, filesect, SECTOR_SIZE, partition_offset + ((off_t)sectors[0] << SECTOR_SHIFT));
    if (memcmp(filesect, syslinux_ldlinux, SECTOR_SIZE))
        die("LDLINUX.SYS content does not match SYSLINUX " SYSLINUX_VERSION);

    patched = syslinux_patch(sectors, nsectors, 0, 0, NULL, NULL);
    if (patched < 0)
        die("LDLINUX.SYS is too small");
    patch_sectors = (patched + SECTOR_SIZE - 1) >> SECTOR_SHIFT;
    for (i = 0; i < patch_sectors; i++)
        write_at(fd, syslinux_ldlinux + i * SECTOR_SIZE, SECTOR_SIZE,
                 partition_offset + ((off_t)sectors[i] << SECTOR_SHIFT));

    /* Boot sector: keep the BPB, replace the boot code */
    read_at(fd, sectbuf, SECTOR_SIZE, partition_offset);
    syslinux_make_bootsect(sectbuf, VFAT);
    write_at(fd, sectbuf, SECTOR_SIZE, partition_offset);

    if (fsync(fd) < 0)
        die_errno("fsync");
    printf("installed SYSLINUX " SYSLINUX_VERSION ": %d sectors mapped, first sector %llu\n",
           nsectors, (unsigned long long)sectors[0]);
    free(sectors);
    return 0;
}

int main(int argc, char *argv[])
{
    if (argc == 2 && !strcmp(argv[1], "emit")) {
        syslinux_reset_adv(syslinux_adv);
        write_all(1, syslinux_ldlinux, syslinux_ldlinux_len);
        write_all(1, syslinux_adv, 2 * ADV_SIZE);
        return 0;
    }
    if (argc == 2 && !strcmp(argv[1], "mbr")) {
        write_all(1, syslinux_mbr, syslinux_mbr_len);
        return 0;
    }
    if (argc == 3 && !strcmp(argv[1], "install")) {
        char *end;
        long long offset = strtoll(argv[2], &end, 10);
        if (*end || offset < 0 || offset % SECTOR_SIZE)
            die("invalid partition offset");
        partition_offset = (off_t)offset;
        return install(0);
    }
    fprintf(stderr, "usage: %s emit | mbr | install BYTE_OFFSET  (install: device on stdin)\n", argv[0]);
    return 2;
}
