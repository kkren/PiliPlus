# Thread Ripper

PiliPlus uses a native Dart adaptation of [SukkaW’s Thread Ripper PR #31](https://github.com/SukkaW/Make-Bilibili-Great-Than-Ever-Before/pull/31), based on commit `43a83a1`. The upstream [MIT license](licenses/sukkaw-thread-ripper.txt) is bundled with the app.

## Settings

Open **音视频设置 → 线程撕裂者** to enable or disable acceleration for the next playback session. Episode acceleration has its own switch. Both switches default to on. The scheduler automatically chooses CDN hosts and limits concurrency. Saved region, custom host and manual thread settings from the previous implementation are no longer used.

## Playback

MediaKit/mpv and Media3 continue to request media through a session-local HTTP listener bound to 127.0.0.1. DASH representation IDs, codecs and initialization/index ranges stay in the existing manifest. DRM, previews, live video and non-DASH sources bypass acceleration.

The scheduler learns first-byte latency, transfer rate and chunk gaps from CDN responses within the playback session. It combines the current playurl addresses with official CDN hosts, preserves signed paths and queries, and learns which hosts or signatures fail. It splits larger ranges, races initial or stalled requests across distinct hosts, uses the original CDN as fallback and stops racing for the session if overlapping bytes disagree. The shared limit is 32 active requests with up to six per host. Small initialization and index ranges for alternate compatible DASH representations can be preloaded.

Native players can request open-ended streams. The proxy serves these in bounded windows in file order, applying socket backpressure between windows. Before response headers are sent, a failed transfer can forward the exact original request. After headers are sent, recovery resumes at the first unsent byte through the original URL. An integrity failure ends any affected response already in progress so that the player can retry.

## Verification

Run `bash tool/test_thread_ripper.sh /path/to/flutter/bin/flutter` to exercise the native HTTP fixtures with Flutter 3.47.9.
