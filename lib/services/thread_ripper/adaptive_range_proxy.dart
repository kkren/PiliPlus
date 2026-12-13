// Native adaptation of SukkaW's Thread Ripper (MIT), PR #31.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:PiliPlus/models/video/play/url.dart';

part 'cdn_candidates.dart';
part 'range_scheduler.dart';

class RipperRangeProxy {
  RipperRangeProxy({
    required this.userAgent,
    this.referer = 'https://www.bilibili.com/',
    this.supersedeTrackRequests = true,
  });

  final String userAgent;
  final String referer;
  // mpv replaces a track's connection on seek. Media3 can use several at once.
  final bool supersedeTrackRequests;
  final _tracks = <String, _Track>{};
  final _requests = <_Cancel>{};
  final _warmups = <_Track, _Transfer>{};
  final _headers = <_Track, Uint8List>{};
  final _client = HttpClient()
    ..autoUncompress = false
    ..connectionTimeout = const Duration(milliseconds: 5500);
  late final _Scheduler _scheduler = _Scheduler(_client, userAgent, referer);
  // Only registered streams pass through this proxy. Count upstream CDN
  // payloads, including races and preloads, never writes to the player.
  int? get port => _tracks.isEmpty ? null : _server?.port;
  int? get downloadSpeed => port == null ? null : _scheduler.downloadSpeed;

  bool _closed = false;
  HttpServer? _server;
  final String _token = List.generate(
    24,
    (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();

  Future<void> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      await server.close(force: true);
      throw StateError('Download session closed');
    }
    _server = server;
    server.listen((request) => _serve(request).ignore());
  }

  String register(BaseItem item, String original) {
    final requested = Uri.tryParse(original);
    final urls = item.playUrls.map(Uri.tryParse).whereType<Uri>().toList();
    if (requested == null || urls.isEmpty) return original;
    if (!_official(requested) && !_peer(requested)) return original;
    final index =
        item.segmentBase?['indexRange'] ?? item.segmentBase?['index_range'];
    final end = index is String
        ? int.tryParse(RegExp(r'^\d+-(\d+)$').firstMatch(index)?.group(1) ?? '')
        : null;
    final codec = (item.codecs ?? '').split('.').first;
    return _register(
      _Track(
        requested,
        {...urls, requested}.toList(),
        isAudio: item is AudioItem,
        codec: codec == 'hvc1' ? 'hev1' : codec,
        bandwidth: item.bandWidth ?? 0,
        indexEnd: end != null && end < 1024 * 1024 ? end : null,
      ),
    );
  }

  // Explicit addresses let the native playback fixtures use local HTTP servers.
  String registerCandidates(
    List<Uri> urls, {
    bool isAudio = false,
    int? indexEnd,
  }) => _register(
    _Track(
      urls.first,
      urls,
      isAudio: isAudio,
      indexEnd: indexEnd,
      fixture: true,
    ),
  );

  String _register(_Track track) {
    if (_closed || _server == null) throw StateError('No download session');
    final id = '/$_token/${_tracks.length}';
    _tracks[id] = track;
    _scheduler.learnHosts(track);
    return 'http://127.0.0.1:${_server!.port}$id';
  }

  void close() {
    if (_closed) return;
    _closed = true;
    for (final request in _requests.toList()) {
      request.cancel();
    }
    _scheduler.close();
    _client.close(force: true);
    unawaited(_server?.close(force: true));
    _tracks.clear();
    _warmups.clear();
    _headers.clear();
  }

  void _preload(_Track playing) {
    if (!_scheduler.enabled) return;
    for (final track in _tracks.values) {
      if (identical(track, playing) ||
          track.isAudio != playing.isAudio ||
          (!track.isAudio && track.codec != playing.codec) ||
          track.preloaded ||
          track.indexEnd == null) {
        continue;
      }
      if (_warmups.length >= 4) return;
      track.preloaded = true;
      final transfer = _scheduler.start(
        track,
        0,
        track.indexEnd!,
        _Priority.warmup,
      );
      _warmups[track] = transfer;
      unawaited(
        transfer.result.future
            .then((bytes) {
              if (_closed || !_scheduler.enabled) return;
              _headers[track] = bytes;
              if (_headers.length > 64) _headers.remove(_headers.keys.first);
            }, onError: (Object _) {})
            .whenComplete(() {
              _warmups.remove(track);
            }),
      );
    }
  }

  Future<Uint8List> _range(
    _Track track,
    int start,
    int end,
    _Cancel request, {
    bool probe = false,
    bool direct = false,
  }) async {
    request.check();
    if (direct) {
      return _scheduler.direct(track, start, end, request, probe: probe);
    }
    final priority = probe || (track.indexEnd != null && end <= track.indexEnd!)
        ? _Priority.critical
        : _Priority.media;
    if (!probe && priority == _Priority.critical) {
      final warm = _warmups[track];
      if (warm != null) {
        _scheduler.promote(warm);
        try {
          await request.bind(
            warm.result.future.timeout(const Duration(milliseconds: 1500)),
          );
        } on Exception {
          request.check();
        }
      }
      final bytes = _headers[track];
      if (bytes != null && _scheduler.enabled) {
        return Uint8List.sublistView(bytes, start, end + 1);
      }
    }
    final transfer = _scheduler.start(
      track,
      start,
      end,
      priority,
      probe: probe,
    );
    request.listeners.add(transfer.cancel);
    try {
      return await transfer.result.future;
    } finally {
      request.listeners.remove(transfer.cancel);
    }
  }

  Future<void> _serve(HttpRequest request) async {
    final track = _tracks[request.uri.path];
    if (track == null || _closed) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    final method = request.method;
    if (method != 'GET' && method != 'HEAD') {
      request.response.statusCode = HttpStatus.methodNotAllowed;
      await request.response.close();
      return;
    }
    final Socket socket;
    try {
      socket = await request.response.detachSocket(writeHeaders: false);
    } catch (_) {
      return;
    }
    final cancel = _Cancel();
    _requests.add(cancel);
    cancel.listeners.add(socket.destroy);
    if (method == 'GET' && supersedeTrackRequests) {
      track.request?.cancel();
      track.request = cancel;
    }
    socket.listen(
      null,
      onError: (Object _) => cancel.cancel(),
      onDone: cancel.cancel,
      cancelOnError: true,
    );
    unawaited(socket.done.then((_) {}, onError: (Object _) => cancel.cancel()));

    var committed = false;
    void writeHead(int status, int length, {String? range, String? type}) {
      committed = true;
      socket.add(
        ascii.encode(
          'HTTP/1.1 $status ${_reasons[status] ?? 'Upstream response'}\r\n'
          'Content-Type: ${type ?? 'application/octet-stream'}\r\n'
          'Accept-Ranges: bytes\r\n'
          '${length < 0 ? '' : 'Content-Length: $length\r\n'}'
          '${range == null ? '' : 'Content-Range: $range\r\n'}'
          'Connection: close\r\n\r\n',
        ),
      );
    }

    final header = request.headers.value(HttpHeaders.rangeHeader);
    try {
      try {
        if (!_scheduler.enabled) throw const _DirectPlayback();
        Uint8List? probe;
        if (track.total == null) {
          final fromStart = header == null || header.startsWith('bytes=0-');
          final bounded = RegExp(r'^bytes=0-(\d+)$').firstMatch(header ?? '');
          final probeEnd = method == 'HEAD' || !fromStart
              ? 0
              : min(
                  64 * 1024 - 1,
                  int.tryParse(bounded?.group(1) ?? '') ?? 64 * 1024 - 1,
                );
          probe = await _range(track, 0, probeEnd, cancel, probe: true);
        }
        final total = track.total!;
        final (start, end) = parseRange(header, total);
        final status = header == null
            ? HttpStatus.ok
            : HttpStatus.partialContent;
        final contentRange = header == null ? null : 'bytes $start-$end/$total';
        if (method == 'HEAD') {
          writeHead(status, end - start + 1, range: contentRange);
        } else {
          // Native players can request an entire representation at once.
          // Flush bounded windows in order through the player's socket.
          const window = 4 * 1024 * 1024;
          var offset = start;
          var direct = false;
          if (start == 0 && probe != null) {
            writeHead(status, end - start + 1, range: contentRange);
            final count = min(probe.length, end + 1);
            socket.add(Uint8List.sublistView(probe, 0, count));
            offset = count;
            await cancel.bind(socket.flush());
          }
          while (offset <= end) {
            // A large seek has no probe to prime the player's buffer.
            final size = offset == start && end - start >= window
                ? 64 * 1024
                : window;
            final last = min(end, offset + size - 1);
            Uint8List bytes;
            try {
              bytes = await _range(track, offset, last, cancel, direct: direct);
            } on Exception catch (error) {
              if (!committed ||
                  error is _IntegrityFailure ||
                  _scheduler.integrityFailed) {
                rethrow;
              }
              // Every previous window is complete. Resume at the first byte
              // still owed to the player using its original URL.
              cancel.check();
              direct = true;
              bytes = await _range(track, offset, last, cancel, direct: true);
            }
            if (_scheduler.integrityFailed && !direct) {
              throw const _IntegrityFailure();
            }
            if (!committed) {
              writeHead(status, end - start + 1, range: contentRange);
            }
            socket.add(bytes);
            offset = last + 1;
            await cancel.bind(socket.flush());
            if (!direct) _preload(track);
          }
          if (!direct) _preload(track);
        }
      } on FormatException {
        writeHead(
          HttpStatus.requestedRangeNotSatisfiable,
          0,
          range: 'bytes */${track.total}',
        );
      } on Exception {
        if (committed) rethrow;
        cancel.check();
        // Before sending headers, hand the exact request to the original CDN.
        final upstream = await _scheduler.open(
          track.original,
          header,
          cancel,
          method: method,
        );
        final body = StreamIterator(upstream);
        try {
          final range = upstream.headers.value(HttpHeaders.contentRangeHeader);
          final type = upstream.headers.value(HttpHeaders.contentTypeHeader);
          var remaining = upstream.contentLength;
          if (upstream.statusCode == 206) {
            final match = _contentRange.firstMatch(range ?? '');
            final total = match == null ? null : int.tryParse(match[3]!);
            if (total == null) {
              throw const HttpException('Invalid original Content-Range');
            }
            final (start, end) = parseRange(header, total);
            if (int.tryParse(match![1]!) != start ||
                int.tryParse(match[2]!) != end ||
                (upstream.contentLength >= 0 &&
                    upstream.contentLength != end - start + 1)) {
              throw const HttpException(
                'Original CDN returned a different range',
              );
            }
            remaining = end - start + 1;
          }
          final exactLength = remaining >= 0;
          writeHead(
            upstream.statusCode,
            remaining,
            range: range != null && _safeHeader.hasMatch(range) ? range : null,
            type: type != null && _safeHeader.hasMatch(type) ? type : null,
          );
          if (method != 'HEAD') {
            while (await cancel.bind(
              body.moveNext().timeout(const Duration(seconds: 8)),
            )) {
              final chunk = body.current;
              _scheduler.recordDownload(chunk.length, _scheduler._now);
              if (exactLength) {
                remaining -= chunk.length;
                if (remaining < 0) {
                  throw const HttpException('Oversized CDN response');
                }
              }
              socket.add(chunk);
              await cancel.bind(socket.flush());
            }
            if (exactLength && remaining != 0) {
              throw const HttpException('Truncated CDN response');
            }
          }
        } finally {
          unawaited(body.cancel());
        }
      }
      await cancel.bind(socket.close());
    } catch (_) {
      if (!committed && !cancel.cancelled) {
        try {
          writeHead(HttpStatus.badGateway, 0);
          await cancel.bind(socket.close());
        } catch (_) {}
      }
    } finally {
      cancel.cancel();
      _requests.remove(cancel);
      if (identical(track.request, cancel)) track.request = null;
    }
  }

  static final _safeHeader = RegExp(r'^[\x20-\x7e]+$');
  static const _reasons = {
    200: 'OK',
    206: 'Partial Content',
    416: 'Range Not Satisfiable',
    502: 'Bad Gateway',
  };

  static (int, int) parseRange(String? value, int total) {
    if (value == null) return (0, total - 1);
    final match = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(value);
    if (match == null || (match[1]!.isEmpty && match[2]!.isEmpty)) {
      throw const FormatException('Invalid Range');
    }
    final int start;
    final int end;
    if (match[1]!.isEmpty) {
      final suffix = int.parse(match[2]!);
      if (suffix <= 0) throw const FormatException('Invalid suffix');
      start = max(0, total - suffix);
      end = total - 1;
    } else {
      start = int.parse(match[1]!);
      end = match[2]!.isEmpty
          ? total - 1
          : min(int.parse(match[2]!), total - 1);
    }
    if (start >= total || end < start) {
      throw const FormatException('Unsatisfiable Range');
    }
    return (start, end);
  }
}

class _Track {
  _Track(
    this.original,
    this.urls, {
    required this.isAudio,
    this.codec = '',
    this.bandwidth = 0,
    this.indexEnd,
    this.fixture = false,
  });

  final Uri original;
  final List<Uri> urls;
  final bool isAudio;
  final String codec;
  final int bandwidth;
  final int? indexEnd;
  final bool fixture;
  final excluded = <String, int>{};
  final refused = <Uri, int>{};
  final nativeRetry = <(int, int), int>{};
  int? total;
  _Cancel? request;
  bool preloaded = false;
}

class _DirectPlayback implements Exception {
  const _DirectPlayback();
}

class _IntegrityFailure implements Exception {
  const _IntegrityFailure();
}

class _Cancel {
  final listeners = <void Function()>{};
  bool cancelled = false;

  void check() {
    if (cancelled) throw const HttpException('Download cancelled');
  }

  Future<T> bind<T>(Future<T> operation) async {
    final stopped = Completer<T>();
    void stop() =>
        stopped.completeError(const HttpException('Download cancelled'));
    final result = Future.any([operation, stopped.future]);
    listeners.add(stop);
    if (cancelled) stop();
    try {
      return await result;
    } finally {
      listeners.remove(stop);
    }
  }

  void cancel() {
    if (cancelled) return;
    cancelled = true;
    for (final listener in listeners.toList()) {
      listener();
    }
    listeners.clear();
  }
}
