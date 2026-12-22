// SPDX-FileCopyrightText: 2026 Nick Wolff <nick@wolff.tech>
// SPDX-License-Identifier: GPL-2.0-only

#ifndef NES_SHM_H
#define NES_SHM_H

#include <stdint.h>
#include <stddef.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Shared-memory frame transport between a nes-helper emulator process
   (writer) and its readers: the wallpaper app, and the screensaver
   plugin.

   v2 (file-backed): tightly packed (pitch == width * 4), pixel buffers
   immediately following nes_shm_t. Used for on-demand /Users/Shared
   mirror files readable by the sandboxed screensaver host.

   v3 (POSIX shm_open): RAM-backed, 256-byte-aligned pitch and buffer
   offsets, page-aligned total size for zero-copy Metal linear textures.

   Double-buffered: the writer fills buffer `back`, then publishes it by
   storing the buffer index into `front` (release). The reader loads
   `front` (acquire) and reads that buffer. */

#define NES_SHM_MAGIC      0x4E455331u /* "NES1" */
#define NES_SHM_VERSION    2u
#define NES_SHM_VERSION_V3 3u
#define NES_SHM_ALIGN      256u
#define NES_SHM_MAX_WIDTH  768u
#define NES_SHM_MAX_HEIGHT 720u

typedef struct {
    uint32_t magic;
    uint32_t version;
    uint32_t width;  /* set by the writer before magic appears */
    uint32_t height;
    uint32_t pitch;  /* width * 4 in v2; 256-byte aligned in v3 */

    /* Written by the helper, read by the app. Use the nes_shm_load/store
       helpers below; Swift cannot express C11 atomics directly. */
    volatile uint32_t front;         /* 0 or 1: last completed buffer */
    volatile uint32_t frame_count;   /* frames published since start */
    volatile uint32_t movie_playing; /* 1 while an FM2 is driving input */
    volatile uint32_t movie_frame;   /* current movie frame index */

    /* pixel buffers follow after the header (tightly packed in v2, aligned in v3) */
} nes_shm_t;

static inline uint32_t nes_shm_load(const volatile uint32_t *p) {
    return __atomic_load_n(p, __ATOMIC_ACQUIRE);
}

static inline void nes_shm_store(volatile uint32_t *p, uint32_t v) {
    __atomic_store_n(p, v, __ATOMIC_RELEASE);
}

static inline size_t nes_shm_align_up(size_t value, size_t align) {
    return (value + align - 1u) & ~(align - 1u);
}

static inline uint32_t nes_shm_aligned_pitch(uint32_t width) {
    return (uint32_t)nes_shm_align_up((size_t)width * 4u, NES_SHM_ALIGN);
}

static inline size_t nes_shm_header_bytes(uint32_t version) {
    return version == NES_SHM_VERSION_V3
        ? nes_shm_align_up(sizeof(nes_shm_t), NES_SHM_ALIGN)
        : sizeof(nes_shm_t);
}

static inline size_t nes_shm_pix_bytes(uint32_t width, uint32_t height) {
    return (size_t)width * height * 4u;
}

static inline size_t nes_shm_buf_bytes(uint32_t pitch, uint32_t height) {
    return (size_t)pitch * (size_t)height;
}

static inline size_t nes_shm_total_size(uint32_t width, uint32_t height) {
    return sizeof(nes_shm_t) + 2u * nes_shm_pix_bytes(width, height);
}

static inline size_t nes_shm_pixel_offset(const nes_shm_t *shm, uint32_t idx) {
    return nes_shm_header_bytes(shm->version)
        + (size_t)idx * nes_shm_buf_bytes(shm->pitch, shm->height);
}

/* Start of pixel buffer `idx` (0 or 1). Shared by writer and reader so
   the layout lives in exactly one place. */
static inline uint8_t *nes_shm_pixels(nes_shm_t *shm, uint32_t idx) {
    return (uint8_t *)shm + nes_shm_pixel_offset(shm, idx);
}

static inline void nes_shm_copy_pixels(uint8_t *dst, uint32_t dst_pitch,
                                       const uint8_t *src, uint32_t src_pitch,
                                       uint32_t width, uint32_t height) {
    size_t row_bytes = (size_t)width * 4u;
    if (dst_pitch == src_pitch && dst_pitch == row_bytes) {
        memcpy(dst, src, row_bytes * (size_t)height);
        return;
    }
    for (uint32_t y = 0; y < height; ++y) {
        memcpy(dst + (size_t)y * dst_pitch, src + (size_t)y * src_pitch, row_bytes);
    }
}

size_t nes_shm_mapped_size(const nes_shm_t *shm);

nes_shm_t *nes_shm_create(const char *path, uint32_t width, uint32_t height);
nes_shm_t *nes_shm_open(const char *path);
void nes_shm_close(nes_shm_t *shm, const char *path, int is_creator);

nes_shm_t *nes_shm_create_posix(const char *name, uint32_t width, uint32_t height);
nes_shm_t *nes_shm_open_posix(const char *name);
void nes_shm_unlink_posix(const char *name);
void nes_shm_close_posix(nes_shm_t *shm, const char *name, int is_creator);

#ifdef __cplusplus
}
#endif

#endif /* NES_SHM_H */
