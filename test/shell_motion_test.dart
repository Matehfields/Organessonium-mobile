import 'dart:ui' as ui;

import 'package:dynamic_color/test_utils.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:organessonium/src/app.dart';
import 'package:organessonium/src/models/metadata_entry.dart';
import 'package:organessonium/src/models/organessonium_file.dart';
import 'package:organessonium/src/utils/app_motion.dart';
import 'package:organessonium/src/theme/app_theme.dart';
import 'package:organessonium/src/ui/favorites/favorites_screen.dart';
import 'package:organessonium/src/ui/files/files_home_screen.dart';
import 'package:organessonium/src/ui/splash/splash_screen.dart';
import 'package:organessonium/src/ui/widgets/drive_refresh_indicator.dart';
import 'package:organessonium/src/ui/widgets/file_item_card.dart';
import 'package:organessonium/src/ui/widgets/opening_logo_target.dart';
import 'package:organessonium/src/ui/widgets/organessonium_logo.dart';

import '../tool/stage00_fixture.dart';

const _surface = ValueKey('shell motion reference');
const _size = Size(390, 840);

void main() {
  testWidgets('Files scroll responds to the wheel, mouse drag and trackpad', (
    tester,
  ) async {
    await _openFixture(tester);
    await tester.pumpAndSettle();
    final scrollable = find.descendant(
      of: find.byType(FilesHomeScreen),
      matching: find.byType(Scrollable),
    );
    final list = tester.state<ScrollableState>(scrollable.first);
    final position = list.position;
    final menu = find.byTooltip('Menu');
    final menuTop = tester.getTopLeft(menu).dy;
    const pointer = Offset(185, 480);

    void wheel(double dy) => tester.binding.handlePointerEvent(
      PointerScrollEvent(
        kind: PointerDeviceKind.mouse,
        position: pointer,
        scrollDelta: Offset(0, dy),
      ),
    );

    wheel(140);
    await tester.pump();
    expect(list.position, same(position));
    expect(position.pixels, 140);
    expect(tester.getTopLeft(menu).dy, lessThan(menuTop));
    wheel(-100);
    await tester.pump();
    expect(position.pixels, 40);
    expect(tester.getTopLeft(menu).dy, menuTop);
    wheel(-80);
    wheel(-120);
    await tester.pumpAndSettle();
    expect(position.pixels, 0);
    expect(find.byType(RefreshProgressIndicator), findsNothing);

    final mouse = await tester.startGesture(
      pointer,
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveBy(const Offset(0, -28));
    await mouse.moveBy(const Offset(0, -108));
    await tester.pump();
    expect(position.pixels, greaterThan(60));
    await mouse.up();
    await tester.pumpAndSettle();

    final beforeTrackpad = position.pixels;
    final trackpad = await tester.startGesture(
      pointer,
      kind: PointerDeviceKind.trackpad,
    );
    await trackpad.panZoomUpdate(pointer, pan: const Offset(0, -32));
    await trackpad.panZoomUpdate(pointer, pan: const Offset(0, -132));
    await tester.pump();
    expect(position.pixels, greaterThan(beforeTrackpad));
    await trackpad.panZoomEnd();
  });

  testWidgets(
    'vertical edges glow for touch while the mouse wheel stops at the edge',
    (tester) async {
      await _openFixture(tester);
      await tester.pumpAndSettle();
      final controller = ScrollController();
      addTearDown(controller.dispose);
      var refreshes = 0;
      Navigator.of(tester.element(find.byType(FilesHomeScreen))).push<void>(
        MaterialPageRoute(
          builder: (_) => Scaffold(
            body: DriveRefreshIndicator(
              onRefresh: () async {
                refreshes++;
              },
              child: ListView.builder(
                controller: controller,
                itemCount: 30,
                itemExtent: 80,
                itemBuilder: (_, _) => const SizedBox.expand(),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      const finger = Offset(195, 420);
      for (final leading in [true, false]) {
        final edge = leading ? 0.0 : controller.position.maxScrollExtent;
        final inward = leading ? 1.0 : -1.0;
        final sample = Offset(195, leading ? 6 : _size.height - 6);
        controller.jumpTo(edge + 60 * inward);
        await tester.pumpAndSettle();
        final before = await _pixels(tester, [sample]);
        tester.binding.handlePointerEvent(
          PointerScrollEvent(
            kind: PointerDeviceKind.mouse,
            position: finger,
            scrollDelta: Offset(0, -260 * inward),
          ),
        );
        await tester.pump(const Duration(milliseconds: 60));
        expect(controller.offset, edge);
        expect(await _pixels(tester, [sample]), before);

        controller.jumpTo(edge + 60 * inward);
        await tester.pumpAndSettle();
        final drag = await tester.startGesture(finger);
        await drag.moveBy(Offset(0, 32 * inward));
        await tester.pump();
        await drag.moveBy(Offset(0, 180 * inward));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        expect(controller.offset, edge);
        expect(await _pixels(tester, [sample]), isNot(before));
        expect(find.byType(RefreshProgressIndicator), findsNothing);
        await drag.up();
        await tester.pumpAndSettle();
      }
      expect(refreshes, 0);
      Navigator.of(tester.element(find.byType(DriveRefreshIndicator))).pop();
      await tester.pumpAndSettle();
    },
  );

  testWidgets('the horizontal glow paints only inside the rounded panel', (
    tester,
  ) async {
    await _openFixture(tester);
    await tester.pumpAndSettle();
    expect(find.byType(StretchingOverscrollIndicator), findsNothing);
    final glow = find.byWidgetPredicate(
      (widget) =>
          widget is GlowingOverscrollIndicator &&
          widget.axis == Axis.horizontal,
    );
    final clip = find
        .ancestor(of: glow, matching: find.byType(ClipRRect))
        .first;
    final bounds = tester.getRect(clip);
    final panel = tester
        .widget<ClipRRect>(clip)
        .clipper!
        .getClip(bounds.size)
        .shift(bounds.topLeft);
    final outside = Offset(panel.left + 4, panel.bottom + 2);
    final inside = Offset(panel.left + 4, panel.center.dy);
    final before = await _pixels(tester, [outside, inside]);

    final drag = await tester.startGesture(Offset(110, panel.center.dy));
    await drag.moveBy(const Offset(24, 0));
    await tester.pump();
    await drag.moveBy(const Offset(200, 0));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    final after = await _pixels(tester, [outside, inside]);
    expect(after.first, before.first);
    expect(after.last, isNot(before.last));
    await drag.up();
    await tester.pumpAndSettle();
  });

  testWidgets('Favorites scrolls its first row up to the rounded panel edge', (
    tester,
  ) async {
    await _openFixture(tester, fileCount: 165);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Favoritos'));
    await tester.pumpAndSettle();
    final favorites = find.byType(FavoritesScreen);
    final grid = find.descendant(
      of: favorites,
      matching: find.byType(GridView),
    );
    final panel = find
        .ancestor(of: grid, matching: find.byType(ClipRRect))
        .first;
    final firstCard = find
        .descendant(of: grid, matching: find.byType(FileItemCard))
        .first;
    final panelTop = tester.getTopLeft(panel).dy;
    expect(tester.getTopLeft(grid).dy, panelTop);
    expect(tester.getTopLeft(firstCard).dy, panelTop + 16);

    tester.binding.handlePointerEvent(
      PointerScrollEvent(
        kind: PointerDeviceKind.mouse,
        position: tester.getCenter(grid),
        scrollDelta: const Offset(0, 32),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(grid).dy, panelTop);
    expect(tester.getTopLeft(firstCard).dy, panelTop - 16);
  });

  test('system themes retain distinct accents and neutral layers', () {
    const base = Color(0xFF252129);
    final palettes = [
      ColorScheme.fromSeed(seedColor: const Color(0xFFB0ABD9)),
      const ColorScheme.dark(
        primary: Color(0xFFB0ABD9),
        secondary: Color(0xFF96CBB8),
        surface: base,
      ),
      const ColorScheme.dark(
        primary: Color(0xFFB0ABD9),
        secondary: Color(0xFF96CBB8),
        tertiary: Color(0xFFF0AAAC),
        onTertiary: Color(0xFF442429),
        surface: base,
      ),
      const ColorScheme.dark(
        primary: Color(0xFFB0ABD9),
        secondary: Color(0xFF96CBB8),
        tertiary: Color(0xFFF0AAAC),
        surface: base,
        surfaceContainerLowest: Color(0xFF1B171E),
        surfaceContainerHigh: Color(0xFF423842),
      ),
    ];
    for (final palette in palettes) {
      final theme = switch (palette.brightness) {
        Brightness.dark => AppTheme.dark(palette),
        Brightness.light => AppTheme.light(palette),
      };
      expect(theme.scaffoldBackgroundColor, palette.surface);
      expect(theme.colorScheme.primary, palette.primary);
      expect(theme.colorScheme.secondary, palette.secondary);
      expect(theme.progressIndicatorTheme.color, palette.tertiary);
      expect(theme.colorScheme.onTertiary, palette.onTertiary);
      expect(theme.colorScheme.surfaceContainerLowest, isNot(palette.surface));
      expect(
        theme.cardTheme.color,
        isNot(theme.colorScheme.surfaceContainerLowest),
      );
      if (palette.surfaceContainerHigh != palette.surface) {
        expect(
          theme.colorScheme.surfaceContainerHigh,
          palette.surfaceContainerHigh,
        );
      }
    }
  });

  testWidgets('a new Android palette keeps the selected tab open', (
    tester,
  ) async {
    DynamicColorTestingUtils.setMockDynamicColors(
      accentColor: const Color(0xFF31769F),
    );
    await _openFixture(tester);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Transferências'));
    await tester.pumpAndSettle();
    final tab = find.byType(NavigationBar);
    final oldPrimary = Theme.of(tester.element(tab)).colorScheme.primary;
    final bar = tester.element(tab);
    final flight = find.byType(OpeningLogoFlightScope);
    final intro = tester.widget<OpeningLogoFlightScope>(flight);
    expect(intro.active, isFalse);

    const accent = Color(0xFFBA6651);
    DynamicColorTestingUtils.setMockDynamicColors(accentColor: accent);
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'organessonium/dynamic_colors',
      const StandardMethodCodec().encodeMethodCall(
        const MethodCall('paletteChanged'),
      ),
      (_) {},
    );
    await tester.pump();
    expect(tester.widget<OpeningLogoFlightScope>(flight).active, isFalse);
    await tester.pumpAndSettle();
    final newPrimary = Theme.of(tester.element(tab)).colorScheme.primary;
    expect(newPrimary, isNot(oldPrimary));
    expect(
      newPrimary,
      ColorScheme.fromSeed(
        seedColor: accent,
        brightness: Brightness.dark,
      ).primary,
    );
    expect(tester.element(tab), same(bar));
    expect(tester.widget<NavigationBar>(tab).selectedIndex, 3);
    expect(
      tester.widget<OpeningLogoFlightScope>(flight).completion,
      same(intro.completion),
    );
  });

  testWidgets('startup follows system brightness and loading uses the theme', (
    tester,
  ) async {
    final system = tester.platformDispatcher;
    addTearDown(system.clearPlatformBrightnessTestValue);
    const palette = ColorScheme.dark(surface: Color(0xFF252129));
    final theme = AppTheme.dark(palette);
    system.platformBrightnessTestValue = Brightness.light;
    await tester.pumpWidget(
      MaterialApp(theme: theme, home: const SplashScreen()),
    );
    expect(
      tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
      const Color(0xFFFAFAFA),
    );
    system.platformBrightnessTestValue = Brightness.dark;
    await tester.pump();
    expect(
      tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
      const Color(0xFF101010),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: const LoadingScreen(message: 'Loading'),
      ),
    );
    expect(
      tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
      theme.scaffoldBackgroundColor,
    );
    expect(
      tester.widget<OrganessoniumLogo>(find.byType(OrganessoniumLogo)).color,
      theme.colorScheme.onSurface,
    );
  });

  testWidgets('opening flight and signature follow their reference frames', (
    tester,
  ) async {
    await _openFixture(tester);

    final flight = find.byWidgetPredicate(
      (widget) => widget is OrganessoniumLogo && widget.size == 92,
    );
    final target = find.byType(OpeningLogoTarget);
    final start = tester.getRect(flight);
    expect(start, const Rect.fromLTWH(148, 373, 92, 92));
    final end = tester.getRect(target);
    final signatureStart = _letterCenter(tester, 'B');
    await _golden('logo_start');

    await tester.pump(const Duration(milliseconds: 380));
    final middle = Rect.lerp(
      start,
      end,
      Curves.easeInOutCubicEmphasized.transform(0.5),
    )!;
    final actual = tester.getRect(flight);
    expect(actual.left, closeTo(middle.left, 0.0001));
    expect(actual.top, closeTo(middle.top, 0.0001));
    expect(actual.width, closeTo(middle.width, 0.0001));
    expect(actual.height, closeTo(middle.height, 0.0001));
    expect(_letterCenter(tester, 'B'), signatureStart);
    await _golden('logo_middle');

    await tester.pump(const Duration(milliseconds: 270));
    final progress = Curves.easeInOutCubic.transform((0.325 - 0.26) / 0.28);
    final letterDelta = _letterCenter(tester, 'B') - signatureStart;
    expect(letterDelta.dx, closeTo(-4 * progress, 0.0001));
    expect(letterDelta.dy, closeTo(-5 * progress, 0.0001));
    final opacity = tester.widgetList<Opacity>(
      find.ancestor(of: find.text('B'), matching: find.byType(Opacity)),
    );
    expect(
      opacity.any((value) => (value.opacity - (1 - progress)).abs() < 0.0001),
      isTrue,
    );

    await tester.pump(const Duration(milliseconds: 109));
    final arriving = tester.getRect(flight);
    expect(arriving.topLeft.dx, closeTo(end.left, 0.01));
    expect(arriving.topLeft.dy, closeTo(end.top, 0.01));
    expect(arriving.width, closeTo(end.width, 0.01));
    await _golden('logo_arrival');
    await tester.pump(const Duration(milliseconds: 2));
    expect(flight, findsNothing);
    expect(tester.getRect(target), end);
    await tester.pump(const Duration(milliseconds: 459));
    await _golden('signature_middle');

    await tester.pump(const Duration(milliseconds: 780));
    expect(find.text('B'), findsNothing);
    expect(find.text('P'), findsOneWidget);
    expect(tester.getRect(target), end);
    await _golden('settled');
  });

  testWidgets('drawer, page swipe and moving panel match the reference', (
    tester,
  ) async {
    await _openFixture(tester);
    await tester.pumpAndSettle();
    final fileCard = find.byType(FileItemCard).first;
    final cardLabel = find
        .descendant(of: fileCard, matching: find.byType(Text))
        .first;
    final cardIcon = find
        .descendant(of: fileCard, matching: find.byType(Icon))
        .first;
    expect(tester.getCenter(cardLabel).dy, tester.getCenter(cardIcon).dy);
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    expect(find.text('Biblioteca'), findsOneWidget);
    await _golden('drawer_open');
    await tester.tapAt(const Offset(380, 420));
    await tester.pumpAndSettle();
    expect(find.text('Biblioteca'), findsNothing);
    await _golden('settled');

    final pages = find.byType(PageView);
    final pageController = tester.widget<PageView>(pages).controller!;
    final swipe = await tester.startGesture(const Offset(320, 400));
    await swipe.moveBy(const Offset(-24, 0));
    await tester.pump();
    await swipe.moveBy(const Offset(-143, 0));
    await tester.pump();
    expect(pageController.page, inExclusiveRange(0, 0.5));
    await _golden('page_middle');
    await swipe.up();
    await tester.pumpAndSettle();
    expect(pageController.page, 0);

    final scroll = await tester.startGesture(const Offset(150, 510));
    await scroll.moveBy(const Offset(0, -24));
    await tester.pump();
    await scroll.moveBy(const Offset(0, -49));
    await tester.pump();
    await _golden('panel_middle');
    await scroll.up();
    await tester.pumpAndSettle();

    final item = find.byType(FileItemCard).hitTestable().first;
    await tester.longPress(item);
    await tester.pumpAndSettle();
    expect(find.text('1 item selecionado'), findsOneWidget);
    await tester.dragFrom(const Offset(340, 580), const Offset(-260, 0));
    await tester.pumpAndSettle();
    expect(pageController.page, 0);
    expect(find.text('1 item selecionado'), findsOneWidget);
  });

  testWidgets('folder listings and the rendered search pill move together', (
    tester,
  ) async {
    final device =
        OrganessoniumFile.folder(
          'Telefone',
          organessoniumSynchronizedRootPath,
        ).copyWith(
          id: 'device',
          parentFolderId: organessoniumSynchronizedRootFolderId,
          deviceType: OrganessoniumDeviceType.phone,
        );
    final album = OrganessoniumFile.folder(
      'Álbum do dispositivo',
      '$organessoniumSynchronizedRootPath/Telefone',
    ).copyWith(id: 'album', parentFolderId: device.id);
    final favorite = OrganessoniumFile.folder(
      'Pasta favorita',
      '/',
    ).copyWith(id: 'starred', favorite: true);
    final insideFavorite = OrganessoniumFile.folder(
      'Dentro da favorita',
      '/Pasta favorita',
    ).copyWith(parentFolderId: favorite.id);
    final fixture = Stage00Fixture(fileCount: 0)
      ..enterDemoMode(fixtureFiles: [device, album, favorite, insideFavorite]);
    await _openFixture(tester, initialFixture: fixture);
    await tester.pumpAndSettle();

    await tester.tap(find.text('Dispositivos'));
    await tester.pumpAndSettle();
    final pager = tester.widget<PageView>(find.byType(PageView)).controller!;
    expect(pager.page, 1);
    final deviceCard = find.widgetWithText(FileItemCard, 'Telefone');
    await tester.tap(deviceCard);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(deviceCard, findsOneWidget);
    expect(pager.page, 1);
    await tester.pumpAndSettle();
    expect(find.text('Telefone'), findsOneWidget);
    expect(find.text('Álbum do dispositivo').hitTestable(), findsOneWidget);
    expect(find.byTooltip('Mais opções').hitTestable(), findsWidgets);
    expect(find.byTooltip('Menu').hitTestable(), findsNothing);

    await tester.tap(find.byTooltip('Voltar').hitTestable());
    await tester.pump();
    final pill = find
        .ancestor(
          of: find.widgetWithIcon(InkWell, Icons.search),
          matching: find.byType(Material),
        )
        .first;
    double checkRenderedRadius() {
      final shape = tester.widget<PhysicalShape>(
        find.descendant(of: pill, matching: find.byType(PhysicalShape)).first,
      );
      final clipper = shape.clipper as ShapeBorderClipper;
      final border = clipper.shape as RoundedRectangleBorder;
      final radius = border.borderRadius.resolve(TextDirection.ltr).topLeft.x;
      final target = tester
          .widget<Material>(pill)
          .borderRadius!
          .resolve(TextDirection.ltr)
          .topLeft
          .x;
      expect(radius, closeTo(target, 0.001));
      return radius;
    }

    await tester.pump(const Duration(milliseconds: 120));
    expect(checkRenderedRadius(), inExclusiveRange(0, 28));
    await tester.pump(const Duration(milliseconds: 120));
    expect(checkRenderedRadius(), 28);
    expect(pager.page, 1);
    expect(deviceCard.hitTestable(), findsOneWidget);

    await tester.tap(find.text('Favoritos'));
    await tester.pumpAndSettle();
    expect(pager.page, 2);
    await tester.tap(find.widgetWithText(FileItemCard, 'Pasta favorita'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 40));
    expect(pager.page, 2);
    await tester.pump(const Duration(milliseconds: 60));
    expect(pager.page, 0);
    await tester.pump(AppMotion.folderNavigation);
    await tester.pumpAndSettle();
    expect(find.text('Pasta favorita').hitTestable(), findsOneWidget);
    expect(find.text('Dentro da favorita').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('system reduced motion reaches the settled logo and label', (
    tester,
  ) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await _openFixture(tester);
    expect(find.byType(OpeningLogoFlightScope), findsNothing);
    expect(find.byType(OpeningLogoTarget), findsOneWidget);
    expect(find.text('B'), findsNothing);
    expect(find.text('P'), findsOneWidget);
  });
}

Future<void> _openFixture(
  WidgetTester tester, {
  int fileCount = 50,
  Stage00Fixture? initialFixture,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = _size;
  tester.platformDispatcher.textScaleFactorTestValue = 0.86;
  tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
  addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
  final fixture = initialFixture ?? Stage00Fixture(fileCount: fileCount);
  addTearDown(fixture.dispose);
  await tester.pumpWidget(
    RepaintBoundary(
      key: _surface,
      child: AppScope(notifier: fixture, child: const OrganessoniumApp()),
    ),
  );
  final logo = find.byType(OrganessoniumLogo);
  final image = tester.widget<Image>(
    find.descendant(of: logo, matching: find.byType(Image)),
  );
  await tester.runAsync(() => precacheImage(image.image, tester.element(logo)));
  fixture.showHome();
  await tester.pump();
  await tester.pump();
}

Future<List<int>> _pixels(WidgetTester tester, List<Offset> positions) async {
  final boundary = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(_surface),
  );
  return (await tester.runAsync(() async {
    final frame = await boundary.toImage();
    try {
      final bytes = (await frame.toByteData(
        format: ui.ImageByteFormat.rawRgba,
      ))!;
      return [
        for (final point in positions)
          bytes.getUint32(
            (point.dy.floor() * frame.width + point.dx.floor()) * 4,
          ),
      ];
    } finally {
      frame.dispose();
    }
  }))!;
}

Offset _letterCenter(WidgetTester tester, String letter) {
  final box = tester.renderObject<RenderBox>(find.text(letter));
  var row = box.parent!;
  while (row is! RenderFlex) {
    row = row.parent!;
  }
  return box.localToGlobal(box.size.center(Offset.zero), ancestor: row);
}

Future<void> _golden(String name) => expectLater(
  find.byKey(_surface),
  matchesGoldenFile('goldens/shell_$name.png'),
);
