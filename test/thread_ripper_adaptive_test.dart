import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:PiliPlus/services/thread_ripper/adaptive_range_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final source = Uint8List.fromList(List.generate(1200000, (i) => i % 251));
  late RipperRangeProxy proxy;
  late HttpClient player;
  late HttpServer primary;
  late HttpServer alternate;
  late List<(String, String?, int)> requests;
  late Map<int, int> active;
  late Map<int, int> peak;
  late Completer<void> warmed;
  late Completer<void> overlap;
  late int overlapStarts;
  late bool interrupted;

  setUp(() async {
    proxy = RipperRangeProxy(userAgent: 'test', supersedeTrackRequests: false);
    player = HttpClient();
    requests = [];
    active = {};
    peak = {};
    warmed = Completer<void>();
    overlap = Completer<void>();
    overlapStarts = 0;
    interrupted = false;

    Future<void> serve(HttpRequest request) async {
      final path = request.uri.path;
      final range = request.headers.value(HttpHeaders.rangeHeader);
      final port = request.connectionInfo!.localPort;
      requests.add((path, range, port));
      final count = active.update(
        port,
        (value) => value + 1,
        ifAbsent: () => 1,
      );
      peak.update(port, (value) => max(value, count), ifAbsent: () => count);
      final response = request.response;
      try {
        if (path == '/direct' && range != 'bytes=11-199') {
          response.statusCode = 403;
          return;
        }
        if (path == '/slow') {
          await Future<void>.delayed(const Duration(seconds: 2));
        }
        if (path == '/limited') {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        final (start, end) = RipperRangeProxy.parseRange(range, source.length);
        response.statusCode = range == null ? 200 : 206;
        if (range != null) {
          final first = path == '/invalid' ? start + 1 : start;
          response.headers.set(
            'Content-Range',
            'bytes $first-$end/${source.length}',
          );
        }
        final bytes = source.sublist(start, end + 1);
        if (path == '/resume' && start >= 65536 && !interrupted) {
          interrupted = true;
          response.add(bytes.sublist(0, 65536));
          await response.flush();
          return;
        }
        if ((path == '/different' || path == '/reference') && start > 0) {
          if (path == '/different') bytes[0] ^= 1;
          response
            ..bufferOutput = false
            ..contentLength = bytes.length
            ..add(bytes.sublist(0, 100));
          await response.flush();
          if (range == 'bytes=500-3000') {
            if (++overlapStarts == 2) overlap.complete();
            await overlap.future.timeout(const Duration(seconds: 2));
          }
          await Future<void>.delayed(const Duration(milliseconds: 150));
          response.add(bytes.sublist(100));
          return;
        }
        response.add(bytes);
      } finally {
        try {
          await response.close();
        } on Exception {
          // A losing racer or disconnected player can cancel in-flight work.
        } finally {
          active.update(port, (value) => value - 1);
          if (path == '/next-quality' && !warmed.isCompleted) warmed.complete();
        }
      }
    }

    primary = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    alternate = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    primary.listen((request) => serve(request).ignore());
    alternate.listen((request) => serve(request).ignore());
    await proxy.start();
  });

  tearDown(() async {
    proxy.close();
    player.close(force: true);
    await primary.close(force: true);
    await alternate.close(force: true);
  });

  Uri cdn(HttpServer server, String path) =>
      Uri.parse('http://127.0.0.1:${server.port}$path');

  Future<(int, List<int>)> read(
    String url, {
    String? range,
    String method = 'GET',
  }) async {
    final request = await player.openUrl(method, Uri.parse(url));
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    final response = await request.close();
    final body = await response.fold(
      <int>[],
      (result, chunk) => result..addAll(chunk),
    );
    return (response.statusCode, body);
  }

  test('bounded and open-ended ranges return exact media', () async {
    final url = proxy.registerCandidates([cdn(primary, '/media')]);
    final results = await Future.wait([
      read(url, range: 'bytes=0-1023'),
      read(url, range: 'bytes=900000-'),
    ]);
    expect(results[0].$1, 206);
    expect(results[0].$2, source.sublist(0, 1024));
    expect(results[1].$1, 206);
    expect(results[1].$2, source.sublist(900000));
    expect((await read(url)).$2, source);
    expect((await read(url, range: 'bytes=2000000-')).$1, 416);
  });

  test(
    'critical request races a distinct CDN before the slow one replies',
    () async {
      final url = proxy.registerCandidates([
        cdn(primary, '/slow'),
        cdn(alternate, '/media'),
      ]);
      final result = await read(
        url,
        range: 'bytes=0-1023',
      ).timeout(const Duration(seconds: 1));
      expect(result.$1, 206);
      expect(result.$2, source.sublist(0, 1024));
      expect(
        requests.map((request) => request.$1),
        containsAll(['/slow', '/media']),
      );
    },
  );

  test('an invalid Content-Range cannot supply media bytes', () async {
    final url = proxy.registerCandidates([
      cdn(primary, '/invalid'),
      cdn(alternate, '/media'),
    ]);
    final result = await read(url, range: 'bytes=0-1023');
    expect(result.$1, 206);
    expect(result.$2, source.sublist(0, 1024));
    final invalid = proxy.registerCandidates([cdn(primary, '/invalid')]);
    expect((await read(invalid, range: 'bytes=0-1023')).$1, 502);
  });

  test(
    'a failed accelerated request forwards the original Range header',
    () async {
      final url = proxy.registerCandidates([cdn(primary, '/direct')]);
      final result = await read(url, range: 'bytes=11-199');
      expect(result.$1, 206);
      expect(result.$2, source.sublist(11, 200));
      expect(requests.map((request) => request.$2), [
        'bytes=0-0',
        'bytes=11-199',
      ]);
    },
  );

  test(
    'overlapping responses are compared and a mismatch disables racing',
    () async {
      final url = proxy.registerCandidates([
        cdn(primary, '/reference'),
        cdn(alternate, '/different'),
      ]);
      await read(url, method: 'HEAD');
      final first = await read(url, range: 'bytes=500-3000');
      expect(first.$1, 206);
      expect(first.$2, source.sublist(500, 3001));
      final inconsistent = requests
          .where((request) => request.$1 == '/different')
          .length;
      expect(inconsistent, 2);
      final second = await read(url, range: 'bytes=700-5000');
      expect(second.$2, source.sublist(700, 5001));
      expect(
        requests.where((request) => request.$1 == '/different'),
        hasLength(inconsistent),
      );
    },
  );

  test('a truncated body resumes at its verified frontier', () async {
    final url = proxy.registerCandidates([cdn(primary, '/resume')]);
    final result = await read(url, range: 'bytes=0-300000');
    expect(result.$2, source.sublist(0, 300001));
    expect(
      requests.map((request) => request.$2),
      containsAllInOrder([
        'bytes=0-65535',
        'bytes=65536-300000',
        'bytes=131072-300000',
      ]),
    );
  });

  test('concurrent tracks respect the six requests per CDN cap', () async {
    final urls = List.generate(
      16,
      (_) => proxy.registerCandidates([cdn(primary, '/limited')]),
    );
    final results = await Future.wait(
      urls.map((url) => read(url, range: 'bytes=0-511')),
    );
    expect(results.every((result) => result.$1 == 206), isTrue);
    expect(peak[primary.port], 6);
  });

  test('quality switch uses the preloaded initialization and index', () async {
    final current = proxy.registerCandidates([
      cdn(primary, '/media'),
    ], indexEnd: 999);
    final next = proxy.registerCandidates([
      cdn(primary, '/next-quality'),
    ], indexEnd: 1999);
    expect((await read(current, range: 'bytes=0-999')).$1, 206);
    await warmed.future.timeout(const Duration(seconds: 1));
    final result = await read(next, range: 'bytes=1000-1999');
    expect(result.$2, source.sublist(1000, 2000));
    final warmup = requests
        .where((request) => request.$1 == '/next-quality')
        .toList();
    expect(warmup.map((request) => request.$2), ['bytes=0-1999']);
  });
}
