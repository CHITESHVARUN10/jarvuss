# Benchmarks, 30 December 2026

Mac mini with M4 and 24 GB. Raw numbers are in [benchmarks-20261230.json](benchmarks-20261230.json).
Memory is the footprint macOS charges to a process unless a row says otherwise.

## Time for each action

Six rounds each in a throwaway Chrome window, including the cursor's movement and the check
that something changed. All 54 actions were confirmed. The first round of some is slower.
Scrolling up needs a second try on this mostly empty test page.

| Action | Median | Slowest |
| --- | ---: | ---: |
| Number every control | 48 ms | 109 ms |
| Move a window to the left half | 141 ms | 829 ms |
| Point at a button | 237 ms | 246 ms |
| Click a number | 316 ms | 316 ms |
| Open a link | 337 ms | 349 ms |
| Scroll down | 382 ms | 389 ms |
| Click a button by name | 410 ms | 457 ms |
| Scroll up | 1020 ms | 1040 ms |
| Drag a window to the right | 1653 ms | 1670 ms |

In Finder, measured once each: selecting the first image 270 to 430 ms, opening a folder 420 ms.
Moving Jarvis's cursor to a corner, side or the middle takes 220 to 480 ms.

## Past use, 17 to 30 December

Successful spoken commands from this Mac's logs, across several versions of Jarvis. Times run from the
final words to the finished command, so they leave out hearing the end of the sentence.

| Route | Commands | Median | 95% within |
| --- | ---: | ---: | ---: |
| Direct, no model | 105 | 131 ms | 3775 ms |
| Through the AI assistant | 74 | 2084 ms | 7920 ms |
| Assistant's first step | 118 | 1336 ms | 2783 ms |
| Dictation, from stop to confirmed text | 368 | 1156 ms | 2382 ms |

The two routes handled different requests, so the ratio of 16 is not a like-for-like speedup.

## Understanding commands without a model

Choosing a direct command takes a median of 0.58 ms and 1.09 ms at the 95th percentile (2307 phrases).

| Phrases | Cases | Correct | Passed on to a model | Wrong |
| --- | ---: | ---: | ---: | ---: |
| Supported wording, five sets | 135 | 104 | 28 | 3 |
| Messy speech, one set | 120 | 13 | 96 | 11 |

The first sets were used while building these commands, so their score is a regression check.
The messy set has misheard words, mixed languages and requests that need an assistant. Its strict score counts
some reasonable results as wrong, such as typing and then pressing Return, or refusing to delete photos.
Real mistakes include "volume down to fifteen", which lowers it by 15, and "play the next number", which
looks for a song of that name. The JSON lists every one.

## Memory

| State | Before | Now |
| --- | ---: | ---: |
| Test copy, idle | 31 MB | 28 MB |
| Command model loaded | 726 MB | 461 MB |
| Highest | 727 MB | 524 MB |
| Five minutes after last use | 524 MB | 105 MB |

The command model loads only when no direct command fits and assistant mode does not take over. It unloads
after about two and a half minutes. Before, macOS kept most of that memory reserved for the app; now it goes
back to the system. The previous version, installed and quiet for 15 minutes, used 72 to 73 MB, 137 MB at its highest and
0.43% of one processor core.

A test copy was ready in 0.57 seconds (three launches). The model's first answer took 0.52 seconds and
later answers took a median of 92 ms.

## Speech

Three synthetic voices, played in real time through the production speech worker.
These clean voices are easier than a person in a room, so read the error rate as a best case.

| Model | Clip | Wait after stopping | Word errors | Peak footprint | Peak resident memory |
| --- | --- | ---: | ---: | ---: | ---: |
| Fluid Speech Pro | 2 s | 323 ms | 0.0% | 123 MB | 761 MB |
| Fluid Speech Pro | 15 s | 1097 ms | 0.0% | 257 MB | 897 MB |

Peak includes the small test worker. The speech helper quits after each recording, and all of its memory returns.
Resident memory also counts model files that macOS can drop when it needs the space.

### After the Fluid changes

Fluid Speech Pro now computes in int8, and decodes ahead when the speaker pauses for 0.2 seconds. The words are
often ready when the recording stops. The noisy clips add steady room noise and 0.4 seconds of quiet before stopping.

| Clip | Wait after stopping | Word errors | Peak footprint |
| --- | ---: | ---: | ---: |
| 2 s | 18 ms | 0.0% | 735 MB |
| 15 s | 513 ms | 0.0% | 920 MB |
| 2 s, noisy | 30 ms | 0.0% | 736 MB |
| 15 s, noisy | 93 ms | 0.0% | 939 MB |

Peak footprint grew because the faster weights are private memory instead of a mapped file. Peak resident memory
grew by about 8-11% on the 15 s clips and 3% on the short ones, and all of it still returns after each recording.

These include a stricter check that never drops a soft last word. It raised the 15 s noisy wait from 22 to 93 ms.

Before that check, a faster-than-real-time replay of 78 LibriSpeech dev-clean recordings (26 people, 2,016 words) gave:

| Room | Median wait | Word errors |
| --- | ---: | ---: |
| Noisy | 683 → 40 ms | 2.33 → 2.23% |
| Silent | 317 → 89 ms | 3.47 → 2.23% |

### Parakeet v2, the only model now

Jarvis later moved to Parakeet v2 on the Neural Engine and dropped Fluid Speech Pro. Both ran on the same 190 clips
with the same helper. Processing time is per clip, and memory is the whole helper.

| Model | Word errors | Word errors, noisy | Processing time | Memory |
| --- | ---: | ---: | ---: | ---: |
| Fluid Speech Pro, processor | 1.60% | 2.13% | 1.36 s | 1,090 MB |
| Fluid Speech Pro, Neural Engine | 1.48% | 2.45% | 0.22 s | 650 MB |
| Parakeet v2, Neural Engine | 1.50% | 2.18% | 0.24 s | 510 MB |

The very first recording after installing takes longer, because macOS prepares the model once.

## T3 Code

`Tests/Bench/t3code.html` imitates T3 Code with made-up threads. Jarvis reads it through Accessibility, like the real app.
All 46 direct phrases passed, with a median of 463 ms when every panel answers 400 ms late. They use no model.
The phrases were also used while building this, so read the score as a regression check.

## Not measured

Live listening's recognition delay, real microphones, battery use, and memory while assistant mode is running.

## Run it again

```zsh
scripts/benchmark_jarvis.py routes logs app speech --output logs/benchmark.json
scripts/benchmark_live_memory.py --seconds 900 --output logs/live-memory.json
source scripts/macos_toolchain.zsh
JARVIS_BENCH_T3=1 swift test --build-system native --filter testPhrasesOnTheBench
JARVIS_BENCH_ACTIONS=$PWD/logs/actions.json swift test --build-system native --filter testActionTimes
```

The last one opens Chrome and takes over the screen for about a minute. The speech run needs the speech
model in the installed app. Add `--app PATH` to test another copy.
