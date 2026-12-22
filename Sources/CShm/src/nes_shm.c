// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

#include "nes_shm.h"

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <string.h>

static size_t v3_mapped_size(uint32_t width, uint32_t height) {
    uint32_t pitch = nes_shm_aligned_pitch(width);
    size_t raw = nes_shm_header_bytes(NES_SHM_VERSION_V3)
        + 2u * nes_shm_buf_bytes(pitch, height);
    size_t page = (size_t)getpagesize();
    return nes_shm_align_up(raw, page);
}

size_t nes_shm_mapped_size(const nes_shm_t *shm) {
    if (!shm)
        return 0;
    if (shm->version == NES_SHM_VERSION_V3)
        return v3_mapped_size(shm->width, shm->height);
    return nes_shm_total_size(shm->width, shm->height);
}

static nes_shm_t *map_fd(int fd, size_t size, int prot) {
    void *p = mmap(NULL, size, prot, MAP_SHARED, fd, 0);
    close(fd);
    return p == MAP_FAILED ? NULL : (nes_shm_t *)p;
}

static void init_header(nes_shm_t *shm, uint32_t version, uint32_t width,
                        uint32_t height, uint32_t pitch, size_t size) {
    memset(shm, 0, size);
    shm->width = width;
    shm->height = height;
    shm->pitch = pitch;
    shm->version = version;
    nes_shm_store(&shm->front, 0);
    /* magic last: readers treat magic as the "segment ready" flag. The
       segment is already full-sized and dimensioned when it appears. */
    __atomic_store_n(&shm->magic, NES_SHM_MAGIC, __ATOMIC_RELEASE);
}

nes_shm_t *nes_shm_create(const char *path, uint32_t width, uint32_t height) {
    if (!path || width == 0 || width > NES_SHM_MAX_WIDTH ||
        height == 0 || height > NES_SHM_MAX_HEIGHT)
        return NULL;
    size_t size = nes_shm_total_size(width, height);
    unlink(path); /* clear any stale file from a crashed helper */
    /* 0644: readers open the file read-only, and the screensaver plugin may
       run as a different sandbox identity than the writer. */
    int fd = open(path, O_CREAT | O_EXCL | O_RDWR, 0644);
    if (fd < 0)
        return NULL;
    if (ftruncate(fd, (off_t)size) != 0) {
        close(fd);
        unlink(path);
        return NULL;
    }
    nes_shm_t *shm = map_fd(fd, size, PROT_READ | PROT_WRITE);
    if (!shm) {
        unlink(path);
        return NULL;
    }
    init_header(shm, NES_SHM_VERSION, width, height, width * 4u, size);
    return shm;
}

nes_shm_t *nes_shm_open(const char *path) {
    if (!path)
        return NULL;
    /* Read-only: readers never write, and the sandboxed screensaver reader
       could not open the file for writing anyway. */
    int fd = open(path, O_RDONLY);
    if (fd < 0)
        return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(nes_shm_t)) {
        close(fd);
        return NULL;
    }
    size_t mapped = (size_t)st.st_size;
    nes_shm_t *shm = map_fd(fd, mapped, PROT_READ);
    if (!shm)
        return NULL;
    /* >= not ==: accept a file larger than the header claims, refuse one
       too small for its own dimensions. */
    if (__atomic_load_n(&shm->magic, __ATOMIC_ACQUIRE) != NES_SHM_MAGIC ||
        shm->version != NES_SHM_VERSION ||
        shm->width == 0 || shm->width > NES_SHM_MAX_WIDTH ||
        shm->height == 0 || shm->height > NES_SHM_MAX_HEIGHT ||
        shm->pitch != shm->width * 4u ||
        mapped < nes_shm_total_size(shm->width, shm->height)) {
        munmap(shm, mapped);
        return NULL;
    }
    return shm;
}

void nes_shm_close(nes_shm_t *shm, const char *path, int is_creator) {
    if (shm)
        munmap(shm, nes_shm_mapped_size(shm));
    if (is_creator && path)
        unlink(path);
}

nes_shm_t *nes_shm_create_posix(const char *name, uint32_t width, uint32_t height) {
    if (!name || name[0] != '/' ||
        width == 0 || width > NES_SHM_MAX_WIDTH ||
        height == 0 || height > NES_SHM_MAX_HEIGHT)
        return NULL;
    size_t size = v3_mapped_size(width, height);
    shm_unlink(name);
    int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
    if (fd < 0)
        return NULL;
    if (ftruncate(fd, (off_t)size) != 0) {
        close(fd);
        shm_unlink(name);
        return NULL;
    }
    nes_shm_t *shm = map_fd(fd, size, PROT_READ | PROT_WRITE);
    if (!shm) {
        shm_unlink(name);
        return NULL;
    }
    init_header(shm, NES_SHM_VERSION_V3, width, height,
                nes_shm_aligned_pitch(width), size);
    return shm;
}

nes_shm_t *nes_shm_open_posix(const char *name) {
    if (!name || name[0] != '/')
        return NULL;
    int fd = shm_open(name, O_RDONLY, 0);
    if (fd < 0)
        return NULL;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(nes_shm_t)) {
        close(fd);
        return NULL;
    }
    size_t mapped = (size_t)st.st_size;
    nes_shm_t *shm = map_fd(fd, mapped, PROT_READ);
    if (!shm)
        return NULL;
    if (__atomic_load_n(&shm->magic, __ATOMIC_ACQUIRE) != NES_SHM_MAGIC ||
        shm->version != NES_SHM_VERSION_V3 ||
        shm->width == 0 || shm->width > NES_SHM_MAX_WIDTH ||
        shm->height == 0 || shm->height > NES_SHM_MAX_HEIGHT ||
        shm->pitch != nes_shm_aligned_pitch(shm->width) ||
        mapped < v3_mapped_size(shm->width, shm->height)) {
        munmap(shm, mapped);
        return NULL;
    }
    return shm;
}

void nes_shm_unlink_posix(const char *name) {
    if (name)
        shm_unlink(name);
}

void nes_shm_close_posix(nes_shm_t *shm, const char *name, int is_creator) {
    if (shm)
        munmap(shm, nes_shm_mapped_size(shm));
    if (is_creator && name)
        shm_unlink(name);
}
