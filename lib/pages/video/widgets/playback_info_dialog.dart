import 'dart:async';
import 'dart:convert';

import 'package:PiliPlus/pages/video/widgets/playback_info.dart';
import 'package:material_ui/material_ui.dart';

class PlaybackInfoDialog extends StatefulWidget {
  const PlaybackInfoDialog({
    super.key,
    required this.read,
    required this.copy,
    this.videoQuality,
    this.audioQuality,
    this.localFile = false,
  });

  final PlaybackInfo? Function() read;
  final ValueChanged<String> copy;
  final String Function()? videoQuality;
  final String? audioQuality;
  final bool localFile;

  @override
  State<PlaybackInfoDialog> createState() => _PlaybackInfoDialogState();
}

class _PlaybackInfoDialogState extends State<PlaybackInfoDialog> {
  late PlaybackInfo? info;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    info = widget.read();
    timer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (ModalRoute.isCurrentOf(context) == false) return;
      final next = widget.read();
      if (next == null) timer.cancel();
      setState(() => info = next);
    });
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  void _showDiagnostics(PlaybackInfo sample) {
    String text;
    try {
      text = JsonEncoder.withIndent(
        '  ',
        (value) => value.toString(),
      ).convert(sample.diagnostics);
    } on JsonUnsupportedObjectError {
      text = sample.diagnostics.toString();
    }
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('${sample.engine} 诊断信息'),
        content: SingleChildScrollView(
          child: SelectableText(
            text,
            style: const TextStyle(fontSize: 13, fontFamily: 'monospace'),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => widget.copy(text),
            child: const Text('复制全部'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  bool get _wide =>
      MediaQuery.sizeOf(context).width >= 700 &&
      MediaQuery.textScalerOf(context).scale(14) <= 17;

  @override
  Widget build(BuildContext context) {
    final sample = info;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final wide = _wide && sample != null;
    final details = sample == null
        ? null
        : TextButton.icon(
            onPressed: () => _showDiagnostics(sample),
            icon: const Icon(Icons.data_object, size: 18),
            label: const Text('查看诊断信息'),
          );
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      constraints: BoxConstraints(maxWidth: wide ? 780 : 460),
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 8, 8, 4),
            child: Row(
              children: [
                Expanded(
                  child: Wrap(
                    spacing: 10,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text('播放信息', style: theme.textTheme.titleLarge),
                      if (sample != null)
                        Text(
                          sample.engine,
                          style: theme.textTheme.labelLarge?.copyWith(
                            color: colors.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                ),
                if (wide) details!,
                IconButton(
                  tooltip: '关闭',
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.pop(context),
                ),
              ],
            ),
          ),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
              child: sample == null
                  ? const Text('播放已结束')
                  : _body(sample, wide, details!),
            ),
          ),
        ],
      ),
    );
  }

  Widget _body(PlaybackInfo sample, bool wide, Widget details) {
    final quality = widget.videoQuality?.call();
    final tracks = [
      if (sample.video.isNotEmpty || (quality?.isNotEmpty ?? false))
        _section(Icons.videocam_outlined, '视频', sample.video, quality),
      if (sample.audio.isNotEmpty || widget.audioQuality != null)
        _section(Icons.graphic_eq, '音频', sample.audio, widget.audioQuality),
    ];
    final performance = _section(Icons.speed, '播放性能', sample.performance);
    final network = widget.localFile ? null : _network(sample, wide);
    if (wide) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(
            child: Column(spacing: 12, children: [?network, performance]),
          ),
          if (tracks.isNotEmpty) ...[
            const SizedBox(width: 28),
            Expanded(child: Column(spacing: 16, children: tracks)),
          ],
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Column(spacing: 16, children: [?network, ...tracks, performance]),
        const Divider(height: 20),
        details,
      ],
    );
  }

  Widget _network(PlaybackInfo sample, bool wide) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    Widget metric(String label, String value) => Expanded(
      child: InkWell(
        onTap: value == '—' ? null : () => widget.copy('$label\n$value'),
        child: Column(
          children: [
            Text(
              label,
              style: theme.textTheme.labelMedium?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              value,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleMedium?.copyWith(
                color: colors.primary,
                fontWeight: FontWeight.w600,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      ),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.primary.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Padding(
        padding: EdgeInsets.symmetric(vertical: wide ? 6 : 12, horizontal: 8),
        child: Column(
          children: [
            Row(
              children: [
                metric(sample.speedLabel, sample.speed),
                SizedBox(
                  width: 1,
                  height: 32,
                  child: ColoredBox(color: colors.outlineVariant),
                ),
                metric('已缓冲', sample.buffer),
              ],
            ),
            if (sample.bandwidth case final bandwidth?)
              Padding(
                padding: EdgeInsets.only(top: wide ? 2 : 6),
                child: Text(
                  '预估带宽  $bandwidth',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _section(
    IconData icon,
    String title,
    Map<String, String> fields, [
    String? quality,
  ]) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(icon, size: 20, color: colors.primary),
            const SizedBox(width: 8),
            Text(title, style: theme.textTheme.titleMedium),
            if (quality != null && quality.isNotEmpty)
              Expanded(
                child: Text(
                  quality,
                  textAlign: TextAlign.end,
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: colors.primary,
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 4),
        for (final field in fields.entries)
          InkWell(
            onTap: () => widget.copy('${field.key}\n${field.value}'),
            child: Padding(
              padding: EdgeInsets.symmetric(vertical: _wide ? 2 : 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 2,
                    child: Text(
                      field.key,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 5,
                    child: Text(
                      field.value,
                      textAlign: TextAlign.end,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}
