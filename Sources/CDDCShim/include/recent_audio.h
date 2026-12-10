#pragma once

#include <stddef.h>
#include <stdint.h>

typedef struct JarvisRecentAudio JarvisRecentAudio;

JarvisRecentAudio *_Nullable JarvisRecentAudioCreate(size_t capacity);
void JarvisRecentAudioDestroy(JarvisRecentAudio *_Nonnull ring);
void JarvisRecentAudioAppend(JarvisRecentAudio *_Nonnull ring,
                            const float *_Nonnull samples, size_t count, uint64_t timestamp);
uint64_t JarvisRecentAudioTimestamp(const JarvisRecentAudio *_Nonnull ring);
size_t JarvisRecentAudioSnapshot(const JarvisRecentAudio *_Nonnull ring,
                                 float *_Nonnull output, size_t capacity);
