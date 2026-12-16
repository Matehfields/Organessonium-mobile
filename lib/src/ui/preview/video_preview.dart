import 'dart:async';

import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../../l10n/app_strings.dart';
import '../../utils/app_motion.dart';

class VideoLoadingIndicator extends StatelessWidget {
  const VideoLoadingIndicator({super.key});

  @override
  Widget build(BuildContext context) => const IgnorePointer(
    child: Center(
      child: SizedBox.square(
        dimension: 42,
        child: CircularProgressIndicator(
          strokeWidth: 3,
          strokeCap: StrokeCap.round,
          backgroundColor: Colors.transparent,
        ),
      ),
    ),
  );
}

/// Keeps the video texture outside the widgets that update on player ticks.
class VideoPreview extends StatefulWidget {
  const VideoPreview({
    required this.controller,
    required this.play,
    required this.showControls,
    required this.onControlsVisibilityChanged,
    required this.onPageScrollLockChanged,
    required this.errorBuilder,
    this.surfaceKey,
    super.key,
  });

  final VideoPlayerController controller;
  final Future<void> Function() play;
  final bool showControls;
  final ValueChanged<bool> onControlsVisibilityChanged;
  final ValueChanged<bool> onPageScrollLockChanged;
  final Widget Function(Object error) errorBuilder;
  final GlobalKey? surfaceKey;

  @override
  State<VideoPreview> createState() => _VideoPreviewState();
}

class _VideoPreviewState extends State<VideoPreview>
    with WidgetsBindingObserver {
  static const _controlsDelay = Duration(seconds: 3);
  Timer? _hideTimer;
  ({VideoPlayerController controller, double? previousSpeed})? _hold;
  Object? _commandError;
  double? _scrubPosition;
  bool _scrubbing = false;

  VideoPlayerController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _scheduleHide();
  }

  @override
  void didUpdateWidget(covariant VideoPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.showControls != widget.showControls) _scheduleHide();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    if (_hold != null) {
      final unlock = widget.onPageScrollLockChanged;
      WidgetsBinding.instance.addPostFrameCallback((_) => unlock(false));
    }
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _endHold(resume: false);
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    if (!widget.showControls || _scrubbing || _hold != null) return;
    _hideTimer = Timer(_controlsDelay, () {
      if (mounted) widget.onControlsVisibilityChanged(false);
    });
  }

  Future<void> _command(
    Future<void> Function(VideoPlayerController) action,
  ) async {
    final controller = _controller;
    try {
      await action(controller);
    } catch (error) {
      if (mounted && identical(_controller, controller)) {
        setState(() => _commandError = error);
      }
    }
  }

  void _togglePlayback() {
    _scheduleHide();
    unawaited(
      _command((controller) async {
        final value = controller.value;
        if (value.isPlaying) {
          await controller.pause();
          return;
        }
        if (value.isCompleted && value.duration > Duration.zero) {
          await controller.seekTo(Duration.zero);
        }
        if (mounted) await widget.play();
      }),
    );
  }

  void _skip(int seconds) {
    _scheduleHide();
    unawaited(
      _command((controller) {
        final value = controller.value;
        final target = (value.position.inMilliseconds + seconds * 1000).clamp(
          0,
          value.duration.inMilliseconds,
        );
        return controller.seekTo(Duration(milliseconds: target));
      }),
    );
  }

  Future<void> _seek(double milliseconds) async {
    _scrubbing = false;
    _scheduleHide();
    await _command(
      (controller) =>
          controller.seekTo(Duration(milliseconds: milliseconds.round())),
    );
    if (mounted && !_scrubbing) setState(() => _scrubPosition = null);
  }

  void _startHold(LongPressStartDetails details, double width) {
    final value = _controller.value;
    if (!value.isPlaying || _hold != null) return;
    final x = details.localPosition.dx;
    final boost = x <= width * .24 || x >= width * .76;
    setState(() {
      _hold = (
        controller: _controller,
        previousSpeed: boost ? value.playbackSpeed : null,
      );
    });
    _hideTimer?.cancel();
    widget.onPageScrollLockChanged(true);
    unawaited(
      _command(
        (controller) =>
            boost ? controller.setPlaybackSpeed(2) : controller.pause(),
      ),
    );
  }

  void _endHold({bool resume = true}) {
    final hold = _hold;
    if (hold == null) return;
    setState(() => _hold = null);
    widget.onPageScrollLockChanged(false);
    _scheduleHide();
    if (!identical(hold.controller, _controller)) return;
    final speed = hold.previousSpeed;
    if (speed != null) {
      unawaited(_command((controller) => controller.setPlaybackSpeed(speed)));
    } else if (resume) {
      unawaited(_command((_) => widget.play()));
    }
  }

  String _time(Duration position) {
    final minutes = position.inMinutes;
    final seconds = position.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (position.inHours == 0) return '$minutes:$seconds';
    return '${position.inHours}:${(minutes % 60).toString().padLeft(2, '0')}:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final strings = AppStrings.of(context);
    final scheme = Theme.of(context).colorScheme;
    final showControls = widget.showControls && _hold == null;
    return LayoutBuilder(
      builder: (context, constraints) => GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => widget.onControlsVisibilityChanged(!widget.showControls),
        onLongPressStart: (details) =>
            _startHold(details, constraints.maxWidth),
        onLongPressEnd: (_) => _endHold(),
        onLongPressCancel: _endHold,
        child: Stack(
          fit: StackFit.expand,
          children: [
            Center(
              child: AspectRatio(
                key: widget.surfaceKey,
                aspectRatio: controller.value.aspectRatio,
                child: RepaintBoundary(child: VideoPlayer(controller)),
              ),
            ),
            ValueListenableBuilder<VideoPlayerValue>(
              valueListenable: controller,
              builder: (context, value, _) {
                final error = _commandError ?? value.errorDescription;
                if (error != null) return widget.errorBuilder(error);
                if (!value.isBuffering) return const SizedBox.shrink();
                return const VideoLoadingIndicator();
              },
            ),
            IgnorePointer(
              ignoring: !showControls,
              child: AnimatedSwitcher(
                duration: AppMotion.duration(
                  context,
                  const Duration(milliseconds: 160),
                ),
                child: showControls
                    ? ValueListenableBuilder<VideoPlayerValue>(
                        valueListenable: controller,
                        builder: (context, value, _) =>
                            value.hasError ||
                                _commandError != null ||
                                value.isBuffering
                            ? const SizedBox.shrink()
                            : _buildControls(context, value),
                      )
                    : const SizedBox.shrink(),
              ),
            ),
            if (_hold != null)
              Positioned(
                left: 12,
                right: 12,
                bottom: 28,
                child: SafeArea(
                  top: false,
                  child: Center(
                    child: DecoratedBox(
                      decoration: ShapeDecoration(
                        shape: const StadiumBorder(),
                        color: scheme.inverseSurface,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 8,
                        ),
                        child: Text(
                          _hold?.previousSpeed == null
                              ? strings.videoHoldPaused
                              : strings.videoSpeedBoost,
                          style: TextStyle(color: scheme.onInverseSurface),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildControls(BuildContext context, VideoPlayerValue value) {
    final strings = AppStrings.of(context);
    final theme = Theme.of(context);
    final total = value.duration.inMilliseconds.toDouble().clamp(
      0.0,
      double.infinity,
    );
    final position =
        (_scrubPosition ?? value.position.inMilliseconds.toDouble()).clamp(
          0.0,
          total,
        );
    final elapsed = _time(value.position);
    final time = total > 0
        ? '${_time(Duration(milliseconds: position.round()))} / ${_time(value.duration)}'
        : elapsed;
    final scheme = theme.colorScheme;
    final trackColor = scheme.brightness == Brightness.dark
        ? scheme.primary
        : scheme.primaryContainer;
    final controlsSurface = scheme.surfaceContainerHigh;
    final pausedSurface = Color.lerp(controlsSurface, scheme.onSurface, 0.12);
    final skipStyle = IconButton.styleFrom(
      backgroundColor: controlsSurface,
      foregroundColor: scheme.onSurface,
      fixedSize: const Size(58, 66),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        const IgnorePointer(child: ColoredBox(color: Color(0x38000000))),
        Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton.filledTonal(
                tooltip: strings.videoSkipBack,
                style: skipStyle,
                onPressed: total > 0 ? () => _skip(-10) : null,
                icon: const Icon(Icons.replay_10_rounded),
              ),
              const SizedBox(width: 8),
              IconButton.filled(
                tooltip: value.isPlaying
                    ? strings.audioPause
                    : strings.audioPlay,
                style: IconButton.styleFrom(
                  backgroundColor: value.isPlaying
                      ? controlsSurface
                      : pausedSurface,
                  foregroundColor: scheme.onSurface,
                  fixedSize: const Size(105, 66),
                  shape: value.isPlaying
                      ? RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(18),
                        )
                      : const StadiumBorder(),
                ),
                iconSize: 34,
                onPressed: _togglePlayback,
                icon: Icon(
                  value.isPlaying
                      ? Icons.pause_rounded
                      : Icons.play_arrow_rounded,
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filledTonal(
                tooltip: strings.videoSkipForward,
                style: skipStyle,
                onPressed: total > 0 ? () => _skip(10) : null,
                icon: const Icon(Icons.forward_10_rounded),
              ),
            ],
          ),
        ),
        if (total > 0)
          Positioned(
            left: 24,
            right: 24,
            bottom: 10,
            child: SafeArea(
              top: false,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    time,
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: Colors.white,
                    ),
                  ),
                  SliderTheme(
                    data: SliderTheme.of(context).copyWith(
                      trackHeight: 4,
                      trackShape: const GappedSliderTrackShape(),
                      thumbShape: const HandleThumbShape(),
                      trackGap: 8,
                      activeTrackColor: trackColor,
                      inactiveTrackColor: Colors.white38,
                      thumbColor: Colors.white,
                      thumbSize: const WidgetStatePropertyAll(Size(4, 28)),
                    ),
                    child: Semantics(
                      label: strings.audioSeek,
                      child: Slider(
                        value: position,
                        max: total > 0 ? total : 1,
                        semanticFormatterCallback: (milliseconds) =>
                            _time(Duration(milliseconds: milliseconds.round())),
                        onChangeStart: (_) {
                          _scrubbing = true;
                          _hideTimer?.cancel();
                        },
                        onChanged: total > 0
                            ? (next) => setState(() => _scrubPosition = next)
                            : null,
                        onChangeEnd: _seek,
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
