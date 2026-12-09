import 'dart:async';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../l10n/app_strings.dart';
import '../../models/transfer_task.dart';
import '../../services/preview_diagnostics.dart';
import '../../theme/app_theme.dart';
import '../../utils/app_motion.dart';
import '../../utils/file_formatters.dart';
import '../preview/preview_image_return.dart';
import 'file_icons.dart';
import 'file_thumbnail.dart';

class TransferActivityTile extends StatefulWidget {
  const TransferActivityTile({
    required this.task,
    this.leading,
    this.onCancel,
    this.onPreview,
    this.onResume,
    this.sourceCardId,
    this.details,
    super.key,
  });

  final TransferTask task;
  final Widget? leading;
  final VoidCallback? onCancel;
  final VoidCallback? onPreview;
  final VoidCallback? onResume;
  final String? sourceCardId;
  final String? details;

  @override
  State<TransferActivityTile> createState() => _TransferActivityTileState();
}

class _TransferActivityTileState extends State<TransferActivityTile> {
  Timer? _timer;
  bool _uploadStalled = false;

  @override
  void initState() {
    super.initState();
    _updateTimer();
  }

  @override
  void didUpdateWidget(covariant TransferActivityTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    final before = oldWidget.task;
    final after = widget.task;
    if (before.id != after.id ||
        before.retryAt != after.retryAt ||
        before.status != after.status ||
        (after.direction == TransferDirection.upload &&
            (before.transferredBytes != after.transferredBytes ||
                before.progress != after.progress ||
                before.message != after.message))) {
      _updateTimer();
    }
  }

  void _updateTimer() {
    _timer?.cancel();
    _timer = null;
    _uploadStalled = false;
    final task = widget.task;
    if (task.status != TransferStatus.active) return;
    if (task.retryAt case final deadline?) {
      if (!deadline.isAfter(DateTime.now())) return;
      _timer = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!deadline.isAfter(DateTime.now())) timer.cancel();
        if (mounted) setState(() {});
      });
    } else if (task.direction == TransferDirection.upload) {
      _timer = Timer(const Duration(seconds: 15), () {
        if (mounted) setState(() => _uploadStalled = true);
      });
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    PreviewDiagnostics.instance.uiBuild(UiBuildRegion.transferItem);
    final task = widget.task;
    final remaining = task.retryAt?.difference(DateTime.now());
    final seconds = remaining == null
        ? null
        : (remaining.inMilliseconds / 1000).ceil().clamp(0, 86400 * 30);
    return _TransferCard(
      task: task,
      strings: AppStrings.of(context),
      leading: widget.leading,
      details: widget.details,
      onCancel: widget.onCancel,
      onPreview: widget.onPreview,
      onResume: widget.onResume,
      sourceCardId: widget.sourceCardId,
      retrySeconds: task.status == TransferStatus.active ? seconds : null,
      uploadStalled: _uploadStalled,
    );
  }
}

SliverGridDelegate transferActivityGridDelegate(
  BuildContext context,
  double width,
) {
  final landscape = MediaQuery.orientationOf(context) == Orientation.landscape;
  final textScale = MediaQuery.textScalerOf(context).scale(1);
  final availableWidth = width - 42;
  final cardWidth = availableWidth / 2;
  final naturalHeight = cardWidth / 0.82;
  final scaledMinimumHeight =
      200.0 + ((textScale - 1).clamp(0, 1).toDouble() * 45);
  final portraitCardHeight = naturalHeight > scaledMinimumHeight
      ? naturalHeight
      : scaledMinimumHeight;
  final gridDelegate = landscape
      ? SliverGridDelegateWithMaxCrossAxisExtent(
          maxCrossAxisExtent: 230,
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          childAspectRatio: textScale > 1.2 ? 0.75 : 0.92,
        )
      : SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: 2,
          mainAxisSpacing: 10,
          crossAxisSpacing: 10,
          childAspectRatio: cardWidth / portraitCardHeight,
        );
  return gridDelegate;
}

class _TransferCard extends StatelessWidget {
  const _TransferCard({
    required this.task,
    required this.strings,
    this.onCancel,
    this.onPreview,
    this.onResume,
    this.retrySeconds,
    required this.uploadStalled,
    this.leading,
    this.sourceCardId,
    this.details,
  });

  final TransferTask task;
  final AppLocalizations strings;
  final VoidCallback? onCancel;
  final VoidCallback? onPreview;
  final VoidCallback? onResume;
  final int? retrySeconds;
  final bool uploadStalled;
  final Widget? leading;
  final String? sourceCardId;
  final String? details;

  @override
  Widget build(BuildContext context) {
    final resultFile = task.resultFile;
    final fileIcon = resultFile == null ? null : iconForFile(resultFile);
    final color = _statusColor(task.status);

    Widget capture(Widget child) =>
        sourceCardId == null ? child : PreviewFlightCapture(child: child);
    final title = Text(
      task.title,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(
        fontSize: 13,
        height: 1.16,
        fontWeight: FontWeight.w600,
      ),
    );
    final card = Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        borderRadius: BorderRadius.circular(8),
        onTap: onPreview,
        child: capture(
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 11),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 40),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      SizedBox(
                        width: 24,
                        height: 24,
                        child:
                            leading ??
                            Icon(
                              fileIcon?.icon ?? _directionIcon(task.direction),
                              color: fileIcon?.color ?? color,
                              size: 22,
                            ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: sourceCardId == null
                            ? title
                            : PreviewCardPart(
                                kind: PreviewCardPartKind.title,
                                child: title,
                              ),
                      ),
                      if (onResume != null)
                        IconButton(
                          tooltip: task.status == TransferStatus.error
                              ? strings.retry
                              : strings.resumeTransfer,
                          onPressed: onResume,
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 32,
                            height: 32,
                          ),
                          icon: Icon(
                            task.status == TransferStatus.error
                                ? Icons.refresh
                                : Icons.play_arrow,
                            size: 22,
                          ),
                        ),
                      if (onCancel != null &&
                          task.direction != TransferDirection.delete)
                        IconButton(
                          tooltip: strings.cancel,
                          onPressed: onCancel,
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 32,
                            height: 32,
                          ),
                          icon: const Icon(Icons.close, size: 22),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                Expanded(child: _body(context, color)),
                if (details case final text? when text.isNotEmpty)
                  Text(
                    text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 11,
                      color: Theme.of(context).hintColor,
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    final id = sourceCardId;
    if (id == null) return card;
    final theme = Theme.of(context);
    return PreviewCardTarget(
      fileId: id,
      surfaceColor: theme.cardTheme.color ?? theme.cardColor,
      shape:
          theme.cardTheme.shape ??
          const RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.circular(12)),
          ),
      child: card,
    );
  }

  Widget _body(BuildContext context, Color color) {
    return switch (task.status) {
      TransferStatus.active || TransferStatus.queued => _ProgressBody(
        task: task,
        strings: strings,
        color: color,
        retrySeconds: retrySeconds,
        uploadStalled: uploadStalled,
      ),
      TransferStatus.done => _CompletedBody(
        task: task,
        strings: strings,
        color: color,
        registerMedia: sourceCardId != null,
      ),
      TransferStatus.error || TransferStatus.canceled => _TerminalBody(
        task: task,
        strings: strings,
        color: color,
      ),
    };
  }
}

class _ProgressBody extends StatelessWidget {
  const _ProgressBody({
    required this.task,
    required this.strings,
    required this.color,
    required this.uploadStalled,
    this.retrySeconds,
  });

  final TransferTask task;
  final AppLocalizations strings;
  final Color color;
  final int? retrySeconds;
  final bool uploadStalled;

  @override
  Widget build(BuildContext context) {
    final showsBytes =
        task.status == TransferStatus.active &&
        (task.direction == TransferDirection.upload ||
            task.direction == TransferDirection.download);
    final uploading = showsBytes && task.direction == TransferDirection.upload;
    final awaitingConfirmation =
        uploading &&
        task.sizeBytes > 0 &&
        task.transferredBytes >= task.sizeBytes;
    final progress = task.status == TransferStatus.queued
        ? 0.0
        : showsBytes && task.sizeBytes > 0
        ? (task.transferredBytes / task.sizeBytes).clamp(0, 1).toDouble()
        : task.progress.clamp(0, 1).toDouble();
    final percent = (progress * 100).round().clamp(0, 99);
    final size = task.sizeBytes > 0 ? FileFormatters.bytes(task.sizeBytes) : '';
    final indeterminate =
        !AppMotion.reduced(context) &&
        (awaitingConfirmation ||
            (task.status == TransferStatus.active &&
                task.direction != TransferDirection.upload &&
                progress <= 0));
    final messageStyle = TextStyle(
      fontSize: 12,
      color: Theme.of(context).hintColor,
    );
    final retry = showsBytes && !uploading ? null : retrySeconds;
    final amount = FileFormatters.bytes(
      uploading && task.sizeBytes > 0
          ? task.transferredBytes.clamp(0, task.sizeBytes).toInt()
          : task.transferredBytes,
    );
    final byteProgress = uploading
        ? (size.isEmpty
              ? strings.uploadBytesSent(amount)
              : strings.uploadBytesOfTotal(amount, size))
        : size.isEmpty && task.transferredBytes > 0
        ? strings.downloadBytesReceived(amount)
        : strings.downloadBytesOfTotal(amount, size.isEmpty ? '0 B' : size);
    final String? statusMessage;
    if (!showsBytes) {
      statusMessage = _transferMessage(strings, task);
    } else if (!uploading) {
      statusMessage = null;
    } else if (retry != null) {
      statusMessage = retry > 0
          ? '${strings.uploadWaitingDiscord} · ${strings.retryIn(retry)}'
          : strings.uploadWaitingDiscord;
    } else if (task.message == strings.generatingVideoPreview ||
        task.message == strings.finalizingUpload) {
      statusMessage = task.message;
    } else if (awaitingConfirmation) {
      statusMessage = strings.uploadAwaitingConfirmation;
    } else if (uploadStalled) {
      statusMessage = strings.uploadNoRecentProgress;
    } else if (task.transferredBytes == 0) {
      statusMessage = strings.transferPreparing;
    } else {
      statusMessage = null;
    }

    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        if (retry != null)
          const SizedBox.square(
            dimension: 62,
            child: Icon(
              Symbols.schedule_rounded,
              color: AppColors.warning,
              size: 48,
            ),
          )
        else
          SizedBox.square(
            dimension: 62,
            child: CircularProgressIndicator(
              value: indeterminate ? null : progress,
              strokeWidth: 4,
              strokeCap: StrokeCap.round,
              color: color,
              backgroundColor: Theme.of(
                context,
              ).colorScheme.surfaceContainerHighest,
            ),
          ),
        const SizedBox(height: 9),
        Text(
          showsBytes
              ? byteProgress
              : retry != null
              ? strings.retryIn(retry)
              : strings.transferProgress(percent, size),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
        ),
        if (uploading || statusMessage != null) ...[
          const SizedBox(height: 4),
          _ProgressMessage(
            text: statusMessage ?? '',
            style: messageStyle,
            isRetrying: retry != null,
          ),
        ],
      ],
    );
  }
}

class _ProgressMessage extends StatelessWidget {
  const _ProgressMessage({
    required this.text,
    required this.style,
    required this.isRetrying,
  });

  final String text;
  final TextStyle style;
  final bool isRetrying;

  @override
  Widget build(BuildContext context) {
    final metrics = TextPainter(
      text: TextSpan(
        text: '\n',
        style: DefaultTextStyle.of(context).style.merge(style),
      ),
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final height = metrics.height;
    metrics.dispose();
    return SizedBox(
      height: height,
      child: Text(
        isRetrying ? text.split('\n').first : text,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.center,
        style: style,
      ),
    );
  }
}

class _CompletedBody extends StatelessWidget {
  const _CompletedBody({
    required this.task,
    required this.strings,
    required this.color,
    required this.registerMedia,
  });

  final TransferTask task;
  final AppLocalizations strings;
  final Color color;
  final bool registerMedia;

  @override
  Widget build(BuildContext context) {
    final file = task.resultFile;
    if (file != null && isTransferMedia(file.mimeType, file.extension)) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                const radius = 7.0;
                final thumbnail = FileThumbnail(
                  file: file,
                  width: constraints.maxWidth,
                  height: constraints.maxHeight,
                  borderRadius: radius,
                );
                return registerMedia
                    ? PreviewCardPart(
                        kind: PreviewCardPartKind.media,
                        radius: radius,
                        child: thumbnail,
                      )
                    : thumbnail;
              },
            ),
          ),
          const SizedBox(height: 5),
          Text(
            _transferMessage(strings, task),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: Theme.of(context).hintColor),
          ),
        ],
      );
    }

    return _TerminalContent(
      icon: Icons.check_circle_outline,
      color: color,
      message: _transferMessage(strings, task),
    );
  }
}

class _TerminalBody extends StatelessWidget {
  const _TerminalBody({
    required this.task,
    required this.strings,
    required this.color,
  });

  final TransferTask task;
  final AppLocalizations strings;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return _TerminalContent(
      icon: task.status == TransferStatus.error
          ? Icons.error_outline
          : Icons.cancel_outlined,
      color: color,
      message: _transferMessage(strings, task),
    );
  }
}

class _TerminalContent extends StatelessWidget {
  const _TerminalContent({
    required this.icon,
    required this.color,
    required this.message,
  });

  final IconData icon;
  final Color color;
  final String message;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(icon, size: 48, color: color),
        const SizedBox(height: 10),
        Tooltip(
          message: message,
          child: Text(
            message,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: Theme.of(context).hintColor),
          ),
        ),
      ],
    );
  }
}

IconData _directionIcon(TransferDirection direction) {
  return switch (direction) {
    TransferDirection.upload => Icons.upload,
    TransferDirection.download => Icons.download,
    TransferDirection.delete => Icons.delete_outline,
    TransferDirection.move => Icons.drive_file_move_outlined,
    TransferDirection.rename => Icons.drive_file_rename_outline,
  };
}

Color _statusColor(TransferStatus status) {
  return switch (status) {
    TransferStatus.done => AppColors.success,
    TransferStatus.error => AppColors.danger,
    TransferStatus.canceled => AppColors.warning,
    _ => AppColors.accent,
  };
}

String _transferMessage(AppLocalizations strings, TransferTask task) {
  if (task.status == TransferStatus.queued) {
    return task.message.isEmpty ? strings.transferQueued : task.message;
  }
  if (task.status == TransferStatus.done) {
    if (task.direction == TransferDirection.upload) {
      return strings.uploadBytesSent(
        FileFormatters.bytes(task.resultFile?.sizeBytes ?? task.sizeBytes),
      );
    }
    final message = task.message.trim();
    return message.isEmpty
        ? strings.transferComplete(task.direction.name)
        : message;
  }
  if (task.status == TransferStatus.canceled) {
    return strings.transferCanceled;
  }
  final message = task.message.trim();
  if (message.isEmpty) {
    return task.status == TransferStatus.active
        ? _activeFallback(strings, task.direction)
        : message;
  }
  if (_isAny(message, const ['Na fila', 'Queued'])) {
    return strings.transferQueued;
  }
  if (_isAny(message, const ['Preparando', 'Preparing'])) {
    return strings.transferPreparing;
  }
  final preparing = _suffixAfterAny(message, const [
    'Preparando ',
    'Preparing ',
  ]);
  if (preparing != null) {
    return '${strings.transferPreparing} $preparing';
  }
  if (_isAny(message, const ['Iniciando', 'Starting'])) {
    return strings.transferStarting;
  }
  if (_isAny(message, const ['Cancelado', 'Canceled'])) {
    return strings.transferCanceled;
  }
  if (_isAny(message, const ['Apagando', 'Deleting'])) {
    return strings.transferDeleting;
  }
  if (_isAny(message, const ['Item apagado', 'Item deleted'])) {
    return strings.transferDeleted;
  }
  if (_isAny(message, const ['Movendo', 'Moving'])) {
    return strings.transferMoving;
  }
  if (_isAny(message, const ['Item movido', 'Item moved'])) {
    return strings.transferMoved;
  }
  final part = _suffixAfterAny(message, const ['Parte ', 'Part ']);
  if (part != null) {
    return strings.transferPart(part);
  }
  final download = _suffixAfterAny(message, const [
    'Baixando ',
    'Downloading ',
  ]);
  if (download != null) {
    return strings.transferDownloading(download);
  }
  return message;
}

String _activeFallback(AppLocalizations strings, TransferDirection direction) {
  return switch (direction) {
    TransferDirection.upload => strings.transferPreparing,
    TransferDirection.download => strings.transferStarting,
    TransferDirection.delete => strings.transferDeleting,
    TransferDirection.move => strings.transferMoving,
    TransferDirection.rename => strings.transferRenaming,
  };
}

bool _isAny(String value, List<String> options) {
  return options.any((option) => value == option);
}

String? _suffixAfterAny(String value, List<String> prefixes) {
  for (final prefix in prefixes) {
    if (value.startsWith(prefix)) {
      return value.substring(prefix.length);
    }
  }
  return null;
}

bool isTransferMedia(String mime, String extension) =>
    mime.startsWith('image/') ||
    mime.startsWith('video/') ||
    const {
      'jpg',
      'jpeg',
      'png',
      'gif',
      'bmp',
      'webp',
      'wbmp',
      'mp4',
      'm4v',
      'mov',
      'webm',
      'mkv',
      'avi',
      '3gp',
    }.contains(extension);
