import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../../features/library/domain/file_classification.dart';
import '../../models/organessonium_file.dart';
import '../../services/performance_manager.dart';
import '../../services/preview_diagnostics.dart';
import '../../services/preview_load_coordinator.dart';
import '../../state/app_scope.dart';
import '../../state/app_state.dart';
import 'file_icons.dart';
import 'thumbnail_image.dart';
import 'thumbnail_viewport.dart';

class FileThumbnail extends StatefulWidget {
  const FileThumbnail({
    required this.file,
    this.size = 42,
    this.width,
    this.height,
    this.borderRadius = 8,
    super.key,
  });

  final OrganessoniumFile file;
  final double size;
  final double? width;
  final double? height;
  final double borderRadius;

  // Keeps provider keys only. Flutter's image cache owns the decoded pixels.
  static final _paintedProviders = Expando<Map<Object, ThumbnailImage>>();
  static const _maxPaintedProviders = 64;

  static Object _cacheKey(AppState state, OrganessoniumFile file) =>
      (file.id, _revision(file), state.encryptionKeyRevision);

  static ThumbnailImage? cachedProvider(
    AppState state,
    OrganessoniumFile file,
  ) {
    if (!state.performanceProfile.previewsEnabled) return null;
    final provider = _paintedProviders[state]?[_cacheKey(state, file)];
    if (provider == null) return null;
    final status = PaintingBinding.instance.imageCache.statusForKey(provider);
    return status.live || status.keepAlive ? provider : null;
  }

  static void _remember(
    AppState state,
    OrganessoniumFile file,
    ThumbnailImage provider,
  ) {
    final providers = _paintedProviders[state] ??= {};
    final key = _cacheKey(state, file);
    providers.remove(key);
    providers[key] = provider;
    if (providers.length > _maxPaintedProviders) {
      providers.remove(providers.keys.first);
    }
  }

  static Object _revision(OrganessoniumFile file) => (
    file.versionId,
    file.previewMessageId,
    file.thumbnailRef,
    file.encryption.salt,
    file.encryption.keyId,
    file.encryption.mode,
  );

  @override
  State<FileThumbnail> createState() => _FileThumbnailState();
}

class _FileThumbnailState extends State<FileThumbnail>
    with AutomaticKeepAliveClientMixin<FileThumbnail> {
  AppState? _state;
  int? _encryptionKeyRevision;
  bool _offline = false;
  bool _enabled = false;
  bool _releaseOffscreen = false;
  bool _visibleRequestsOnly = false;
  bool _failed = false;
  ScrollPosition? _position;
  ScrollPosition? _pagePosition;
  ThumbnailVisibility? _visibility;
  ThumbnailPlacement? _placement;
  PreviewLoadHandle? _load;
  String? _path;
  ThumbnailImage? _provider;
  (int, int)? _providerLayout;
  bool _frameReported = false;

  @override
  bool get wantKeepAlive => _enabled && !_releaseOffscreen;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final state = AppScope.watch(context, AppAspect.previews);
    if (!identical(_state, state) ||
        _encryptionKeyRevision != state.encryptionKeyRevision) {
      _resetPreview();
      _state = state;
      _encryptionKeyRevision = state.encryptionKeyRevision;
    } else if (_offline && !state.offline && _path == null) {
      _cancelLoad();
      _failed = false;
    }
    _offline = state.offline;
    // Changes in viewport or text geometry can move variable-height rows.
    MediaQuery.sizeOf(context);
    MediaQuery.textScalerOf(context);
    _syncPolicy();
  }

  @override
  void didUpdateWidget(covariant FileThumbnail oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_source(oldWidget.file) != _source(widget.file)) _resetPreview();
    _syncPolicy();
  }

  Object _source(OrganessoniumFile file) => (
    file.id,
    file.name,
    file.mimeType,
    file.isFolder,
    file.namesMessageId,
    file.storage,
    file.thumbnailPath,
    FileThumbnail._revision(file),
  );

  void _syncPolicy() {
    final profile = _state!.performanceProfile;
    _enabled =
        profile.previewsEnabled &&
        classifyFile(
          extension: widget.file.extension,
          mimeType: widget.file.mimeType,
          isFolder: widget.file.isFolder,
        ).supportsThumbnail;
    _releaseOffscreen = profile.releaseOffscreenPreviews;
    _visibleRequestsOnly =
        _releaseOffscreen ||
        profile.preloadPolicy == PreloadPolicy.visibleOnly ||
        profile.preloadPolicy == PreloadPolicy.none;
    updateKeepAlive();
    if (!_enabled) {
      _detachViewport();
      _resetPreview();
      return;
    }
    _syncViewport();
    _applyPlacement();
  }

  void _syncViewport() {
    if (_path != null && !_releaseOffscreen) {
      _detachViewport();
      return;
    }
    final scrollable = Scrollable.maybeOf(context);
    if (scrollable == null) {
      _detachViewport();
      _placement = ThumbnailVisibility.visible;
      return;
    }
    final page = axisDirectionToAxis(scrollable.axisDirection) == Axis.vertical
        ? Scrollable.maybeOf(context, axis: Axis.horizontal)
        : null;
    if (identical(_position, scrollable.position) &&
        identical(_pagePosition, page?.position)) {
      _visibility?.invalidate();
      return;
    }
    _detachViewport();
    _position = scrollable.position;
    _pagePosition = page?.position;
    _visibility = ThumbnailVisibility.watch(
      scrollable: scrollable,
      enclosingPage: page,
      anchor: () => mounted ? context.findRenderObject() : null,
      onChanged: _onPlacementChanged,
    );
  }

  bool get _nearViewport =>
      (_placement?.priority ?? PreviewLoadPriority.distant).rank <=
      PreviewLoadPriority.nearViewport.rank;

  bool get _showImage => _enabled && (!_releaseOffscreen || _nearViewport);

  void _onPlacementChanged(ThumbnailPlacement next) {
    if (!mounted) return;
    final previous = _placement;
    final wasShowing = _showImage;
    _placement = next;
    if (next.priority == PreviewLoadPriority.visible &&
        previous?.priority != PreviewLoadPriority.visible) {
      _failed = false;
    }
    if (_path != null && wasShowing != _showImage) setState(() {});
    _load?.updatePriority(next.priority, next.order);
    _applyPlacement();
  }

  void _applyPlacement() {
    final placement = _placement;
    if (placement == null || !_enabled) return;
    // Keep work and decoded cache entries when an item just crosses an edge.
    if (_visibleRequestsOnly && !_nearViewport) _cancelLoad();
    if (_visibleRequestsOnly &&
        placement.priority != PreviewLoadPriority.visible) {
      return;
    }
    if (_load != null || _path != null || _failed) return;

    final handle = _state!.requestThumbnail(
      widget.file,
      priority: placement.priority,
      order: placement.order,
    );
    _load = handle;
    PreviewDiagnostics.instance.event('ui.card_request');
    unawaited(_resolve(handle));
  }

  Future<void> _resolve(PreviewLoadHandle handle) async {
    String? path;
    try {
      path = await handle.future;
    } catch (_) {
      // Keep the file icon when a thumbnail cannot be resolved.
      PreviewDiagnostics.instance.event('ui.thumbnail_error');
    }
    if (!mounted || !identical(_load, handle)) return;
    _load = null;
    if (path == null || path.trim().isEmpty) {
      _failed = true;
      return;
    }
    setState(() => _path = path);
    if (!_releaseOffscreen) _detachViewport();
  }

  void _cancelLoad() {
    _load?.cancel();
    _load = null;
  }

  void _resetPreview() {
    _cancelLoad();
    _path = null;
    _provider = null;
    _failed = false;
    _frameReported = false;
  }

  void _detachViewport() {
    _visibility?.dispose();
    _visibility = null;
    _position = null;
    _pagePosition = null;
    _placement = null;
  }

  @override
  void dispose() {
    _detachViewport();
    _cancelLoad();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    PreviewDiagnostics.instance.cardBuild(widget.file.id);
    final path = _path;
    if (!_showImage || path == null) return _icon(context);
    final width = widget.width ?? widget.size;
    final height = widget.height ?? widget.size;
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    int pixels(double extent) =>
        extent.isFinite ? (extent * pixelRatio).ceil().clamp(1, 768) : 768;
    final layout = (pixels(width), pixels(height));
    if (_provider == null || _providerLayout != layout) {
      final extent = _state!.performanceProfile.thumbnailDecodeExtent;
      // Keep the displayed decode across budget changes for this layout.
      _provider = ThumbnailImage(
        File(path),
        revision: (
          FileThumbnail._revision(widget.file),
          _encryptionKeyRevision,
        ),
        width: layout.$1.clamp(1, extent),
        height: layout.$2.clamp(1, extent),
        maximumExtent: extent,
      );
      _providerLayout = layout;
      _frameReported = false;
      PreviewDiagnostics.instance.event('ui.provider_created');
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(widget.borderRadius),
      child: Image(
        image: _provider!,
        width: width,
        height: height,
        fit: BoxFit.cover,
        alignment: Alignment.center,
        filterQuality: FilterQuality.low,
        gaplessPlayback: true,
        frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
          if (frame == null) return _icon(context);
          if (!_frameReported) {
            _frameReported = true;
            FileThumbnail._remember(_state!, widget.file, _provider!);
            PreviewDiagnostics.instance.event('ui.first_frame');
          }
          return child;
        },
        errorBuilder: (context, error, stackTrace) {
          PreviewDiagnostics.instance.event('ui.decode_error');
          return _icon(context);
        },
      ),
    );
  }

  Widget _icon(BuildContext context) {
    final width = widget.width ?? widget.size;
    final height = widget.height ?? widget.size;
    final iconRatio = widget.file.isFolder ? 0.88 : 0.72;
    final iconSize = (width < height ? width : height) * iconRatio;
    final icon = iconForFile(widget.file);
    return SizedBox(
      width: width,
      height: height,
      child: Center(
        child: Icon(icon.icon, color: icon.color, size: iconSize),
      ),
    );
  }
}
