import 'package:flutter/material.dart';
import 'package:material_loading_indicator/loading_indicator.dart'
    as material_loading;

class AppMotion {
  const AppMotion._();

  static const folderNavigation = Duration(milliseconds: 240);

  static bool reduced(BuildContext context) {
    return MediaQuery.maybeOf(context)?.disableAnimations ?? false;
  }

  static Duration duration(BuildContext context, Duration normal) {
    return reduced(context) ? Duration.zero : normal;
  }

  static Widget progressIndicator(
    BuildContext context, {
    double size = 48,
    bool contained = false,
  }) {
    if (reduced(context)) {
      return _reducedLoadingIndicator(
        context,
        size: size,
        contained: contained,
      );
    }

    final indicator = contained
        ? material_loading.LoadingIndicator.contained()
        : material_loading.LoadingIndicator();
    return SizedBox.square(
      dimension: size,
      child: FittedBox(child: indicator),
    );
  }

  static Widget _reducedLoadingIndicator(
    BuildContext context, {
    required double size,
    required bool contained,
  }) {
    final scheme = Theme.of(context).colorScheme;
    final indicator = Center(
      child: Icon(
        Icons.autorenew,
        size: size * 0.56,
        color: scheme.onSurfaceVariant.withValues(alpha: 0.82),
      ),
    );
    final semanticIndicator = Semantics(
      label: MaterialLocalizations.of(context).refreshIndicatorSemanticLabel,
      child: indicator,
    );
    if (!contained) {
      return SizedBox.square(dimension: size, child: semanticIndicator);
    }
    return SizedBox.square(
      dimension: size,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: scheme.primaryContainer,
          shape: BoxShape.circle,
        ),
        child: semanticIndicator,
      ),
    );
  }
}
