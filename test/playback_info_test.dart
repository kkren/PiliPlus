import 'package:PiliPlus/pages/video/widgets/playback_info.dart';
import 'package:PiliPlus/pages/video/widgets/playback_info_dialog.dart';
import 'package:PiliPlus/plugin/pl_player/media3/media3_player_controller.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart' show AudioParams, PlayerState;

const sample = Media3PlayerState(
  position: Duration(seconds: 10),
  buffered: Duration(milliseconds: 32500),
  rate: 1.25,
  debugInfo: {
    'networkSpeedBytesPerSecond': 2621440,
    'bandwidthEstimateBitsPerSecond': 20000000,
    'videoFormat': {
      'width': 1920,
      'height': 1080,
      'frameRate': 59.940059,
      'codecs': 'hev1.1.6.L120.90',
      'bitrate': 4800000,
      'colorInfo': {
        'hdr': true,
        'colorSpaceName': 'BT.2020',
        'lumaBitdepth': 10,
      },
    },
    'audioFormat': {
      'sampleMimeType': 'audio/mp4a-latm',
      'averageBitrate': 192000,
      'sampleRate': 48000,
      'channelCount': 2,
      'language': 'und',
    },
    'videoDecoderCounters': {
      'renderedOutputBufferCount': 999,
      'droppedBufferCount': 1,
    },
    'videoDecoder': 'c2.qti.hevc.decoder',
    'audioDecoder': 'c2.android.aac.decoder',
    'volume': 100.0,
    'media': {'videoSource': 'private-url'},
  },
);

void main() {
  test(
    'Media3 separates speed, bitrate, buffer ahead and decoder statistics',
    () {
      final info = PlaybackInfo.media3(sample);
      expect(info.speed, '2.5 MB/s');
      expect(info.buffer, '22.5 秒');
      expect(info.bandwidth, '20 Mbps');
      expect(info.video['分辨率'], '1920 × 1080 · 59.94 fps');
      expect(info.video['编码'], 'H.265 (HEVC) · 4.8 Mbps');
      expect(info.video['色彩'], 'HDR · BT.2020 · 10 bit');
      expect(info.audio['编码'], 'AAC · 192 kbps');
      expect(info.audio['采样与声道'], '48 kHz · 立体声');
      expect(info.audio.containsKey('语言'), isFalse);
      expect(info.performance['丢帧'], '1 帧 · 0.1%');
      expect(info.performance['播放倍速'], '1.25×');
    },
  );

  test('Media3 keeps zero distinct from unavailable and clamps a stale buffer after seeking', () {
    final info = PlaybackInfo.media3(
      const Media3PlayerState(
        position: Duration(seconds: 20),
        debugInfo: {
          'networkSpeedBytesPerSecond': 0,
          'videoFormat': {'width': -1, 'height': -1, 'frameRate': double.nan},
          'bandwidthEstimateBitsPerSecond': -1,
          'droppedVideoFrames': 0,
        },
      ),
    );
    expect(info.speed, '0 B/s');
    expect(info.buffer, '0 秒');
    expect(info.video, isEmpty);
    expect(info.bandwidth, isNull);
    expect(info.performance['丢帧'], '0 帧');
  });

  test(
    'proxy speed excludes loopback and hides the local bandwidth estimate',
    () {
      final media3 = PlaybackInfo.media3(sample, proxySpeed: 524288);
      // Android already excludes the local proxy. Add direct audio if present.
      expect(media3.speed, '3 MB/s');
      expect(media3.bandwidth, isNull);
      expect(media3.diagnostics['proxyDownloadBytesPerSecond'], 524288);
      final mpv = PlaybackInfo.mpv(
        PlayerState(),
        (name) => name == 'cache-speed' ? '99999999' : '',
        proxySpeed: 0,
      );
      expect(mpv.speed, '0 B/s');
    },
  );

  test('mpv uses native units and separates output and decoder drops', () {
    const properties = {
      'cache-speed': '102400',
      'demuxer-cache-duration': '12.32',
      'current-tracks/video/codec': 'av1',
      'video-bitrate': '10000000',
      'current-tracks/audio/codec': 'flac',
      'frame-drop-count': '2',
      'decoder-frame-drop-count': '0',
      'hwdec-current': 'no',
    };
    final info = PlaybackInfo.mpv(
      PlayerState(
        audioParams: const AudioParams(sampleRate: 44100, channelCount: 6),
      ),
      (name) => properties[name] ?? '',
    );
    expect(info.speed, '100 KB/s');
    expect(info.buffer, '12.3 秒');
    expect(info.video['编码'], 'AV1 · 10 Mbps');
    expect(info.audio['编码'], 'FLAC');
    expect(info.audio['采样与声道'], '44.1 kHz · 6 声道');
    expect(info.performance['视频解码'], '软件解码');
    expect(info.performance['渲染丢帧'], '2 帧');
    expect(info.performance['解码丢帧'], '0 帧');
    final empty = PlaybackInfo.mpv(PlayerState(), (_) => '');
    expect(empty.speed, '—');
    expect(empty.video, isEmpty);
    expect(empty.audio, isEmpty);
  });

  testWidgets('refreshes adaptive quality and speed, then stops when closed', (
    tester,
  ) async {
    var reads = 0;
    var quality = '自动（1080P）';
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) => PlaybackInfoDialog(
                read: () => PlaybackInfo.media3(
                  ++reads == 1 ? sample : const Media3PlayerState(),
                ),
                videoQuality: () => quality,
                copy: (_) {},
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    expect(find.text('2.5 MB/s'), findsOneWidget);
    expect(find.text('自动（1080P）'), findsOneWidget);
    expect(find.textContaining('private-url'), findsNothing);
    quality = '自动（720P）';
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('自动（720P）'), findsOneWidget);
    expect(find.text('2.5 MB/s'), findsNothing);
    await tester.tap(find.byTooltip('关闭'));
    await tester.pumpAndSettle();
    final stopped = reads;
    await tester.pump(const Duration(seconds: 2));
    expect(reads, stopped);
  });

  testWidgets(
    'landscape puts network and tracks side by side and copies readings',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(780, 360);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      String? copied;
      await tester.pumpWidget(
        MaterialApp(
          home: PlaybackInfoDialog(
            read: () => PlaybackInfo.media3(sample),
            copy: (text) => copied = text,
          ),
        ),
      );
      final speed = find.text('2.5 MB/s');
      expect(
        tester.getCenter(speed).dx,
        lessThan(tester.getCenter(find.text('视频')).dx),
      );
      await tester.tap(speed);
      expect(copied, '下载速度\n2.5 MB/s');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'local audio omits network and video, and stops polling after disposal',
    (tester) async {
      var reads = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: PlaybackInfoDialog(
            localFile: true,
            read: () => ++reads == 1
                ? PlaybackInfo.mpv(
                    PlayerState(),
                    (name) =>
                        name == 'current-tracks/audio/codec' ? 'flac' : '',
                  )
                : null,
            copy: (_) {},
          ),
        ),
      );
      expect(find.text('视频'), findsNothing);
      expect(find.text('已缓冲'), findsNothing);
      expect(find.text('FLAC'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('播放已结束'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      expect(reads, 2);
    },
  );

  testWidgets(
    'small screens allow scrolling to diagnostics and copying a snapshot',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 480);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      String? copied;
      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context)
                .copyWith(textScaler: const TextScaler.linear(1.5)),
            child: child!,
          ),
          home: PlaybackInfoDialog(
            read: () => PlaybackInfo.media3(sample),
            videoQuality: () => '自动（1080P60）',
            audioQuality: '192K',
            copy: (text) => copied = text,
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      final details = find.text('查看诊断信息');
      await tester.ensureVisible(details);
      await tester.pumpAndSettle();
      await tester.tap(details);
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制全部'));
      expect(copied, contains('private-url'));
      expect(tester.takeException(), isNull);
    },
  );
}
