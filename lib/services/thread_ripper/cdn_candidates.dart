part of 'adaptive_range_proxy.dart';

const _seedHosts = [
  'upos-sz-mirrorali.bilivideo.com',
  'upos-sz-mirrorhw.bilivideo.com',
  'upos-sz-mirrorbos.bilivideo.com',
  'upos-sz-mirror08c.bilivideo.com',
  'upos-sz-mirrorbd.bilivideo.com',
  'upos-sz-mirrorcos.bilivideo.com',
  'upos-sz-mirrorcoso1.bilivideo.com',
  'upos-sz-mirrorcosb.bilivideo.com',
  'upos-sz-mirrorcosov.bilivideo.com',
  'upos-sz-mirroraliov.bilivideo.com',
  'upos-sz-estgoss.bilivideo.com',
  'cn-hk-eq-01-01.bilivideo.com',
  'cn-hk-eq-01-03.bilivideo.com',
  'upos-hz-mirrorakam.akamaized.net',
];

bool _official(Uri url) =>
    (url.scheme == 'https' || url.scheme == 'http') &&
    url.userInfo.isEmpty &&
    (url.host.endsWith('.bilivideo.com') ||
        url.host.endsWith('.bilivideo.cn') ||
        url.host.endsWith('.bilivideo.net') ||
        url.host.endsWith('.biliapi.net') ||
        url.host == 'upos-hz-mirrorakam.akamaized.net');

bool _peer(Uri url) => url.queryParameters['os'] == 'mcdn' || _peerHost(url);

bool _peerHost(Uri url) =>
    url.host.split('.').first.contains('302') ||
    url.host == 'upos-sz-mirror14b.bilivideo.com' ||
    url.host == 'szbdyd.com' ||
    url.host.endsWith('.szbdyd.com') ||
    url.host.endsWith('.nexusedgeio.com') ||
    url.host.endsWith('.ahdohpiechei.com') ||
    RegExp(r'(^|[.-])(mcdn|pcdn|p2p)([.-]|$)').hasMatch(url.host);

bool _akamai(Uri url) => url.host.endsWith('.akamaized.net');

class _Candidate {
  _Candidate(this.url, this.tier, {bool? akamai})
    : family =
          (akamai ??
                  (_akamai(url) &&
                      !url.queryParameters.containsKey('upsig'))) ||
              url.queryParameters.containsKey('hdnts')
          ? 'akam'
          : 'upos';

  final Uri url;
  final int tier;
  late final int? _deadline = _signatureDeadline(url);
  final String family;
  // Loopback fixtures can use several origins on the same address.
  String get host => url.host == '127.0.0.1' || url.host == 'localhost'
      ? url.authority
      : url.host;
  String get key => url.hasQuery ? '${url.path}?${url.query}' : url.path;

  bool get expiring {
    final deadline = _deadline;
    return deadline != null &&
        deadline <= DateTime.now().millisecondsSinceEpoch ~/ 1000 + 60;
  }
}

final _tokenExpiry = RegExp(r'(?:^|~)exp=(\d+)');

int? _signatureDeadline(Uri url) {
  final query = url.queryParameters;
  final token = _tokenExpiry.firstMatch(query['hdnts'] ?? '');
  final values = [
    int.tryParse(query['deadline'] ?? ''),
    int.tryParse(token?.group(1) ?? ''),
  ].whereType<int>().where((value) => value > 0);
  return values.isEmpty ? null : values.reduce(min);
}

enum _Outcome {
  ok,
  canceled,
  network,
  stall,
  invalid,
  missing,
  refused,
  throttled,
}

class _Host {
  final ttfbs = <double>[];
  final rates = <double>[];
  final gaps = <double>[];
  final families = <String>{};
  final refused = <String, int>{};
  String? lastAddress;
  int lastUsed = -30001;
  int lastDelivery = -30001;
  int cooldown = 0;
  int failures = 0;

  void sample(List<double> samples, double value) {
    samples.add(value);
    if (samples.length > 8) samples.removeAt(0);
  }
}

double _median(List<double> values) {
  final sorted = [...values]..sort();
  final middle = sorted.length ~/ 2;
  return sorted.length.isOdd
      ? sorted[middle]
      : (sorted[middle - 1] + sorted[middle]) / 2;
}

double? _estimate(List<double> samples, {bool latency = false}) {
  if (samples.isEmpty) return null;
  final typical = _median(samples);
  if (samples.length >= 3) {
    final latest = samples.last;
    final previous = samples[samples.length - 2];
    if (latency && min(latest, previous) > typical * 2) {
      return min(latest, previous);
    }
    if (!latency && max(latest, previous) < typical / 2) {
      return max(latest, previous);
    }
  }
  return typical;
}
