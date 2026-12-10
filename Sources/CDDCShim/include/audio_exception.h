#pragma once
#import <AVFAudio/AVFAudio.h>
#include <CoreFoundation/CoreFoundation.h>

// All potentially throwing Objective-C calls stay inside this implementation.
// Never execute a Swift operation inside an Objective-C exception catcher.
double JarvisAudioInputSampleRate(AVAudioEngine * _Nonnull engine);
CFStringRef _Nullable JarvisStartAudioEngine(AVAudioEngine * _Nonnull engine,
    double sampleRate, AVAudioNodeTapBlock _Nonnull tap) CF_RETURNS_RETAINED;
void JarvisStopAudioEngine(AVAudioEngine * _Nonnull engine, bool removeTap);
