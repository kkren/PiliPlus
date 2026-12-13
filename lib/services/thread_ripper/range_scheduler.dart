part of 'adaptive_range_proxy.dart';

enum _Priority { critical, media, warmup }

class _Scheduler {
  _Scheduler(this.client, this.userAgent, this.referer);

  static const _kib = 1024;
  static const _hostCap = 6;
  static const _globalCap = 32;
  static const _minPiece = 192 * _kib;

  final HttpClient client;
  final String userAgent;
  final String referer;
  final _clock = Stopwatch()..start();
  final _ticks = List.filled(20, -1);
  final _downloaded = List.filled(20, 0);

  // Match Media3's one-second window of 50 ms buckets. This is independent
  // of per-host throughput estimates used for range scheduling.
  void recordDownload(int count, int now) {
    final tick = now ~/ 50;
    final i = tick % _ticks.length;
    if (_ticks[i] != tick) {
      _ticks[i] = tick;
      _downloaded[i] = 0;
    }
    _downloaded[i] += count;
  }

  int get downloadSpeed {
    final tick = _now ~/ 50;
    var total = 0;
    for (var i = 0; i < _ticks.length; i++) {
      if (tick - _ticks[i] < _ticks.length) total += _downloaded[i];
    }
    return total;
  }

  final _hosts = <String, _Host>{};
  final _knownHosts = <String>{..._seedHosts};
  final _accepted = <String>{};
  final _rejected = <String>{};
  final _transfers = <_Transfer>{};
  final _running = <_Attempt>{};
  final _recentFailures = <int>[];
  Timer? _timer;
  bool _closed = false;
  bool integrityFailed = false;
  int _offUntil = 0;
  int _rotation = 0;
  int _lastDelivery = -30001;

  int get _now => _clock.elapsedMilliseconds;
  bool get enabled => !_closed && !integrityFailed && _now >= _offUntil;

  void learnHosts(_Track track) {
    if (track.fixture) return;
    for (final url in track.urls) {
      if (_official(url) && !_peer(url) && url.path.contains('/upgcxcode/')) {
        _knownHosts.add(url.host);
      }
    }
  }

  List<_Candidate> _candidates(_Track track) {
    if (track.fixture) {
      return track.urls.map((url) => _Candidate(url, 0)).toList();
    }
    final candidates = <Uri, _Candidate>{};
    for (final url in track.urls) {
      if (!_official(url) && !_peer(url)) continue;
      final listedUrl = url.replace(scheme: 'https', port: 443);
      final listed = _Candidate(listedUrl, 0);
      if (!_peer(url)) candidates[listedUrl] = listed;
      if (url.path.contains('/upgcxcode/')) {
        for (final host in _knownHosts) {
          final moved = url.replace(
            scheme: 'https',
            host: host,
            port: 443,
            userInfo: '',
            fragment: '',
          );
          final foreign = _akamai(moved) != (listed.family == 'akam');
          candidates.putIfAbsent(
            moved,
            () => _Candidate(
              moved,
              foreign ? 7 : 2,
              akamai: listed.family == 'akam',
            ),
          );
        }
      } else if (_peer(url)) {
        final source = url.queryParameters['xy_usource'];
        if (source != null) {
          final moved = url.replace(
            scheme: 'https',
            host: source,
            port: 443,
            userInfo: '',
            fragment: '',
          );
          if (_official(moved) && !_peer(moved)) {
            candidates[moved] = _Candidate(moved, 4);
          }
        } else if (RegExp(r'^/v\d+/resource(?:/|$)').hasMatch(url.path)) {
          final proxy = Uri.https('proxy-tf-all-ws.bilivideo.com', '/', {
            'url': url.toString(),
          });
          candidates[proxy] = _Candidate(proxy, 5);
        }
      }
    }
    return candidates.values.toList();
  }

  _Transfer start(
    _Track track,
    int start,
    int end,
    _Priority priority, {
    bool probe = false,
    bool direct = false,
  }) {
    final transfer = _Transfer(
      track,
      start,
      end,
      priority,
      _now,
      direct ? [_Candidate(track.original, 0)] : _candidates(track),
      probe: probe,
      direct: direct,
    );
    if (_closed ||
        (!direct &&
            (!enabled ||
                transfer.candidates.isEmpty ||
                (track.nativeRetry[(start, end)] ?? 0) > _now))) {
      transfer.result.completeError(const _DirectPlayback());
      return transfer;
    }
    final (rate, ttfb) = _typical();
    final length = end - start + 1;
    final owners = _owners(transfer, min(length, 1024 * _kib));
    final count =
        probe ||
            direct ||
            length < (2 * rate * ttfb).clamp(128 * _kib, 1024 * _kib)
        ? 1
        : (length /
                  (rate * (4 * ttfb).clamp(600, 1500)).clamp(
                    _minPiece,
                    4096 * _kib,
                  ))
              .ceil()
              .clamp(1, min(16, 4 * max(1, owners.length)));
    for (var i = 0; i < count; i++) {
      transfer.pieces.add(
        _Segment(
          start + length * i ~/ count,
          start + length * (i + 1) ~/ count - 1,
        ),
      );
    }
    transfer.rescues = min(4, (count + 3) ~/ 4);
    _transfers.add(transfer);
    _timer ??= Timer.periodic(const Duration(milliseconds: 50), (_) => _tick());
    _pump();
    return transfer;
  }

  Future<Uint8List> direct(
    _Track track,
    int start,
    int end,
    _Cancel cancel, {
    bool probe = false,
  }) async {
    final transfer = this.start(
      track,
      start,
      end,
      _Priority.critical,
      probe: probe,
      direct: true,
    );
    cancel.listeners.add(transfer.cancel);
    try {
      return await transfer.result.future;
    } finally {
      cancel.listeners.remove(transfer.cancel);
    }
  }

  void promote(_Transfer job) {
    if (job.result.isCompleted || job.priority != _Priority.warmup) return;
    job
      ..priority = _Priority.critical
      ..startRaces = true;
    _pump();
  }

  void close() {
    _closed = true;
    _timer?.cancel();
    _timer = null;
    for (final transfer in _transfers.toList()) {
      transfer.cancel();
    }
  }

  _Host _host(String key) => _hosts.putIfAbsent(key, _Host.new);

  (double, double) _typical() {
    final rates = _hosts.values
        .map((host) => _estimate(host.rates))
        .whereType<double>()
        .toList();
    final ttfbs = _hosts.values
        .map((host) => _estimate(host.ttfbs, latency: true))
        .whereType<double>()
        .toList();
    return (
      rates.isEmpty ? 768 * _kib / 1000 : _median(rates),
      ttfbs.isEmpty ? 350 : _median(ttfbs),
    );
  }

  bool _usable(_Transfer transfer, _Candidate candidate) {
    final host = _host(candidate.host);
    return !candidate.expiring &&
        !_rejected.contains(candidate.key) &&
        (host.refused[candidate.family] ?? 0) <= _now &&
        (transfer.track.refused[candidate.url] ?? 0) <= _now &&
        (transfer.track.excluded[candidate.host] ?? 0) <= _now;
  }

  List<_Choice> _options(
    _Transfer job,
    int bytes, {
    bool ignoreCapacity = false,
  }) {
    final grouped = <String, List<_Candidate>>{};
    for (final address in job.candidates) {
      if (job.direct || _usable(job, address)) {
        (grouped[address.host] ??= []).add(address);
      }
    }
    final (typicalRate, typicalTtfb) = _typical();
    final options = <_Choice>[];
    for (final entry in grouped.entries) {
      final host = _host(entry.key);
      if (!job.direct && host.cooldown > _now) continue;
      final running = _running
          .where((attempt) => attempt.address.host == entry.key)
          .toList();
      if (!ignoreCapacity && running.length >= _hostCap) continue;
      final ownRate = _estimate(host.rates);
      var rate = ownRate ?? typicalRate;
      final receiving = running
          .where(
            (attempt) => attempt.firstAt != null && !attempt.cancel.cancelled,
          )
          .toList();
      final combined = receiving.fold<double>(
        0,
        (rate, attempt) => rate + attempt.rateAt(_now),
      );
      if (combined > 0) rate = min(rate, combined / receiving.length);
      final ttfb =
          (_estimate(host.ttfbs, latency: true) ?? typicalTtfb) *
          (_now - host.lastUsed > 30000 ? 2 : 1);
      final known = entry.value
          .where((address) => address.key == host.lastAddress)
          .firstOrNull;
      final family = entry.value
          .where((address) => host.families.contains(address.family))
          .toList();
      final pool = family.isNotEmpty ? family : entry.value;
      final tier = pool.map((item) => item.tier).reduce(min);
      final preferred = pool.where((item) => item.tier == tier).toList();
      final address = known ?? preferred[_rotation % preferred.length];
      options.add(
        _Choice(address, rate, ttfb, ownRate != null, running.length, bytes),
      );
    }
    return options;
  }

  Set<String> _owners(_Transfer job, int bytes) {
    final measured = _options(
      job,
      bytes,
      ignoreCapacity: true,
    ).where((option) => option.measured).toList();
    if (measured.isEmpty) return {};
    final fastest = measured.map((option) => option.eta).reduce(min);
    return {
      for (final option in measured)
        if (option.eta <= 1.25 * fastest) option.address.host,
    };
  }

  _Choice? _choose(
    _Transfer job,
    _Segment piece, {
    bool race = false,
    bool explore = false,
  }) {
    final length = piece.end - piece.frontier + 1;
    var options = _options(job, length)
        .where(
          (option) => piece.active.every(
            (attempt) => attempt.address.host != option.address.host,
          ),
        )
        .toList();
    if (options.isEmpty) return null;
    if (!race && !job.direct && job.priority != _Priority.warmup) {
      final owners = _owners(job, length);
      if (owners.isNotEmpty) {
        final availableOwners = options
            .where((option) => owners.contains(option.address.host))
            .toList();
        // A busy owner can keep another piece from starting, but it cannot
        // block a retry after all available owners have already failed it.
        if (availableOwners.isEmpty && piece.tried.isEmpty) return null;
        if (availableOwners.any(
          (option) => !piece.tried.contains(option.address.host),
        )) {
          options = availableOwners;
        }
      }
    }
    final untried = options
        .where((option) => !piece.tried.contains(option.address.host))
        .toList();
    if (untried.isNotEmpty) options = untried;
    final unknown = options.where((option) => !option.measured).toList();
    final preferUnknown =
        unknown.isNotEmpty &&
        (explore ||
            unknown.length == options.length ||
            job.priority == _Priority.warmup);
    if (preferUnknown) {
      options = unknown;
    } else if (race) {
      options = options.where((option) => option.measured).toList();
    }
    options.sort((a, b) {
      if (preferUnknown) {
        final tier = min(
          2,
          a.address.tier ~/ 2,
        ).compareTo(min(2, b.address.tier ~/ 2));
        if (tier != 0) return tier;
      }
      if (preferUnknown ||
          (!race && length >= 256 * _kib && job.pieces.length > 1)) {
        final load = a.active.compareTo(b.active);
        if (load != 0) return load;
      }
      return a.eta.compareTo(b.eta);
    });
    return options.first;
  }

  bool _hasRoom(_Transfer job) =>
      _running.length < _globalCap &&
      (job.priority != _Priority.warmup ||
          (_running.length < _globalCap - 2 &&
              _running
                      .where(
                        (attempt) => attempt.job.priority == _Priority.warmup,
                      )
                      .length <
                  4));

  void _pump() {
    if (_closed) return;
    final ordered = _transfers.where((job) => !job.result.isCompleted).toList()
      ..sort((a, b) {
        final priority = a.priority.index.compareTo(b.priority.index);
        return priority == 0 ? a.started.compareTo(b.started) : priority;
      });
    for (final job in ordered) {
      if (!_hasRoom(job)) continue;
      for (final piece in job.pieces) {
        if (!_hasRoom(job)) break;
        if (piece.done ||
            piece.active.isNotEmpty ||
            piece.frontier > piece.end) {
          continue;
        }
        final target = _choose(job, piece);
        if (target != null) _launch(job, piece, target);
      }
      if (!job.direct && job.startRaces && job.pieces.first.active.isNotEmpty) {
        job.startRaces = false;
        if (job.pieces.length == 1) {
          final width = switch (job.priority) {
            _Priority.critical => 3,
            _Priority.media => 2,
            _Priority.warmup => 1,
          };
          for (var i = 1; i < width; i++) {
            if (!_race(job, job.pieces.first, explore: true)) break;
          }
        } else if (job.priority != _Priority.warmup) {
          final tail = job.pieces.last;
          if (tail.active.isNotEmpty) {
            _race(job, tail, explore: true, unknownOnly: true);
          }
        }
      }
    }
  }

  bool _race(
    _Transfer job,
    _Segment piece, {
    bool explore = false,
    bool unknownOnly = false,
  }) {
    if (job.direct || piece.extras >= 2 || !_hasRoom(job)) return false;
    final choice = _choose(job, piece, race: true, explore: explore);
    if (choice == null || (unknownOnly && choice.measured)) return false;
    piece.extras++;
    _launch(job, piece, choice);
    return true;
  }

  void _launch(_Transfer job, _Segment piece, _Choice choice) {
    final attempt = _Attempt(
      job,
      piece,
      choice,
      _now,
      gap: _estimate(_host(choice.address.host).gaps, latency: true),
    );
    _rotation++;
    piece.active.add(attempt);
    piece.tried.add(choice.address.host);
    _running.add(attempt);
    unawaited(_run(attempt));
  }

  void _fail(_Transfer job, Exception error) {
    if (job.result.isCompleted) return;
    job.result.completeError(error);
    for (final piece in job.pieces) {
      for (final attempt in piece.active) {
        attempt.cancel.cancel();
      }
    }
    if (job.priority == _Priority.warmup ||
        job.direct ||
        error is _IntegrityFailure) {
      return;
    }
    job.track.nativeRetry.removeWhere((_, expires) => expires <= _now);
    job.track.nativeRetry[(job.start, job.end)] = _now + 30000;
    _recentFailures.removeWhere((time) => _now - time >= 60000);
    _recentFailures.add(_now);
    if (_recentFailures.length >= 3) {
      _offUntil = _now + 30000;
      _recentFailures.clear();
    }
  }

  void _tick() {
    final now = _now;
    _transfers.removeWhere((job) => job.result.isCompleted);
    if (_transfers.isEmpty && _running.isEmpty) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    for (final job in _transfers.toList()) {
      if ((job.covered == 0 &&
              now - job.started >= (job.direct ? 5500 : 4800)) ||
          now - job.lastProgress >= 8000 ||
          (!job.direct &&
              job.candidates.every((address) => !_usable(job, address)))) {
        _fail(job, const HttpException('No usable CDN range response'));
        continue;
      }
      if (job.direct || job.priority == _Priority.warmup) continue;
      for (final piece in job.pieces.toList()) {
        final active =
            piece.active.where((attempt) => !attempt.cancel.cancelled).toList()
              ..sort((a, b) => b.position.compareTo(a.position));
        if (piece.done || active.isEmpty) continue;
        final lead = active.first;
        for (final lag in active.skip(1)) {
          if ((!lag.probe || lag.bytes >= 64 * _kib) &&
              (lag.firstAt == null
                  ? lead.bytes >= 64 * _kib
                  : lag.position < lead.position)) {
            lag.cancel.cancel();
          }
        }
        final urgency = job.priority == _Priority.critical ? 0.7 : 0.85;
        final soft = lead.firstAt == null ? lead.ttfbSoft : lead.stallSoft;
        final quiet = now - (lead.lastAt ?? lead.started);
        if (quiet >= soft * urgency &&
            (active.length == 1 ||
                active.every((attempt) => attempt.firstAt == null))) {
          _race(job, piece);
        } else if (active.length == 1 &&
            lead.firstAt != null &&
            now - lead.firstAt! >= 250) {
          _relieve(job, piece, lead, now);
        }
        if (lead.firstAt != null &&
            quiet >= 2 * lead.stallSoft * urgency &&
            now - _host(lead.address.host).lastDelivery >=
                2 * lead.stallSoft * urgency &&
            (piece.active.length > 1 || now - lead.started >= 7500)) {
          lead.stalled = true;
          lead.cancel.cancel();
        }
      }
    }
    _pump();
  }

  void _relieve(_Transfer job, _Segment piece, _Attempt lead, int now) {
    final rate = lead.rateAt(now);
    final remaining = piece.end - piece.frontier + 1;
    final deadline =
        job.started + (job.priority == _Priority.critical ? 0 : 1500);
    final eta = now + remaining / rate;
    if (eta < deadline - 500 || !_hasRoom(job)) return;
    // Divide the tail where both hosts would finish at about the same time.
    if (rate > 0 && remaining >= 2 * _minPiece && job.pieces.length < 16) {
      final target = _choose(job, piece);
      if (target != null) {
        final keep =
            (rate *
                    (target.ttfb + remaining / target.rate) /
                    (1 + rate / target.rate))
                .ceil();
        if (keep >= max(_minPiece, rate * target.ttfb) &&
            remaining - keep >= _minPiece) {
          final split = piece.frontier + keep;
          final tail = _Segment(split, piece.end);
          piece.end = split - 1;
          job.pieces.add(tail);
          _launch(job, tail, target);
          return;
        }
      }
    }
    final delivered = job.rateAt(now);
    final previous = job.lastHedge;
    if (job.saturated ||
        (job.track.bandwidth > 0 && delivered >= job.track.bandwidth / 1000) ||
        (previous != null && now - previous.$1 < 500)) {
      return;
    }
    if (previous != null && previous.$2 > 0 && delivered <= previous.$2) {
      job.saturated = true;
      return;
    }
    final (typical, _) = _typical();
    final late = eta > deadline && job.rescues > 0;
    if ((rate < .6 * typical || late) && _race(job, piece, explore: true)) {
      if (late) job.rescues--;
      job.lastHedge = (now, delivered);
    }
  }

  Future<HttpClientResponse> open(
    Uri url,
    String? range,
    _Cancel cancel, {
    String method = 'GET',
    bool accelerated = false,
  }) async {
    final watch = Stopwatch()..start();
    const timeout = Duration(milliseconds: 5500);
    for (var redirects = 0; redirects <= 5; redirects++) {
      cancel.check();
      final pending = client.openUrl(method, url);
      final HttpClientRequest request;
      try {
        request = await cancel.bind(pending.timeout(timeout - watch.elapsed));
      } on Exception {
        unawaited(
          pending.then((request) => request.abort(), onError: (Object _) {}),
        );
        rethrow;
      }
      void abort() => request.abort();
      cancel.listeners.add(abort);
      try {
        request.followRedirects = !accelerated;
        request.headers
          ..set(HttpHeaders.acceptEncodingHeader, 'identity')
          ..set(HttpHeaders.userAgentHeader, userAgent)
          ..set(HttpHeaders.refererHeader, referer);
        if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
        final response = await cancel.bind(
          request.close().timeout(timeout - watch.elapsed),
        );
        if (!accelerated || !response.isRedirect) return response;
        final location = response.headers.value(HttpHeaders.locationHeader);
        final next = location == null ? null : url.resolve(location);
        unawaited(response.listen(null).cancel());
        if (next == null ||
            next.userInfo.isNotEmpty ||
            _peerHost(next) ||
            (!_official(next) &&
                !_akamai(next) &&
                !(next.host == url.host && next.port == url.port))) {
          throw const _RejectedResponse(_Outcome.invalid);
        }
        if (next.scheme != 'https' &&
            (next.host != url.host ||
                next.port != url.port ||
                next.scheme != url.scheme)) {
          throw const _RejectedResponse(_Outcome.invalid);
        }
        url = next;
      } on Exception {
        request.abort();
        rethrow;
      } finally {
        cancel.listeners.remove(abort);
      }
    }
    throw const _RejectedResponse(_Outcome.invalid);
  }

  Future<_Outcome> _receive(_Attempt attempt) async {
    final job = attempt.job;
    final piece = attempt.piece;
    final start = attempt.position;
    final requestedEnd = piece.end;
    final response = await open(
      attempt.address.url,
      'bytes=$start-$requestedEnd',
      attempt.cancel,
      accelerated: !job.direct,
    );
    final stream = StreamIterator(response);
    try {
      attempt.cancel.check();
      final status = response.statusCode;
      if (status != 206) {
        final outcome = switch (status) {
          401 || 403 => _Outcome.refused,
          404 || 410 => _Outcome.missing,
          412 || 429 || 503 => _Outcome.throttled,
          >= 500 => _Outcome.network,
          _ => _Outcome.invalid,
        };
        return outcome;
      }
      final range = _contentRange.firstMatch(
        response.headers.value(HttpHeaders.contentRangeHeader) ?? '',
      );
      if (range == null) return _Outcome.invalid;
      final first = int.tryParse(range[1]!);
      final last = int.tryParse(range[2]!);
      final total = int.tryParse(range[3]!);
      if (first != start ||
          last == null ||
          total == null ||
          last >= total ||
          last < start ||
          (last != requestedEnd &&
              !(job.probe && last == total - 1 && last < requestedEnd)) ||
          (job.track.total != null && job.track.total != total) ||
          (response.contentLength >= 0 &&
              response.contentLength != last - start + 1) ||
          (response.headers.value(HttpHeaders.contentEncodingHeader) ??
                  'identity') !=
              'identity') {
        return _Outcome.invalid;
      }
      job.track.total = total;
      if (job.probe) {
        piece.end = last;
        job.end = last;
      }
      var offset = start;
      while (await attempt.cancel.bind(
        stream.moveNext().timeout(const Duration(seconds: 8)),
      )) {
        final chunk = stream.current;
        if (chunk.isEmpty) continue;
        final now = _now;
        recordDownload(chunk.length, now);
        final previous = attempt.lastAt;
        if (previous != null) {
          attempt.gaps.add((now - previous).toDouble());
          if (attempt.gaps.length > 64) attempt.gaps.removeAt(0);
        }
        if (attempt.firstAt == null) {
          attempt
            ..firstAt = now
            ..firstChunk = chunk.length;
        }
        attempt
          ..lastAt = now
          ..bytes += chunk.length
          ..meter.add((now, attempt.bytes));
        _trimMeter(attempt.meter, now);
        _host(attempt.address.host).lastDelivery = _lastDelivery = now;
        if (offset + chunk.length > last + 1) return _Outcome.invalid;
        final end = min(offset + chunk.length, piece.end + 1);
        final overlap = min(end, piece.frontier);
        for (var at = offset; at < overlap; at++) {
          if (job.buffer[at - job.start] != chunk[at - offset]) {
            throw const _IntegrityFailure();
          }
        }
        if (end > piece.frontier) {
          final added = end - piece.frontier;
          job.buffer.setRange(
            piece.frontier - job.start,
            end - job.start,
            chunk,
            piece.frontier - offset,
          );
          job
            ..covered += added
            ..lastProgress = now
            ..meter.add((now, job.covered));
          _trimMeter(job.meter, now);
          piece.frontier = end;
          piece.tried.clear();
        }
        attempt.position = end;
        offset += chunk.length;
        // The remainder of a split piece belongs to its new owner.
        if (piece.end < last && end > piece.end) return _Outcome.ok;
      }
      return offset == last + 1 ? _Outcome.ok : _Outcome.network;
    } finally {
      unawaited(stream.cancel());
    }
  }

  Future<void> _run(_Attempt attempt) async {
    final job = attempt.job;
    final piece = attempt.piece;
    var outcome = _Outcome.network;
    try {
      outcome = await _receive(attempt);
    } on _IntegrityFailure catch (error) {
      integrityFailed = true;
      for (final active in _transfers.toList()) {
        if (!active.direct) _fail(active, error);
      }
    } on _RejectedResponse catch (error) {
      outcome = error.outcome;
    } on Exception {
      if (attempt.cancel.cancelled) {
        outcome = attempt.stalled ? _Outcome.stall : _Outcome.canceled;
      }
    } finally {
      _running.remove(attempt);
      piece.active.remove(attempt);
    }
    if (!job.direct && !integrityFailed) _learn(attempt, outcome);
    if (!job.result.isCompleted && !piece.done) {
      if (outcome == _Outcome.ok && piece.frontier > piece.end) {
        piece.done = true;
        for (final other in piece.active) {
          other.cancel.cancel();
        }
        if (job.pieces.every((item) => item.done)) {
          job.result.complete(
            Uint8List.sublistView(job.buffer, 0, job.end - job.start + 1),
          );
        }
      } else if (outcome != _Outcome.canceled &&
          piece.frontier > piece.end &&
          piece.active.isEmpty) {
        // The body did not end cleanly. Do not commit a partially verified range.
        _fail(job, const HttpException('Invalid CDN body'));
      } else if (outcome != _Outcome.canceled &&
          (job.direct || (++piece.failures >= 6 && piece.active.isEmpty))) {
        _fail(job, const HttpException('CDN range failed'));
      }
    }
    _pump();
  }

  void _learn(_Attempt attempt, _Outcome outcome) {
    final job = attempt.job;
    final address = attempt.address;
    final host = _host(address.host);
    final now = _now;
    host.lastUsed = now;
    final first = attempt.firstAt;
    if (first != null &&
        (outcome == _Outcome.ok || outcome == _Outcome.canceled)) {
      host.sample(host.ttfbs, max(1, first - attempt.started).toDouble());
      final duration = attempt.lastAt! - first;
      final bytes = attempt.bytes - attempt.firstChunk;
      if (duration > 0 &&
          bytes >= 16 * _kib &&
          (host.rates.isEmpty ||
              (outcome == _Outcome.ok && attempt.bytes >= 48 * _kib))) {
        host.sample(host.rates, bytes / duration);
      }
      if (attempt.gaps.isNotEmpty) {
        final sorted = [...attempt.gaps]..sort();
        host.sample(host.gaps, sorted[(sorted.length * .9).ceil() - 1]);
      }
    }
    switch (outcome) {
      case _Outcome.ok:
        host.failures = 0;
        host.families.add(address.family);
        host.refused.remove(address.family);
        host.lastAddress = address.key;
        _accepted.add(address.key);
      case _Outcome.missing || _Outcome.invalid:
        job.track.excluded[address.host] = 1 << 53;
      case _Outcome.refused:
        job.track.refused[address.url] = now + 60000;
        if (address.expiring ||
            (!_accepted.contains(address.key) &&
                host.families.contains(address.family) &&
                job.candidates.any(
                  (other) =>
                      other.key == address.key && other.host != address.host,
                ))) {
          _rejected.add(address.key);
        } else if (_accepted.contains(address.key) &&
            !host.families.contains(address.family)) {
          host.refused[address.family] = now + 30 * 60000;
        }
      case _Outcome.throttled:
        host.cooldown = max(
          host.cooldown,
          now + (2000 << min(host.failures++, 3)),
        );
      case _Outcome.network || _Outcome.stall:
        if (now - _lastDelivery < 3000 && now - host.lastDelivery > 2000) {
          host.cooldown = max(
            host.cooldown,
            now + (500 << min(host.failures++, 5)),
          );
        }
      case _Outcome.canceled:
        break;
    }
  }
}

final _contentRange = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');

class _RejectedResponse implements Exception {
  const _RejectedResponse(this.outcome);
  final _Outcome outcome;
}

class _Choice {
  _Choice(
    this.address,
    this.rate,
    this.ttfb,
    this.measured,
    this.active,
    int bytes,
  ) : eta = ttfb + bytes / rate;
  final _Candidate address;
  final double rate;
  final double ttfb;
  final bool measured;
  final int active;
  final double eta;
}

class _Transfer {
  _Transfer(
    this.track,
    this.start,
    this.end,
    this.priority,
    this.started,
    this.candidates, {
    required this.probe,
    required this.direct,
  }) : buffer = Uint8List(end - start + 1),
       lastProgress = started,
       meter = [(started, 0)];

  final _Track track;
  final int start;
  int end;
  _Priority priority;
  final int started;
  final List<_Candidate> candidates;
  final bool probe;
  final bool direct;
  final Uint8List buffer;
  final List<(int, int)> meter;
  final result = Completer<Uint8List>();
  final pieces = <_Segment>[];
  int lastProgress;
  int covered = 0;
  int rescues = 0;
  bool startRaces = true;
  bool saturated = false;
  (int, double)? lastHedge;

  double rateAt(int now) =>
      (covered - meter.first.$2) / max(1, now - meter.first.$1);

  void cancel() {
    if (result.isCompleted) return;
    result.completeError(const HttpException('Download cancelled'));
    for (final piece in pieces) {
      for (final attempt in piece.active) {
        attempt.cancel.cancel();
      }
    }
  }
}

class _Segment {
  _Segment(this.frontier, this.end);
  int frontier;
  int end;
  final active = <_Attempt>{};
  final tried = <String>{};
  bool done = false;
  int failures = 0;
  int extras = 0;
}

class _Attempt {
  _Attempt(this.job, this.piece, _Choice choice, this.started, {double? gap})
    : address = choice.address,
      position = piece.frontier,
      probe = !choice.measured,
      ttfbSoft = (2 * choice.ttfb).clamp(250, 1200),
      stallSoft = gap == null ? 600 : (4 * gap).clamp(300, 1000);

  final _Transfer job;
  final _Segment piece;
  final _Candidate address;
  final int started;
  final bool probe;
  final double ttfbSoft;
  final double stallSoft;
  final cancel = _Cancel();
  final gaps = <double>[];
  final meter = <(int, int)>[];
  int position;
  int? firstAt;
  int? lastAt;
  int firstChunk = 0;
  int bytes = 0;
  bool stalled = false;

  double rateAt(int now) {
    if (meter.length < 2) return 0;
    final (time, previous) = meter.first;
    return (bytes - previous) / max(1, now - time);
  }
}

void _trimMeter(List<(int, int)> meter, int now) {
  while (meter.length > 2 && (meter[1].$1 <= now - 500 || meter.length > 64)) {
    meter.removeAt(0);
  }
}
