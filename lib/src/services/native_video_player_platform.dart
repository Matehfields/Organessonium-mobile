import 'dart:async';
import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:uuid/uuid.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import '../models/video_stream_source.dart';
import 'discord_storage_service.dart';
import 'video_network_priority.dart';

class VideoSourceRegistration {
  VideoSourceRegistration(
    this.source,
    this.storage,
    this.prefetch,
    this.cancelToken,
    this.onProgress,
  );
  final VideoStreamSource source;
  final VideoStreamingStorage storage;
  final int prefetch;
  final CancelToken cancelToken;
  final void Function(double)? onProgress;
  final String id = const Uuid().v4();
  int? playerId;
  Duration? duration;
  ValueChanged<Duration>? onDurationChanged;
  bool closed = false;
  bool creating = false;
  Future<void> creationSettled = Future<void>.value();
  Uri get uri => Uri(scheme: 'organessonium', host: id);
}

/// Delegates all ordinary video_player sources to the installed plugin.
/// Only the app's opaque session URI is handled by the RAM source.
class NativeVideoPlayerPlatform extends VideoPlayerPlatform {
  NativeVideoPlayerPlatform._(this._delegate) {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'refresh') {
        throw MissingPluginException();
      }
      final args = Map<Object?, Object?>.from(call.arguments as Map);
      final registration = _sources[args['session']];
      if (registration == null || registration.closed) {
        throw PlatformException(
          code: 'closed',
          message: 'Video session is closed.',
        );
      }
      return registration.storage.refreshVideoChunk(
        source: registration.source,
        index: (args['index'] as num).toInt(),
        cancelToken: registration.cancelToken,
      );
    });
  }
  final VideoPlayerPlatform _delegate;
  static const _channel = MethodChannel('organessonium/video');
  final Map<String, VideoSourceRegistration> _sources = {};
  final Map<int, VideoSourceRegistration> _players = {};
  final Map<int, int> _textures = {};
  Future<void>? _initialization;
  static NativeVideoPlayerPlatform install() {
    final current = VideoPlayerPlatform.instance;
    if (current is NativeVideoPlayerPlatform) {
      return current;
    }
    final adapter = NativeVideoPlayerPlatform._(current);
    VideoPlayerPlatform.instance = adapter;
    return adapter;
  }

  VideoSourceRegistration register(
    VideoStreamSource source,
    VideoStreamingStorage storage,
    int prefetch,
    CancelToken cancelToken,
    void Function(double)? onProgress,
  ) {
    final registration = VideoSourceRegistration(
      source,
      storage,
      prefetch,
      cancelToken,
      onProgress,
    );
    _sources[registration.id] = registration;
    return registration;
  }

  void unregister(VideoSourceRegistration registration) {
    registration.closed = true;
    if (!registration.cancelToken.isCancelled) {
      registration.cancelToken.cancel('Video closed');
    }
    registration.source.clearKey();
    _sources.remove(registration.id);
    final player = registration.playerId;
    if (player != null) {
      VideoNetworkPriority.update(player, false);
    } else if (!registration.creating) {
      unawaited(registration.source.close().catchError((Object _) {}));
    }
  }

  @override
  Future<void> init() => _initialization ??= _initialize();
  Future<void> _initialize() async {
    await _delegate.init();
    await _channel.invokeMethod<void>('init');
  }

  @override
  Future<int?> createWithOptions(VideoCreationOptions options) async {
    await init();
    final uri = Uri.tryParse(options.dataSource.uri ?? '');
    if (uri?.scheme != 'organessonium') {
      return _delegate.createWithOptions(options);
    }
    final registration = _sources[uri!.host];
    if (registration == null || registration.closed) {
      throw StateError('Video session is closed.');
    }
    final settled = Completer<void>();
    registration.creating = true;
    registration.creationSettled = settled.future;
    try {
      final value = await _channel.invokeMapMethod<String, Object?>('create', {
        'session': registration.id,
        ...registration.source.toPlatform(registration.prefetch),
      });
      final id = (value!['playerId'] as num).toInt();
      if (registration.closed) {
        await _channel.invokeMethod<void>('dispose', {'playerId': id});
        throw StateError('Video session is closed.');
      }
      registration.playerId = id;
      _players[id] = registration;
      _textures[id] = (value['textureId'] as num).toInt();
      return id;
    } finally {
      registration.source.clearKey();
      registration.creating = false;
      try {
        if (registration.closed && registration.playerId == null) {
          await registration.source.close();
        }
      } finally {
        settled.complete();
      }
    }
  }

  @override
  Future<void> dispose(int playerId) async {
    final registration = _players.remove(playerId);
    if (registration == null) {
      return _delegate.dispose(playerId);
    }
    unregister(registration);
    _textures.remove(playerId);
    try {
      await _call('dispose', playerId);
    } finally {
      await registration.source.close();
    }
  }

  Future<void> _call(
    String method,
    int id, [
    Map<String, Object> args = const {},
  ]) => _channel.invokeMethod<void>(method, {'playerId': id, ...args});
  @override
  Stream<VideoEvent> videoEventsFor(int playerId) {
    if (!_players.containsKey(playerId)) {
      return _delegate.videoEventsFor(playerId);
    }
    return EventChannel('organessonium/video/events/$playerId')
        .receiveBroadcastStream()
        .where((dynamic raw) {
          final event = raw as Map;
          if (event['event'] == 'network') {
            if (_players[playerId]?.closed == false) {
              VideoNetworkPriority.update(playerId, event['busy'] == true);
            }
            return false;
          }
          if (event['event'] == 'durationChanged') {
            final registration = _players[playerId];
            final milliseconds = event['duration'] as int?;
            if (registration != null &&
                !registration.closed &&
                milliseconds != null &&
                milliseconds > 0) {
              final duration = Duration(milliseconds: milliseconds);
              registration.duration = duration;
              registration.onDurationChanged?.call(duration);
            }
            return false;
          }
          if (event['event'] == 'openingProgress') {
            _players[playerId]?.onProgress?.call(
              (event['progress'] as num).toDouble(),
            );
            return false;
          }
          return true;
        })
        .map((dynamic raw) {
          final event = raw as Map;
          final type = VideoEventType.values.firstWhere(
            (t) => t.name == event['event'],
            orElse: () => VideoEventType.unknown,
          );
          return VideoEvent(
            eventType: type,
            duration: type == VideoEventType.initialized
                ? Duration(milliseconds: (event['duration'] as num).toInt())
                : null,
            size: type == VideoEventType.initialized
                ? Size(
                    (event['width'] as num).toDouble(),
                    (event['height'] as num).toDouble(),
                  )
                : null,
            rotationCorrection:
                (event['rotationCorrection'] as num?)?.toInt() ?? 0,
            isPlaying: event['isPlaying'] as bool?,
            buffered: type == VideoEventType.bufferingUpdate
                ? [
                    DurationRange(
                      Duration.zero,
                      Duration(milliseconds: (event['end'] as num).toInt()),
                    ),
                  ]
                : null,
          );
        });
  }

  @override
  Widget buildViewWithOptions(VideoViewOptions options) =>
      _textures.containsKey(options.playerId)
      ? Texture(textureId: _textures[options.playerId]!)
      : _delegate.buildViewWithOptions(options);
  @override
  Future<void> play(int playerId) => _players.containsKey(playerId)
      ? _call('play', playerId)
      : _delegate.play(playerId);
  @override
  Future<void> pause(int playerId) => _players.containsKey(playerId)
      ? _call('pause', playerId)
      : _delegate.pause(playerId);
  @override
  Future<void> seekTo(int playerId, Duration position) =>
      _players.containsKey(playerId)
      ? _call('seek', playerId, {'position': position.inMilliseconds})
      : _delegate.seekTo(playerId, position);
  @override
  Future<void> setLooping(int playerId, bool looping) =>
      _players.containsKey(playerId)
      ? _call('loop', playerId, {'loop': looping})
      : _delegate.setLooping(playerId, looping);
  @override
  Future<void> setVolume(int playerId, double volume) =>
      _players.containsKey(playerId)
      ? _call('volume', playerId, {'volume': volume})
      : _delegate.setVolume(playerId, volume);
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) =>
      _players.containsKey(playerId)
      ? _call('speed', playerId, {'speed': speed})
      : _delegate.setPlaybackSpeed(playerId, speed);
  @override
  Future<Duration> getPosition(int playerId) async =>
      _players.containsKey(playerId)
      ? Duration(
          milliseconds: (await _channel.invokeMethod<num>('position', {
            'playerId': playerId,
          }))!.toInt(),
        )
      : _delegate.getPosition(playerId);
  @override
  Future<void> setMixWithOthers(bool mixWithOthers) async {
    await _delegate.setMixWithOthers(mixWithOthers);
    await _channel.invokeMethod<void>('mix', {'mix': mixWithOthers});
  }

  @override
  Future<void> setAllowBackgroundPlayback(bool allowBackgroundPlayback) =>
      _delegate.setAllowBackgroundPlayback(allowBackgroundPlayback);
  @override
  Future<void> setWebOptions(int playerId, VideoPlayerWebOptions options) =>
      _delegate.setWebOptions(playerId, options);
  @override
  Future<List<VideoAudioTrack>> getAudioTracks(int playerId) =>
      _players.containsKey(playerId)
      ? Future.value(const [])
      : _delegate.getAudioTracks(playerId);
  @override
  Future<void> selectAudioTrack(int playerId, String trackId) =>
      _players.containsKey(playerId)
      ? Future.error(UnsupportedError('Audio track selection is unavailable.'))
      : _delegate.selectAudioTrack(playerId, trackId);
  @override
  Future<List<VideoTrack>> getVideoTracks(int playerId) =>
      _players.containsKey(playerId)
      ? Future.value(const [])
      : _delegate.getVideoTracks(playerId);
  @override
  Future<void> selectVideoTrack(int playerId, VideoTrack? track) =>
      _players.containsKey(playerId)
      ? Future.error(UnsupportedError('Video track selection is unavailable.'))
      : _delegate.selectVideoTrack(playerId, track);
}
