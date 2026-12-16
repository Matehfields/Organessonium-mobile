import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:dio/dio.dart';
import 'package:material_loading_indicator/loading_indicator.dart';
import 'package:photo_view/photo_view.dart';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:organessonium/src/app.dart';
import 'package:organessonium/src/models/organessonium_file.dart';
import 'package:organessonium/src/services/discord_storage_service.dart';
import 'package:organessonium/src/services/preview_load_coordinator.dart';
import 'package:organessonium/src/state/app_state.dart';
import 'package:organessonium/src/ui/widgets/file_item_card.dart';
import 'package:organessonium/src/ui/preview/preview_screen.dart';
import 'package:organessonium/src/ui/preview/video_preview.dart';
import 'package:video_player/video_player.dart';

class _PendingPreviewState extends AppState {
  _PendingPreviewState(this.thumbnailPath);
  final String thumbnailPath;
  bool requestedOriginal = false;

  @override
  PreviewLoadHandle requestThumbnail(
    OrganessoniumFile file, {
    PreviewLoadPriority priority = PreviewLoadPriority.distant,
    double order = double.maxFinite,
    bool allowLocalSource = false,
    bool allowOriginalDownload = true,
  }) => PreviewLoadHandle.completed(thumbnailPath);

  final Completer<String> download = Completer<String>();
  TransferProgress? reportProgress;

  @override
  Future<String> ensurePreviewCached(
    OrganessoniumFile file, {
    TransferProgress? onProgress,
    CancelToken? cancelToken,
    int? maxDownloadBytes,
  }) {
    requestedOriginal = true;
    reportProgress = onProgress;
    return download.future;
  }
}

class _PendingFileDetails extends AppState {
  final details = Completer<OrganessoniumFile>();

  @override
  Future<OrganessoniumFile> loadEntryDetails(OrganessoniumFile entry) =>
      details.future;
}

void main() {
  testWidgets('video timeline paints a contrasting vertical position marker', (
    tester,
  ) async {
    final controller = VideoPlayerController.asset('timeline-test.mp4')
      ..value = const VideoPlayerValue(
        duration: Duration(seconds: 50),
        position: Duration(seconds: 25),
        size: Size(1280, 720),
        isInitialized: true,
      );
    addTearDown(controller.dispose);
    const frame = ValueKey('video controls frame');
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(
          backgroundColor: Colors.black,
          body: RepaintBoundary(
            key: frame,
            child: VideoPreview(
              controller: controller,
              play: () async {},
              showControls: true,
              onControlsVisibilityChanged: (_) {},
              onPageScrollLockChanged: (_) {},
              errorBuilder: (error) => Text('$error'),
            ),
          ),
        ),
      ),
    );
    expect(find.text('0:25 / 0:50'), findsOneWidget);
    final slider = tester.getRect(find.byType(Slider));
    final boundaryFinder = find.byKey(frame);
    final origin = tester.getTopLeft(boundaryFinder);
    final center = slider.center - origin;
    final boundary = tester.renderObject<RenderRepaintBoundary>(boundaryFinder);
    await tester.runAsync(() async {
      final image = await boundary.toImage();
      try {
        final pixels = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        int colorAt(Offset point) => pixels.getUint32(
          4 * (point.dy.floor() * image.width + point.dx.floor()),
        );
        expect(colorAt(center.translate(0, -10)), 0xffffffff);
        expect(colorAt(center.translate(0, 10)), 0xffffffff);
        expect(colorAt(center.translate(5, 0)) >> 8, 0);
      } finally {
        image.dispose();
      }
    });
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('fallback preview shimmers in the size field until it loads', (
    tester,
  ) async {
    final state = _PendingFileDetails();
    addTearDown(state.dispose);
    final file = OrganessoniumFile(
      id: 'archive',
      name: 'files.zip',
      threadId: 'thread',
      namesMessageId: 'message',
      path: '/',
      type: OrganessoniumEntryType.file,
      sizeBytes: 0,
      uploadedAt: DateTime.utc(2026),
    );
    await tester.pumpWidget(
      AppScope(
        notifier: state,
        child: MaterialApp(home: PreviewScreen(file: file)),
      ),
    );
    const label = 'Loading file size...';
    final placeholder = find.byWidgetPredicate(
      (widget) => widget is Semantics && widget.properties.label == label,
    );
    final box = find.descendant(
      of: placeholder,
      matching: find.byType(DecoratedBox),
    );
    expect(box, findsOneWidget);
    expect(find.byType(LoadingIndicator), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text(label), findsNothing);
    expect(find.text('0 B'), findsNothing);
    final before = tester.widget<DecoratedBox>(box).decoration;
    await tester.pump(const Duration(milliseconds: 450));
    expect(tester.widget<DecoratedBox>(box).decoration, isNot(before));
    state.details.complete(file.copyWith(sizeBytes: 8192));
    await tester.pump();
    expect(find.text('8.0 KB'), findsOneWidget);
    expect(placeholder, findsNothing);
  });

  testWidgets(
    'photo slides in with its cached thumbnail until the original decodes',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('preview_opening_');
      final miniature = File('${directory.path}/photo.png');
      miniature.writeAsBytesSync(
        base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAABIAAAAgCAIAAACQHr+mAAAACXBIWXMAAAABAAAAAQBPJcTWAAAAH0lEQVR4nGP8y0AOYCFL16i2UW2j2ka1jWob1UYnbQCC2wF7OHfV2gAAAABJRU5ErkJggg==',
        ),
      );
      final state = _PendingPreviewState(miniature.path);
      addTearDown(() {
        state.dispose();
        directory.deleteSync(recursive: true);
      });
      final file = OrganessoniumFile(
        id: 'image',
        name: 'photo.png',
        threadId: '',
        namesMessageId: '',
        path: '/',
        type: OrganessoniumEntryType.file,
        sizeBytes: 1024,
        uploadedAt: DateTime.utc(2026),
        mimeType: 'image/png',
      );
      await tester.pumpWidget(
        AppScope(
          notifier: state,
          child: MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.topLeft,
                child: SizedBox(
                  width: 160,
                  height: 190,
                  child: Builder(
                    builder: (context) => FileItemCard(
                      file: file,
                      onOpen: () =>
                          Navigator.of(context).push(previewRoute(file: file)),
                      onMore: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      final photo = find.byType(RawImage);
      for (var frame = 0; frame < 30 && photo.evaluate().isEmpty; frame++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 16));
      }
      final thumb = tester.widget<RawImage>(photo).image!;
      await tester.tap(find.text(file.name));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 90));
      final preview = find.byType(PreviewScreen);
      expect(tester.getTopLeft(preview).dx, isPositive);
      final back = find.byIcon(Icons.arrow_back);
      expect(tester.getBottomRight(back).dy, lessThanOrEqualTo(0));
      expect(
        tester.getRect(preview).height,
        tester.view.physicalSize.height / tester.view.devicePixelRatio,
      );
      final previewPhoto = find.descendant(of: preview, matching: photo);
      expect(
        tester.widget<RawImage>(previewPhoto).image!.isCloneOf(thumb),
        isTrue,
      );
      expect(state.requestedOriginal, isTrue);
      expect(state.reportProgress, isNull);

      await tester.pump(const Duration(milliseconds: 370));
      await tester.pump();
      expect(tester.getTopLeft(preview).dx, closeTo(0, 0.01));
      final startY = tester.getTopLeft(back).dy;
      expect(startY, isNegative);
      await tester.pump(const Duration(milliseconds: 60));
      expect(tester.getTopLeft(back).dy, greaterThan(startY));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(back).dy, isPositive);
      expect(
        tester.widget<RawImage>(previewPhoto).image!.isCloneOf(thumb),
        isTrue,
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byType(LoadingIndicator), findsNothing);

      state.download.complete(File('assets/images/logo.png').absolute.path);
      final decodedPhoto = find.descendant(
        of: find.byType(PhotoView),
        matching: photo,
      );
      for (var frame = 0; frame < 30; frame++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 16));
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.byType(LoadingIndicator), findsNothing);
        if (decodedPhoto.evaluate().isNotEmpty &&
            tester.widget<RawImage>(decodedPhoto).image != null) {
          break;
        }
      }
      expect(
        tester.widget<RawImage>(decodedPhoto).image!.width,
        greaterThan(thumb.width),
      );
      await tester.pumpAndSettle();
      final fade = find.ancestor(
        of: previewPhoto.last,
        matching: find.byType(AnimatedOpacity),
      );
      expect(tester.widget<AnimatedOpacity>(fade.first).opacity, 0);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );
}
