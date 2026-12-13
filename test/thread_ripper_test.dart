import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/services/thread_ripper/adaptive_range_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('episode playurl flags that keep thread-ripper off', () {
    final plain = PlayUrlModel.fromJson({});
    expect((plain.isDrm, plain.isPreview), (false, false));
    final drm = PlayUrlModel.fromJson({'is_drm': true, 'is_preview': 0});
    expect((drm.isDrm, drm.isPreview), (true, false));
    final preview = PlayUrlModel.fromJson({'is_drm': false, 'is_preview': 1});
    expect((preview.isDrm, preview.isPreview), (false, true));
  });

  test('open, bounded, suffix and invalid downstream ranges', () {
    expect(RipperRangeProxy.parseRange(null, 100), (0, 99));
    expect(RipperRangeProxy.parseRange('bytes=20-', 100), (20, 99));
    expect(RipperRangeProxy.parseRange('bytes=20-999', 100), (20, 99));
    expect(RipperRangeProxy.parseRange('bytes=-10', 100), (90, 99));
    for (final value in [
      'bytes=100-',
      'bytes=20-10',
      'bytes=-0',
      'bytes=1-2,4-5',
      'bytes=-',
    ]) {
      expect(
        () => RipperRangeProxy.parseRange(value, 100),
        throwsFormatException,
      );
    }
  });

  late HttpServer cdn;
  late HttpServer alternate;
  late HttpClient client;
  late RipperRangeProxy proxy;
  late Uint8List source;
  late List<String> paths;
  late List<(String, int, int)> requests;
  late Set<int> interruptedEnds;
  late int active;
  late int peak;
  late List<Timer> timers;

  setUp(() async {
    source = Uint8List.fromList(List.generate(1100000, (i) => (i * 37) % 251));
    paths = [];
    requests = [];
    interruptedEnds = {};
    timers = [];
    active = peak = 0;
    Future<void> serve(HttpRequest request) async {
      paths.add(request.uri.path);
      active++;
      peak = max(peak, active);
      final response = request.response;
      unawaited(
        response.done.then((_) => active--, onError: (Object _) => active--),
      );
      try {
        final range = RipperRangeProxy.parseRange(
          request.headers.value('range'),
          source.length,
        );
        final (start, end) = range;
        requests.add((request.uri.path, start, end));
        if (request.uri.path == '/forbidden') {
          response.statusCode = 403;
          await response.close();
          return;
        }
        if (request.uri.path == '/ignored') {
          response.statusCode = 200;
          await response.close();
          return;
        }
        response.statusCode = 206;
        final reportedTotal = request.uri.path == '/changed' && start > 0
            ? source.length + 100
            : source.length;
        final reportedStart = request.uri.path == '/wrong' ? start + 1 : start;
        response.headers.set(
          'Content-Range',
          'bytes $reportedStart-$end/$reportedTotal',
        );
        var body = source.sublist(start, end + 1);
        if (request.uri.path == '/resume' &&
            start >= 65536 &&
            body.length > 65536 &&
            interruptedEnds.add(end)) {
          response.add(body.sublist(0, 65536));
          await response.flush();
          // Verified headers, then an interrupted body. The next request must
          // start at the last received byte, even on another CDN.
          await response.close();
          return;
        }
        if (request.uri.path == '/short') {
          body = body.sublist(0, body.length ~/ 2);
        }
        if (request.uri.path == '/large') {
          body = Uint8List.fromList([...body, 0]);
        }
        void send() {
          try {
            response.add(body);
            unawaited(response.close().catchError((Object _) {}));
          } catch (_) {}
        }

        if (request.uri.path == '/seek' && start > 0 && start < 900000) {
          timers.add(Timer(const Duration(milliseconds: 200), send));
        } else if (request.uri.path == '/slow') {
          timers.add(Timer(const Duration(seconds: 3), send));
        } else {
          // Different delays force out-of-order completion and real overlap.
          timers.add(Timer(Duration(milliseconds: start % 7 + 10), send));
        }
      } catch (_) {
        try {
          await response.close();
        } catch (_) {}
      }
    }

    cdn = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
      ..listen(serve);
    alternate = await HttpServer.bind(InternetAddress.loopbackIPv4, 0)
      ..listen(serve);
    client = HttpClient();
    proxy = RipperRangeProxy(userAgent: 'test');
    await proxy.start();
  });

  tearDown(() async {
    proxy.close();
    client.close(force: true);
    for (final timer in timers) {
      timer.cancel();
    }
    await cdn.close(force: true);
    await alternate.close(force: true);
  });

  Uri endpoint(String path) => Uri.parse('http://127.0.0.1:${cdn.port}$path');
  String register(List<String> paths) => proxy.registerCandidates([
    for (final (index, path) in paths.indexed)
      index.isEven
          ? endpoint(path)
          : endpoint(path).replace(port: alternate.port),
  ]);
  Future<(HttpClientResponse, List<int>)> fetch(
    String url, {
    String? range,
    String method = 'GET',
  }) async {
    final req = await client.openUrl(method, Uri.parse(url));
    if (range != null) req.headers.set('range', range);
    final res = await req.close();
    final bytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
    return (res, bytes);
  }

  test(
    'parallel chunks arrive in exact file order with shared connection limit',
    () async {
      // Two tracks: a newer request on the same track replaces the older one.
      final results = await Future.wait([
        fetch(register(['/good'])),
        fetch(register(['/good']), range: 'bytes=3-800000'),
      ]);
      expect(results[0].$1.statusCode, 200);
      expect(results[0].$2, source);
      expect(results[1].$1.statusCode, 206);
      expect(results[1].$2, source.sublist(3, 800001));
      expect(peak, greaterThan(1));
      expect(peak, lessThanOrEqualTo(6));
    },
  );

  test('a request from the file start needs no separate probe', () async {
    final result = await fetch(register(['/good']));
    expect(result.$2, source);
    expect(requests.first, ('/good', 0, 65535));
    expect(requests.where((r) => r.$2 == 0 && r.$3 == 0), isEmpty);
  });

  test(
    'network speed counts upstream payload once and expires when idle',
    () async {
      expect(proxy.downloadSpeed, isNull);
      final url = register(['/good']);
      expect(proxy.downloadSpeed, 0);
      expect((await fetch(url, range: 'bytes=0-4095')).$2.length, 4096);
      expect(proxy.downloadSpeed, 4096);
      await Future<void>.delayed(const Duration(milliseconds: 1050));
      expect(proxy.downloadSpeed, 0);
    },
  );

  test('a file shorter than the probe is served whole', () async {
    source = Uint8List.fromList(List.generate(1000, (i) => i % 251));
    final url = register(['/good']);
    final whole = await fetch(url);
    expect(whole.$1.statusCode, 200);
    expect(whole.$2, source);
    expect(
      (await fetch(url, range: 'bytes=10-99')).$2,
      source.sublist(10, 100),
    );
  });

  test('HEAD, suffix, open-ended seek and 416 responses', () async {
    final url = register(['/good']);
    final head = await fetch(url, method: 'HEAD');
    expect(head.$1.contentLength, source.length);
    expect(head.$2, isEmpty);
    expect(
      (await fetch(url, range: 'bytes=-19')).$2,
      source.sublist(source.length - 19),
    );
    expect(
      (await fetch(url, range: 'bytes=1099900-')).$2,
      source.sublist(1099900),
    );
    expect((await fetch(url, range: 'bytes=2000000-')).$1.statusCode, 416);
  });

  for (final bad in [
    '/forbidden',
    '/ignored',
    '/wrong',
    '/short',
    '/large',
    '/changed',
  ]) {
    test(
      'rejects $bad and retries another CDN without corrupting bytes',
      () async {
        final result = await fetch(register([bad, '/good']));
        expect(result.$1.statusCode, 200);
        expect(result.$2, source);
        expect(paths, contains(bad));
        expect(paths, contains('/good'));
      },
    );
  }

  test('slow first response is hedged before its first-byte timeout', () async {
    final watch = Stopwatch()..start();
    final result = await fetch(
      register(['/slow', '/good']),
      range: 'bytes=0-100',
    );
    expect(result.$2, source.sublist(0, 101));
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
  });

  test(
    'all invalid upstream responses produce 502, never fake media bytes',
    () async {
      final result = await fetch(register(['/wrong']));
      expect(result.$1.statusCode, 502);
      expect(result.$2, isEmpty);
    },
  );

  test('session close cancels active and queued ranges promptly', () async {
    final url = register(['/slow']);
    final pending = fetch(url)
        .then<Object>((value) => value, onError: (Object e) => e);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    proxy.close();
    await pending.timeout(const Duration(seconds: 1));
    final count = paths.length;
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(paths.length, count);
  });

  test(
    'unknown paths cannot turn the listener into an arbitrary URL proxy',
    () async {
      final url = Uri.parse(register(['/good']));
      final result = await fetch(
        url.replace(path: '/https://example.com').toString(),
      );
      expect(result.$1.statusCode, 404);
      expect(paths, isEmpty);
    },
  );
  test(
    'a seek disconnect stops old work and new ranges remain usable',
    () async {
      // Several windows long: work that outlived the disconnect would go on
      // to request ranges past the first window.
      source = Uint8List.fromList(
        List.generate(6 * 1024 * 1024, (i) => (i * 37) % 251),
      );
      final url = Uri.parse(register(['/seek']));
      final socket = await Socket.connect(url.host, url.port);
      socket.write('GET ${url.path} HTTP/1.1\r\nHost: ${url.host}\r\n\r\n');
      await socket.flush();
      await socket.first;
      socket.destroy();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final oldCount = paths.length;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(paths.length, oldCount);
      expect(requests.every((r) => r.$2 < 64 * 1024 + 4 * 1024 * 1024), isTrue);
      final next = await fetch(url.toString(), range: 'bytes=900000-900999');
      expect(next.$2, source.sublist(900000, 901000));
    },
  );
  test('a newer request for a track replaces the older one', () async {
    final url = Uri.parse(register(['/seek']));
    final older = await Socket.connect(url.host, url.port);
    older.write('GET ${url.path} HTTP/1.1\r\nHost: ${url.host}\r\n\r\n');
    await older.flush();
    var received = 0;
    final started = Completer<void>();
    final ended = Completer<void>();
    older.listen(
      (data) {
        received += data.length;
        if (!started.isCompleted) started.complete();
      },
      onError: (Object _) {
        if (!ended.isCompleted) ended.complete();
      },
      onDone: () {
        if (!ended.isCompleted) ended.complete();
      },
    );
    await started.future;
    // Like mpv's seek: the new range is requested while the old connection
    // is still open.
    final next = await fetch(url.toString(), range: 'bytes=900000-900999');
    expect(next.$2, source.sublist(900000, 901000));
    await ended.future.timeout(const Duration(seconds: 1));
    expect(received, lessThan(source.length));
    older.destroy();
  });
  test(
    'Media3 concurrent ranges on one track complete without cancellation',
    () async {
      proxy.close();
      proxy = RipperRangeProxy(
        supersedeTrackRequests: false,
        userAgent: 'test',
      );
      await proxy.start();
      final url = register(['/seek']);
      final older = fetch(url, range: 'bytes=65536-400000');
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final next = fetch(url, range: 'bytes=900000-900999');
      final results = await Future.wait([older, next]);
      expect(results[0].$1.statusCode, 206);
      expect(results[0].$2, source.sublist(65536, 400001));
      expect(results[1].$1.statusCode, 206);
      expect(results[1].$2, source.sublist(900000, 901000));
    },
  );

  test('2 MiB media does not become dozens of tiny round trips', () async {
    source = Uint8List(2 * 1024 * 1024);
    proxy.close();
    proxy = RipperRangeProxy(userAgent: 'test');
    await proxy.start();
    final result = await fetch(register(['/good']));
    expect(result.$2, source);
    expect(paths.length, lessThanOrEqualTo(10));
  });

  test('audio is not fetched as 64 KiB round trips', () async {
    source = Uint8List(2 * 1024 * 1024);
    final result = await fetch(
      proxy.registerCandidates([endpoint('/good')], isAudio: true),
    );
    expect(result.$2, source);
    expect(paths.length, lessThanOrEqualTo(10));
  });

  test(
    'interrupted verified pieces resume without dropping or repeating bytes',
    () async {
      proxy.close();
      proxy = RipperRangeProxy(userAgent: 'test');
      await proxy.start();
      final result = await fetch(register(['/resume']));
      expect(result.$2, source);
      final pieces = requests.where((r) => r.$2 >= 65536).toList();
      expect(
        pieces.any(
          (a) => pieces.any((b) => a.$3 == b.$3 && b.$2 == a.$2 + 65536),
        ),
        isTrue,
      );
    },
  );
}
