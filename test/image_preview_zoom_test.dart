import 'dart:async';
import 'dart:io';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:photo_view/photo_view.dart';
import 'package:organessonium/src/app.dart';
import 'package:organessonium/src/models/organessonium_file.dart';
import 'package:organessonium/src/services/discord_storage_service.dart';
import 'package:organessonium/src/state/app_state.dart';
import 'package:organessonium/src/ui/preview/preview_screen.dart';
import 'package:organessonium/src/ui/widgets/file_item_card.dart';
import 'package:organessonium/src/ui/widgets/file_item_tile.dart';

class _LocalPreviewState extends AppState {
  _LocalPreviewState(this.imagePath);
  final String imagePath;
  Future<void>? pendingImage;

  @override
  Future<String> ensurePreviewCached(
    OrganessoniumFile file, {
    TransferProgress? onProgress,
    CancelToken? cancelToken,
    int? maxDownloadBytes,
  }) async {
    await pendingImage;
    return imagePath;
  }

  @override
  Future<void> releasePreview(
    OrganessoniumFile file,
    String? path, {
    bool force = false,
  }) async {}
}

void main() {
  testWidgets('image zoom and vertical swipes keep the preview open', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final dir = Directory.systemTemp.createTempSync('image_zoom_');
    final path = '${dir.path}/portrait.png';
    File(path).writeAsBytesSync(
      base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAABIAAAAgCAIAAACQHr+mAAAACXBIWXMAAAABAAAAAQBPJcTWAAAAH0lEQVR4nGP8y0AOYCFL16i2UW2j2ka1jWob1UYnbQCC2wF7OHfV2gAAAABJRU5ErkJggg==',
      ),
    );
    final state = _LocalPreviewState(path);
    final file = OrganessoniumFile(
      id: 'local',
      name: 'A portrait with a long filename.png',
      threadId: '',
      namesMessageId: '',
      path: '/',
      type: OrganessoniumEntryType.file,
      sizeBytes: 1,
      uploadedAt: DateTime(2026),
      mimeType: 'image/png',
    );
    await tester.pumpWidget(
      AppScope(
        notifier: state,
        child: MaterialApp(
          home: Scaffold(
            body: Stack(
              fit: StackFit.expand,
              children: [
                Align(
                  alignment: Alignment.topLeft,
                  child: Builder(
                    builder: (context) => TextButton(
                      onPressed: () =>
                          Navigator.of(context).push(previewRoute(file: file)),
                      child: const Text('Abrir prévia'),
                    ),
                  ),
                ),
                Positioned(
                  left: 24,
                  top: 186,
                  width: 160,
                  height: 146,
                  child: Builder(
                    builder: (context) => FileItemCard(
                      file: file,
                      onOpen: () =>
                          Navigator.of(context).push(previewRoute(file: file)),
                      onMore: () {},
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    Future<PhotoViewControllerBase<PhotoViewControllerValue>>
    openImage() async {
      await tester.tap(find.text('Abrir prévia'));
      final photo = find.byType(PhotoView);
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 65));
        if (photo.evaluate().isNotEmpty) {
          final controller = tester.widget<PhotoView>(photo).controller!;
          if (controller.scale != null) return controller;
        }
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
      }
      throw TestFailure('Preview image did not finish loading');
    }

    final controller = await openImage();
    await tester.pumpAndSettle();
    final base = controller.scale!;
    await tester.tap(find.byTooltip('Zoom in'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(controller.scale, closeTo(base * 1.5, 0.001));
    await tester.tap(find.byTooltip('Zoom out'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(controller.scale, closeTo(base, 0.001));
    const cursor = Offset(110, 250);
    const viewportCenter = Offset(180, 320);
    final originalImagePoint = (cursor - viewportCenter) / base;
    void wheel(
      double dy, {
      Offset position = cursor,
      PointerDeviceKind kind = PointerDeviceKind.mouse,
    }) => tester.binding.handlePointerEvent(
      PointerScrollEvent(
        kind: kind,
        position: position,
        scrollDelta: Offset(0, dy),
      ),
    );
    wheel(-48);
    await tester.pumpAndSettle();
    expect(controller.scale!, greaterThan(base));
    final anchoredPoint =
        (cursor - viewportCenter - controller.position) / controller.scale!;
    expect(anchoredPoint.dx, closeTo(originalImagePoint.dx, 0.01));
    expect(anchoredPoint.dy, closeTo(originalImagePoint.dy, 0.01));
    wheel(48);
    await tester.pumpAndSettle();
    expect(controller.scale, closeTo(base, 0.001));
    expect(controller.position, Offset.zero);
    const toolbarPointer = Offset(180, 24);
    wheel(-48, position: toolbarPointer);
    await tester.pumpAndSettle();
    expect(controller.scale!, greaterThan(base));
    wheel(48, position: toolbarPointer);
    await tester.pumpAndSettle();
    expect(controller.scale, closeTo(base, 0.001));
    wheel(-48, kind: PointerDeviceKind.unknown);
    await tester.pumpAndSettle();
    expect(controller.scale!, greaterThan(base));
    wheel(48, kind: PointerDeviceKind.unknown);
    await tester.pumpAndSettle();
    expect(controller.scale, closeTo(base, 0.001));
    await tester.tapAt(const Offset(180, 320));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(const Offset(180, 320));
    await tester.pumpAndSettle();
    expect(controller.scale, closeTo(base * 1.5, 0.001));
    expect(
      tester.widget<PageView>(find.byType(PageView)).physics,
      isA<NeverScrollableScrollPhysics>(),
    );
    await tester.timedDragFrom(
      const Offset(180, 200),
      const Offset(0, 260),
      const Duration(milliseconds: 480),
    );
    await tester.pumpAndSettle();
    expect(find.byType(PreviewScreen), findsOneWidget);
    final first = await tester.startGesture(const Offset(100, 320), pointer: 1);
    final second = await tester.startGesture(
      const Offset(260, 320),
      pointer: 2,
    );
    await tester.pump();
    await first.moveTo(const Offset(120, 320));
    await second.moveTo(const Offset(240, 320));
    await tester.pump();
    await first.moveTo(const Offset(170, 320));
    await second.moveTo(const Offset(190, 320));
    await tester.pump();
    await first.up();
    await second.up();
    await tester.pumpAndSettle();
    expect(controller.scale, closeTo(base, 0.001));
    expect(
      tester.widget<PageView>(find.byType(PageView)).physics,
      isNot(isA<NeverScrollableScrollPhysics>()),
    );
    // Zoom stays relative to the contained image after resizing the viewport.
    await tester.binding.setSurfaceSize(const Size(360, 800));
    await tester.pumpAndSettle();
    await tester.tapAt(const Offset(180, 400));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(const Offset(180, 400));
    await tester.pumpAndSettle();
    expect(controller.scale, closeTo(base * 1.5, 0.001));
    await tester.tapAt(const Offset(180, 400));
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tapAt(const Offset(180, 400));
    await tester.pumpAndSettle();
    expect(controller.scale, closeTo(base, 0.001));
    final page = find.byType(PageView);
    final center = tester.getCenter(page);
    final toolbar = find.byIcon(Icons.arrow_back);
    final card = find.byType(FileItemCard, skipOffstage: false);
    final sourceRect = tester.getRect(card);

    final shortPull = await tester.startGesture(center);
    await shortPull.moveBy(const Offset(0, 26));
    await tester.pump();
    await shortPull.moveBy(const Offset(0, 35));
    await tester.pump();
    expect(tester.getCenter(page), center);
    await shortPull.up();
    await tester.pumpAndSettle();
    expect(find.byType(PreviewScreen), findsOneWidget);

    Future<void> expectSlideOut() async {
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 135));
      final midway = tester.getCenter(page);
      expect(midway.dx, greaterThan(center.dx));
      expect(midway.dy, center.dy);
      expect(tester.getRect(card), sourceRect);
      await tester.pumpAndSettle();
      expect(find.byType(PreviewScreen), findsNothing);
      expect(tester.getRect(card), sourceRect);
    }

    final longPull = await tester.startGesture(center);
    await longPull.moveBy(const Offset(0, 26));
    await tester.pump();
    await longPull.moveBy(const Offset(0, 244));
    await tester.pump();
    await longPull.up();
    await tester.pumpAndSettle();
    expect(tester.getCenter(page), center);

    await tester.dragFrom(tester.getCenter(toolbar), const Offset(0, 250));
    await tester.pumpAndSettle();
    expect(tester.getCenter(page), center);

    for (final systemBack in [false, true]) {
      if (systemBack) {
        await openImage();
        await tester.pumpAndSettle();
      }
      if (systemBack) {
        await tester.binding.handlePopRoute();
      } else {
        await tester.tap(toolbar);
      }
      await expectSlideOut();
    }

    final loading = Completer<void>();
    state.pendingImage = loading.future;
    await tester.tap(find.text('Abrir prévia'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    expect(find.byType(PhotoView), findsNothing);
    expect(tester.getCenter(page).dx, greaterThan(center.dx));
    final quickPull = await tester.startGesture(const Offset(295, 270));
    await quickPull.moveBy(const Offset(0, 30));
    await quickPull.moveBy(const Offset(0, 210));
    await quickPull.up();
    await tester.pumpAndSettle();
    expect(find.byType(PreviewScreen), findsOneWidget);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(PreviewScreen), findsNothing);
    expect(tester.getRect(card), sourceRect);
    loading.complete();
    await tester.pumpWidget(const SizedBox());
    state.dispose();
    dir.deleteSync(recursive: true);
  });

  testWidgets('archives use the same slide and reduced motion fades in place', (
    tester,
  ) async {
    final state = _LocalPreviewState('');
    final file = OrganessoniumFile(
      id: 'archive',
      name: 'archive.zip',
      threadId: '',
      namesMessageId: '',
      path: '/',
      type: OrganessoniumEntryType.file,
      sizeBytes: 42,
      chunkCount: 1,
      uploadedAt: DateTime(2026),
      mimeType: 'application/zip',
    );
    for (final reduced in [false, true]) {
      await tester.pumpWidget(
        AppScope(
          notifier: state,
          child: MaterialApp(
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: reduced),
              child: child!,
            ),
            home: Scaffold(
              body: Builder(
                builder: (context) => FileItemTile(
                  file: file,
                  onOpen: () =>
                      Navigator.of(context).push(previewRoute(file: file)),
                  onMore: () {},
                ),
              ),
            ),
          ),
        ),
      );
      final source = find.byType(FileItemTile);
      final destination = tester.getRect(source);
      await tester.tap(find.text(file.name));
      await tester.pumpAndSettle();
      final page = find.byType(PageView);
      final center = tester.getCenter(page);
      await tester.timedDragFrom(
        center,
        const Offset(0, 220),
        const Duration(milliseconds: 100),
      );
      await tester.pumpAndSettle();
      expect(tester.getCenter(page), center);
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(Duration(milliseconds: reduced ? 45 : 180));
      if (reduced) {
        expect(tester.getCenter(page), center);
        final fades = tester.widgetList<FadeTransition>(
          find.ancestor(of: page, matching: find.byType(FadeTransition)),
        );
        expect(
          fades.any((fade) => fade.opacity.value > 0 && fade.opacity.value < 1),
          isTrue,
        );
      } else {
        expect(tester.getCenter(page).dx, greaterThan(center.dx));
        expect(tester.getCenter(page).dy, center.dy);
      }
      await tester.pumpAndSettle();
      expect(find.byType(PreviewScreen), findsNothing);
      expect(tester.getRect(source), destination);
    }
    await tester.pumpWidget(const SizedBox());
    state.dispose();
  });
}
