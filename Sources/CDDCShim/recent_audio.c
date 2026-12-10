#include "recent_audio.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

struct JarvisRecentAudio {
    size_t capacity;
    uint64_t written; // Producer only.
    _Atomic uint64_t published;
    _Atomic uint64_t timestamp;
    // Each slot stores its sequence tag and float bits in one atomic word.
    _Atomic uint64_t slots[];
};

_Static_assert(ATOMIC_LLONG_LOCK_FREE == 2, "Audio tap requires lock-free atomics");

JarvisRecentAudio *JarvisRecentAudioCreate(size_t capacity) {
    if (capacity == 0 || capacity > 384000 * 8) return NULL;
    JarvisRecentAudio *ring = malloc(sizeof(*ring) + capacity * sizeof(*ring->slots));
    if (!ring) return NULL;
    ring->capacity = capacity;
    ring->written = 0;
    atomic_init(&ring->published, 0);
    atomic_init(&ring->timestamp, 0);
    for (size_t i = 0; i < capacity; ++i) atomic_init(&ring->slots[i], 0);
    return ring;
}

void JarvisRecentAudioDestroy(JarvisRecentAudio *ring) { free(ring); }

void JarvisRecentAudioAppend(JarvisRecentAudio *ring, const float *samples,
                            size_t count, uint64_t timestamp) {
    size_t skip = count > ring->capacity ? count - ring->capacity : 0;
    uint64_t start = ring->written + skip;
    size_t slot = start % ring->capacity;
    for (size_t i = skip; i < count; ++i) {
        uint32_t bits;
        memcpy(&bits, samples + i, sizeof(bits));
        uint64_t tagged = (start++ << 32) | bits;
        atomic_store_explicit(&ring->slots[slot], tagged, memory_order_relaxed);
        if (++slot == ring->capacity) slot = 0;
    }
    ring->written = start;
    atomic_store_explicit(&ring->published, start, memory_order_release);
    atomic_store_explicit(&ring->timestamp, timestamp, memory_order_relaxed);
}

uint64_t JarvisRecentAudioTimestamp(const JarvisRecentAudio *ring) {
    return atomic_load_explicit(&ring->timestamp, memory_order_relaxed);
}

size_t JarvisRecentAudioSnapshot(const JarvisRecentAudio *ring, float *output, size_t capacity) {
    if (capacity > ring->capacity) capacity = ring->capacity;
    for (int attempt = 0; attempt < 3; ++attempt) {
        uint64_t end = atomic_load_explicit(&ring->published, memory_order_acquire);
        size_t count = end < capacity ? (size_t)end : capacity;
        uint64_t start = end - count;
        size_t slot = start % ring->capacity;
        size_t copied = 0;
        for (; copied < count; ++copied) {
            uint64_t tagged = atomic_load_explicit(&ring->slots[slot], memory_order_relaxed);
            if ((uint32_t)(tagged >> 32) != (uint32_t)(start + copied)) break;
            uint32_t bits = (uint32_t)tagged;
            memcpy(output + copied, &bits, sizeof(bits));
            if (++slot == ring->capacity) slot = 0;
        }
        if (copied == count) return count;
    }
    return 0;
}
