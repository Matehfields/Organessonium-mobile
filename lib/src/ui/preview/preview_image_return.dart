import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

/// Reserves the entire card or list row while its painted parts return to it.
class PreviewCardTarget extends StatefulWidget {
  const PreviewCardTarget({
    required this.fileId,
    required this.child,
    this.surfaceColor = Colors.transparent,
    this.shape = const RoundedRectangleBorder(),
    super.key,
  });

  final String fileId;
  final Widget child;
  final Color surfaceColor;
  final ShapeBorder shape;

  static final _targets = Expando<_RouteImageTargets>();

  static PreviewCardDestination? visibleIn(
    ModalRoute<dynamic>? route,
    String fileId,
    RenderBox viewport,
  ) {
    if (route == null) return null;
    final targets = _targets[route]?.byId[fileId];
    if (targets == null) return null;
    PreviewCardDestination? largest;
    var area = 0.0;
    for (final target in targets) {
      final candidate = target._boundsIn(viewport);
      if (candidate == null) continue;
      final visible = candidate.visible;
      final candidateArea = visible.width * visible.height;
      if (candidateArea > area) {
        largest = candidate;
        area = candidateArea;
      }
    }
    return largest;
  }

  /// Newly built items inherit the hidden state before the source route paints.
  static void setInFlight(ModalRoute<dynamic> route, String id, bool inFlight) {
    final targets = _targets[route] ??= _RouteImageTargets();
    if (!inFlight && targets.hiddenId != id) return;
    final previous = targets.hiddenId;
    if (previous != null && previous != id) {
      targets.byId[previous]?.forEach((target) => target._setHidden(false));
    }
    targets.hiddenId = inFlight ? id : null;
    targets.byId[id]?.forEach((target) => target._setHidden(inFlight));
  }

  @override
  State<PreviewCardTarget> createState() => _PreviewCardTargetState();
}

class _RouteImageTargets {
  final byId = <String, Set<_PreviewCardTargetState>>{};
  String? hiddenId;
}

typedef PreviewCardDestination = ({
  Rect bounds,
  Rect visible,
  Rect media,
  Rect title,
  TextStyle? titleStyle,
  int? titleMaxLines,
  double mediaRadius,
  Color surfaceColor,
  ShapeBorder shape,
  ui.Image? Function() capture,
  ui.Image? Function() cloneThumbnail,
});

ui.Image? _cloneThumbnail(RenderObject object) {
  if (object is RenderImage) return object.image?.clone();
  ui.Image? image;
  object.visitChildren((child) => image ??= _cloneThumbnail(child));
  return image;
}

RenderParagraph? _findTitleParagraph(RenderObject object) {
  if (object is RenderParagraph) return object;
  RenderParagraph? paragraph;
  object.visitChildren((child) => paragraph ??= _findTitleParagraph(child));
  return paragraph;
}

class _PreviewCardTargetState extends State<PreviewCardTarget> {
  ModalRoute<dynamic>? _route;
  bool _hidden = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final route = ModalRoute.of(context);
    if (route == _route) return;
    _unregister(widget.fileId);
    _route = route;
    _register();
  }

  @override
  void didUpdateWidget(covariant PreviewCardTarget oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.fileId != widget.fileId) {
      _unregister(oldWidget.fileId);
      _hidden = false;
      _register();
    }
  }

  void _register() {
    final route = _route;
    if (route == null) return;
    final targets = PreviewCardTarget._targets[route] ??= _RouteImageTargets();
    (targets.byId[widget.fileId] ??= {}).add(this);
    _hidden = targets.hiddenId == widget.fileId;
  }

  void _unregister(String id) {
    final route = _route;
    if (route == null) return;
    final byId = PreviewCardTarget._targets[route]?.byId;
    final states = byId?[id];
    states?.remove(this);
    if (states?.isEmpty == true) byId!.remove(id);
  }

  /// Measures against the current overlay and all intervening viewport clips,
  /// so a kept-alive card on another tab cannot receive the flight.
  PreviewCardDestination? _boundsIn(RenderBox viewport) {
    if (!mounted || !viewport.attached || !viewport.hasSize) return null;
    final box = context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) {
      return null;
    }
    final rect = MatrixUtils.transformRect(
      box.getTransformTo(null),
      Offset.zero & box.size,
    );
    if (rect.isEmpty || !rect.isFinite) return null;
    var visible = rect.intersect(
      MatrixUtils.transformRect(
        viewport.getTransformTo(null),
        Offset.zero & viewport.size,
      ),
    );
    if (visible.isEmpty) return null;
    RenderObject child = box;
    for (var parent = child.parent; parent != null; parent = child.parent) {
      final clip = parent.describeApproximatePaintClip(child);
      if (clip != null) {
        visible = visible.intersect(
          MatrixUtils.transformRect(parent.getTransformTo(null), clip),
        );
        if (visible.isEmpty) return null;
      }
      child = parent;
    }
    Rect local(Rect bounds) => Rect.fromPoints(
      viewport.globalToLocal(bounds.topLeft),
      viewport.globalToLocal(bounds.bottomRight),
    );
    _PreviewFlightBoundary? content;
    _PreviewCardPartBox? media;
    _PreviewCardPartBox? title;
    void findParts(RenderObject child) {
      // The boundary sits inside the item's Material so ink highlights and
      // surface colors stay out of the captured foreground.
      if (child is _PreviewFlightBoundary) content = child;
      if (child is _PreviewCardPartBox) {
        if (child.kind == PreviewCardPartKind.media) {
          media = child;
        } else {
          title = child;
        }
      } else if (media == null || title == null || content == null) {
        child.visitChildren(findParts);
      }
    }

    box.visitChildren(findParts);
    final frame = content;
    final mediaBox = media;
    final titleBox = title;
    if (frame == null || mediaBox == null || titleBox == null) return null;
    final frameBounds = PreviewFlightCapture.boundsIn(frame, viewport);
    final frameVisible = frameBounds.intersect(local(visible));
    final mediaBounds = PreviewFlightCapture.boundsIn(mediaBox, viewport);
    if (frameVisible.isEmpty || mediaBounds.isEmpty) return null;
    final paragraph = _findTitleParagraph(titleBox);
    return (
      bounds: frameBounds,
      visible: frameVisible,
      media: mediaBounds,
      title: PreviewFlightCapture.boundsIn(titleBox, viewport),
      titleStyle: paragraph?.text.style,
      titleMaxLines: paragraph?.maxLines,
      mediaRadius: mediaBox.radius,
      surfaceColor: widget.surfaceColor,
      shape: widget.shape,
      capture: frame.capture,
      cloneThumbnail: () => _cloneThumbnail(mediaBox),
    );
  }

  void _setHidden(bool hidden) {
    if (mounted && hidden != _hidden) setState(() => _hidden = hidden);
  }

  @override
  void dispose() {
    _unregister(widget.fileId);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      Opacity(opacity: _hidden ? 0 : 1, child: widget.child);
}

enum PreviewCardPartKind { media, title }

/// Measures an element in the existing card layout without changing it.
class PreviewCardPart extends SingleChildRenderObjectWidget {
  const PreviewCardPart({
    required this.kind,
    required super.child,
    this.radius = 0,
    super.key,
  });

  final PreviewCardPartKind kind;
  final double radius;

  @override
  RenderProxyBox createRenderObject(BuildContext context) =>
      _PreviewCardPartBox(kind, radius);

  @override
  void updateRenderObject(BuildContext context, RenderProxyBox renderObject) {
    final box = renderObject as _PreviewCardPartBox;
    box.kind = kind;
    box.radius = radius;
  }
}

class _PreviewCardPartBox extends RenderProxyBox {
  _PreviewCardPartBox(this.kind, this.radius);

  PreviewCardPartKind kind;
  double radius;
}

/// Captures the most recent painted layer only when a return is requested.
class PreviewFlightCapture extends SingleChildRenderObjectWidget {
  const PreviewFlightCapture({required super.child, super.key});

  @override
  RenderRepaintBoundary createRenderObject(BuildContext context) =>
      _PreviewFlightBoundary();

  static Rect boundsIn(RenderBox box, RenderBox viewport) {
    final transform = box.getTransformTo(null);
    final bounds = MatrixUtils.transformRect(transform, Offset.zero & box.size);
    return Rect.fromPoints(
      viewport.globalToLocal(bounds.topLeft),
      viewport.globalToLocal(bounds.bottomRight),
    );
  }
}

class _PreviewFlightBoundary extends RenderRepaintBoundary {
  ui.Image? capture() {
    // A covered route can have a pending repaint. Its previous layer still
    // contains what the user saw before opening the preview.
    final painted = layer;
    if (painted is! OffsetLayer || !painted.hasChildren || size.isEmpty) {
      return null;
    }
    final ratio = (512 / size.longestSide).clamp(0.5, 2.0);
    return painted.toImageSync(Offset.zero & size, pixelRatio: ratio);
  }
}

typedef PreviewImageGeometry = ({
  Rect clip,
  Rect image,
  double radius,
  Rect? visible,
});

Rect _bitmapBounds(ui.Image image) =>
    Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble());

Rect _mapRect(Rect part, Rect from, Rect to) => Rect.fromLTWH(
  to.left + (part.left - from.left) * to.width / from.width,
  to.top + (part.top - from.top) * to.height / from.height,
  part.width * to.width / from.width,
  part.height * to.height / from.height,
);

/// Captures the card around the media and title that animate independently.
class PreviewCardSnapshot {
  PreviewCardSnapshot(this.image, PreviewCardDestination destination)
    : bounds = _bitmapBounds(image),
      media = _mapRect(
        destination.media,
        destination.bounds,
        _bitmapBounds(image),
      ),
      title = _mapRect(
        destination.title,
        destination.bounds,
        _bitmapBounds(image),
      ),
      surfaceColor = destination.surfaceColor,
      shape = destination.shape;

  final ui.Image image;
  final Rect bounds;
  final Rect media;
  final Rect title;
  final Color surfaceColor;
  final ShapeBorder shape;

  void paintFrame(Canvas canvas, PreviewCardFlight frame) {
    final mediaSlot = _mapRect(media, bounds, frame.bounds);
    final titleSlot = _mapRect(title, bounds, frame.bounds);
    final paint = Paint()
      ..color = Colors.white.withValues(alpha: frame.opacity)
      ..filterQuality = FilterQuality.low;
    canvas.save();
    canvas.clipRect(frame.visible);
    final outline = ShapeBorder.lerp(
      const RoundedRectangleBorder(
        borderRadius: BorderRadius.all(Radius.circular(14)),
      ),
      shape,
      frame.formation,
    )!;
    final silhouette = outline.getOuterPath(frame.surface);
    if (surfaceColor.a > 0) {
      canvas.drawPath(
        silhouette,
        Paint()
          ..color = Color.lerp(Colors.black, surfaceColor, frame.formation)!,
      );
    }
    canvas.clipPath(silhouette);
    canvas.save();
    canvas.clipRect(mediaSlot, clipOp: ui.ClipOp.difference);
    canvas.clipRect(titleSlot, clipOp: ui.ClipOp.difference);
    canvas.drawImageRect(image, bounds, frame.bounds, paint);
    canvas.restore();
    canvas.restore();
  }
}

typedef PreviewCardFlight = ({
  PreviewCardSnapshot snapshot,
  Rect bounds,
  Rect header,
  Rect surface,
  Rect visible,
  Rect title,
  double formation,
  double progress,
  double opacity,
});

class PreviewImageFlightPainter extends CustomPainter {
  const PreviewImageFlightPainter(
    this.image,
    this.geometry, {
    required this.source,
    this.card,
  });

  final ui.Image? image;
  final PreviewImageGeometry geometry;
  final Rect source;
  final PreviewCardFlight? card;

  @override
  void paint(Canvas canvas, Size size) {
    final frame = card;
    if (frame != null && frame.opacity > 0) {
      frame.snapshot.paintFrame(canvas, frame);
    }
    final pixels = image;
    if (pixels == null) return;
    final incoming = frame == null
        ? 0.0
        : const Interval(0.75, 1).transform(frame.progress);
    canvas.save();
    final visible = geometry.visible;
    if (visible != null) canvas.clipRect(visible);
    canvas.clipRRect(
      RRect.fromRectAndRadius(geometry.clip, Radius.circular(geometry.radius)),
    );
    canvas.drawImageRect(
      pixels,
      source,
      geometry.image,
      Paint()
        ..color = Colors.white.withValues(alpha: 1 - incoming)
        ..filterQuality = FilterQuality.low,
    );
    if (frame != null && incoming > 0) {
      canvas.drawImageRect(
        frame.snapshot.image,
        frame.snapshot.media,
        geometry.clip,
        Paint()
          ..color = Colors.white.withValues(alpha: incoming)
          ..filterQuality = FilterQuality.low,
      );
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(PreviewImageFlightPainter oldDelegate) =>
      image != oldDelegate.image ||
      geometry != oldDelegate.geometry ||
      source != oldDelegate.source ||
      card != oldDelegate.card;
}

/// Clips the existing player texture as it lands inside its rounded card.
class PreviewVideoFlightClip extends CustomClipper<Path> {
  const PreviewVideoFlightClip(this.geometry);

  final PreviewImageGeometry geometry;

  @override
  Path getClip(Size size) {
    final clip = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          geometry.clip,
          Radius.circular(geometry.radius),
        ),
      );
    final visible = geometry.visible;
    return visible == null
        ? clip
        : Path.combine(
            ui.PathOperation.intersect,
            clip,
            Path()..addRect(visible),
          );
  }

  @override
  bool shouldReclip(PreviewVideoFlightClip oldClipper) =>
      geometry != oldClipper.geometry;
}
