import 'dart:convert';
import 'dart:io';

// The picker interface supplies the same XFile bytes as the Android plugin.
// ignore: depend_on_referenced_packages
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:organessonium/src/app.dart';
import 'package:organessonium/src/models/organessonium_file.dart';
import 'package:organessonium/src/services/crypto/custom_encryption_key_manager.dart';
import 'package:organessonium/src/services/preview_load_coordinator.dart';
import 'package:organessonium/src/state/app_state.dart';
import 'package:organessonium/src/storage/secure_encryption_key_store.dart';
import 'package:organessonium/src/ui/widgets/file_thumbnail.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _RecoveryPicker extends FileSelectorPlatform {
  _RecoveryPicker(this.bytes);
  final Uint8List bytes;

  @override
  Future<XFile?> openFile({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async => XFile.fromData(bytes);
}

class _ThumbnailState extends AppState {
  _ThumbnailState(this.path);
  final String path;

  @override
  PreviewLoadHandle requestThumbnail(
    OrganessoniumFile file, {
    PreviewLoadPriority priority = PreviewLoadPriority.distant,
    double order = double.maxFinite,
    bool allowLocalSource = false,
    bool allowOriginalDownload = true,
  }) => PreviewLoadHandle.completed(encryptionKeyRevision == 0 ? null : path);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pathProvider = MethodChannel('plugins.flutter.io/path_provider');
  final vector =
      jsonDecode(
            File('test/fixtures/metadata-key-vector.json').readAsStringSync(),
          )
          as Map;
  late Directory directory;
  late FileSelectorPlatform previousPicker;
  late Uint8List recovery;

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
  });
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('key_import_regression_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, (_) async => directory.path);
    FlutterSecureStorage.setMockInitialValues({});
    previousPicker = FileSelectorPlatform.instance;
    recovery = base64.decode(vector['recovery'] as String).asUnmodifiableView();
    FileSelectorPlatform.instance = _RecoveryPicker(recovery);
  });
  tearDown(() async {
    FileSelectorPlatform.instance = previousPicker;
    final database = await openDatabase('${directory.path}/organessonium.db');
    await database.close();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProvider, null);
    await directory.delete(recursive: true);
  });

  test(
    'imports desktop OEK1 from immutable picker bytes while Custom is active',
    () async {
      final store = SecureEncryptionKeyStore();
      final manager = CustomEncryptionKeyManager(keyStore: store);
      final previousMaster = Uint8List.fromList(List.filled(32, 99));
      final previousId = CustomEncryptionKeyManager.calculateKeyId(
        previousMaster,
      );
      await store.writeKey(keyId: previousId, keyBytes: previousMaster);
      await store.setActiveKeyId(previousId);
      final state = AppState();
      addTearDown(state.dispose);
      await state.setFileEncryptionMode('custom');

      expect(await state.importCustomEncryptionKey(), isTrue);
      expect(await manager.resolveActiveKey(), List.generate(32, (i) => i));
      expect(await manager.resolveKey(previousId), previousMaster);
      expect(state.settings.fileEncryptionMode, 'custom');
      expect(state.encryptionKeyRevision, 1);
      expect(recovery, base64.decode(vector['recovery'] as String));
    },
  );

  test('rejects a damaged recovery without replacing the active key', () async {
    final manager = CustomEncryptionKeyManager(
      keyStore: SecureEncryptionKeyStore(),
    );
    await manager.importRecovery(recovery);
    final active = await manager.activeKeyId();
    final damaged = Uint8List.fromList(recovery)..[69] ^= 1;
    FileSelectorPlatform.instance = _RecoveryPicker(
      damaged.asUnmodifiableView(),
    );
    final state = AppState();
    addTearDown(state.dispose);

    await expectLater(
      state.importCustomEncryptionKey(),
      throwsA(isA<InvalidEncryptionRecoveryFileException>()),
    );
    expect(await manager.activeKeyId(), active);
    expect(state.encryptionKeyRevision, 0);
  });

  testWidgets('a visible thumbnail retries after importing the matching key', (
    tester,
  ) async {
    final image = File('${directory.path}/thumbnail.png');
    image.writeAsBytesSync(
      base64.decode(
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAusB9Wl6DsUAAAAASUVORK5CYII=',
      ),
    );
    final state = _ThumbnailState(image.path);
    final file = OrganessoniumFile(
      id: 'photo',
      name: 'photo.png',
      threadId: 'thread',
      namesMessageId: 'metadata',
      path: '/',
      type: OrganessoniumEntryType.file,
      sizeBytes: 10,
      uploadedAt: DateTime.utc(2026),
      mimeType: 'image/png',
    );
    await tester.pumpWidget(
      AppScope(
        notifier: state,
        child: MaterialApp(
          home: Scaffold(body: FileThumbnail(file: file)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsNothing);

    await tester.runAsync(state.importCustomEncryptionKey);
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    state.dispose();
  });
}
