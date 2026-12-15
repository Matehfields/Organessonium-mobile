import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:organessonium/src/app.dart';
import 'package:organessonium/src/models/organessonium_file.dart';
import 'package:organessonium/src/models/transfer_task.dart';
import 'package:organessonium/src/services/discord_storage_service.dart';
import 'package:organessonium/src/services/preview_load_coordinator.dart';
import 'package:organessonium/src/state/app_state.dart';
import 'package:organessonium/src/theme/app_theme.dart';
import 'package:organessonium/src/ui/preview/preview_image_return.dart';
import 'package:organessonium/src/ui/preview/preview_screen.dart';
import 'package:organessonium/src/ui/transfers/transfers_screen.dart';

void main() {
  testWidgets('a photo opens from and returns to the selected transfer card', (
    tester,
  ) async {
    final state = _PendingTransferPhotoState();
    state.entries.removeAt(0);
    final photo = state.entries.single.resultFile!;
    state.entries.add(
      TransferTask.create(
        id: 'repeat',
        title: 'Second transfer',
        direction: TransferDirection.upload,
        resultFile: photo,
      ).copyWith(status: TransferStatus.done, progress: 1),
    );
    addTearDown(state.dispose);
    addTearDown(state.previews.dispose);
    await tester.binding.setSurfaceSize(const Size(360, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      AppScope(
        notifier: state,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: const Scaffold(body: TransfersScreen()),
        ),
      ),
    );
    final selected = find.byKey(const ValueKey('repeat'));
    final selectedImage = find.descendant(
      of: selected,
      matching: find.byType(RawImage),
    );
    for (
      var attempt = 0;
      attempt < 30 && selectedImage.evaluate().isEmpty;
      attempt++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    final thumbnail = tester.widget<RawImage>(selectedImage).image!;
    final opening = find.byWidgetPredicate(
      (widget) =>
          widget is CustomPaint && widget.painter is PreviewImageFlightPainter,
    );
    PreviewImageFlightPainter flight() =>
        tester.widget<CustomPaint>(opening).painter!
            as PreviewImageFlightPainter;

    await tester.tap(find.text('Second transfer'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 35));
    expect(flight().image?.isCloneOf(thumbnail), isTrue);
    expect(flight().geometry.clip.center.dx, greaterThan(180));
    await tester.pumpAndSettle();
    final fallback = find.descendant(
      of: find.byType(PreviewScreen),
      matching: find.byType(RawImage),
    );
    expect(
      tester.widget<RawImage>(fallback).image!.isCloneOf(thumbnail),
      isTrue,
    );
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.binding.handlePopRoute();
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(flight().card!.bounds.center.dx, greaterThan(180));
    double opacityFor(Finder card) => tester
        .widget<Opacity>(
          find.descendant(of: card, matching: find.byType(Opacity)).first,
        )
        .opacity;
    expect(opacityFor(selected), 0);
    expect(opacityFor(find.byKey(const ValueKey('download'))), 1);
    await tester.pumpAndSettle();
    expect(find.byType(PreviewScreen), findsNothing);
    expect(opacityFor(selected), 1);
  });

  testWidgets('empty transfers show the illustration at phone sizes', (
    tester,
  ) async {
    final state = _TransferPreviewState()..entries.clear();
    addTearDown(state.dispose);
    addTearDown(state.previews.dispose);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final size in const [Size(360, 640), Size(740, 360)]) {
      await tester.binding.setSurfaceSize(size);
      await tester.pumpWidget(
        AppScope(
          notifier: state,
          child: const MaterialApp(home: Scaffold(body: TransfersScreen())),
        ),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.text('No transfers'), findsOneWidget);
      expect(find.byType(Image), findsOneWidget);
    }
  });

  testWidgets(
    'recovery offers Resume without removing Cancel from the existing card',
    (tester) async {
      final state = _ResumablePreviewState();
      state.entries.removeAt(1);
      state.entries[0] = state.entries[0].copyWith(
        status: TransferStatus.queued,
        message: 'Interrupted after confirmed chunks',
      );
      addTearDown(state.dispose);
      addTearDown(state.previews.dispose);
      await tester.pumpWidget(
        AppScope(
          notifier: state,
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: const Scaffold(body: TransfersScreen()),
          ),
        ),
      );
      expect(find.byIcon(Icons.play_arrow), findsOneWidget);
      expect(find.byIcon(Icons.close), findsOneWidget);
      await tester.tap(find.byIcon(Icons.play_arrow));
      await tester.pump();
      expect(state.resumeCalls, 1);
      expect(find.text('1.0 KB of 2.0 KB sent'), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow), findsNothing);
      expect(find.byIcon(Icons.close), findsOneWidget);
    },
  );
  testWidgets('keeps transfer progress in place and shows retry time once', (
    tester,
  ) async {
    final state = _TransferPreviewState();
    state.entries.removeAt(1);
    addTearDown(state.dispose);
    addTearDown(state.previews.dispose);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);

    await tester.pumpWidget(
      AppScope(
        notifier: state,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: const Scaffold(body: TransfersScreen()),
        ),
      ),
    );

    for (final size in const [Size(360, 800), Size(800, 360)]) {
      tester.view.physicalSize = size;
      state.entries[0] = state.entries[0].copyWith(
        message: 'Uploading part 1/1',
        clearRetry: true,
      );
      state.notifyListeners();
      await tester.pump();
      final center = tester.getCenter(find.byType(CircularProgressIndicator));

      for (final stage in const [
        'Uploading thumbnail to Discord',
        'Generating 480p video preview\nPreparing encrypted parts',
        'Publishing metadata',
      ]) {
        state.entries[0] = state.entries[0].copyWith(message: stage);
        state.notifyListeners();
        await tester.pump();
        expect(find.text(stage), findsNothing);
        expect(find.text('1.0 KB of 2.0 KB sent'), findsOneWidget);
        expect(
          tester.getCenter(find.byType(CircularProgressIndicator)),
          center,
        );
      }

      state.entries[0] = state.entries[0].copyWith(
        message: 'Discord rate limit.\nRetrying in 90s',
      );
      state.setUploadRetry(DateTime.now().add(const Duration(seconds: 90)));
      await tester.pump();
      expect(tester.getCenter(find.byIcon(Symbols.schedule_rounded)), center);
      expect(
        find.text('Waiting for Discord · Resuming in 90s'),
        findsOneWidget,
      );
      expect(find.text('1.0 KB of 2.0 KB sent'), findsOneWidget);
      expect(find.textContaining('Retrying in'), findsNothing);

      state.entries[0] = state.entries[0].copyWith(
        message: 'Publishing metadata',
      );
      state.setUploadRetry(null);
      await tester.pump();
      expect(tester.getCenter(find.byType(CircularProgressIndicator)), center);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets(
    'uses detailed transfer cards in a responsive grid and preserves previews on rotation',
    (tester) async {
      final state = _TransferPreviewState();
      addTearDown(state.dispose);
      addTearDown(state.previews.dispose);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 800);

      await tester.pumpWidget(
        AppScope(
          notifier: state,
          child: MaterialApp(
            theme: AppTheme.dark(),
            home: const Scaffold(body: TransfersScreen()),
          ),
        ),
      );

      for (final size in const [
        Size(360, 800),
        Size(800, 360),
        Size(360, 800),
      ]) {
        tester.view.physicalSize = size;
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));
        for (var attempt = 0; attempt < 20; attempt++) {
          final images = tester.widgetList<RawImage>(find.byType(RawImage));
          if (images.any((image) => image.image != null)) break;
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 20));
        }

        expect(find.byKey(const ValueKey('upload')), findsOneWidget);
        expect(find.byKey(const ValueKey('download')), findsOneWidget);
        expect(find.byType(Card), findsNWidgets(2));
        for (final card in tester.widgetList<Card>(find.byType(Card))) {
          expect(card.shape, isNull);
          expect(card.color, isNull);
        }
        expect(
          tester
              .widget<CircularProgressIndicator>(
                find.byType(CircularProgressIndicator),
              )
              .value,
          0.5,
        );
        expect(find.text('1.0 KB of 2.0 KB sent'), findsOneWidget);
        expect(find.byType(SliverGrid), findsOneWidget);
        expect(
          tester.getTopLeft(find.byKey(const ValueKey('upload'))).dy,
          tester.getTopLeft(find.byKey(const ValueKey('download'))).dy,
        );
        if (size.width < size.height) {
          final cardSize = tester.getSize(find.byKey(const ValueKey('upload')));
          expect(cardSize.height, greaterThan(cardSize.width));
        }
        expect(
          tester
              .widgetList<RawImage>(find.byType(RawImage))
              .any((image) => image.image != null),
          isTrue,
        );
        expect(tester.takeException(), isNull);
      }

      expect(find.byType(GridView), findsNothing);
      expect(
        find.byKey(const ValueKey('transfers-scroll-view')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('cancel-all-transfers')),
        findsOneWidget,
      );
      state.setUploadRetry(DateTime.now().add(const Duration(seconds: 2)));
      await tester.pump();
      expect(find.byIcon(Symbols.schedule_rounded), findsOneWidget);
      expect(find.text('Waiting for Discord · Resuming in 2s'), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      state.setUploadRetry(null);
      await tester.pump();
      expect(find.byIcon(Symbols.schedule_rounded), findsNothing);
      expect(find.text('1.0 KB of 2.0 KB sent'), findsOneWidget);
      state.entries.addAll(
        List.generate(
          10,
          (index) => TransferTask.create(
            id: 'queued-$index',
            title: 'Queued $index',
            direction: TransferDirection.download,
          ),
        ),
      );
      state.notifyListeners();
      await tester.pump();
      final scroll = find.byKey(const ValueKey('transfers-scroll-view'));
      await tester.drag(scroll, const Offset(0, -240));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('clear-transfer-history')).hitTestable(),
        findsNothing,
      );
      expect(find.byType(Card).hitTestable(), findsWidgets);
      await tester.drag(scroll, const Offset(0, 600));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('cancel-all-transfers')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('confirm-cancel-all-transfers')),
      );
      await tester.pumpAndSettle();
      expect(
        state.entries.where((task) => task.status == TransferStatus.canceled),
        hasLength(11),
      );
      expect(
        state.entries.singleWhere((task) => task.id == 'download').status,
        TransferStatus.done,
      );
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(find.byKey(const ValueKey('cancel-all-transfers')), findsNothing);
    },
  );
}

class _TransferPreviewState extends AppState {
  final previews = PreviewLoadCoordinator();

  @override
  List<TransferTask> get transfers => entries;

  final List<TransferTask> entries = [
    TransferTask.create(
          id: 'upload',
          title: 'Sending.jpg',
          direction: TransferDirection.upload,
          sizeBytes: 2048,
        )
        .copyWith(
          status: TransferStatus.active,
          progress: 0.5,
          sizeBytes: 2048,
          message: 'Encrypting part 1/2',
        )
        .copyWith(transferredBytes: 1024),
    TransferTask.create(
      id: 'download',
      title: 'Received.png',
      direction: TransferDirection.download,
      resultFile: OrganessoniumFile(
        id: 'image',
        name: 'Received.png',
        threadId: 'image-thread',
        namesMessageId: 'image-metadata',
        path: '/',
        type: OrganessoniumEntryType.file,
        sizeBytes: 2048,
        uploadedAt: DateTime(2026),
        mimeType: 'image/png',
        previewMessageId: 'thumbnail',
      ),
    ).copyWith(status: TransferStatus.done, progress: 1),
  ];

  void setUploadRetry(DateTime? retryAt) {
    entries[0] = entries[0].copyWith(
      retryAt: retryAt,
      clearRetry: retryAt == null,
    );
    notifyListeners();
  }

  @override
  void cancelTransfer(String id) {
    final index = entries.indexWhere((task) => task.id == id);
    entries[index] = entries[index].copyWith(status: TransferStatus.canceled);
    notifyListeners();
  }

  @override
  PreviewLoadHandle requestThumbnail(
    OrganessoniumFile file, {
    PreviewLoadPriority priority = PreviewLoadPriority.distant,
    double order = double.maxFinite,
    bool allowLocalSource = false,
    bool allowOriginalDownload = true,
  }) => previews.request(
    key: file.id,
    localLookup: () async => File('assets/images/logo.png').absolute.path,
    remoteLoad: (_) async => null,
    priority: priority,
    order: order,
  );
}

class _ResumablePreviewState extends _TransferPreviewState {
  int resumeCalls = 0;
  @override
  bool canResumeTransfer(String id) => id == 'upload' && resumeCalls == 0;
  @override
  Future<void> resumeTransfer(String id) async {
    resumeCalls++;
    entries[0] = entries[0].copyWith(
      status: TransferStatus.active,
      message: 'Resumed existing chunks',
    );
    notifyListeners();
  }
}

class _PendingTransferPhotoState extends _TransferPreviewState {
  final original = Completer<String>();

  @override
  Future<String> ensurePreviewCached(
    OrganessoniumFile file, {
    TransferProgress? onProgress,
    CancelToken? cancelToken,
    int? maxDownloadBytes,
  }) => original.future;
}
