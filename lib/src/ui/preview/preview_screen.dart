import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show listEquals, precisionErrorTolerance;
import 'package:flutter/gestures.dart'
    show
        GestureBinding,
        PointerScrollEvent,
        PointerSignalEvent,
        kDefaultMouseScrollToScaleFactor;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:photo_view/photo_view.dart';
import 'package:video_player/video_player.dart';
import 'package:dio/dio.dart';

import '../../app.dart';
import '../../l10n/app_strings.dart';
import '../../l10n/localized_error.dart';
import '../../models/organessonium_file.dart';
import '../../services/crypto/encryption_exceptions.dart';
import '../../services/preview_diagnostics.dart';
import '../../services/preview_load_coordinator.dart';
import '../../services/preview_service.dart';
import '../../services/video_playback.dart';
import '../../state/app_state.dart';
import '../../theme/app_theme.dart';
import '../../utils/app_motion.dart';
import '../../utils/camera_raw.dart';
import '../../utils/file_formatters.dart';
import '../widgets/file_action_sheet.dart';
import '../widgets/file_icons.dart';
import '../widgets/thumbnail_image.dart';
import 'audio_preview.dart';
import 'preview_image_return.dart';
import 'video_preview.dart';

enum _MarkdownViewMode { rendered, source }

class PreviewScreen extends StatefulWidget {
  const PreviewScreen({
    required this.file,
    this.files = const [],
    this.readOnly = false,
    this.sourceCardId,
    super.key,
  });

  final OrganessoniumFile file;
  final List<OrganessoniumFile> files;
  final bool readOnly;
  final String? sourceCardId;

  @override
  State<PreviewScreen> createState() => _PreviewScreenState();
}

Route<void> previewRoute({
  required OrganessoniumFile file,
  List<OrganessoniumFile> files = const [],
  bool readOnly = false,
  String? sourceCardId,
}) {
  final kind = PreviewService().kindFor(file);
  final opensMedia = kind == PreviewKind.image || kind == PreviewKind.video;
  return _PreviewPageRoute(
    opensMedia: opensMedia,
    transitionDuration: const Duration(milliseconds: 250),
    reverseTransitionDuration: const Duration(milliseconds: 230),
    pageBuilder: (context, animation, secondaryAnimation) {
      return PreviewScreen(
        file: file,
        files: files,
        readOnly: readOnly || file.isHistoricalVersion,
        sourceCardId: sourceCardId,
      );
    },
    transitionsBuilder: (context, animation, secondaryAnimation, child) {
      if (AppMotion.reduced(context)) {
        return child;
      }
      final isPopping = animation.status == AnimationStatus.reverse;
      if (opensMedia && !isPopping) return child;
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutQuart,
        reverseCurve: Curves.easeInCubic,
      );
      final fade = CurvedAnimation(
        parent: animation,
        curve: const Interval(0.08, 1, curve: Curves.easeOut),
        reverseCurve: Curves.easeIn,
      );
      final offset = Tween<Offset>(
        begin: isPopping ? const Offset(1, 0) : const Offset(0.14, 0),
        end: Offset.zero,
      ).animate(curved);
      return FadeTransition(
        opacity: fade,
        child: SlideTransition(position: offset, child: child),
      );
    },
  );
}

class _PreviewPageRoute extends PageRouteBuilder<void> {
  _PreviewPageRoute({
    required this.opensMedia,
    required super.pageBuilder,
    required super.transitionsBuilder,
    required super.transitionDuration,
    required super.reverseTransitionDuration,
  });

  final bool opensMedia;
  bool _revealSource = false;
  ModalRoute<dynamic>? sourceRoute;

  @override
  bool get opaque => !_revealSource;

  @override
  void didChangePrevious(Route<dynamic>? previousRoute) {
    super.didChangePrevious(previousRoute);
    sourceRoute = previousRoute is ModalRoute<dynamic> ? previousRoute : null;
  }

  void revealSource(bool reveal) {
    if (_revealSource == reveal) return;
    _revealSource = reveal;
    // Only paint the previous route while it is exposed by the gesture.
    if (animation?.isCompleted == true && overlayEntries.isNotEmpty) {
      overlayEntries.first.opaque = opaque;
    }
  }

  void completePull() => controller?.reverseDuration = Duration.zero;

  bool finishOpening() {
    final opening = controller;
    if (opening?.status != AnimationStatus.forward) return false;
    opening!.value = 1;
    return true;
  }
}

typedef _PreviewImageSnapshot = ({
  ui.Image image,
  Rect source,
  PreviewImageGeometry geometry,
});

class _PreviewScreenState extends State<PreviewScreen>
    with TickerProviderStateMixin {
  static const _cardFormationDistance = 126.0;
  static const _visibleCardFraction = 0.6;

  late final List<OrganessoniumFile> _files;
  late final PageController _controller;
  late final AnimationController _pullOffset;
  late final AnimationController _landing;
  late final Listenable _pullMotion;
  late Listenable _sceneMotion;
  Animation<double>? _openingAnimation;
  ({ui.Image image, PreviewCardDestination origin})? _openingMedia;
  final _previewService = PreviewService();
  final _viewportKey = GlobalKey();
  final _videoSurfaceKey = GlobalKey();
  final _imageViews = <String, _ImagePreviewState>{};
  _PreviewImageSnapshot? _pulledImage;
  ({
    VideoPlayerController controller,
    PreviewImageGeometry geometry,
    Future<void> Function() play,
    bool resume,
  })?
  _pulledVideo;
  PreviewCardSnapshot? _cardSnapshot;
  ({ModalRoute<dynamic> route, String id})? _inFlightTarget;
  PreviewImageGeometry? _landingStart;
  PreviewImageGeometry? _landingEnd;
  PreviewCardDestination? _cardDestination;
  double? _horizontalDragOrigin;
  double _horizontalPull = 0;
  final Set<String> _metadataHydrationInFlight = <String>{};
  final Set<String> _metadataSizeResolved = <String>{};
  final _thumbnailLoads =
      <String, ({String revision, PreviewLoadHandle handle})>{};
  final _preparedThumbnails = <String, ThumbnailImage>{};
  late int _index;
  bool _pageScrollLocked = false;
  bool _controlsVisible = true;
  bool _toolbarVisibleAtPull = true;
  bool _finishingDismiss = false;
  bool _handedOff = false;

  @override
  void initState() {
    super.initState();
    _files = _viewerFiles();
    _index = _files.indexWhere((file) => file.id == widget.file.id);
    if (_index < 0) {
      _index = 0;
    }
    _controller = PageController(initialPage: _index);
    _pullOffset = AnimationController.unbounded(vsync: this);
    _landing = AnimationController(
      vsync: this,
      animationBehavior: AnimationBehavior.preserve,
    );
    _pullMotion = Listenable.merge([_pullOffset, _landing]);
    _sceneMotion = _pullMotion;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (_openingAnimation == null &&
        route is _PreviewPageRoute &&
        route.opensMedia) {
      _openingAnimation = route.animation;
      _sceneMotion = Listenable.merge([_pullMotion, _openingAnimation]);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || widget.file.isHistoricalVersion) return;
        final viewport = _viewport;
        if (viewport == null) return;
        final origin = PreviewCardTarget.visibleIn(
          route.sourceRoute,
          _cardIdFor(widget.file),
          viewport,
        );
        if (origin == null) return;
        final thumbnail = origin.cloneThumbnail();
        if (thumbnail != null) {
          setState(() => _openingMedia = (image: thumbnail, origin: origin));
        }
      });
    }
    unawaited(_applySystemUi());
    _scheduleMetadataHydration(_index);
    _updateThumbnailWindow();
  }

  @override
  void dispose() {
    for (final request in _thumbnailLoads.values) {
      request.handle.cancel();
    }
    _thumbnailLoads.clear();
    final target = _inFlightTarget;
    if (target != null) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => PreviewCardTarget.setInFlight(target.route, target.id, false),
      );
    }
    _disposeFlightSnapshots();
    _openingMedia?.image.dispose();
    _landing.dispose();
    _pullOffset.dispose();
    _controller.dispose();
    unawaited(_restoreSystemUiAfterPreview());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final current = _files[_index];
    final canDismiss = Navigator.canPop(context);
    final reducedMotion = AppMotion.reduced(context);
    final preview = Scaffold(
      backgroundColor: Colors.transparent,
      body: Stack(
        key: _viewportKey,
        fit: StackFit.expand,
        children: [
          AnimatedBuilder(
            animation: _sceneMotion,
            builder: (context, _) => ColoredBox(
              color: Colors.black.withValues(
                alpha: _backdropOpacity * _openingProgress,
              ),
            ),
          ),
          Positioned.fill(
            child: AnimatedBuilder(
              animation: _sceneMotion,
              builder: (context, child) {
                final mediaInFlight = _mediaInFlight;
                return Transform.translate(
                  offset: Offset(
                    0,
                    mediaInFlight || reducedMotion ? 0 : _pullOffset.value,
                  ),
                  child: Opacity(
                    opacity: _handedOff || mediaInFlight
                        ? 0
                        : reducedMotion
                        ? 1 - _landing.value
                        : _openingMedia == null
                        ? _openingProgress
                        : _openingProgress < 1
                        ? 0
                        : 1,
                    child: child,
                  ),
                );
              },
              child: _dismissGesture(
                enabled: canDismiss && !_pageScrollLocked,
                child: PageView.builder(
                  controller: _controller,
                  physics: _pageScrollLocked
                      ? const NeverScrollableScrollPhysics()
                      : null,
                  itemCount: _files.length,
                  onPageChanged: (value) {
                    setState(() {
                      _index = value;
                      _pageScrollLocked = false;
                    });
                    _scheduleMetadataHydration(value);
                    _updateThumbnailWindow();
                    if (!_controlsVisible) unawaited(_applySystemUi());
                  },
                  itemBuilder: (context, index) => _SinglePreviewPage(
                    key: ValueKey(_files[index].id),
                    file: _files[index],
                    thumbnail: _sourceThumbnail(_files[index]),
                    thumbnailProvider: _preparedThumbnails[_files[index].id],
                    active: index == _index,
                    showControls: _controlsVisible && index == _index,
                    videoSurfaceKey: index == _index ? _videoSurfaceKey : null,
                    onVideoControlsVisibilityChanged: _setControlsVisible,
                    sizeLoading:
                        _files[index].sizeBytes <= 0 &&
                        _metadataHydrationInFlight.contains(_files[index].id),
                    sizeKnown:
                        _files[index].sizeBytes > 0 ||
                        _files[index].hasPayloadChunks ||
                        _files[index].isHistoricalVersion ||
                        _metadataSizeResolved.contains(_files[index].id),
                    onToggleControls: _toggleControls,
                    onPageScrollLockChanged: _setPageScrollLocked,
                  ),
                ),
              ),
            ),
          ),
          IgnorePointer(
            child: AnimatedBuilder(
              animation: _pullMotion,
              builder: (context, _) => _buildReturnFlight(),
            ),
          ),
          IgnorePointer(
            child: AnimatedBuilder(
              animation: _sceneMotion,
              builder: (context, _) => _buildOpeningMedia(),
            ),
          ),
          _buildToolbar(current, canDismiss),
        ],
      ),
    );
    return PopScope<void>(
      canPop: !canDismiss,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _requestDismiss();
      },
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerSignal: _handleWheel,
        child: preview,
      ),
    );
  }

  Widget _buildToolbar(OrganessoniumFile current, bool canDismiss) {
    final theme = Theme.of(context);
    final strings = AppStrings.of(context);
    final padding = MediaQuery.paddingOf(context);
    final direction = Directionality.of(context);
    final sign = direction == TextDirection.ltr ? 1.0 : -1.0;
    final hasActions = !widget.readOnly && !current.isHistoricalVersion;
    final leading = IconButton(
      tooltip: MaterialLocalizations.of(context).backButtonTooltip,
      onPressed: _requestDismiss,
      icon: const Icon(Icons.arrow_back),
    );
    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (hasActions) ...[
          IconButton(
            tooltip: current.favorite
                ? strings.removeFromFavorites
                : strings.addToFavorites,
            onPressed: () => _toggleFavorite(current),
            icon: Icon(
              current.favorite ? Icons.star_rounded : Icons.star_border,
            ),
          ),
          IconButton(
            tooltip: strings.moreOptions,
            onPressed: () =>
                showFileActionSheet(context, current, includePreview: false),
            icon: const Icon(Symbols.more_vert_rounded),
          ),
        ],
      ],
    );

    return LayoutBuilder(
      builder: (context, constraints) => AnimatedBuilder(
        animation: _sceneMotion,
        builder: (context, _) {
          final width = constraints.maxWidth;
          final height = padding.top + kToolbarHeight;
          final bar = Rect.fromLTWH(0, 0, width, height);
          const buttonWidth = 48.0;
          final actionsWidth = hasActions ? 2 * buttonWidth : 0.0;
          final titleStart = Rect.fromLTRB(
            padding.left + (sign > 0 ? buttonWidth : actionsWidth),
            padding.top,
            width - padding.right - (sign > 0 ? actionsWidth : buttonWidth),
            height,
          );
          final geometry = _returnGeometry();
          final frame = geometry == null ? null : _cardFlight(geometry.clip);
          final exit = _toolbarExitFraction;
          final travel = frame == null ? 0.0 : exit;
          final lift = frame == null && !AppMotion.reduced(context)
              ? -height * exit
              : 0.0;
          final opacity = AppMotion.reduced(context)
              ? 1 - _landing.value
              : _openingProgress;
          final destination = _cardDestination;
          final titleRect = Rect.lerp(titleStart, frame?.title, travel)!;
          final chromeRect = frame?.header ?? bar;
          final sourceStyle = theme.textTheme.titleMedium?.copyWith(
            color: theme.colorScheme.onSurface,
            fontWeight: FontWeight.w700,
          );
          final titleStyle = TextStyle.lerp(
            sourceStyle,
            destination?.titleStyle ?? sourceStyle,
            travel,
          );
          final duration = AppMotion.duration(
            context,
            const Duration(milliseconds: 150),
          );
          final canUseToolbar =
              (frame == null ? _controlsVisible : _toolbarVisibleAtPull) &&
              !_handedOff;
          Widget chrome(Widget child) => AnimatedOpacity(
            duration: duration,
            opacity: canUseToolbar ? 1 : 0,
            child: child,
          );

          return Stack(
            clipBehavior: Clip.none,
            children: [
              Positioned.fromRect(
                rect: chromeRect.shift(Offset(0, lift)),
                child: IgnorePointer(
                  ignoring: !canUseToolbar,
                  child: chrome(
                    _dismissGesture(
                      enabled: canDismiss,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: theme.colorScheme.surface.withValues(
                            alpha: opacity * (1 - travel),
                          ),
                          borderRadius: BorderRadius.circular(14 * travel),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                left: padding.left,
                right: padding.right,
                top: padding.top + lift,
                height: kToolbarHeight,
                child: IgnorePointer(
                  ignoring: !canUseToolbar,
                  child: chrome(
                    _dismissGesture(
                      enabled: canDismiss,
                      child: Material(
                        type: MaterialType.transparency,
                        child: Opacity(
                          opacity: opacity * (1 - travel),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Transform.translate(
                                offset: Offset(-56 * travel * sign, 0),
                                child: leading,
                              ),
                              Transform.translate(
                                offset: Offset(104 * travel * sign, 0),
                                child: actions,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
              Positioned.fromRect(
                rect: titleRect.shift(Offset(0, lift)),
                child: IgnorePointer(
                  child: AnimatedOpacity(
                    duration: frame == null ? duration : Duration.zero,
                    opacity: _handedOff
                        ? 0
                        : opacity * (canUseToolbar ? 1 : travel),
                    child: Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: Text(
                        current.name,
                        style: titleStyle,
                        maxLines: travel > .55
                            ? destination?.titleMaxLines ?? 1
                            : 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  PreviewImageGeometry? get _flightOrigin =>
      _pulledVideo?.geometry ?? _pulledImage?.geometry;

  bool get _mediaInFlight =>
      _flightOrigin != null && (_pullOffset.value > 0 || _finishingDismiss);

  PreviewImageGeometry? _returnGeometry() {
    final origin = _flightOrigin;
    if (origin == null || !_mediaInFlight || _handedOff) return null;
    final end = _landingEnd;
    if (end == null) return _pulledGeometry(origin);
    final start = _landingStart!;
    final t = _landing.value;
    return (
      clip: Rect.lerp(start.clip, end.clip, t)!,
      image: Rect.lerp(start.image, end.image, t)!,
      radius: ui.lerpDouble(start.radius, end.radius, t)!,
      visible: null,
    );
  }

  Widget _buildReturnFlight() {
    final flight = _returnGeometry();
    if (flight == null) return const SizedBox.shrink();
    final card = _cardFlight(flight.clip);
    final geometry = (
      clip: flight.clip,
      image: flight.image,
      radius: flight.radius,
      visible: card?.visible,
    );
    final bitmap = _pulledImage;
    final frame = CustomPaint(
      painter: PreviewImageFlightPainter(
        bitmap?.image,
        geometry,
        source: bitmap?.source ?? Rect.zero,
        card: card,
      ),
    );
    final video = _pulledVideo;
    if (video == null) return frame;
    // Texture-backed video keeps the decoder's displayed frame available until
    // the route hands off to the real thumbnail in the source card.
    return Stack(
      fit: StackFit.expand,
      children: [
        frame,
        ClipPath(
          clipper: PreviewVideoFlightClip(geometry),
          child: Stack(
            children: [
              Positioned.fromRect(
                rect: geometry.image,
                child: VideoPlayer(video.controller),
              ),
            ],
          ),
        ),
      ],
    );
  }

  double get _openingProgress {
    final animation = _openingAnimation;
    if (animation == null ||
        animation.status == AnimationStatus.reverse ||
        AppMotion.reduced(context) ||
        _pullOffset.value > 0 ||
        _finishingDismiss) {
      return 1;
    }
    return Curves.easeOutCubic.transform(animation.value);
  }

  ui.Image? _sourceThumbnail(OrganessoniumFile file) =>
      file.id == widget.file.id ? _openingMedia?.image : null;

  String _cardIdFor(OrganessoniumFile file) =>
      file.id == widget.file.id ? widget.sourceCardId ?? file.id : file.id;

  Widget _buildOpeningMedia() {
    final start = _openingMedia;
    final progress = _openingProgress;
    if (start == null || progress == 1) return const SizedBox.shrink();
    final pixels = Size(
      start.image.width.toDouble(),
      start.image.height.toDouble(),
    );
    final origin = start.origin;
    final coverScale = math.max(
      origin.media.width / pixels.width,
      origin.media.height / pixels.height,
    );
    final covered = Alignment.center.inscribe(
      pixels * coverScale,
      origin.media,
    );
    final viewport = Offset.zero & _viewportSize;
    final contained = Alignment.center.inscribe(
      applyBoxFit(BoxFit.contain, pixels, viewport.size).destination,
      viewport,
    );
    return CustomPaint(
      painter: PreviewImageFlightPainter(start.image, (
        clip: Rect.lerp(origin.media, contained, progress)!,
        image: Rect.lerp(covered, contained, progress)!,
        radius: origin.mediaRadius * (1 - progress),
        visible: Rect.lerp(origin.visible, viewport, progress),
      ), source: Offset.zero & pixels),
    );
  }

  Rect _followCardPart(Rect part, Rect media, Rect movingMedia) {
    // Keep the card insets attached to the media edges as the media resizes.
    double follow(
      double value,
      double start,
      double end,
      double movingStart,
      double movingEnd,
    ) {
      final fraction = ((value - start) / (end - start)).clamp(0.0, 1.0);
      return value +
          ui.lerpDouble(movingStart - start, movingEnd - end, fraction)!;
    }

    return Rect.fromLTRB(
      follow(
        part.left,
        media.left,
        media.right,
        movingMedia.left,
        movingMedia.right,
      ),
      follow(
        part.top,
        media.top,
        media.bottom,
        movingMedia.top,
        movingMedia.bottom,
      ),
      follow(
        part.right,
        media.left,
        media.right,
        movingMedia.left,
        movingMedia.right,
      ),
      follow(
        part.bottom,
        media.top,
        media.bottom,
        movingMedia.top,
        movingMedia.bottom,
      ),
    );
  }

  PreviewCardFlight? _cardFlight(Rect movingMedia) {
    final snapshot = _cardSnapshot;
    final destination = _cardDestination;
    if (snapshot == null || destination == null) return null;
    final bounds = _followCardPart(
      destination.bounds,
      destination.media,
      movingMedia,
    );
    final title = _followCardPart(
      destination.title,
      destination.media,
      movingMedia,
    );
    final formation = _toolbarExitFraction;
    final header = Rect.lerp(
      Rect.fromLTWH(
        0,
        0,
        _viewportSize.width,
        MediaQuery.paddingOf(context).top + kToolbarHeight,
      ),
      Rect.fromLTRB(
        bounds.left,
        bounds.top,
        bounds.right,
        math.max(movingMedia.top, title.bottom),
      ),
      formation,
    )!;
    final surface = bounds.expandToInclude(header);
    final progress = _landingEnd != null ? _landing.value : 0.0;
    // Apply the destination's crop in the moving frame's coordinates.
    final targetClip = _followCardPart(
      destination.visible,
      destination.bounds,
      surface,
    );
    final visible = Rect.lerp(
      surface,
      targetClip,
      progress,
    )!.intersect(Offset.zero & _viewportSize);
    final pullOpacity = (_pullOffset.value / 96).clamp(0.0, 1.0);
    return (
      snapshot: snapshot,
      bounds: bounds,
      header: header,
      surface: surface,
      visible: visible,
      title: title,
      formation: formation,
      progress: progress,
      opacity: ui.lerpDouble(pullOpacity, 1, progress)!,
    );
  }

  double get _pullFormation => Curves.easeOutCubic.transform(
    (_pullOffset.value / _cardFormationDistance).clamp(0.0, 1.0),
  );

  double get _toolbarExitFraction {
    if (_handedOff) return 1;
    final pull = _pullFormation;
    return pull + (1 - pull) * _landing.value;
  }

  void _handleWheel(PointerSignalEvent event) {
    if (_pullOffset.value == 0 && !_finishingDismiss) {
      _imageViews[_files[_index].id]?._handleWheel(event);
    }
  }

  Size get _viewportSize => _viewport?.size ?? MediaQuery.sizeOf(context);

  RenderBox? get _viewport {
    final box = _viewportKey.currentContext?.findRenderObject();
    return box is RenderBox && box.hasSize ? box : null;
  }

  double get _backdropOpacity {
    if (_handedOff) return 0;
    if (AppMotion.reduced(context)) return 1 - _landing.value;
    final progress = (_pullOffset.value / (_viewportSize.height * 0.58)).clamp(
      0.0,
      1.0,
    );
    return (1 - Curves.easeOut.transform(progress)) * (1 - _landing.value);
  }

  PreviewImageGeometry _pulledGeometry(PreviewImageGeometry frame) {
    final size = _viewportSize;
    final center = size.center(Offset.zero);
    final distance = _pullOffset.value;
    final scale = 1 - 0.27 * (distance / (size.height * 0.65)).clamp(0.0, 1.0);
    Rect shrink(Rect rect) => Rect.fromCenter(
      center: center + (rect.center - center) * scale,
      width: rect.width * scale,
      height: rect.height * scale,
    );
    final media = shrink(frame.clip);
    final destination = _cardDestination!;
    final bounds = _followCardPart(
      destination.bounds,
      destination.media,
      media,
    );
    final visibleWidth =
        math.min(bounds.width, size.width) * _visibleCardFraction;
    final visibleHeight =
        math.min(bounds.height, size.height) * _visibleCardFraction;
    final horizontalLimit = _horizontalPull < 0
        ? bounds.right - visibleWidth
        : size.width - bounds.left - visibleWidth;
    final offset = Offset(
      _horizontalPull.sign *
          _resistAtEdge(
            _horizontalPull.abs() * _pullFormation,
            horizontalLimit,
          ),
      _resistAtEdge(distance, size.height - bounds.top - visibleHeight),
    );
    return (
      clip: media.shift(offset),
      image: shrink(frame.image).shift(offset),
      radius: 7 * (distance / 76).clamp(0.0, 1.0),
      visible: null,
    );
  }

  static double _resistAtEdge(double distance, double limit) {
    if (limit <= 0) return 0;
    final freeTravel = limit * 0.55;
    if (distance <= freeTravel) return distance;
    final room = limit - freeTravel;
    final excess = distance - freeTravel;
    // Motion starts at finger speed and approaches the edge with less travel.
    return freeTravel + room * excess / (room + excess);
  }

  Widget _dismissGesture({required bool enabled, required Widget child}) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      supportedDevices: const {
        ui.PointerDeviceKind.touch,
        ui.PointerDeviceKind.stylus,
        ui.PointerDeviceKind.invertedStylus,
      },
      onVerticalDragStart: enabled
          ? (_) {
              if (_finishingDismiss) return;
              _pullOffset.stop();
              _horizontalDragOrigin = null;
            }
          : null,
      onVerticalDragUpdate: enabled ? _movePreview : null,
      onVerticalDragEnd: enabled
          ? (details) => unawaited(_finishPull(details.primaryVelocity ?? 0))
          : null,
      onVerticalDragCancel: enabled ? _cancelPull : null,
      child: child,
    );
  }

  void _movePreview(DragUpdateDetails details) {
    if (_finishingDismiss) return;
    final offset = math.max(
      0.0,
      _pullOffset.value + (details.primaryDelta ?? 0),
    );
    final route = ModalRoute.of(context);
    if (offset > 0 && _pullOffset.value == 0) _beginPull(route);
    final hasCard = _cardDestination != null;
    if (hasCard && offset >= _cardFormationDistance) {
      final x = details.globalPosition.dx;
      _horizontalDragOrigin ??= x - _horizontalPull;
      _horizontalPull = x - _horizontalDragOrigin!;
    } else {
      _horizontalDragOrigin = null;
    }
    _pullOffset.value = hasCard
        ? offset
        : math.min(offset, _viewportSize.height);
    if (offset == 0) _releasePull();
    if (route is _PreviewPageRoute && !AppMotion.reduced(context)) {
      route.revealSource(offset > 0);
    }
  }

  void _beginPull(ModalRoute<dynamic>? route) {
    if (_flightOrigin != null || AppMotion.reduced(context)) return;
    final viewport = _viewport;
    final origin = route is _PreviewPageRoute ? route.sourceRoute : null;
    final file = _files[_index];
    final kind = _previewService.kindFor(file);
    if (viewport == null ||
        origin == null ||
        file.isHistoricalVersion ||
        kind == PreviewKind.pdf ||
        kind == PreviewKind.text) {
      return;
    }
    final cardId = _cardIdFor(file);
    final destination = PreviewCardTarget.visibleIn(origin, cardId, viewport);
    if (destination == null) return;
    final image = destination.capture();
    if (image == null) return;
    final card = PreviewCardSnapshot(image, destination);
    _cardSnapshot = card;
    _cardDestination = destination;
    _toolbarVisibleAtPull = _controlsVisible;
    if (kind == PreviewKind.video) _freezeVideo(viewport);
    _pulledImage = _imageViews[file.id]?.snapshotFor(viewport);
    if (_flightOrigin == null) {
      final thumbnail = _sourceThumbnail(file);
      final source = thumbnail == null
          ? card.media
          : Rect.fromLTWH(
              0,
              0,
              thumbnail.width.toDouble(),
              thumbnail.height.toDouble(),
            );
      final limit = kind == PreviewKind.unsupported
          ? const Size.square(112)
          : thumbnail == null
          ? viewport.size * 0.8
          : viewport.size;
      final fit = applyBoxFit(BoxFit.contain, source.size, limit);
      final rect = Alignment.center.inscribe(
        fit.destination,
        Offset.zero & viewport.size,
      );
      _pulledImage = (
        image: (thumbnail ?? image).clone(),
        source: source,
        geometry: (clip: rect, image: rect, radius: 0, visible: null),
      );
    }
    _inFlightTarget = (route: origin, id: cardId);
    PreviewCardTarget.setInFlight(origin, cardId, true);
  }

  void _freezeVideo(RenderBox viewport) {
    final surface = _videoSurfaceKey.currentContext;
    final box = surface?.findRenderObject();
    final page = surface?.findAncestorStateOfType<_SinglePreviewPageState>();
    final controller = page?._videoController;
    if (controller == null ||
        !controller.value.isInitialized ||
        controller.value.hasError ||
        box is! RenderBox ||
        !box.attached ||
        !box.hasSize) {
      return;
    }
    final bounds = PreviewFlightCapture.boundsIn(box, viewport);
    if (bounds.isEmpty || !bounds.isFinite) return;
    final playing = controller.value.isPlaying;
    _pulledVideo = (
      controller: controller,
      geometry: (clip: bounds, image: bounds, radius: 0, visible: null),
      play: page?._videoPlayback?.play ?? controller.play,
      resume: playing,
    );
    unawaited(_setFlightPlayback(controller.pause));
  }

  Future<void> _setFlightPlayback(Future<void> Function() change) async {
    try {
      await change();
    } catch (error) {
      // The player can close when the app loses its preview session.
      PreviewDiagnostics.instance.event(
        'ui.video_flight_playback_error',
        fields: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  void _releasePull({bool resumeVideo = true}) {
    final target = _inFlightTarget;
    if (target != null) {
      PreviewCardTarget.setInFlight(target.route, target.id, false);
    }
    _inFlightTarget = null;
    final video = _pulledVideo;
    _disposeFlightSnapshots();
    if (resumeVideo && video?.resume == true) {
      unawaited(_setFlightPlayback(video!.play));
    }
    _landingStart = null;
    _landingEnd = null;
    _cardDestination = null;
    _horizontalDragOrigin = null;
    _horizontalPull = 0;
    _landing.value = 0;
  }

  void _disposeFlightSnapshots() {
    _pulledImage?.image.dispose();
    _pulledImage = null;
    _pulledVideo = null;
    _cardSnapshot?.image.dispose();
    _cardSnapshot = null;
  }

  void _cancelPull() => unawaited(_settlePull(dismiss: false));

  Future<void> _finishPull(double velocity) {
    final threshold = (MediaQuery.sizeOf(context).height * 0.18).clamp(
      80.0,
      160.0,
    );
    final distance = _pullOffset.value;
    return _settlePull(
      dismiss: distance >= threshold || (distance >= 32 && velocity > 850),
    );
  }

  Future<void> _settlePull({required bool dismiss}) async {
    if (_finishingDismiss || (!dismiss && _pullOffset.value == 0)) return;
    _finishingDismiss = dismiss;
    final route = ModalRoute.of(context);
    final reducedMotion = AppMotion.reduced(context);
    if (dismiss) {
      _pullOffset.stop();
      _beginPull(route);
      if (route is _PreviewPageRoute) route.revealSource(true);
      final wasOpening = route is _PreviewPageRoute && route.finishOpening();
      if (wasOpening || _pullOffset.value == 0 || _flightOrigin == null) {
        // Measure in the final viewport after revealing and painting the source.
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted) return;
        _beginPull(route);
      }
    }
    try {
      if (dismiss && (reducedMotion || _prepareLanding())) {
        await _landing
            .animateTo(
              1,
              duration: Duration(milliseconds: reducedMotion ? 100 : 320),
              curve: reducedMotion
                  ? Curves.easeOutCubic
                  : Curves.easeInOutCubic,
            )
            .orCancel;
        if (!reducedMotion) {
          await WidgetsBinding.instance.endOfFrame;
        }
      } else {
        await _pullOffset
            .animateTo(
              dismiss ? _viewportSize.height : 0,
              duration: AppMotion.duration(
                context,
                const Duration(milliseconds: 185),
              ),
              curve: Curves.easeOutCubic,
            )
            .orCancel;
      }
    } on TickerCanceled {
      return;
    }
    if (!mounted) return;
    if (dismiss && route?.isCurrent == true && Navigator.canPop(context)) {
      setState(() => _handedOff = true);
      _releasePull(resumeVideo: false);
      if (route is _PreviewPageRoute) route.completePull();
      unawaited(_restoreSystemUiAfterPreview());
      Navigator.of(context).pop();
      return;
    }
    _finishingDismiss = false;
    _pullOffset.value = 0;
    _releasePull();
    if (route is _PreviewPageRoute) route.revealSource(false);
  }

  bool _prepareLanding() {
    final geometry = _flightOrigin;
    final target = _inFlightTarget;
    final viewport = _viewport;
    if (geometry == null || target == null || viewport == null) return false;
    final destination = PreviewCardTarget.visibleIn(
      target.route,
      target.id,
      viewport,
    );
    if (destination == null) return false;
    final bounds = destination.media;
    final size = _pulledImage?.source.size ?? geometry.image.size;
    final scale = math.max(
      bounds.width / size.width,
      bounds.height / size.height,
    );
    _landingStart = _pulledGeometry(geometry);
    _landingEnd = (
      clip: bounds,
      image: Rect.fromCenter(
        center: bounds.center,
        width: size.width * scale,
        height: size.height * scale,
      ),
      radius: destination.mediaRadius,
      visible: null,
    );
    _cardDestination = destination;
    return true;
  }

  void _requestDismiss() {
    if (Navigator.canPop(context) &&
        ModalRoute.of(context)?.isCurrent == true) {
      unawaited(_settlePull(dismiss: true));
    }
  }

  List<OrganessoniumFile> _viewerFiles() {
    if (widget.file.isHistoricalVersion) return [widget.file];
    final unique = <String, OrganessoniumFile>{};
    for (final file in widget.files) {
      if (file.isFile) {
        unique[file.id] = file;
      }
    }
    unique.putIfAbsent(widget.file.id, () => widget.file);
    return unique.values.toList();
  }

  void _updateThumbnailWindow() {
    final nearby = <String, ({OrganessoniumFile file, int distance})>{
      for (final offset in const [0, 1, -1, 2, -2, 3, -3])
        if (_index + offset >= 0 && _index + offset < _files.length)
          _files[_index + offset].id: (
            file: _files[_index + offset],
            distance: offset.abs(),
          ),
    };
    nearby.removeWhere((_, item) {
      final kind = _previewService.kindFor(item.file);
      return item.file.isHistoricalVersion ||
          (kind != PreviewKind.image &&
              (kind != PreviewKind.video || item.distance != 0));
    });
    _thumbnailLoads.removeWhere((id, request) {
      if (nearby.containsKey(id)) return false;
      request.handle.cancel();
      _preparedThumbnails.remove(id);
      return true;
    });

    final state = AppScope.read(context);
    for (final item in nearby.values) {
      final file = item.file;
      final priority = item.distance == 0
          ? PreviewLoadPriority.visible
          : PreviewLoadPriority.nearViewport;
      final order = item.distance.toDouble();
      final revision = '${file.payloadCacheKey}:${file.previewMessageId}';
      final previous = _thumbnailLoads[file.id];
      if (previous?.revision == revision) {
        previous!.handle.updatePriority(priority, order);
        continue;
      }
      previous?.handle.cancel();
      _preparedThumbnails.remove(file.id);
      final handle = state.requestThumbnail(
        file,
        priority: priority,
        order: order,
        allowOriginalDownload: false,
      );
      _thumbnailLoads[file.id] = (revision: revision, handle: handle);
      unawaited(_prepareThumbnail(file, handle));
    }
  }

  Future<void> _prepareThumbnail(
    OrganessoniumFile file,
    PreviewLoadHandle handle,
  ) async {
    try {
      final path = await handle.future;
      if (!mounted ||
          path == null ||
          !identical(_thumbnailLoads[file.id]?.handle, handle)) {
        return;
      }
      final thumbnail = ThumbnailImage(
        File(path),
        revision: file.payloadCacheKey,
        width: 512,
        height: 512,
        maximumExtent: 512,
      );
      var decoded = true;
      await precacheImage(
        thumbnail,
        context,
        onError: (_, _) {
          decoded = false;
          PreviewDiagnostics.instance.event('ui.thumbnail_error');
        },
      );
      if (decoded &&
          mounted &&
          identical(_thumbnailLoads[file.id]?.handle, handle)) {
        setState(() => _preparedThumbnails[file.id] = thumbnail);
      }
    } catch (_) {
      PreviewDiagnostics.instance.event('ui.thumbnail_error');
    }
  }

  void _scheduleMetadataHydration(int index) {
    if (index < 0 || index >= _files.length) {
      return;
    }
    final file = _files[index];
    final needsPreviewMetadata =
        (_isImageOrVideo(file) && file.previewMessageId.trim().isEmpty);
    final needsDetails =
        file.sizeBytes <= 0 ||
        file.chunkCount <= 0 ||
        file.mimeType.trim().isEmpty ||
        needsPreviewMetadata;
    if (!file.isFile ||
        !needsDetails ||
        file.namesMessageId.trim().isEmpty ||
        !_metadataHydrationInFlight.add(file.id)) {
      return;
    }
    unawaited(_hydrateMetadata(file));
  }

  Future<void> _hydrateMetadata(OrganessoniumFile summary) async {
    var sizeResolved = false;
    var changed = false;
    try {
      final hydrated = await AppScope.read(context).loadEntryDetails(summary);
      if (!mounted) {
        return;
      }
      final resolvedIndex = _files.indexWhere(
        (entry) => entry.id == hydrated.id,
      );
      if (resolvedIndex < 0) {
        return;
      }
      sizeResolved = true;
      final current = _files[resolvedIndex];
      if (current.sizeBytes == hydrated.sizeBytes &&
          current.mimeType == hydrated.mimeType &&
          current.chunkCount == hydrated.chunkCount &&
          listEquals(current.chunkRefs, hydrated.chunkRefs) &&
          current.previewMessageId == hydrated.previewMessageId &&
          current.videoPreviewMessageId == hydrated.videoPreviewMessageId &&
          listEquals(
            current.videoPreviewChunkRefs,
            hydrated.videoPreviewChunkRefs,
          ) &&
          listEquals(
            current.videoPreviewChunkMessageIds,
            hydrated.videoPreviewChunkMessageIds,
          ) &&
          current.threadId == hydrated.threadId) {
        return;
      }
      _files[resolvedIndex] = hydrated;
      changed = true;
    } catch (error) {
      PreviewDiagnostics.instance.event(
        'metadata.resolve_error',
        key: summary.id,
        fields: {'errorType': error.runtimeType.toString()},
      );
    } finally {
      _metadataHydrationInFlight.remove(summary.id);
      if (mounted && (changed || summary.sizeBytes <= 0)) {
        setState(() {
          if (sizeResolved) _metadataSizeResolved.add(summary.id);
        });
        if (changed) _updateThumbnailWindow();
      }
    }
  }

  bool _isImageOrVideo(OrganessoniumFile file) {
    final mime = file.mimeType.toLowerCase();
    return mime.startsWith('image/') ||
        mime.startsWith('video/') ||
        cameraRawMimeTypes.containsKey(file.extension) ||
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
        }.contains(file.extension);
  }

  Future<void> _toggleFavorite(OrganessoniumFile current) async {
    final updated = current.copyWith(favorite: !current.favorite);
    setState(() => _files[_index] = updated);
    try {
      await AppScope.read(context).setFavorite([current], updated.favorite);
    } catch (_) {
      if (mounted) {
        setState(() => _files[_index] = current);
      }
    }
  }

  void _toggleControls() => _setControlsVisible(!_controlsVisible);

  void _setControlsVisible(bool visible) {
    if (!mounted || _controlsVisible == visible) return;
    setState(() => _controlsVisible = visible);
    if (!_isVideoPage && _pullOffset.value == 0 && !_finishingDismiss) {
      unawaited(_applySystemUi());
    }
  }

  Future<void> _restoreSystemUiAfterPreview() async {
    await SystemChrome.setEnabledSystemUIMode(
      SystemUiMode.manual,
      overlays: SystemUiOverlay.values,
    );
    SystemChrome.setSystemUIOverlayStyle(
      const SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        systemNavigationBarColor: Colors.transparent,
        systemStatusBarContrastEnforced: false,
        systemNavigationBarContrastEnforced: false,
      ),
    );
  }

  bool get _isVideoPage =>
      _previewService.kindFor(_files[_index]) == PreviewKind.video;

  Future<void> _applySystemUi() async {
    if (!mounted) {
      return;
    }
    if (!_controlsVisible && !_isVideoPage) {
      await SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
      return;
    }

    final scheme = Theme.of(context).colorScheme;
    final dark = scheme.brightness == Brightness.dark;
    await SystemChrome.setEnabledSystemUIMode(
      SystemUiMode.manual,
      overlays: SystemUiOverlay.values,
    );
    SystemChrome.setSystemUIOverlayStyle(
      SystemUiOverlayStyle(
        statusBarColor: scheme.surface,
        systemNavigationBarColor: scheme.surface,
        statusBarIconBrightness: dark ? Brightness.light : Brightness.dark,
        systemNavigationBarIconBrightness: dark
            ? Brightness.light
            : Brightness.dark,
        systemStatusBarContrastEnforced: false,
        systemNavigationBarContrastEnforced: false,
      ),
    );
  }

  void _setPageScrollLocked(bool locked) {
    if (!mounted || _pageScrollLocked == locked) {
      return;
    }
    if (locked && _pullOffset.value > 0) _cancelPull();
    setState(() => _pageScrollLocked = locked);
  }
}

class _SinglePreviewPage extends StatefulWidget {
  const _SinglePreviewPage({
    required this.file,
    required this.thumbnail,
    required this.thumbnailProvider,
    required this.active,
    required this.showControls,
    required this.videoSurfaceKey,
    required this.onVideoControlsVisibilityChanged,
    required this.sizeLoading,
    required this.sizeKnown,
    required this.onToggleControls,
    required this.onPageScrollLockChanged,
    super.key,
  });

  final OrganessoniumFile file;
  final ui.Image? thumbnail;
  final ThumbnailImage? thumbnailProvider;
  final bool active;
  final bool showControls;
  final GlobalKey? videoSurfaceKey;
  final ValueChanged<bool> onVideoControlsVisibilityChanged;
  final bool sizeLoading;
  final bool sizeKnown;
  final VoidCallback onToggleControls;
  final ValueChanged<bool> onPageScrollLockChanged;

  @override
  State<_SinglePreviewPage> createState() => _SinglePreviewPageState();
}

class _SinglePreviewPageState extends State<_SinglePreviewPage> {
  final PreviewService _previewService = PreviewService();
  final ValueNotifier<double> _previewDownloadProgress = ValueNotifier(0);
  Future<_PreviewPayload>? _pathFuture;
  VideoPlayerController? _videoController;
  VideoPlayback? _videoPlayback;
  CancelToken? _videoOpenToken;
  CancelToken? _previewDownloadToken;
  int _videoLoadGeneration = 0;
  AppState? _state;
  String? _resolvedPath;
  bool _resolvedPathNeedsCleanup = false;
  bool _loadScheduled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _state ??= AppScope.read(context);
    _scheduleLoad();
  }

  @override
  void didUpdateWidget(covariant _SinglePreviewPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    final fileChanged = oldWidget.file.id != widget.file.id;
    final previewMetadataChanged =
        fileChanged ||
        oldWidget.file.name != widget.file.name ||
        oldWidget.file.mimeType != widget.file.mimeType ||
        oldWidget.file.sizeBytes != widget.file.sizeBytes ||
        oldWidget.file.chunkCount != widget.file.chunkCount ||
        !listEquals(oldWidget.file.chunkRefs, widget.file.chunkRefs) ||
        oldWidget.file.namesMessageId != widget.file.namesMessageId ||
        oldWidget.file.previewMessageId != widget.file.previewMessageId ||
        oldWidget.file.videoPreviewMessageId !=
            widget.file.videoPreviewMessageId ||
        !listEquals(
          oldWidget.file.videoPreviewChunkRefs,
          widget.file.videoPreviewChunkRefs,
        ) ||
        !listEquals(
          oldWidget.file.videoPreviewChunkMessageIds,
          widget.file.videoPreviewChunkMessageIds,
        );
    final kind = _previewService.kindFor(widget.file);
    // Streaming resolves the full message itself. Its first metadata update
    // must not tear down an already opening or playing decoder.
    final hydratedVideoSummary =
        kind == PreviewKind.video &&
        _previewService.kindFor(oldWidget.file) == PreviewKind.video &&
        !fileChanged &&
        !oldWidget.file.hasPayloadChunks &&
        oldWidget.file.namesMessageId.isNotEmpty &&
        oldWidget.file.namesMessageId == widget.file.namesMessageId &&
        oldWidget.file.threadId == widget.file.threadId &&
        (oldWidget.file.versionId.isEmpty ||
            oldWidget.file.versionId == widget.file.versionId);
    final reload = previewMetadataChanged && !hydratedVideoSummary;
    if (reload) {
      _release(oldWidget.file);
      _disposeVideoController();
      _resolvedPath = null;
      _pathFuture = null;
      _previewDownloadProgress.value = 0;
      _loadScheduled = false;
    }
    if (!widget.active &&
        oldWidget.active &&
        (kind == PreviewKind.video ||
            kind == PreviewKind.audio ||
            _previewDownloadToken != null)) {
      _disposeVideoController();
      if (kind == PreviewKind.audio) _release(oldWidget.file);
      _pathFuture = null;
      _loadScheduled = false;
    }
    if (widget.active && (!oldWidget.active || reload)) {
      _scheduleLoad();
    }
  }

  @override
  void dispose() {
    _release(widget.file);
    _disposeVideoController();
    _previewDownloadProgress.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final kind = _previewService.kindFor(widget.file);
    Widget fallback({
      Object? error,
      VoidCallback? onRetry,
      VoidCallback? onOpenRecovered,
    }) => _UnsupportedPreview(
      file: widget.file,
      sizeLoading: widget.sizeLoading,
      sizeKnown: widget.sizeKnown,
      error: error,
      onRetry: onRetry,
      onOpenRecovered: onOpenRecovered,
    );
    if (kind == PreviewKind.unsupported) {
      return fallback();
    }
    return FutureBuilder<_PreviewPayload>(
      future: _pathFuture,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          if (kind == PreviewKind.image) return _photoPlaceholder();
          if (kind == PreviewKind.video) {
            final poster = _thumbnailWidget();
            return Stack(
              fit: StackFit.expand,
              children: [?poster, const VideoLoadingIndicator()],
            );
          }
          return ValueListenableBuilder<double>(
            valueListenable: _previewDownloadProgress,
            builder: (context, progress, _) =>
                _FullScreenPreviewProgressIndicator(progress: progress),
          );
        }
        final previewError = snapshot.error;
        if (previewError != null || snapshot.data == null) {
          final mismatch =
              previewError is AuthenticatedContentSizeMismatchException
              ? previewError
              : null;
          return fallback(
            error: previewError,
            onRetry: _retry,
            onOpenRecovered: mismatch == null
                ? null
                : () => _openRecovered(mismatch),
          );
        }
        final payload = snapshot.data!;
        final path = payload.path;
        return switch (kind) {
          PreviewKind.image => _ImagePreview(
            file: widget.file,
            showControls: widget.showControls,
            path: path,
            onRetry: _retry,
            onToggleControls: widget.onToggleControls,
            onPageScrollLockChanged: widget.onPageScrollLockChanged,
            placeholder: _photoPlaceholder(),
          ),
          PreviewKind.video =>
            payload.videoController == null
                ? fallback(onRetry: _retry)
                : VideoPreview(
                    key: ObjectKey(payload.videoController),
                    controller: payload.videoController!,
                    play: _videoPlayback?.play ?? payload.videoController!.play,
                    surfaceKey: widget.videoSurfaceKey,
                    showControls: widget.showControls,
                    onControlsVisibilityChanged:
                        widget.onVideoControlsVisibilityChanged,
                    onPageScrollLockChanged: widget.onPageScrollLockChanged,
                    errorBuilder: (error) =>
                        fallback(error: error, onRetry: _retry),
                  ),
          PreviewKind.audio =>
            payload.videoController == null
                ? fallback(onRetry: _retry)
                : AudioPreview(
                    controller: payload.videoController!,
                    errorBuilder: (error) =>
                        fallback(error: error, onRetry: _retry),
                  ),
          PreviewKind.pdf => _PdfPreview(
            file: widget.file,
            path: path,
            onToggleControls: widget.onToggleControls,
            onPageScrollLockChanged: widget.onPageScrollLockChanged,
          ),
          PreviewKind.text => _TextPreview(
            file: widget.file,
            path: path,
            onRetry: _retry,
            onPageScrollLockChanged: widget.onPageScrollLockChanged,
          ),
          PreviewKind.unsupported => fallback(),
        };
      },
    );
  }

  Widget _photoPlaceholder() {
    const pending = Center(
      child: Icon(Icons.image_outlined, color: Colors.white54, size: 48),
    );
    return _thumbnailWidget(placeholder: pending) ?? pending;
  }

  Widget? _thumbnailWidget({Widget placeholder = const SizedBox.expand()}) {
    final thumbnail = widget.thumbnail;
    if (thumbnail != null) {
      return RawImage(
        image: thumbnail,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.low,
      );
    }
    final provider = widget.thumbnailProvider;
    if (provider == null) return null;
    return Image(
      image: provider,
      fit: BoxFit.contain,
      filterQuality: FilterQuality.low,
      frameBuilder: (_, child, frame, synchronous) =>
          synchronous || frame != null ? child : placeholder,
      errorBuilder: (_, _, _) => placeholder,
    );
  }

  void _scheduleLoad({bool force = false}) {
    if (!widget.active ||
        _loadScheduled ||
        (!force && _pathFuture != null) ||
        _previewService.kindFor(widget.file) == PreviewKind.unsupported) {
      return;
    }
    _loadScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.active) {
        _loadScheduled = false;
        return;
      }
      setState(() {
        _loadScheduled = false;
        _pathFuture = _loadPath();
      });
    });
  }

  Future<_PreviewPayload> _loadPath() async {
    final videoGeneration = _videoLoadGeneration;
    final state = _state ?? AppScope.read(context);
    final file = widget.file;
    final kind = _previewService.kindFor(file);
    final usesPlayer = kind == PreviewKind.video || kind == PreviewKind.audio;
    if (kind != PreviewKind.image) {
      await _waitForPresentation();
    }
    if (usesPlayer &&
        (!mounted ||
            !widget.active ||
            videoGeneration != _videoLoadGeneration)) {
      throw StateError('Preview is closed.');
    }
    _previewDownloadProgress.value = 0;
    if (kind == PreviewKind.video) {
      final token = CancelToken();
      _videoOpenToken = token;
      final playback = await state.openVideoPreview(
        widget.file,
        cancelToken: token,
      );
      if (playback != null) {
        if (!mounted ||
            !widget.active ||
            videoGeneration != _videoLoadGeneration ||
            token.isCancelled ||
            _videoOpenToken != token) {
          await state.closeVideoPreview(playback);
          throw StateError('Video preview is closed.');
        }
        _videoPlayback = playback;
        _videoController = playback.controller;
        _setPreviewDownloadProgress(1);
        return _PreviewPayload(path: '', videoController: playback.controller);
      }
    }
    late final String path;
    final previewToken = kind == PreviewKind.text || kind == PreviewKind.audio
        ? CancelToken()
        : null;
    _previewDownloadToken = previewToken;
    try {
      path = await state.ensurePreviewCached(
        file,
        cancelToken: previewToken,
        maxDownloadBytes: kind == PreviewKind.text
            ? PreviewService.maxTextPreviewBytes
            : null,
        onProgress: kind == PreviewKind.image || kind == PreviewKind.video
            ? null
            : (progress, _) => _setPreviewDownloadProgress(
                usesPlayer ? progress * .9 : progress,
              ),
      );
    } on AuthenticatedContentSizeMismatchException catch (error) {
      _resolvedPath = error.recoveredPath;
      _resolvedPathNeedsCleanup = true;
      rethrow;
    } finally {
      if (identical(_previewDownloadToken, previewToken)) {
        _previewDownloadToken = null;
      }
    }
    if (usesPlayer) {
      if (!mounted ||
          !widget.active ||
          videoGeneration != _videoLoadGeneration) {
        await state.releasePreview(file, path);
        throw StateError('Preview is closed.');
      }
      _setPreviewDownloadProgress(0.9);
    }
    final payload = await _createPayloadForPath(path, kind);
    if (kind != PreviewKind.image) _setPreviewDownloadProgress(1);
    return payload;
  }

  void _openRecovered(AuthenticatedContentSizeMismatchException error) {
    _disposeVideoController();
    final kind = _previewService.kindFor(widget.file);
    if (kind != PreviewKind.image) _setPreviewDownloadProgress(1);
    setState(() {
      _pathFuture = _createRecoveredPayload(error, kind);
    });
  }

  Future<_PreviewPayload> _createRecoveredPayload(
    AuthenticatedContentSizeMismatchException error,
    PreviewKind kind,
  ) async {
    try {
      return await _createPayloadForPath(
        error.recoveredPath,
        kind,
        cleanupOnRelease: true,
      );
    } catch (_) {
      throw const EncryptionFormatException(
        'Authenticated recovered preview is unavailable.',
      );
    }
  }

  Future<_PreviewPayload> _createPayloadForPath(
    String path,
    PreviewKind kind, {
    bool cleanupOnRelease = false,
  }) async {
    final generation = _videoLoadGeneration;
    final file = widget.file;
    final usesPlayer = kind == PreviewKind.video || kind == PreviewKind.audio;
    final cachedFile = File(path);
    if (!await cachedFile.exists()) {
      throw FileSystemException('Arquivo de preview nao encontrado.', path);
    }
    final length = await cachedFile.length();
    if (length <= 0) {
      throw FileSystemException('Arquivo de preview vazio.', path);
    }
    if (usesPlayer &&
        (!mounted || !widget.active || generation != _videoLoadGeneration)) {
      await _state?.releasePreview(file, path, force: cleanupOnRelease);
      throw StateError('Preview is closed.');
    }
    if (_resolvedPath != path) _release(file);
    _resolvedPath = path;
    _resolvedPathNeedsCleanup = cleanupOnRelease;
    if (usesPlayer) {
      final controller = VideoPlayerController.file(cachedFile);
      try {
        await controller.initialize();
        await controller.setLooping(false);
      } catch (_) {
        await controller.dispose();
        rethrow;
      }
      if (!mounted || !widget.active || generation != _videoLoadGeneration) {
        await controller.dispose();
        throw StateError('Preview is closed.');
      }
      _disposeVideoController();
      _videoController = controller;
      return _PreviewPayload(path: path, videoController: controller);
    }
    return _PreviewPayload(path: path);
  }

  void _retry() {
    _disposeVideoController();
    _release(widget.file);
    _previewDownloadProgress.value = 0;
    setState(() => _pathFuture = null);
    _scheduleLoad(force: true);
  }

  void _setPreviewDownloadProgress(double progress) {
    if (!mounted) {
      return;
    }
    final next = progress.clamp(_previewDownloadProgress.value, 1.0).toDouble();
    if (_previewDownloadProgress.value != next) {
      _previewDownloadProgress.value = next;
    }
  }

  Future<void> _waitForPresentation() async {
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted) {
      return;
    }
    final animation = ModalRoute.of(context)?.animation;
    for (var frame = 0; frame < 20 && mounted; frame++) {
      if (animation == null ||
          animation.status == AnimationStatus.completed ||
          animation.status == AnimationStatus.dismissed) {
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }
  }

  void _release(OrganessoniumFile file) {
    final path = _resolvedPath;
    if (path == null) {
      return;
    }
    final force = _resolvedPathNeedsCleanup;
    _resolvedPath = null;
    _resolvedPathNeedsCleanup = false;
    unawaited(_state?.releasePreview(file, path, force: force));
  }

  void _disposeVideoController() {
    _previewDownloadToken?.cancel();
    _previewDownloadToken = null;
    _videoLoadGeneration++;
    final token = _videoOpenToken;
    _videoOpenToken = null;
    if (token != null && !token.isCancelled) token.cancel('Video closed');
    final playback = _videoPlayback;
    _videoPlayback = null;
    final controller = _videoController;
    _videoController = null;
    if (playback != null) {
      unawaited(_state?.closeVideoPreview(playback) ?? playback.dispose());
      return;
    }
    if (controller == null) {
      return;
    }
    unawaited(controller.dispose());
  }
}

class _FullScreenPreviewProgressIndicator extends StatelessWidget {
  const _FullScreenPreviewProgressIndicator({this.progress});

  final double? progress;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final currentProgress = progress;
    return Center(
      child: SizedBox.square(
        dimension: 48,
        child: CircularProgressIndicator(
          value: currentProgress,
          color: scheme.primary,
          backgroundColor: scheme.primaryContainer,
          strokeCap: StrokeCap.round,
          semanticsLabel: AppStrings.of(context).loadingPreview,
        ),
      ),
    );
  }
}

class _PreviewPayload {
  const _PreviewPayload({required this.path, this.videoController});

  final String path;
  final VideoPlayerController? videoController;
}

int _fullPreviewCacheWidth(BuildContext context, double logicalWidth) {
  final ratio = MediaQuery.devicePixelRatioOf(context);
  return (logicalWidth * ratio).round().clamp(720, 1800).toInt();
}

ImageProvider<Object> _fullPreviewImageProvider(String path, int cacheWidth) {
  return ResizeImage.resizeIfNeeded(cacheWidth, null, FileImage(File(path)));
}

class _ImagePreview extends StatefulWidget {
  const _ImagePreview({
    required this.file,
    required this.showControls,
    required this.path,
    required this.onRetry,
    required this.onToggleControls,
    required this.onPageScrollLockChanged,
    required this.placeholder,
  });

  final OrganessoniumFile file;
  final bool showControls;
  final String path;
  final VoidCallback onRetry;
  final VoidCallback onToggleControls;
  final ValueChanged<bool> onPageScrollLockChanged;
  final Widget placeholder;

  @override
  State<_ImagePreview> createState() => _ImagePreviewState();
}

class _ImagePreviewState extends State<_ImagePreview>
    with SingleTickerProviderStateMixin {
  int _activePointers = 0;
  final _controller = PhotoViewController();
  final _ready = ValueNotifier(false);
  late final AnimationController _zoomAnimation;
  StreamSubscription<PhotoViewControllerValue>? _scaleSubscription;
  double? _initialScale;
  double _zoomFrom = 1;
  double _zoomTo = 1;
  Size? _viewport;
  bool _scrollLocked = false;
  ImageProvider<Object>? _observedProvider;
  ImageStream? _imageStream;
  ImageStreamListener? _imageListener;
  ImageInfo? _decodedImage;
  Size? _imageSize;
  _PreviewScreenState? _previewScreen;

  void _observeImageSize(ImageProvider<Object> provider) {
    if (_observedProvider == provider) return;
    if (_imageListener != null) _imageStream?.removeListener(_imageListener!);
    _observedProvider = provider;
    _decodedImage?.dispose();
    _decodedImage = null;
    _imageSize = null;
    _imageStream = provider.resolve(ImageConfiguration.empty);
    _imageListener = ImageStreamListener(
      (info, _) {
        _decodedImage?.dispose();
        _decodedImage = info;
        _imageSize = Size(
          info.image.width.toDouble(),
          info.image.height.toDouble(),
        );
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _decodedImage != null) {
            _ready.value = true;
          }
        });
      },
      onError: (Object error, StackTrace? stack) {
        // PhotoView presents the loading error and retry action.
      },
    );
    _imageStream!.addListener(_imageListener!);
  }

  @override
  void initState() {
    super.initState();
    _previewScreen = context.findAncestorStateOfType<_PreviewScreenState>();
    _previewScreen?._imageViews[widget.file.id] = this;
    _zoomAnimation =
        AnimationController(
          vsync: this,
          duration: const Duration(milliseconds: 200),
        )..addListener(() {
          final t = Curves.easeInOut.transform(_zoomAnimation.value);
          final scale = _zoomFrom + (_zoomTo - _zoomFrom) * t;
          _controller.updateMultiple(
            scale: scale,
            position: _boundedPosition(_controller.position, scale),
          );
        });
    _scaleSubscription = _controller.outputStateStream.listen((value) {
      _initialScale ??= value.scale;
      _syncPageScrollLock();
    });
  }

  @override
  void dispose() {
    final views = _previewScreen?._imageViews;
    if (views?[widget.file.id] == this) views?.remove(widget.file.id);
    _scaleSubscription?.cancel();
    if (_imageListener != null) _imageStream?.removeListener(_imageListener!);
    _decodedImage?.dispose();
    _ready.dispose();
    _zoomAnimation.dispose();
    _controller.dispose();
    widget.onPageScrollLockChanged(false);
    super.dispose();
  }

  _PreviewImageSnapshot? snapshotFor(RenderBox viewport) {
    final image = _decodedImage?.image;
    final scale = _controller.scale;
    final size = _imageSize;
    final box = context.findRenderObject();
    if (image == null ||
        scale == null ||
        size == null ||
        box is! RenderBox ||
        !box.hasSize) {
      return null;
    }
    final origin = box.localToGlobal(Offset.zero, ancestor: viewport);
    final rect = Rect.fromCenter(
      center: origin + box.size.center(Offset.zero) + _controller.position,
      width: size.width * scale,
      height: size.height * scale,
    );
    return (
      image: image.clone(),
      source: Offset.zero & size,
      geometry: (
        clip: rect.intersect(origin & box.size),
        image: rect,
        radius: 0,
        visible: null,
      ),
    );
  }

  Offset _boundedPosition(Offset position, double scale) {
    final size = _imageSize;
    final viewport = _viewport;
    if (size == null || viewport == null) return position;
    final x = math.max(0.0, (size.width * scale - viewport.width) / 2);
    final y = math.max(0.0, (size.height * scale - viewport.height) / 2);
    return Offset(position.dx.clamp(-x, x), position.dy.clamp(-y, y));
  }

  void _handleWheel(PointerSignalEvent event) {
    // Android may report a wheel signal with a different pointer kind.
    // Touch drags and pinch gestures arrive through separate APIs.
    if (event is! PointerScrollEvent ||
        event.scrollDelta.dy == 0 ||
        event.scrollDelta.dy.abs() < event.scrollDelta.dx.abs()) {
      return;
    }
    GestureBinding.instance.pointerSignalResolver.register(event, (resolved) {
      if (resolved is! PointerScrollEvent || !mounted) return;
      final factor = math.exp(
        -resolved.scrollDelta.dy / kDefaultMouseScrollToScaleFactor,
      );
      _zoomBy(factor, pointer: resolved.position);
      resolved.respond(allowPlatformDefault: false);
    });
  }

  void _zoomBy(double factor, {Offset? pointer}) {
    final size = _imageSize;
    final viewport = _viewport;
    final scale = _controller.scale;
    final box = context.findRenderObject();
    if (size == null ||
        viewport == null ||
        scale == null ||
        box is! RenderBox ||
        !box.hasSize) {
      return;
    }
    final contained = math.min(
      viewport.width / size.width,
      viewport.height / size.height,
    );
    final covered = math.max(
      viewport.width / size.width,
      viewport.height / size.height,
    );
    final next = (scale * factor).clamp(contained, covered * 5);
    _zoomAnimation.stop();
    final focal = pointer == null
        ? Offset.zero
        : box.globalToLocal(pointer) - viewport.center(Offset.zero);
    final position = focal + (_controller.position - focal) * (next / scale);
    _controller.updateMultiple(
      scale: next,
      position: _boundedPosition(position, next),
    );
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final viewport = Size(constraints.maxWidth, constraints.maxHeight);
        if (_viewport != viewport) {
          _viewport = viewport;
          _initialScale = null;
          _zoomAnimation.stop();
        }
        final cacheWidth = _fullPreviewCacheWidth(
          context,
          constraints.maxWidth,
        );
        final imageProvider = _fullPreviewImageProvider(
          widget.path,
          cacheWidth,
        );
        _observeImageSize(imageProvider);
        final photo = Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (_) {
            _zoomAnimation.stop();
            _activePointers++;
            _syncPageScrollLock();
          },
          onPointerUp: (_) => _releasePointer(),
          onPointerCancel: (_) => _releasePointer(),
          child: PhotoViewGestureDetectorScope(
            axis: Axis.horizontal,
            child: PhotoView(
              key: ValueKey(viewport),
              controller: _controller,
              imageProvider: imageProvider,
              backgroundDecoration: const BoxDecoration(color: Colors.black),
              customSize: Size(constraints.maxWidth, constraints.maxHeight),
              initialScale: PhotoViewComputedScale.contained,
              minScale: PhotoViewComputedScale.contained,
              maxScale: PhotoViewComputedScale.covered * 5,
              basePosition: Alignment.center,
              strictScale: false,
              enablePanAlways: false,
              enableRotation: false,
              gaplessPlayback: true,
              filterQuality: FilterQuality.low,
              gestureDetectorBehavior: HitTestBehavior.opaque,
              scaleStateCycle: _nextScaleState,
              onTapUp: (context, details, value) {
                widget.onToggleControls();
              },
              loadingBuilder: (context, event) => widget.placeholder,
              errorBuilder: (context, error, stackTrace) {
                return _UnsupportedPreview(
                  file: widget.file,
                  error: error,
                  onRetry: widget.onRetry,
                );
              },
            ),
          ),
        );
        final strings = AppStrings.of(context);
        return Stack(
          fit: StackFit.expand,
          children: [
            photo,
            if (widget.showControls)
              PositionedDirectional(
                end: 16,
                bottom: 12,
                child: SafeArea(
                  top: false,
                  child: ValueListenableBuilder<bool>(
                    valueListenable: _ready,
                    builder: (context, ready, _) {
                      if (!ready) return const SizedBox.shrink();
                      return Material(
                        color: Theme.of(
                          context,
                        ).colorScheme.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(24),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: strings.zoomOut,
                              onPressed: () => _zoomBy(1 / 1.5),
                              icon: const Icon(Icons.zoom_out),
                            ),
                            IconButton(
                              tooltip: strings.zoomIn,
                              onPressed: () => _zoomBy(1.5),
                              icon: const Icon(Icons.zoom_in),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  PhotoViewScaleState _nextScaleState(PhotoViewScaleState current) {
    final base = _initialScale ?? _controller.scale;
    if (base == null) return PhotoViewScaleState.initial;
    _initialScale = base;
    _zoomFrom = _controller.scale ?? base;
    _zoomTo = _zoomFrom > base * 1.01 ? base : base * 1.5;
    scheduleMicrotask(() {
      if (mounted) _zoomAnimation.forward(from: 0);
    });
    return current;
  }

  void _releasePointer() {
    if (_activePointers > 0) {
      _activePointers--;
    }
    _syncPageScrollLock();
  }

  void _syncPageScrollLock() {
    final base = _initialScale;
    final zoomed = base != null && (_controller.scale ?? base) > base * 1.01;
    final locked = _activePointers > 1 || zoomed;
    if (_scrollLocked == locked) return;
    _scrollLocked = locked;
    widget.onPageScrollLockChanged(locked);
  }
}

class _PdfPreview extends StatefulWidget {
  const _PdfPreview({
    required this.file,
    required this.path,
    required this.onToggleControls,
    required this.onPageScrollLockChanged,
  });

  final OrganessoniumFile file;
  final String path;
  final VoidCallback onToggleControls;
  final ValueChanged<bool> onPageScrollLockChanged;

  @override
  State<_PdfPreview> createState() => _PdfPreviewState();
}

class _PdfPreviewState extends State<_PdfPreview> {
  late PdfViewerController _controller;
  int? _pageCount;
  double? _initialZoom;
  bool _expanded = false;
  bool _zoomed = false;
  int _activePointers = 0;

  @override
  void initState() {
    super.initState();
    _attachController();
  }

  @override
  void didUpdateWidget(covariant _PdfPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path == widget.path) {
      return;
    }
    _detachController();
    _pageCount = null;
    _initialZoom = null;
    _expanded = false;
    _zoomed = false;
    _activePointers = 0;
    widget.onPageScrollLockChanged(false);
    _attachController();
  }

  @override
  void dispose() {
    widget.onPageScrollLockChanged(false);
    _detachController();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ready = _pageCount != null;
    final hasMoreThanOnePage = ready && _pageCount! > 1;
    final showReadMore = hasMoreThanOnePage && !_expanded;
    final interactive = ready && !showReadMore;
    final androidScrollPhysics = ScrollConfiguration.of(
      context,
    ).getScrollPhysics(context);

    final viewer = Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) {
        _activePointers++;
        _syncPageScrollLock();
      },
      onPointerUp: (_) => _releasePointer(),
      onPointerCancel: (_) => _releasePointer(),
      child: PdfViewer.file(
        widget.path,
        key: ValueKey<String>('pdf-viewer-${widget.path}'),
        controller: _controller,
        params: PdfViewerParams(
          backgroundColor: Colors.black,
          scrollPhysics: androidScrollPhysics,
          scrollPhysicsScale: androidScrollPhysics,
          sizeDelegateProvider: const PdfViewerSizeDelegateProviderSmart(),
          panEnabled: interactive && (_expanded || _zoomed),
          scaleEnabled: interactive,
          onViewerReady: _handleViewerReady,
          onGeneralTap: (context, controller, details) {
            if (details.type == PdfViewerGeneralTapType.tap) {
              widget.onToggleControls();
            } else if (details.type == PdfViewerGeneralTapType.doubleTap) {
              unawaited(
                _toggleDoubleTapZoom(controller, details.localPosition),
              );
              return true;
            }
            return false;
          },
          loadingBannerBuilder: (context, bytesDownloaded, totalBytes) =>
              Center(child: AppMotion.progressIndicator(context)),
          errorBannerBuilder: (context, error, stackTrace, documentRef) =>
              _UnsupportedPreview(file: widget.file, error: error),
        ),
      ),
    );

    return ColoredBox(
      color: Colors.black,
      child: Stack(
        children: [
          Positioned.fill(
            child: IgnorePointer(ignoring: !interactive, child: viewer),
          ),
          if (showReadMore)
            _PdfReadMoreOverlay(
              onReadMore: _expandPdf,
              onPreviewTap: widget.onToggleControls,
            ),
        ],
      ),
    );
  }

  void _attachController() {
    _controller = PdfViewerController()..addListener(_handleControllerChanged);
  }

  void _detachController() {
    _controller.removeListener(_handleControllerChanged);
  }

  void _handleViewerReady(
    PdfDocument document,
    PdfViewerController controller,
  ) {
    if (!mounted || !identical(controller, _controller)) {
      return;
    }
    final pageCount = controller.pageCount;
    if (_pageCount != pageCount) {
      setState(() => _pageCount = pageCount);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !identical(controller, _controller) ||
          !controller.isReady) {
        return;
      }
      _initialZoom ??= controller.currentZoom;
      _handleControllerChanged();
    });
  }

  void _handleControllerChanged() {
    if (!mounted || !_controller.isReady || _initialZoom == null) {
      return;
    }
    final zoomed =
        (_controller.currentZoom - _initialZoom!).abs() >
        precisionErrorTolerance;
    if (_zoomed == zoomed) {
      return;
    }
    setState(() => _zoomed = zoomed);
    _syncPageScrollLock();
  }

  Future<void> _toggleDoubleTapZoom(
    PdfViewerController controller,
    Offset localPosition,
  ) async {
    final initialZoom = _initialZoom;
    if (!controller.isReady || initialZoom == null) {
      return;
    }
    final isAtInitialZoom =
        (controller.currentZoom - initialZoom).abs() <= precisionErrorTolerance;
    if (isAtInitialZoom) {
      await controller.zoomUpOnLocalPosition(localPosition: localPosition);
      return;
    }
    await controller.zoomOnLocalPosition(
      localPosition: localPosition,
      newZoom: initialZoom,
    );
  }

  void _expandPdf() {
    if (_expanded) {
      return;
    }
    setState(() => _expanded = true);
    _syncPageScrollLock();
  }

  void _releasePointer() {
    if (_activePointers > 0) {
      _activePointers--;
    }
    _syncPageScrollLock();
  }

  void _syncPageScrollLock() {
    final fullDocument = _expanded && _pageCount != null && _pageCount! > 1;
    widget.onPageScrollLockChanged(
      fullDocument || _activePointers > 1 || _zoomed,
    );
  }
}

class _PdfReadMoreOverlay extends StatelessWidget {
  const _PdfReadMoreOverlay({
    required this.onReadMore,
    required this.onPreviewTap,
  });

  final VoidCallback onReadMore;
  final VoidCallback onPreviewTap;

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    return Positioned.fill(
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTap: onPreviewTap,
            ),
          ),
          const Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: [
                      Colors.transparent,
                      Colors.transparent,
                      Colors.black,
                    ],
                    stops: [0, 0.68, 0.94],
                  ),
                ),
              ),
            ),
          ),
          Align(
            alignment: Alignment.bottomCenter,
            child: SafeArea(
              minimum: const EdgeInsets.fromLTRB(16, 12, 16, 18),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: onReadMore,
                  icon: const Icon(Icons.expand_more),
                  label: Text(strings.readMore),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _TextPreview extends StatefulWidget {
  const _TextPreview({
    required this.file,
    required this.path,
    required this.onRetry,
    required this.onPageScrollLockChanged,
  });

  final OrganessoniumFile file;
  final String path;
  final VoidCallback onRetry;
  final ValueChanged<bool> onPageScrollLockChanged;

  @override
  State<_TextPreview> createState() => _TextPreviewState();
}

class _TextPreviewState extends State<_TextPreview> {
  Future<TextPreviewContent>? _textFuture;
  _MarkdownViewMode _markdownMode = _MarkdownViewMode.rendered;
  bool _markdownExpanded = false;

  @override
  void initState() {
    super.initState();
    _textFuture = _readText();
  }

  @override
  void didUpdateWidget(covariant _TextPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.path != widget.path) {
      widget.onPageScrollLockChanged(false);
      _textFuture = _readText();
      _markdownExpanded = false;
    }
  }

  @override
  void dispose() {
    widget.onPageScrollLockChanged(false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    return FutureBuilder<TextPreviewContent>(
      future: _textFuture,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return Center(child: AppMotion.progressIndicator(context));
        }
        if (snapshot.hasError) {
          return _UnsupportedPreview(
            file: widget.file,
            error: snapshot.error,
            onRetry: widget.onRetry,
          );
        }

        final text = snapshot.data?.text ?? '';
        final truncated = snapshot.data?.truncated == true;
        final banner = Padding(
          padding: const EdgeInsets.all(12),
          child: Text(strings.textPreviewTruncated),
        );
        if (!_isMarkdown(widget.file)) {
          final preview = _RawTextPreview(text: text);
          return truncated
              ? Column(
                  children: [
                    banner,
                    Expanded(child: preview),
                  ],
                )
              : preview;
        }

        return Column(
          children: [
            if (truncated) banner,
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
              child: SizedBox(
                width: double.infinity,
                child: SegmentedButton<_MarkdownViewMode>(
                  segments: [
                    ButtonSegment(
                      value: _MarkdownViewMode.rendered,
                      icon: const Icon(Icons.article_outlined),
                      label: Text(strings.rendered),
                    ),
                    ButtonSegment(
                      value: _MarkdownViewMode.source,
                      icon: const Icon(Icons.code),
                      label: Text(strings.markdown),
                    ),
                  ],
                  selected: {_markdownMode},
                  onSelectionChanged: (value) {
                    widget.onPageScrollLockChanged(false);
                    setState(() {
                      _markdownMode = value.first;
                      _markdownExpanded = false;
                    });
                  },
                ),
              ),
            ),
            Expanded(
              child: AnimatedSwitcher(
                duration: AppMotion.duration(
                  context,
                  const Duration(milliseconds: 220),
                ),
                reverseDuration: AppMotion.duration(
                  context,
                  const Duration(milliseconds: 170),
                ),
                switchInCurve: Curves.easeOutCubic,
                switchOutCurve: Curves.easeInCubic,
                transitionBuilder: (child, animation) {
                  final offset = Tween<Offset>(
                    begin: const Offset(0, 0.025),
                    end: Offset.zero,
                  ).animate(animation);
                  return FadeTransition(
                    opacity: animation,
                    child: SlideTransition(position: offset, child: child),
                  );
                },
                child: _markdownMode == _MarkdownViewMode.rendered
                    ? _markdownExpanded
                          ? _MarkdownRenderedPreview(
                              key: const ValueKey('markdown-reader'),
                              document: widget.file,
                              source: text,
                              textColor: Theme.of(
                                context,
                              ).colorScheme.onSurface,
                              softColor: Theme.of(context).hintColor,
                              panelColor: Theme.of(context).cardColor,
                              borderColor: Theme.of(context).dividerColor,
                            )
                          : _MarkdownReadMorePreview(
                              key: const ValueKey('markdown-summary'),
                              document: widget.file,
                              source: text,
                              onReadMore: _expandMarkdown,
                            )
                    : _RawTextPreview(
                        key: const ValueKey('markdown-source'),
                        text: text,
                      ),
              ),
            ),
          ],
        );
      },
    );
  }

  void _expandMarkdown() {
    widget.onPageScrollLockChanged(true);
    setState(() => _markdownExpanded = true);
  }

  Future<TextPreviewContent> _readText() =>
      PreviewService.readTextPreview(widget.path);

  bool _isMarkdown(OrganessoniumFile file) {
    final mime = file.mimeType.toLowerCase();
    return mime == 'text/markdown' ||
        file.extension == 'md' ||
        file.extension == 'markdown';
  }
}

class _MarkdownReadMorePreview extends StatelessWidget {
  const _MarkdownReadMorePreview({
    required this.source,
    required this.document,
    required this.onReadMore,
    super.key,
  });

  final String source;
  final OrganessoniumFile document;
  final VoidCallback onReadMore;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final strings = AppStrings.of(context);
    final summarySource = source.length <= 8000
        ? source
        : source.substring(0, 8000);
    return Stack(
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: ShaderMask(
              shaderCallback: (bounds) => const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Colors.white, Colors.white, Colors.transparent],
                stops: [0, 0.72, 1],
              ).createShader(bounds),
              blendMode: BlendMode.dstIn,
              child: _MarkdownRenderedPreview(
                source: summarySource,
                document: document,
                textColor: theme.colorScheme.onSurface,
                softColor: theme.hintColor,
                panelColor: theme.cardColor,
                borderColor: theme.dividerColor,
                physics: const NeverScrollableScrollPhysics(),
              ),
            ),
          ),
        ),
        Align(
          alignment: Alignment.bottomCenter,
          child: SafeArea(
            minimum: const EdgeInsets.fromLTRB(16, 12, 16, 18),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                onPressed: onReadMore,
                icon: const Icon(Icons.expand_more),
                label: Text(strings.readMore),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _RawTextPreview extends StatelessWidget {
  const _RawTextPreview({required this.text, super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final chunks = _chunks(text);
    return ListView.builder(
      padding: const EdgeInsets.all(16),
      itemCount: chunks.length,
      addAutomaticKeepAlives: false,
      addSemanticIndexes: false,
      itemBuilder: (context, index) => SelectableText(
        chunks[index],
        style: const TextStyle(fontFamily: 'monospace', height: 1.35),
      ),
    );
  }

  List<String> _chunks(String value) {
    const targetLength = 6000;
    if (value.length <= targetLength) {
      return [value];
    }

    final chunks = <String>[];
    var start = 0;
    while (start < value.length) {
      var end = start + targetLength;
      if (end >= value.length) {
        end = value.length;
      } else {
        final lineBreak = value.lastIndexOf('\n', end);
        if (lineBreak > start) {
          end = lineBreak + 1;
        }
      }
      chunks.add(value.substring(start, end));
      start = end;
    }
    return chunks;
  }
}

class _MarkdownImage extends StatefulWidget {
  const _MarkdownImage({
    required this.document,
    required this.reference,
    required this.alt,
    super.key,
  });

  final OrganessoniumFile document;
  final String reference;
  final String alt;

  @override
  State<_MarkdownImage> createState() => _MarkdownImageState();
}

class _MarkdownImageState extends State<_MarkdownImage> {
  final _cancel = CancelToken();
  late final Future<(Uint8List, int)?> _image;

  @override
  void initState() {
    super.initState();
    _image = _load(AppScope.read(context));
  }

  Future<(Uint8List, int)?> _load(AppState state) async {
    final bytes = await state.loadMarkdownImage(
      widget.document,
      widget.reference,
      cancelToken: _cancel,
    );
    if (bytes == null || _cancel.isCancelled) return null;
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        if (descriptor.width > 4096 ||
            descriptor.height > 4096 ||
            descriptor.width * descriptor.height > 12 * 1024 * 1024) {
          return null;
        }
        return (bytes, math.min(1600, descriptor.width));
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  @override
  void dispose() {
    _cancel.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<(Uint8List, int)?>(
      future: _image,
      builder: (_, snapshot) {
        final image = snapshot.data;
        if (image == null) return Text(widget.alt);
        return Image.memory(
          image.$1,
          cacheWidth: image.$2,
          semanticLabel: widget.alt,
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => Text(widget.alt),
        );
      },
    );
  }
}

class _MarkdownRenderedPreview extends StatelessWidget {
  const _MarkdownRenderedPreview({
    required this.source,
    required this.document,
    required this.textColor,
    required this.softColor,
    required this.panelColor,
    required this.borderColor,
    this.physics,
    super.key,
  });

  final String source;
  final OrganessoniumFile document;
  final Color textColor;
  final Color softColor;
  final Color panelColor;
  final Color borderColor;
  final ScrollPhysics? physics;

  @override
  Widget build(BuildContext context) {
    final blocks = _blocks(context);
    return ListView.builder(
      physics: physics,
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 28),
      itemCount: blocks.length,
      addAutomaticKeepAlives: false,
      addSemanticIndexes: false,

      itemBuilder: (context, index) => blocks[index],
    );
  }

  List<Widget> _blocks(BuildContext context) {
    final lines = source.replaceAll('\r\n', '\n').split('\n');
    final blocks = <Widget>[];
    final codeBuffer = StringBuffer();
    var inCode = false;
    var index = 0;

    while (index < lines.length) {
      final line = lines[index];
      if (line.trim().startsWith('```')) {
        if (inCode) {
          blocks.add(_codeBlock(codeBuffer.toString().trimRight()));
          codeBuffer.clear();
        }
        inCode = !inCode;
        index++;
        continue;
      }
      if (inCode) {
        codeBuffer.writeln(line);
        index++;
        continue;
      }

      if (_isTableStart(lines, index)) {
        final header = _splitTableRow(lines[index]);
        final rows = <List<String>>[];
        index += 2;
        while (index < lines.length && _isTableRow(lines[index])) {
          rows.add(_splitTableRow(lines[index]));
          index++;
        }
        blocks.add(_tableBlock(header, rows));
        continue;
      }

      blocks.add(_lineBlock(context, line));
      index++;
    }

    if (codeBuffer.isNotEmpty) {
      blocks.add(_codeBlock(codeBuffer.toString().trimRight()));
    }
    return blocks;
  }

  static final _internalImage = RegExp(
    r'!\[((?:\\.|[^\]\\])*)\]\((organessonium-(?:drive-image|image)://[^\s)]+)\)',
  );

  Widget _lineBlock(BuildContext context, String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) {
      return const SizedBox(height: 10);
    }
    if (RegExp(r'^-{3,}$').hasMatch(trimmed)) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 12),
        child: Divider(),
      );
    }

    final images = _internalImage.allMatches(trimmed).toList(growable: false);
    if (images.isNotEmpty) {
      final blocks = <Widget>[];
      var offset = 0;
      for (final image in images) {
        if (image.start > offset) {
          blocks.add(
            _lineBlock(context, trimmed.substring(offset, image.start)),
          );
        }
        final reference = image.group(2)!;
        blocks.add(
          _MarkdownImage(
            key: ValueKey((
              document.id,
              document.versionIdentity,
              reference,
              image.start,
            )),
            document: document,
            reference: reference,
            alt: image
                .group(1)!
                .replaceAllMapped(RegExp(r'\\(.)'), (match) => match[1]!),
          ),
        );
        offset = image.end;
      }
      if (offset < trimmed.length) {
        blocks.add(_lineBlock(context, trimmed.substring(offset)));
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: blocks,
      );
    }

    final heading = RegExp(r'^(#{1,6})\s+(.+)$').firstMatch(trimmed);
    if (heading != null) {
      final level = heading.group(1)!.length;
      final text = heading.group(2)!;
      final size = switch (level) {
        1 => 26.0,
        2 => 22.0,
        3 => 19.0,
        _ => 16.0,
      };
      return Padding(
        padding: EdgeInsets.only(top: level == 1 ? 14 : 10, bottom: 8),
        child: Text.rich(
          TextSpan(children: _inlineSpans(text, _baseStyle(size))),
          style: _baseStyle(size).copyWith(fontWeight: FontWeight.w800),
        ),
      );
    }

    final bullet = RegExp(r'^[-*]\s+(.+)$').firstMatch(trimmed);
    if (bullet != null) {
      return _listItem(bullet.group(1)!, '\u2022');
    }

    final numbered = RegExp(r'^(\d+)\.\s+(.+)$').firstMatch(trimmed);
    if (numbered != null) {
      return _listItem(numbered.group(2)!, '${numbered.group(1)}.');
    }

    if (trimmed.startsWith('>')) {
      final quote = trimmed.replaceFirst(RegExp(r'^>\s?'), '');
      return Container(
        margin: const EdgeInsets.symmetric(vertical: 6),
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        decoration: const BoxDecoration(
          border: Border(left: BorderSide(color: AppColors.muted, width: 3)),
        ),
        child: Text.rich(
          TextSpan(children: _inlineSpans(quote, _baseStyle(14))),
          style: _baseStyle(14).copyWith(color: softColor),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text.rich(
        TextSpan(children: _inlineSpans(trimmed, _baseStyle(15))),
        style: _baseStyle(15),
      ),
    );
  }

  bool _isTableStart(List<String> lines, int index) {
    return index + 1 < lines.length &&
        _isTableRow(lines[index]) &&
        _isTableSeparator(lines[index + 1]);
  }

  bool _isTableRow(String line) {
    return _splitTableRow(line).length >= 2;
  }

  bool _isTableSeparator(String line) {
    final cells = _splitTableRow(line);
    if (cells.length < 2) {
      return false;
    }
    return cells.every((cell) => RegExp(r'^:?-{3,}:?$').hasMatch(cell.trim()));
  }

  List<String> _splitTableRow(String line) {
    var trimmed = line.trim();
    if (!trimmed.contains('|')) {
      return const [];
    }
    if (trimmed.startsWith('|')) {
      trimmed = trimmed.substring(1);
    }
    if (trimmed.endsWith('|')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    return trimmed.split('|').map((cell) => cell.trim()).toList();
  }

  Widget _tableBlock(List<String> header, List<List<String>> rows) {
    final columnCount = [
      header.length,
      ...rows.map((row) => row.length),
    ].reduce((a, b) => a > b ? a : b);
    String cellAt(List<String> row, int index) {
      return index < row.length ? row[index] : '';
    }

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 10),
      decoration: BoxDecoration(
        color: panelColor,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: borderColor),
      ),
      clipBehavior: Clip.antiAlias,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: DataTable(
          headingRowColor: WidgetStateProperty.all(panelColor),
          border: TableBorder(
            horizontalInside: BorderSide(color: borderColor),
            verticalInside: BorderSide(color: borderColor),
            bottom: BorderSide(color: borderColor),
          ),
          columns: [
            for (var index = 0; index < columnCount; index++)
              DataColumn(
                label: Text.rich(
                  TextSpan(
                    children: _inlineSpans(
                      cellAt(header, index),
                      _baseStyle(14),
                    ),
                  ),
                  style: _baseStyle(14).copyWith(fontWeight: FontWeight.w800),
                ),
              ),
          ],
          rows: [
            for (final row in rows)
              DataRow(
                cells: [
                  for (var index = 0; index < columnCount; index++)
                    DataCell(
                      Text.rich(
                        TextSpan(
                          children: _inlineSpans(
                            cellAt(row, index),
                            _baseStyle(14),
                          ),
                        ),
                        style: _baseStyle(14),
                      ),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _listItem(String text, String marker) {
    return Padding(
      padding: const EdgeInsets.only(left: 4, bottom: 7),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 28,
            child: Text(
              marker,
              style: _baseStyle(15).copyWith(color: softColor),
            ),
          ),
          Expanded(
            child: Text.rich(
              TextSpan(children: _inlineSpans(text, _baseStyle(15))),
              style: _baseStyle(15),
            ),
          ),
        ],
      ),
    );
  }

  Widget _codeBlock(String text) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.symmetric(vertical: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: panelColor,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: borderColor),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: SelectableText(
          text,
          style: TextStyle(
            fontFamily: 'monospace',
            color: textColor,
            height: 1.35,
          ),
        ),
      ),
    );
  }

  List<TextSpan> _inlineSpans(String text, TextStyle baseStyle) {
    final spans = <TextSpan>[];
    var index = 0;
    while (index < text.length) {
      final rest = text.substring(index);
      final link = RegExp(r'^\[([^\]]+)\]\(([^)]+)\)').firstMatch(rest);
      if (link != null) {
        spans.add(
          TextSpan(
            text: link.group(1),
            style: baseStyle.copyWith(
              color: AppColors.accent,
              decoration: TextDecoration.underline,
            ),
          ),
        );
        index += link.group(0)!.length;
        continue;
      }

      final strong = _delimited(rest, '**');
      if (strong != null) {
        spans.add(
          TextSpan(
            text: strong.value,
            style: baseStyle.copyWith(fontWeight: FontWeight.w800),
          ),
        );
        index += strong.length;
        continue;
      }

      final code = _delimited(rest, '`');
      if (code != null) {
        spans.add(
          TextSpan(
            text: code.value,
            style: baseStyle.copyWith(
              fontFamily: 'monospace',
              color: textColor,
              backgroundColor: panelColor,
            ),
          ),
        );
        index += code.length;
        continue;
      }

      final italic = _delimited(rest, '*');
      if (italic != null) {
        spans.add(
          TextSpan(
            text: italic.value,
            style: baseStyle.copyWith(fontStyle: FontStyle.italic),
          ),
        );
        index += italic.length;
        continue;
      }

      final next = _nextSpecial(rest);
      spans.add(TextSpan(text: rest.substring(0, next), style: baseStyle));
      index += next;
    }
    return spans;
  }

  _DelimitedText? _delimited(String text, String marker) {
    if (!text.startsWith(marker)) {
      return null;
    }
    final end = text.indexOf(marker, marker.length);
    if (end <= marker.length) {
      return null;
    }
    return _DelimitedText(
      text.substring(marker.length, end),
      end + marker.length,
    );
  }

  int _nextSpecial(String text) {
    final indexes = [
      text.indexOf('['),
      text.indexOf('**'),
      text.indexOf('`'),
      text.indexOf('*'),
    ].where((value) => value > 0).toList();
    if (indexes.isEmpty) {
      return text.length;
    }
    indexes.sort();
    return indexes.first;
  }

  TextStyle _baseStyle(double size) {
    return TextStyle(color: textColor, fontSize: size, height: 1.42);
  }
}

class _DelimitedText {
  const _DelimitedText(this.value, this.length);

  final String value;
  final int length;
}

class _UnsupportedPreview extends StatelessWidget {
  const _UnsupportedPreview({
    required this.file,
    this.sizeLoading = false,
    this.sizeKnown = false,
    this.error,
    this.onRetry,
    this.onOpenRecovered,
  });

  final OrganessoniumFile file;
  final bool sizeLoading;
  final bool sizeKnown;
  final Object? error;
  final VoidCallback? onRetry;
  final VoidCallback? onOpenRecovered;

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final icon = iconForFile(file);
    final mismatch = error is AuthenticatedContentSizeMismatchException;
    final unsafeCryptoError = _isUnsafeCryptoError(error);
    final errorMessage = switch (error) {
      null => null,
      AuthenticatedContentSizeMismatchException() =>
        strings.authenticatedContentSizeMismatch,
      EncryptionException(:final message, failure: null)
          when unsafeCryptoError =>
        message,
      final failure => localizedError(failure, strings),
    };
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon.icon, size: 66, color: icon.color),
            const SizedBox(height: 16),
            Text(
              file.name,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 6),
            if (sizeLoading)
              const _FileSizePlaceholder()
            else
              Text(
                sizeKnown || file.sizeBytes > 0 || file.hasPayloadChunks
                    ? FileFormatters.bytes(file.sizeBytes)
                    : strings.fileSizeUnavailable,
                style: TextStyle(color: Theme.of(context).hintColor),
              ),
            if (errorMessage != null) ...[
              const SizedBox(height: 12),
              Text(
                errorMessage,
                textAlign: TextAlign.center,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ],
            const SizedBox(height: 18),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              alignment: WrapAlignment.center,
              children: [
                if (onRetry != null)
                  OutlinedButton.icon(
                    onPressed: onRetry,
                    icon: const Icon(Icons.autorenew),
                    label: Text(strings.retry),
                  ),
                if (mismatch && onOpenRecovered != null)
                  FilledButton.icon(
                    onPressed: onOpenRecovered,
                    icon: const Icon(Icons.visibility_outlined),
                    label: Text(strings.openAnyway),
                  ),
                if (!unsafeCryptoError && !mismatch) ...[
                  FilledButton.icon(
                    onPressed: () => _run(
                      context,
                      () => AppScope.read(context).openExternally(file),
                    ),
                    icon: const Icon(Icons.open_in_new),
                    label: Text(strings.openWithOtherApp),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _run(context, () async {
                      await AppScope.read(context).saveToDownloads(file);
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text(strings.savedToDownloads)),
                        );
                      }
                    }),
                    icon: const Icon(Icons.download_outlined),
                    label: Text(strings.download),
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _run(
    BuildContext context,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (error) {
      if (!context.mounted) {
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(localizedError(error, AppStrings.of(context)))),
      );
    }
  }
}

class _FileSizePlaceholder extends StatefulWidget {
  const _FileSizePlaceholder();

  @override
  State<_FileSizePlaceholder> createState() => _FileSizePlaceholderState();
}

class _FileSizePlaceholderState extends State<_FileSizePlaceholder>
    with SingleTickerProviderStateMixin {
  late final _sweep = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1300),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduced(context)) {
      _sweep.stop();
    } else if (!_sweep.isAnimating) {
      _sweep.repeat();
    }
  }

  @override
  void dispose() {
    _sweep.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const gray = Color(0xFF343434);
    final reduced = AppMotion.reduced(context);
    return Semantics(
      label: AppStrings.of(context).loadingFileSize,
      child: SizedBox(
        height: 20,
        child: Center(
          widthFactor: 1,
          child: RepaintBoundary(
            child: AnimatedBuilder(
              animation: _sweep,
              child: const SizedBox(width: 44, height: 8),
              builder: (context, child) {
                final center = _sweep.value * 4 - 2;
                return DecoratedBox(
                  decoration: BoxDecoration(
                    color: gray,
                    borderRadius: BorderRadius.circular(3),
                    gradient: reduced
                        ? null
                        : LinearGradient(
                            begin: Alignment(center - 1, 0),
                            end: Alignment(center + 1, 0),
                            colors: const [gray, Color(0xFF535353), gray],
                          ),
                  ),
                  child: child,
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

bool _isUnsafeCryptoError(Object? error) {
  return error is EncryptionAuthenticationException ||
      error is EncryptionKeyException ||
      error is EncryptionFormatException ||
      error is EncryptionSizeException;
}
