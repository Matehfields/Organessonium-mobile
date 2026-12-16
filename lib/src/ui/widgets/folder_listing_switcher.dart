import 'package:flutter/material.dart';

import '../../utils/app_motion.dart';

/// Uses the same motion for folder listings and the Favorites-to-Files handoff.
class FolderListingSwitcher extends StatelessWidget {
  const FolderListingSwitcher({
    required this.child,
    this.animate = true,
    super.key,
  });

  static const exitDuration = Duration(milliseconds: 80);
  static const handoffPoint = 1 / 3;
  static const _enterCurve = Interval(
    handoffPoint,
    1,
    curve: Curves.easeOutCubic,
  );
  static final _scale = Tween<double>(begin: 0.96, end: 1);

  // The pager changes tabs only while the listing is fully transparent.
  static final handoffVisibility = TweenSequence<double>([
    TweenSequenceItem(
      tween: Tween<double>(
        begin: 1,
        end: 0,
      ).chain(CurveTween(curve: Curves.easeInCubic)),
      weight: handoffPoint,
    ),
    TweenSequenceItem(
      tween: Tween<double>(
        begin: 0,
        end: 1,
      ).chain(CurveTween(curve: Curves.easeOutCubic)),
      weight: 1 - handoffPoint,
    ),
  ]);

  final Widget child;
  final bool animate;

  static Widget fadeAndScale(Widget child, Animation<double> visibility) =>
      FadeTransition(
        opacity: visibility,
        child: ScaleTransition(scale: _scale.animate(visibility), child: child),
      );

  static Widget _transition(Widget child, Animation<double> visibility) =>
      AnimatedBuilder(
        animation: visibility,
        child: fadeAndScale(child, visibility),
        builder: (context, child) {
          final leaving = visibility.status == AnimationStatus.reverse;
          return IgnorePointer(
            ignoring: leaving,
            child: ExcludeSemantics(excluding: leaving, child: child),
          );
        },
      );

  @override
  Widget build(BuildContext context) {
    return AnimatedSwitcher(
      duration: animate
          ? AppMotion.duration(context, AppMotion.folderNavigation)
          : Duration.zero,
      reverseDuration: AppMotion.duration(context, exitDuration),
      switchInCurve: _enterCurve,
      switchOutCurve: Curves.easeOutCubic,
      transitionBuilder: _transition,
      layoutBuilder: (current, previous) =>
          AnimatedSwitcher.defaultLayoutBuilder(
            current,
            animate ? previous : const <Widget>[],
          ),
      child: child,
    );
  }
}
