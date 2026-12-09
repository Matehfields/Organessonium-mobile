import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollCacheExtent;
import 'package:flutter_test/flutter_test.dart';
import 'package:organessonium/src/app.dart';
import 'package:organessonium/src/models/organessonium_file.dart';
import 'package:organessonium/src/services/performance_manager.dart';
import 'package:organessonium/src/services/preview_load_coordinator.dart';
import 'package:organessonium/src/state/app_state.dart';
import 'package:organessonium/src/ui/widgets/file_thumbnail.dart';
import 'package:organessonium/src/ui/widgets/opening_logo_target.dart';

void main() {
  testWidgets('variable rows reveal a thumbnail during a held vertical drag', (
    tester,
  ) async {
    _viewport(tester);
    final answer = Completer<String?>();
    final state = _Fixture(
      local: (_) => Future.value(null),
      remote: (file) => file.id == 'row-4' ? answer.future : Future.value(null),
    );
    addTearDown(state.dispose);
    await tester.pumpWidget(
      _app(
        state,
        ListView.builder(
          itemCount: 30,
          scrollCacheExtent: const ScrollCacheExtent.pixels(250),
          itemBuilder: (context, index) => SizedBox(
            height: index.isEven ? 100 : 60,
            child: Center(child: _thumbnail(_file('row-$index'))),
          ),
        ),
      ),
    );
    expect(state.requests, isNot(contains('row-4')));

    final drag = await tester.startGesture(const Offset(140, 240));
    await drag.moveBy(const Offset(0, -155));
    await tester.pump();
    expect(state.requests, contains('row-4'));
    answer.complete('assets/images/empty_files.png');
    await _image(tester, 'row-4');
    expect(
      const Rect.fromLTWH(
        0,
        0,
        300,
        300,
      ).contains(tester.getCenter(find.byKey(const ValueKey('row-4')))),
      isTrue,
    );

    await drag.moveBy(const Offset(0, 130));
    await tester.pump();
    await drag.moveBy(const Offset(0, -130));
    await tester.pump();
    expect(state.requests.where((id) => id == 'row-4'), hasLength(1));
    await drag.up();
  });

  testWidgets('an entering page paints its thumbnail while the swipe is held', (
    tester,
  ) async {
    _viewport(tester);
    final answer = Completer<String?>();
    final intro = Completer<void>();
    final state = _Fixture(local: (_) => answer.future);
    addTearDown(state.dispose);
    await tester.pumpWidget(
      _app(
        state,
        OpeningLogoFlightScope(
          active: true,
          targetKey: GlobalKey(),
          completion: intro.future,
          child: PageView(
            allowImplicitScrolling: true,
            children: [
              const SizedBox.expand(),
              ListView(
                children: [
                  SizedBox(
                    height: 100,
                    child: Center(child: _thumbnail(_file('incoming'))),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
    expect(state.requests, isEmpty);

    final drag = await tester.startGesture(const Offset(275, 165));
    await drag.moveBy(const Offset(-224, 0));
    await tester.pump();
    expect(state.requests, ['incoming']);
    answer.complete('assets/images/empty_files.png');
    await _image(tester, 'incoming');
    expect(
      const Rect.fromLTWH(
        0,
        0,
        300,
        300,
      ).contains(tester.getCenter(find.byKey(const ValueKey('incoming')))),
      isTrue,
    );
    expect(intro.isCompleted, isFalse);
    await drag.up();
    await tester.pumpAndSettle();
  });

  testWidgets('a revision replaces cached pixels from the same disk path', (
    tester,
  ) async {
    _viewport(tester, pixelRatio: 2);
    final directory = Directory.systemTemp.createTempSync(
      'thumbnail-revision-',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/thumb.png');
    final state = _Fixture(local: (_) async => file.path);
    addTearDown(state.dispose);
    final initial = _file('same').copyWith(versionId: 'first');

    await tester.runAsync(() => _writePng(file, 300, 900));
    await tester.pumpWidget(_app(state, Center(child: _thumbnail(initial))));
    final portrait = await _image(tester, 'same');
    expect((portrait.width, portrait.height), (84, 252));

    await tester.runAsync(() => _writePng(file, 900, 300));
    await tester.pumpWidget(
      _app(
        state,
        Center(child: _thumbnail(initial.copyWith(versionId: 'second'))),
      ),
    );
    final landscape = await _image(tester, 'same');
    expect((landscape.width, landscape.height), (252, 84));
    expect(state.requests, ['same', 'same']);
  });

  testWidgets('a visible thumbnail recovers after an offline failure', (
    tester,
  ) async {
    final state = _Fixture(
      offline: true,
      local: (_) async => null,
      remote: (_) async => throw StateError('Offline fixture'),
    );
    addTearDown(state.dispose);
    await tester.pumpWidget(_app(state, _thumbnail(_file('retry'))));
    await tester.pump(const Duration(milliseconds: 40));
    expect(find.byType(RawImage), findsNothing);
    expect(state.requests, ['retry']);

    state.reconnect((_) async => 'assets/images/empty_files.png');
    await _image(tester, 'retry');
    expect(state.requests, ['retry', 'retry']);
  });
}

void _viewport(WidgetTester tester, {double pixelRatio = 1}) {
  tester.view.devicePixelRatio = pixelRatio;
  tester.view.physicalSize = Size.square(300 * pixelRatio);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
}

Widget _app(_Fixture state, Widget body) => AppScope(
  notifier: state,
  child: MaterialApp(home: Scaffold(body: body)),
);

OrganessoniumFile _file(String id) => OrganessoniumFile(
  id: id,
  name: '$id.png',
  threadId: 'mock_payload',
  namesMessageId: '',
  path: '/',
  type: OrganessoniumEntryType.file,
  sizeBytes: 1,
  mimeType: 'image/png',
  uploadedAt: DateTime.utc(2026),
);

FileThumbnail _thumbnail(OrganessoniumFile file) =>
    FileThumbnail(key: ValueKey(file.id), file: file);

Future<ui.Image> _image(WidgetTester tester, String id) async {
  final finder = find.descendant(
    of: find.byKey(ValueKey(id)),
    matching: find.byType(RawImage),
  );
  for (var attempt = 0; attempt < 25; attempt++) {
    await tester.pump(const Duration(milliseconds: 20));
    for (final image in tester.widgetList<RawImage>(finder)) {
      if (image.image case final decoded?) return decoded;
    }
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 12)),
    );
  }
  throw TestFailure('No decoded thumbnail for $id');
}

Future<void> _writePng(File file, int width, int height) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const Color(0xFF3B729D), BlendMode.src);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  try {
    final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!;
    await file.writeAsBytes(
      bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
    );
  } finally {
    image.dispose();
    picture.dispose();
  }
}

typedef _Resolve = Future<String?> Function(OrganessoniumFile);

class _Fixture extends AppState {
  _Fixture({required this.local, this._remote, this._offline = false});

  final _Resolve local;
  _Resolve? _remote;
  bool _offline;
  final requests = <String>[];
  final _previews = PreviewLoadCoordinator(localConcurrency: 2);

  @override
  bool get offline => _offline;

  @override
  PerformanceProfile get performanceProfile =>
      PerformanceManager.profileForMode(PerformanceMode.standard);

  void reconnect(_Resolve remote) {
    _remote = remote;
    _offline = false;
    notifyListeners();
  }

  @override
  PreviewLoadHandle requestThumbnail(
    OrganessoniumFile file, {
    PreviewLoadPriority priority = PreviewLoadPriority.distant,
    double order = double.maxFinite,
    bool allowLocalSource = false,
    bool allowOriginalDownload = true,
  }) {
    requests.add(file.id);
    return _previews.request(
      key: '${file.id}:${file.versionId}',
      localLookup: () => local(file),
      remoteLoad: (_) async => _remote?.call(file),
      priority: priority,
      order: order,
    );
  }

  @override
  void dispose() {
    unawaited(_previews.dispose());
    super.dispose();
  }
}
