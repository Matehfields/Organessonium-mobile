import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:organessonium/src/app.dart';
import 'package:organessonium/src/models/app_settings.dart';
import 'package:organessonium/src/models/organessonium_file.dart';
import 'package:organessonium/src/models/transfer_task.dart';
import 'package:organessonium/src/services/preview_load_coordinator.dart';
import 'package:organessonium/src/state/app_state.dart';
import 'package:organessonium/src/theme/app_theme.dart';
import 'package:organessonium/src/ui/favorites/favorites_screen.dart';
import 'package:organessonium/src/ui/files/files_home_screen.dart';
import 'package:organessonium/src/ui/shell/organessonium_shell.dart';
import 'package:organessonium/src/ui/widgets/file_item_card.dart';
import 'package:organessonium/src/ui/widgets/file_thumbnail.dart';

void main() {
  testWidgets('notifies only the affected state observations', (tester) async {
    final state = _LibraryFixture();
    addTearDown(state.dispose);
    final rebuilt = <AppAspect>[];
    const observed = [
      AppAspect.identity,
      AppAspect.navigation,
      AppAspect.library,
      AppAspect.librarySummary,
      AppAspect.transfers,
      AppAspect.favorites,
      AppAspect.backupStatus,
      AppAspect.settings,
      AppAspect.language,
      AppAspect.previews,
    ];
    await tester.pumpWidget(
      AppScope(
        notifier: state,
        child: Column(
          children: [
            for (final aspect in observed)
              Builder(
                builder: (context) {
                  AppScope.watch(context, aspect);
                  rebuilt.add(aspect);
                  return const SizedBox.shrink();
                },
              ),
          ],
        ),
      ),
    );

    Future<void> verify(VoidCallback change, Set<AppAspect> expected) async {
      rebuilt.clear();
      change();
      await tester.pump();
      expect(rebuilt, unorderedEquals(expected));
    }

    await verify(() => state.advanceTransfer(0.75), {AppAspect.transfers});
    await verify(() => state.advanceBackup(0.8), {AppAspect.backupStatus});
    await verify(() => state.setQuery('Photo 01'), {AppAspect.library});
    await verify(() => state.openFolder(state.files.first), {
      AppAspect.navigation,
      AppAspect.library,
    });
    await verify(() => state.replaceFavorite('Updated.png'), {
      AppAspect.favorites,
    });
    await verify(state.switchAppearance, {
      AppAspect.settings,
      AppAspect.language,
    });
    await verify(state.pulse, {});

    await tester.pumpWidget(const SizedBox.shrink());
    expect(state.observed, isFalse);
  });

  testWidgets('progress and selection keep the file cards and previews alive', (
    tester,
  ) async {
    _phone(tester);
    final state = _LibraryFixture();
    addTearDown(state.dispose);
    final rebuilt = <Type, int>{};
    final previousHook = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, builtOnce) {
      if (!builtOnce) return;
      rebuilt.update(
        element.widget.runtimeType,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
    };
    addTearDown(() => debugOnRebuildDirtyWidget = previousHook);

    await tester.pumpWidget(
      AppScope(
        notifier: state,
        child: MaterialApp(
          theme: AppTheme.dark(),
          home: const OrganessoniumShell(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(FileItemCard), findsWidgets);

    rebuilt.clear();
    for (var tick = 1; tick <= 10; tick++) {
      state.advanceTransfer(tick / 20);
      await tester.pump(const Duration(milliseconds: 16));
    }
    for (final widget in [
      OrganessoniumShell,
      FilesHomeScreen,
      FileItemCard,
      FileThumbnail,
    ]) {
      expect(rebuilt[widget] ?? 0, 0, reason: widget.toString());
    }

    final first = _card('photo-0');
    final second = _card('photo-1');
    rebuilt.clear();
    state.thumbnail.complete('assets/images/empty_files.png');
    for (var attempt = 0; attempt < 20; attempt++) {
      await tester.pump(const Duration(milliseconds: 20));
      if (tester
          .widgetList<RawImage>(
            find.descendant(of: first, matching: find.byType(RawImage)),
          )
          .any((widget) => widget.image != null)) {
        break;
      }
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
    }
    expect(
      tester
          .widgetList<RawImage>(
            find.descendant(of: first, matching: find.byType(RawImage)),
          )
          .any((widget) => widget.image != null),
      isTrue,
    );
    expect(rebuilt[FileItemCard] ?? 0, 0);
    expect(rebuilt[FileThumbnail] ?? 0, 0);

    rebuilt.clear();
    await tester.longPress(first);
    await tester.pumpAndSettle();
    await tester.tap(second);
    await tester.pumpAndSettle();
    expect(rebuilt[FileItemCard] ?? 0, 0);
    expect(rebuilt[FileThumbnail] ?? 0, 0);
    expect(
      find.descendant(of: second, matching: find.byIcon(Icons.check)),
      findsOneWidget,
    );

    final scroll = find
        .descendant(
          of: find.byType(FilesHomeScreen),
          matching: find.byType(Scrollable),
        )
        .first;
    await tester.drag(scroll, const Offset(0, -180));
    await tester.pumpAndSettle();
    final position = tester.state<ScrollableState>(scroll).position.pixels;
    expect(position, greaterThan(0));
    state.renameFixture();
    await tester.pumpAndSettle();
    expect(tester.state<ScrollableState>(scroll).position.pixels, position);
    expect(tester.widget<FileItemCard>(second).selected, isTrue);
    expect(find.text('Photo 01 renamed.png'), findsOneWidget);
  });

  testWidgets('favorites, search, transfer progress and appearance stay live', (
    tester,
  ) async {
    _phone(tester);
    final state = _LibraryFixture();
    addTearDown(state.dispose);
    await tester.pumpWidget(
      AppScope(notifier: state, child: const OrganessoniumApp()),
    );
    await tester.pumpAndSettle();

    state.switchAppearance();
    await tester.pumpAndSettle();
    expect(find.text('Arquivos'), findsWidgets);
    final shell = tester.element(find.byType(OrganessoniumShell));
    expect(Theme.of(shell).brightness, Brightness.light);

    await tester.tap(find.text('Favoritos').last);
    await tester.pumpAndSettle();
    expect(find.text('Initial favorite.png').hitTestable(), findsOneWidget);
    List<OrganessoniumFile> visibleFavorites() => tester
        .state<FavoritesScreenState>(find.byType(FavoritesScreen))
        .visibleItems;
    final initialFavorites = visibleFavorites();
    state.replaceFavorite('Updated favorite.png');
    await tester.pumpAndSettle();
    expect(find.text('Updated favorite.png').hitTestable(), findsOneWidget);
    final updatedFavorites = visibleFavorites();
    expect(updatedFavorites, isNot(same(initialFavorites)));

    await tester.tap(find.text('Transferências').last);
    await tester.pumpAndSettle();
    state.advanceTransfer(0.75);
    await tester.pump();
    expect(find.textContaining('75%').hitTestable(), findsOneWidget);

    await tester.tap(find.text('Favoritos').last);
    await tester.pumpAndSettle();
    expect(find.text('Updated favorite.png').hitTestable(), findsOneWidget);
    expect(visibleFavorites(), same(updatedFavorites));

    await tester.tap(find.text('Arquivos').last);
    await tester.pumpAndSettle();
    state.setQuery('Photo 01');
    await tester.pumpAndSettle();
    expect(_card('photo-1').hitTestable(), findsOneWidget);
    expect(_card('photo-0').hitTestable(), findsNothing);
  });
}

Finder _card(String id) => find.byWidgetPredicate(
  (widget) => widget is FileItemCard && widget.file.id == id,
);

void _phone(WidgetTester tester) {
  tester.view.physicalSize = const Size(430, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

class _LibraryFixture extends AppState {
  _LibraryFixture() {
    enterDemoMode(
      fixtureFiles: [
        OrganessoniumFile.folder('Folder', '/'),
        for (var index = 0; index < 24; index++)
          _photo(
            'photo-$index',
            'Photo ${index.toString().padLeft(2, '0')}.png',
          ),
        _photo('nested', 'Nested.png').copyWith(path: '/Folder'),
      ],
    );
  }

  final thumbnail = Completer<String?>();
  final _previews = PreviewLoadCoordinator();
  final _tasks = [
    TransferTask.create(
      id: 'sample-transfer',
      title: 'Download de teste',
      direction: TransferDirection.download,
      sizeBytes: 1024,
    ).copyWith(status: TransferStatus.active, progress: 0.25),
  ];
  AppSettings _appearance = const AppSettings(
    language: 'en',
    themeMode: 'dark',
  );
  int _revision = 0;
  double _backup = 0;
  String _favorite = 'Initial favorite.png';

  bool get observed => hasListeners;

  @override
  bool get initialized => true;
  @override
  bool get startupLoading => false;
  @override
  AppSettings get settings => _appearance;
  @override
  ThemeMode get themeMode =>
      settings.themeMode == 'light' ? ThemeMode.light : ThemeMode.dark;
  @override
  List<TransferTask> get transfers => _tasks;
  @override
  bool get hasActiveTransfers => true;
  @override
  int get favoritesRevision => _revision;
  @override
  double get backupProgress => _backup;

  @override
  Future<List<OrganessoniumFile>> loadFavoriteSerial({
    bool refresh = false,
  }) async => [_photo('favorite', _favorite).copyWith(favorite: true)];

  @override
  PreviewLoadHandle requestThumbnail(
    OrganessoniumFile file, {
    PreviewLoadPriority priority = PreviewLoadPriority.distant,
    double order = double.maxFinite,
    bool allowLocalSource = false,
    bool allowOriginalDownload = true,
  }) => file.id == 'photo-0'
      ? _previews.request(
          key: file.id,
          priority: priority,
          order: order,
          localLookup: () => thumbnail.future,
          remoteLoad: (_) async => null,
        )
      : PreviewLoadHandle.completed();

  void pulse() => notifyListeners();

  void advanceTransfer(double progress) {
    _tasks[0] = _tasks.single.copyWith(progress: progress);
    notifyListeners();
  }

  void advanceBackup(double progress) {
    _backup = progress;
    notifyListeners();
  }

  void switchAppearance() {
    _appearance = _appearance.copyWith(language: 'pt-BR', themeMode: 'light');
    notifyListeners();
  }

  void replaceFavorite(String name) {
    _favorite = name;
    _revision++;
    notifyListeners();
  }

  void renameFixture() => enterDemoMode(
    fixtureFiles: [
      for (final file in files)
        file.id == 'photo-1'
            ? file.copyWith(name: 'Photo 01 renamed.png')
            : file,
    ],
  );

  @override
  void dispose() {
    if (!thumbnail.isCompleted) thumbnail.complete(null);
    unawaited(_previews.dispose());
    super.dispose();
  }
}

OrganessoniumFile _photo(String id, String name) => OrganessoniumFile(
  id: id,
  name: name,
  threadId: 'mock_$id',
  namesMessageId: '',
  path: '/',
  type: OrganessoniumEntryType.file,
  sizeBytes: 100,
  uploadedAt: DateTime.utc(2026),
  mimeType: 'image/png',
);
