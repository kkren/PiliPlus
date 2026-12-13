import 'package:PiliPlus/plugin/pl_player/media3/media3_player_controller.dart';
import 'package:media_kit/media_kit.dart' show PlayerState;

/// One sample for the playback dialog. Omit optional fields the engine lacks.
class PlaybackInfo {
  PlaybackInfo._({
    required this.engine,
    required this.speedLabel,
    required num? bytesPerSecond,
    required num? bufferedSeconds,
    required this.video,
    required this.audio,
    required this.performance,
    required this.diagnostics,
    this.bandwidth,
  }) : speed =
           _scaled(bytesPerSecond, 1024, const [
             'B/s',
             'KB/s',
             'MB/s',
             'GB/s',
           ]) ??
           '—',
       buffer = bufferedSeconds == null
           ? '—'
           : '${_decimal(bufferedSeconds.clamp(0, double.infinity), 1)} 秒';

  final String engine;
  final String speedLabel;
  final String speed;
  final String buffer;
  final String? bandwidth;
  final Map<String, String> video;
  final Map<String, String> audio;
  final Map<String, String> performance;
  final Map<String, Object?> diagnostics;

  factory PlaybackInfo.media3(Media3PlayerState state, {int? proxySpeed}) {
    final debug = state.debugInfo;
    final video = debug['videoFormat'] as Map?;
    final audio = debug['audioFormat'] as Map?;
    final color = video?['colorInfo'] as Map?;
    final counters = debug['videoDecoderCounters'] as Map?;
    final rendered = _count(counters?['renderedOutputBufferCount']);
    final dropped =
        _count(counters?['droppedBufferCount']) ??
        _count(debug['droppedVideoFrames']);
    final total = (rendered ?? 0) + (dropped ?? 0);
    return PlaybackInfo._(
      engine: 'Media3',
      speedLabel: '下载速度',
      bytesPerSecond: proxySpeed == null
          ? _number(debug['networkSpeedBytesPerSecond'])
          : proxySpeed + (_number(debug['networkSpeedBytesPerSecond']) ?? 0),
      // Media3's adaptive bandwidth estimate can include loopback reads.
      bandwidth: proxySpeed == null
          ? _bitrate(debug['bandwidthEstimateBitsPerSecond'])
          : null,
      bufferedSeconds: (state.buffered - state.position).inMilliseconds / 1000,
      video: {
        '分辨率': ?_resolution(
          _positive(video?['width']) ?? state.width,
          _positive(video?['height']) ?? state.height,
          video?['frameRate'],
        ),
        '编码': ?_format(video),
        '色彩': ?_join([
          if (color?['hdr'] == true) 'HDR',
          _text(color?['colorSpaceName']),
          _text(color?['colorTransferName']),
          if (_positive(color?['lumaBitdepth']) case final bits?) '$bits bit',
        ]),
      },
      audio: {
        '编码': ?_format(audio),
        '采样与声道': ?_audioDetails(audio?['sampleRate'], audio?['channelCount']),
        '语言': ?_text(audio?['language']),
      },
      performance: {
        if (dropped != null)
          '丢帧': _join([
            '$dropped 帧',
            if (rendered != null &&
                total > 0 &&
                counters?['droppedBufferCount'] != null)
              dropped > 0 && dropped * 10000 < total
                  ? '<0.01%'
                  : '${_decimal(100 * dropped / total)}%',
          ])!,
        if (rendered != null) '已渲染': '$rendered 帧',
        '视频解码器': ?_text(debug['videoDecoder']),
        '音频解码器': ?_text(debug['audioDecoder']),
        ..._playback(state.rate, debug['volume']),
      },
      diagnostics: proxySpeed == null
          ? debug
          : {...debug, 'proxyDownloadBytesPerSecond': proxySpeed},
    );
  }

  factory PlaybackInfo.mpv(
    PlayerState state,
    String Function(String) property, {
    int? proxySpeed,
  }) {
    final video = state.videoParams;
    final audio = state.audioParams;
    final vt = state.track.video;
    final at = state.track.audio;
    final hwdec = _text(property('hwdec-current'));
    final volume = _number(property('volume')) ?? state.volume;
    final dropped = _count(property('frame-drop-count'));
    final decoderDropped = _count(property('decoder-frame-drop-count'));
    final speed = _number(property('cache-speed'));
    final cache = _number(property('demuxer-cache-duration'));
    final videoCodec = _codec(
      _text(property('current-tracks/video/codec')) ?? vt.codec,
    );
    final audioCodec = _codec(
      _text(property('current-tracks/audio/codec')) ?? at.codec,
    );
    return PlaybackInfo._(
      engine: 'mpv',
      speedLabel: proxySpeed == null ? '缓存下载速度' : '下载速度',
      bytesPerSecond: proxySpeed ?? speed,
      bufferedSeconds:
          cache ??
          (state.buffer > Duration.zero
              ? (state.buffer - state.position).inMilliseconds / 1000
              : null),
      video: {
        '分辨率': ?_resolution(
          video.w ?? state.width,
          video.h ?? state.height,
          _positive(property('container-fps')) ?? vt.fps,
        ),
        '编码': ?_join([
          videoCodec,
          _bitrate(property('video-bitrate')) ?? _bitrate(vt.bitrate),
        ]),
        '色彩': ?_join([
          _text(video.primaries),
          _text(video.gamma),
          _text(video.hwPixelformat ?? video.pixelformat),
        ]),
      },
      audio: {
        '编码': ?_join([
          audioCodec,
          _bitrate(property('audio-bitrate')) ?? _bitrate(at.bitrate),
        ]),
        '采样与声道': ?_audioDetails(
          audio.sampleRate ?? at.samplerate,
          audio.channelCount ?? at.channelscount,
        ),
        '语言': ?_text(at.language),
      },
      performance: {
        if (dropped != null) '渲染丢帧': '$dropped 帧',
        if (decoderDropped != null) '解码丢帧': '$decoderDropped 帧',
        if (hwdec != null && videoCodec != null)
          '视频解码': hwdec == 'no' ? '软件解码' : '硬件解码 · $hwdec',
        ..._playback(state.rate, volume),
      },
      diagnostics: {
        'Resolution': '${state.width}x${state.height}',
        'VideoParams': video,
        'AudioParams': audio,
        'Media': state.playlist,
        'AudioTrack': at,
        'VideoTrack': vt,
        'rate': state.rate,
        'Volume': volume,
        'hwdec': hwdec,
        'cache-speed': speed,
        'proxyDownloadBytesPerSecond': ?proxySpeed,
        'demuxer-cache-duration': cache,
        'frame-drop-count': dropped,
        'decoder-frame-drop-count': decoderDropped,
      },
    );
  }

  static Map<String, String> _playback(double rate, Object? volume) => {
    '播放倍速': '${_decimal(rate)}×',
    if (_number(volume) case final v?) '音量': '${v.round()}%',
  };

  static num? _number(Object? value) {
    final n = value is num ? value : num.tryParse(value.toString());
    return n != null && n.isFinite && n >= 0 ? n : null;
  }

  static num? _positive(Object? value) {
    final n = _number(value);
    return n == 0 ? null : n;
  }

  static int? _count(Object? value) => _number(value)?.toInt();

  static String? _text(Object? value) {
    final s = value?.toString().trim();
    return switch (s) {
      null || '' || 'unknown' || 'und' || 'N/A' => null,
      _ => s,
    };
  }

  static String? _join(List<String?> parts) =>
      _text(parts.whereType<String>().join(' · '));

  static String _decimal(num value, [int places = 2]) =>
      value.toStringAsFixed(places).replaceFirst(RegExp(r'\.?0+$'), '');

  static String? _scaled(num? value, int base, List<String> units) {
    if (value == null) return null;
    var i = 0;
    var scaled = value;
    while (scaled >= base && i < units.length - 1) {
      scaled /= base;
      i++;
    }
    return '${_decimal(scaled)} ${units[i]}';
  }

  static String? _bitrate(Object? value) =>
      _scaled(_positive(value), 1000, const ['bps', 'kbps', 'Mbps', 'Gbps']);

  static String? _resolution(num w, num h, Object? frameRate) => _join([
    if (w > 0 && h > 0) '$w × $h',
    if (_positive(frameRate) case final fps?) '${_decimal(fps)} fps',
  ]);

  static String? _audioDetails(Object? rate, Object? channels) => _join([
    if (_positive(rate) case final hz?) '${_decimal(hz / 1000)} kHz',
    if (_positive(channels) case final count?)
      switch (count) {
        1 => '单声道',
        2 => '立体声',
        _ => '$count 声道',
      },
  ]);

  static String? _format(Map? track) => _join([
    _codec(_text(track?['codecs']) ?? _text(track?['sampleMimeType'])),
    _bitrate(track?['bitrate']) ?? _bitrate(track?['averageBitrate']),
  ]);

  static String? _codec(String? value) {
    final name = value?.toLowerCase().split('/').last;
    return switch (name?.split('.').first) {
      'avc' || 'avc1' || 'avc3' || 'h264' => 'H.264 (AVC)',
      'hevc' || 'hvc1' || 'hev1' || 'h265' => 'H.265 (HEVC)',
      'av01' || 'av1' => 'AV1',
      'vp09' || 'vp9' => 'VP9',
      'dvhe' || 'dvh1' || 'dolby-vision' => 'Dolby Vision',
      'mp4a' || 'mp4a-latm' || 'aac' => 'AAC',
      'ec-3' || 'eac3' => 'Dolby Digital Plus',
      'ac-3' || 'ac3' => 'Dolby Digital',
      'flac' => 'FLAC',
      'opus' => 'Opus',
      _ => _text(value),
    };
  }
}
