import 'package:flutter/material.dart';
import 'package:video_player/video_player.dart';

import '../../l10n/app_strings.dart';

class AudioPreview extends StatefulWidget {
  const AudioPreview({
    required this.controller,
    required this.errorBuilder,
    super.key,
  });

  final VideoPlayerController controller;
  final Widget Function(Object error) errorBuilder;

  @override
  State<AudioPreview> createState() => _AudioPreviewState();
}

class _AudioPreviewState extends State<AudioPreview> {
  double? _scrubbingPosition;
  Object? _commandError;

  VideoPlayerController get _controller => widget.controller;

  Future<void> _togglePlayback() async {
    try {
      final value = _controller.value;
      if (value.isPlaying) {
        await _controller.pause();
      } else {
        if (value.duration > Duration.zero &&
            value.position >= value.duration) {
          await _controller.seekTo(Duration.zero);
        }
        if (mounted) await _controller.play();
      }
    } catch (error) {
      if (mounted) setState(() => _commandError = error);
    }
  }

  Future<void> _seek(double milliseconds) async {
    try {
      await _controller.seekTo(Duration(milliseconds: milliseconds.round()));
    } catch (error) {
      if (mounted) setState(() => _commandError = error);
    } finally {
      if (mounted) setState(() => _scrubbingPosition = null);
    }
  }

  String _time(Duration duration) {
    String two(int seconds) => seconds.toString().padLeft(2, '0');
    final minutes = duration.inMinutes;
    final seconds = two(duration.inSeconds.remainder(60));
    if (duration.inHours == 0) return '$minutes:$seconds';
    return '${duration.inHours}:${two(minutes.remainder(60))}:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final theme = Theme.of(context);
    return SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: ValueListenableBuilder<VideoPlayerValue>(
              valueListenable: _controller,
              builder: (context, value, _) {
                final error = _commandError ?? value.errorDescription;
                if (error != null) return widget.errorBuilder(error);
                final duration = value.duration.isNegative
                    ? Duration.zero
                    : value.duration;
                final total = duration.inMilliseconds.toDouble();
                final position =
                    (_scrubbingPosition ??
                            value.position.inMilliseconds.toDouble())
                        .clamp(0.0, total)
                        .toDouble();
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.music_note_rounded,
                      size: 64,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(height: 16),
                    Semantics(
                      label: strings.audioSeek,
                      child: Slider(
                        value: position,
                        max: total > 0 ? total : 1,
                        semanticFormatterCallback: (value) =>
                            _time(Duration(milliseconds: value.round())),
                        onChanged: total > 0
                            ? (value) =>
                                  setState(() => _scrubbingPosition = value)
                            : null,
                        onChangeEnd: total > 0 ? _seek : null,
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text(_time(Duration(milliseconds: position.round()))),
                          Text(_time(duration)),
                        ],
                      ),
                    ),
                    const SizedBox(height: 14),
                    IconButton.filled(
                      tooltip: value.isPlaying
                          ? strings.audioPause
                          : strings.audioPlay,
                      onPressed: _togglePlayback,
                      iconSize: 32,
                      icon: Icon(
                        value.isPlaying
                            ? Icons.pause_rounded
                            : Icons.play_arrow_rounded,
                      ),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
