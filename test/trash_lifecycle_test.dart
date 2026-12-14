import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:organessonium/src/app.dart';
import 'package:organessonium/src/models/app_failure.dart';
import 'package:organessonium/src/models/app_settings.dart';
import 'package:organessonium/src/models/folder_index.dart';
import 'package:organessonium/src/models/folder_serial.dart';
import 'package:organessonium/src/models/metadata_entry.dart';
import 'package:organessonium/src/models/organessonium_file.dart';
import 'package:organessonium/src/repositories/folder_serial_repository.dart';
import 'package:organessonium/src/services/discord_rest_storage_service.dart';
import 'package:organessonium/src/services/metadata_service.dart';
import 'package:organessonium/src/services/crypto/metadata_codec.dart';
import 'package:organessonium/src/services/crypto/serial_metadata_transport.dart';
import 'package:organessonium/src/services/debug_log_service.dart';
import 'package:organessonium/src/services/serial_index_service.dart';
import 'package:organessonium/src/services/trash_service.dart';
import 'package:organessonium/src/state/app_state.dart';
import 'package:organessonium/src/storage/shared_storage_local_store.dart';
import 'package:organessonium/src/theme/app_theme.dart';
import 'package:organessonium/src/ui/trash/trash_screen.dart';
import 'package:organessonium/src/ui/widgets/file_item_card.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'support/shared_storage_server.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late _Discord adapter;
  late MemorySharedStore local;
  late DiscordRestStorageService discord;
  late FolderSerialRepository repository;
  late SerialIndexService index;
  late TrashService trash;

  Matcher failure(AppFailureCode code) => isA<LocalizedStateError>().having(
    (error) => error.failure.code,
    'failure code',
    code,
  );

  DiscordRestStorageService connect({
    String? token,
    SharedStorageLocalStore? store,
  }) {
    final dio = Dio(BaseOptions(baseUrl: 'https://discord.test/'))
      ..httpClientAdapter = adapter;
    return DiscordRestStorageService(
      AppSettings(
        botToken: token ?? 'test-${directory.path}',
        guildId: 'test-guild',
        namesChannelId: 'names',
        foldersForumId: 'folders',
        serialChannelId: 'serial',
      ),
      dio: dio,
      cdnDio: Dio()..httpClientAdapter = adapter,
      sharedStorageLocalStore: store ?? local,
    );
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('organessonium_trash_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          (_) async => directory.path,
        );
    adapter = _Discord();
    local = MemorySharedStore();
    discord = connect();
    repository = FolderSerialRepository(baseDirectory: directory);
    index = SerialIndexService(repository);
    trash = TrashService(discord, repository, index);
    for (final id in ['root', 'trash', 'photos']) {
      await index.reconcileFolder(
        folderId: id,
        parentFolderId: 'root',
        folderName: id,
        children: const [],
      );
    }
  });
  tearDown(() async {
    await DebugLogService.instance.flush();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('plugins.flutter.io/path_provider'),
          null,
        );
    await directory.delete(recursive: true);
  });

  test('unreadable child blocks permanent folder deletion', () async {
    final folder = adapter.addFolder('album', 'trash', 'Album');
    final child = adapter.addFile('legacy', folder.id);
    final message = adapter.messages[folder.threadId]![child.namesMessageId]!;
    final invalid = jsonDecode(message['content'] as String) as Map;
    invalid.remove('name');
    message['content'] = jsonEncode(invalid);

    await expectLater(discord.deleteEntry(folder), throwsStateError);

    expect(
      adapter.operations.where((request) => request.startsWith('DELETE')),
      isEmpty,
    );
    expect(adapter.messages['names'], contains('map-album'));
    expect(adapter.messages['thread-trash'], contains(folder.namesMessageId));
    expect(adapter.messages[folder.threadId], contains(child.namesMessageId));
  });

  test(
    'incomplete folder history keeps metadata, mapping and serial',
    () async {
      final folder = adapter.addFolder('protected', 'trash', 'Sensitive Album');
      final snapshot = await index.reconcileFolder(
        folderId: folder.id,
        parentFolderId: 'trash',
        folderName: folder.name,
        children: const [],
      );
      await discord.synchronizeTrashSerials({folder.id: snapshot.bytes});
      final remoteSerial =
          (await discord.loadFolderIndex())[folder.id]!.serialMessageId;
      expect(remoteSerial, isNotEmpty);
      adapter.operations.clear();

      for (final status in [403, 404, 429, 200]) {
        adapter.listFailure = (folder.threadId, status);
        await expectLater(
          discord.deleteEntry(folder),
          throwsA(failure(AppFailureCode.discordFolderDeletionUnverified)),
        );
      }
      expect(
        adapter.operations.where((request) => request.startsWith('DELETE')),
        isEmpty,
      );
      expect(adapter.messages['names'], contains('map-protected'));
      expect(adapter.messages['serial'], contains(remoteSerial));
      expect(adapter.messages['thread-trash'], contains(folder.namesMessageId));
      expect(adapter.messages[folder.threadId], contains(folder.threadId));
      final report = await DebugLogService.instance.reportText();
      expect(report, contains('trash.folder_delete.remote_unavailable'));
      expect(report, contains('"statusCode":429'));
      expect(report, isNot(contains('Sensitive Album')));
      expect(report, isNot(contains('thread-protected')));
      expect(report, isNot(contains(directory.path)));
    },
  );

  test(
    'a child published during empty verification blocks the unlink',
    () async {
      final folder = adapter.addFolder('racing', 'trash', 'Racing');
      adapter.afterList = (channel) {
        if (channel != folder.threadId) return;
        adapter.afterList = null;
        adapter.addFile('late-child', folder.id);
      };
      await expectLater(
        discord.deleteEntry(folder),
        throwsA(failure(AppFailureCode.discordFolderDeletionUnverified)),
      );
      expect(
        adapter.operations.where((request) => request.startsWith('DELETE')),
        isEmpty,
      );
      expect(adapter.messages['thread-trash'], contains(folder.namesMessageId));
      expect(adapter.messages[folder.threadId], contains('meta-late-child'));
    },
  );

  test('accepted source DELETE with lost response survives restart', () async {
    final file = adapter.addFile('interrupted', 'root');
    adapter.loseDeletionResponse = file.namesMessageId;
    Future<OrganessoniumFile> move(DiscordRestStorageService service) =>
        service.relocateTrashEntry(
          file,
          destinationFolderId: 'trash',
          destinationPath: '/@trash',
          restore: false,
        );

    await expectLater(
      move(discord),
      throwsA(failure(AppFailureCode.trashRelocationPending)),
    );
    expect(
      adapter.messages['thread-root'],
      isNot(contains(file.namesMessageId)),
    );
    final destination = adapter.messages['thread-trash']!;
    expect(destination, hasLength(1));
    final destinationId = destination.keys.single;

    adapter.forbiddenMessage = null;
    final restarted = connect();
    final untouched = adapter.operations.length;
    await connect(token: 'another-test-bot').recoverPendingTrashRelocations();
    expect(adapter.operations.length, untouched);
    await restarted.recoverPendingTrashRelocations();
    final recoveredTrash = TrashService(restarted, repository, index);
    final moved = (await recoveredTrash.relocate(file, restore: false)).entry;

    expect(moved.namesMessageId, destinationId);
    expect(destination.keys, [destinationId]);
    expect(
      adapter.operations.where(
        (request) => request == 'POST channels/thread-trash/messages',
      ),
      hasLength(1),
    );
    expect(
      adapter.operations,
      isNot(contains('DELETE channels/thread-trash/messages/$destinationId')),
    );
    expect((await adapter.metadata(moved))['desktopExtension'], {
      'preserve': true,
    });
  });

  test(
    'ordinary move recovers an accepted POST with one destination',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfiNoIsolate;
      final storeDirectory = Directory('${directory.path}/move-store');
      var store = SqliteSharedStorageLocalStore(directory: storeDirectory);
      addTearDown(() => store.close());
      final file = adapter.addFile('ordinary-move', 'root', favorite: true);
      final replacement = file.copyWith(
        parentFolderId: 'photos',
        path: '/photos',
        name: 'Moved and renamed.txt',
      );
      Future<OrganessoniumFile> move(DiscordRestStorageService service) =>
          service.replaceRegistryEntry(file, replacement);
      adapter.postTimeoutChannel = 'thread-photos';

      await expectLater(
        move(connect(store: store)),
        throwsA(failure(AppFailureCode.trashRelocationPending)),
      );
      expect(adapter.messages['thread-root'], contains(file.namesMessageId));
      final destination = adapter.messages['thread-photos']!;
      final destinationId = destination.keys.single;
      await store.close();
      store = SqliteSharedStorageLocalStore(directory: storeDirectory);

      final restarted = connect(store: store);
      await restarted.recoverPendingTrashRelocations();
      final moved = await move(restarted);
      expect(moved.namesMessageId, destinationId);
      expect(moved.path, '/photos');
      expect(moved.name, 'Moved and renamed.txt');
      expect(moved.favorite, isTrue);
      expect(moved.chunkMessageIds, file.chunkMessageIds);
      expect((await adapter.metadata(moved))['desktopExtension'], {
        'preserve': true,
      });
      expect(adapter.messages['thread-root'], isEmpty);
      expect(destination.keys, [destinationId]);
      expect(
        adapter.operations.where(
          (request) => request == 'POST channels/thread-photos/messages',
        ),
        hasLength(1),
      );
      expect(
        adapter.operations.where((request) => request.startsWith('DELETE')),
        ['DELETE channels/thread-root/messages/${file.namesMessageId}'],
      );
    },
  );

  test(
    'accepted POST survives closing and reopening the production intent store',
    () async {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfiNoIsolate;
      final storeDirectory = Directory('${directory.path}/writer-store');
      var store = SqliteSharedStorageLocalStore(directory: storeDirectory);
      addTearDown(() => store.close());
      final file = adapter.addFile('lost-post', 'root');
      adapter.postTimeoutChannel = 'thread-trash';
      adapter.archived.addAll({'thread-root', 'thread-trash'});
      final service = connect(store: store);
      await expectLater(
        service.relocateTrashEntry(
          file,
          destinationFolderId: 'trash',
          destinationPath: '/@trash',
          restore: false,
        ),
        throwsA(failure(AppFailureCode.trashRelocationPending)),
      );
      expect(adapter.messages['thread-root'], contains(file.namesMessageId));
      final destinationId = adapter.messages['thread-trash']!.keys.single;
      await store.close();
      store = SqliteSharedStorageLocalStore(directory: storeDirectory);

      final restarted = connect(store: store);
      await restarted.recoverPendingTrashRelocations();
      final recovered = (await restarted.loadFolderEntries(
        folderId: 'trash',
      )).single;
      expect(recovered.namesMessageId, destinationId);
      expect((await restarted.loadFolderEntries(folderId: 'root')), isEmpty);
      expect(adapter.archived, containsAll({'thread-root', 'thread-trash'}));
      // First POST receives the explicit archived-thread error and the second
      // succeeds without an ACK. Restart only reads the accepted message.
      expect(
        adapter.operations.where(
          (request) => request == 'POST channels/thread-trash/messages',
        ),
        hasLength(2),
      );
      expect(
        adapter.operations.where(
          (request) => request.startsWith('DELETE channels/thread-trash'),
        ),
        isEmpty,
      );
      await store.close();
    },
  );

  test('concurrent source edit after POST preserves both references', () async {
    final file = adapter.addFile('changed', 'root');
    adapter.afterWrite = () {
      final row = adapter.messages['thread-root']![file.namesMessageId]!;
      final revised = jsonDecode(row['content'] as String) as Map;
      revised['name'] = 'edited by other client.txt';
      row['content'] = jsonEncode(revised);
    };
    await expectLater(
      trash.relocate(file, restore: false),
      throwsA(failure(AppFailureCode.trashRelocationConflict)),
    );
    expect(
      (await adapter.metadata(file))['name'],
      'edited by other client.txt',
    );
    final copy = (await discord.loadFolderEntries(folderId: 'trash')).single;
    expect(copy.id, file.id);
    expect(copy.name, file.name);
    expect(
      adapter.operations.where((request) => request.startsWith('DELETE')),
      isEmpty,
    );
    await expectLater(
      trash.relocate(copy, restore: true),
      throwsA(failure(AppFailureCode.trashRelocationConflict)),
    );
    expect(adapter.messages['thread-trash'], contains(copy.namesMessageId));
  });

  test(
    'move and restore preserve complete wire metadata and OSER v3',
    () async {
      final file = adapter.addFile('photo', 'photos', favorite: true);
      final original = Map<String, dynamic>.of(await adapter.metadata(file));
      await index.reconcileFolder(
        folderId: 'photos',
        parentFolderId: 'root',
        folderName: 'Photos',
        children: [file],
      );
      await index.rebuildFavorites([file]);
      final moved = await trash.relocate(file, restore: false);
      final movedJson = await adapter.metadata(moved.entry);
      expect(moved.entry.parentFolderId, 'trash');
      expect(movedJson['trash']['originalParentFolderId'], 'photos');
      expect(DateTime.parse(movedJson['trash']['deletedAt']).isUtc, isTrue);
      expect(
        Map.of(movedJson)
          ..remove('trash')
          ..['parentFolderId'] = 'photos',
        original,
      );
      expect((await repository.loadFolder('photos'))!.children, isEmpty);
      expect((await repository.loadFavorites())!.children, isEmpty);
      final serial = moved.serials.singleWhere(
        (s) => s.serial.folderId == 'trash',
      );
      final serialBytes = await SerialMetadataTransport(
        MetadataCodec(),
      ).decode(serial.bytes);
      expect(ByteData.sublistView(serialBytes).getUint16(4, Endian.little), 3);
      expect(serial.serial.kind, FolderSerialKind.folder);
      await discord.synchronizeTrashSerials({
        for (final result in moved.serials)
          result.serial.folderId: result.bytes,
      });
      final publishedTrash = (await discord.loadFolderIndex())['trash']!;
      expect(publishedTrash.serialMessageId, isNotEmpty);
      trash.pendingSerials.clear();
      final restored = await trash.relocate(moved.entry, restore: true);
      await discord.synchronizeTrashSerials({
        for (final result in restored.serials)
          result.serial.folderId: result.bytes,
      });
      expect(
        (await discord.loadFolderIndex())['trash']!.serialMessageId,
        isNot(publishedTrash.serialMessageId),
      );
      expect(
        adapter.messages['serial'],
        contains(publishedTrash.serialMessageId),
      );
      expect(await adapter.metadata(restored.entry), original);
      expect(restored.entry.path, '/Photos');
      expect((await repository.loadFolder('trash'))!.children, isEmpty);
      expect((await repository.loadFavorites())!.children.single.id, file.id);
      expect(adapter.deletedChannels, isEmpty);
      expect(adapter.messages['names']!.keys, contains('map-trash'));
    },
  );

  test(
    'source rejection keeps both references and retry uses the same destination',
    () async {
      final file = adapter.addFile('failed', 'root');
      adapter.rejectDeletion = file.namesMessageId;
      await expectLater(
        discord.relocateTrashEntry(
          file,
          destinationFolderId: 'trash',
          destinationPath: '/@trash',
          restore: false,
        ),
        throwsA(failure(AppFailureCode.trashRelocationPending)),
      );
      expect(
        adapter.messages['thread-root']!.keys,
        contains(file.namesMessageId),
      );
      final destinationId = adapter.messages['thread-trash']!.keys.single;
      adapter.rejectDeletion = null;
      final retried = await discord.relocateTrashEntry(
        file,
        destinationFolderId: 'trash',
        destinationPath: '/@trash',
        restore: false,
      );
      expect(retried.namesMessageId, destinationId);
      expect(
        adapter.messages['thread-root'],
        isNot(contains(file.namesMessageId)),
      );
      expect(adapter.deletedChannels, isEmpty);
      expect(
        adapter.operations.where((s) => s.startsWith('POST')).first,
        'POST channels/thread-trash/messages',
      );
    },
  );

  test(
    'folder relocation keeps descendants and favorites; restore rejects collisions',
    () async {
      final folder = adapter.addFolder('album', 'photos', 'Album');
      final child = adapter.addFile('child', folder.id, favorite: true);
      final sibling = adapter.addFolder('other-album', 'photos', 'Other');
      final siblingChild = adapter.addFile('other-photo', sibling.id);
      await index.reconcileFolder(
        folderId: 'album',
        parentFolderId: 'photos',
        folderName: 'Album',
        children: [child],
      );
      await index.reconcileFolder(
        folderId: sibling.id,
        parentFolderId: 'photos',
        folderName: sibling.name,
        children: [siblingChild],
      );
      await index.reconcileFolder(
        folderId: 'photos',
        parentFolderId: 'root',
        folderName: 'Photos',
        children: [folder, sibling],
      );
      await index.rebuildFavorites([child]);
      final childJson = Map.of(await adapter.metadata(child));
      final moved = await trash.relocate(folder, restore: false);
      expect(await adapter.metadata(child), childJson);
      expect((await repository.loadFolder('photos'))!.aggregate.fileCount, 0);
      expect((await repository.loadFolder('trash'))!.aggregate.fileCount, 0);
      expect((await repository.loadFolder('album'))!.parentFolderId, 'trash');
      expect(trash.contains(child), isTrue);
      expect((await repository.loadFavorites())!.children, isEmpty);
      final collision = adapter.addFolder('other', 'photos', 'Album');
      await expectLater(
        trash.relocate(moved.entry, restore: true),
        throwsStateError,
      );
      expect((await adapter.metadata(moved.entry))['parentFolderId'], 'trash');
      adapter.messages['thread-photos']!.remove(collision.namesMessageId);
      final restored = await trash.relocate(moved.entry, restore: true);
      expect(restored.entry.parentFolderId, 'photos');
      expect((await repository.loadFolder('photos'))!.aggregate.fileCount, 2);
      expect((await repository.loadFolder('album'))!.parentFolderId, 'photos');
      expect(trash.contains(child), isFalse);
      expect((await repository.loadFavorites())!.children.single.id, child.id);
      expect(adapter.deletedChannels, isEmpty);
    },
  );

  test('restore uses root when the original parent no longer exists', () async {
    final file = adapter.addFile('orphan', 'trash', recovery: 'missing-parent');
    final restored = await trash.relocate(file, restore: true);
    expect(restored.entry.parentFolderId, 'root');
    expect(restored.entry.path, '/');
    expect(
      (await adapter.metadata(restored.entry)).containsKey('trash'),
      isFalse,
    );
  });

  test(
    'Trash recovery republishes the shared reference and preserves bytes',
    () async {
      final server = SharedStorageServer();
      addTearDown(() {
        server.dio.close();
        server.cdn.close();
      });
      final writer = server.storage(local);
      final source = await File(
        '${directory.path}/shared.txt',
      ).writeAsString('shared Trash fixture');
      final file = await writer.uploadFile(
        file: source,
        logicalPath: '/',
        parentFolderId: 'root',
      );
      expect(file.storage?.isShared, isTrue);
      server.unknownMetadataAck = true;

      await expectLater(
        writer.relocateTrashEntry(
          file,
          destinationFolderId: 'trash',
          destinationPath: '/@trash',
          restore: false,
        ),
        throwsA(failure(AppFailureCode.trashRelocationPending)),
      );
      expect(server.messages['100'], contains(file.namesMessageId));
      final restarted = server.storage(local);
      await restarted.recoverPendingTrashRelocations();

      final observer = server.storage(
        MemorySharedStore('bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb'),
      );
      final moved = (await observer.loadFolderEntries(
        folderId: 'trash',
      )).single;
      expect(await observer.loadFolderEntries(folderId: 'root'), isEmpty);
      expect(moved.chunkRefs, file.chunkRefs);
      final references = server.documents.where(
        (doc) =>
            doc['entryType'] == 'storageReference' &&
            doc['scope'] == 'file:${file.id}',
      );
      expect(references.last['metadataMessageId'], moved.namesMessageId);
      expect(references.last['metadataThreadId'], '102');
      final downloaded = await observer.downloadFile(
        file: moved,
        targetDirectory: Directory('${directory.path}/readback'),
      );
      expect(await File(downloaded).readAsBytes(), await source.readAsBytes());
    },
  );

  test(
    'permanent folder deletion protects children and publishes empty trash',
    () async {
      final folder = adapter.addFolder('album', 'trash', 'Album');
      final child = adapter.addFile('remaining', folder.id);
      await index.reconcileFolder(
        folderId: folder.id,
        parentFolderId: 'trash',
        folderName: folder.name,
        children: [child],
      );
      await index.reconcileFolder(
        folderId: 'trash',
        parentFolderId: 'root',
        folderName: 'trash',
        children: [folder],
      );
      await expectLater(discord.deleteEntry(folder), throwsStateError);
      expect(adapter.deletedChannels, isEmpty);
      expect(adapter.messages['names']!.keys, contains('map-album'));
      expect(
        adapter.messages['thread-trash']!.keys,
        contains(folder.namesMessageId),
      );
      await discord.deleteEntry(child);
      await discord.deleteEntry(folder);
      await index.applyFolderChanges(
        folderId: 'trash',
        removedIds: {folder.id},
      );
      final empty = await trash.load('trash', refresh: true);
      expect(empty.children, isEmpty);
      expect(empty.aggregate.totalItems, 0);
      expect(empty.aggregate.totalBytes, 0);
      expect(
        (await discord.loadFolderIndex())['trash']!.serialMessageId,
        isNotEmpty,
      );
      expect(adapter.messages['names']!.keys, contains('map-trash'));
      expect(adapter.messages['names']!.keys, contains('map-album'));
      expect(adapter.messages[folder.threadId], contains(folder.threadId));
      expect(adapter.deletedChannels, ['payload-remaining']);
    },
  );

  testWidgets(
    'trash renders shared cards and restoration visibly removes the item',
    (tester) async {
      final state = _TrashState(
        adapter.addFile('visible', 'trash', recovery: 'root'),
      );
      addTearDown(state.dispose);
      await tester.pumpWidget(
        AppScope(
          notifier: state,
          child: MaterialApp(
            locale: const Locale('pt'),
            supportedLocales: const [Locale('pt'), Locale('en')],
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            theme: AppTheme.dark(),
            home: const TrashScreen(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Lixeira'), findsOneWidget);
      expect(find.byType(FileItemCard), findsOneWidget);
      await tester.longPress(find.byType(FileItemCard));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Restaurar'));
      await tester.pumpAndSettle();
      expect(state.restored, ['visible']);
      expect(find.byType(FileItemCard), findsNothing);
      expect(find.text('A lixeira está vazia'), findsOneWidget);
    },
  );

  testWidgets(
    'trash extends a held selection while scrolling past the first rows',
    (tester) async {
      final items = [
        for (var i = 0; i < 22; i++)
          adapter.addFile('item-${i.toString().padLeft(2, '0')}', 'trash'),
      ];
      final state = _TrashState(items.first)..entries = items;
      addTearDown(state.dispose);
      await tester.pumpWidget(
        AppScope(
          notifier: state,
          child: const MaterialApp(home: TrashScreen()),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byTooltip('Empty trash'), findsOneWidget);
      final grid = find.byType(GridView);
      final scrollable = tester.state<ScrollableState>(
        find.descendant(of: grid, matching: find.byType(Scrollable)),
      );
      final gesture = await tester.startGesture(
        tester.getCenter(find.byType(FileItemCard).first),
      );
      await tester.pump(const Duration(milliseconds: 650));
      final bounds = tester.getRect(grid);
      await gesture.moveTo(Offset(bounds.left + 100, bounds.bottom - 8));
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 70));
      }
      final position = scrollable.position.pixels;
      expect(position, greaterThan(0));
      await gesture.up();
      await tester.pumpAndSettle();
      final title = tester.widget<AppBar>(find.byType(AppBar)).title! as Text;
      expect(
        int.parse(RegExp(r'\d+').firstMatch(title.data!)!.group(0)!),
        greaterThan(4),
      );
      expect(scrollable.position.pixels, lessThanOrEqualTo(position + 21));
    },
  );
}

class _TrashState extends AppState {
  _TrashState(OrganessoniumFile file) : entries = [file];
  List<OrganessoniumFile> entries;
  List<String> restored = [];
  @override
  AppSettings get settings =>
      const AppSettings(previewEnabled: false, language: 'pt-BR');
  @override
  Future<List<OrganessoniumFile>> loadTrashContents({
    String folderId = 'trash',
    String folderPath = '/@trash',
    bool refresh = false,
  }) async => entries;
  @override
  Future<int> restoreEntries(List<OrganessoniumFile> files) async {
    restored.addAll(files.map((f) => f.id));
    entries = entries.where((f) => !restored.contains(f.id)).toList();
    notifyListeners();
    return files.length;
  }
}

class _Discord implements HttpClientAdapter {
  _Discord() {
    for (final id in ['root', 'trash', 'photos']) {
      addMapping(id);
    }
  }
  final messages = <String, Map<String, Map<String, dynamic>>>{'names': {}};
  final attachments = <String, List<int>>{};
  final operations = <String>[];
  final deletedChannels = <String>[];
  String? rejectDeletion;
  String? loseDeletionResponse;
  String? forbiddenMessage;
  (String, int)? listFailure;
  void Function(String channel)? afterList;
  void Function()? afterWrite;
  String? postTimeoutChannel;
  final archived = <String>{};
  int nextId = 1;
  void addMapping(String id) {
    messages.putIfAbsent('thread-$id', () => {});
    messages['names']!['map-$id'] = _message(
      'map-$id',
      FolderIndexEntry(folderId: id, threadId: 'thread-$id').toMappingJson(),
    );
  }

  OrganessoniumFile addFile(
    String id,
    String parent, {
    bool favorite = false,
    String? recovery,
  }) {
    return _add({
      'schemaVersion': 2,
      'entryType': 'file',
      'fileId': id,
      'threadId': 'payload-$id',
      'name': '$id.txt',
      'mimeType': 'text/plain',
      'sizeBytes': 123,
      'uploadedAt': '2026-10-01T12:00:00Z',
      'batchId': 'batch-$id',
      'chunks': ['chunk-$id'],
      'parentFolderId': parent,
      'fav': favorite,
      'preview': {'messageId': 'preview-$id'},
      'desktopExtension': {'preserve': true},
      if (recovery != null)
        'trash': {
          'originalParentFolderId': recovery,
          'deletedAt': '2026-10-04T15:00:00Z',
        },
    });
  }

  OrganessoniumFile addFolder(String id, String parent, String name) {
    addMapping(id);
    final thread = 'thread-$id';
    messages[thread]![thread] = _message(thread, {
      'schemaVersion': folderIndexSchemaVersion,
      'entryType': folderIndexHeaderEntryType,
      'folderId': id,
      'parentFolderId': parent,
      'name': name,
    });
    return _add({
      'schemaVersion': 2,
      'entryType': 'folder',
      'folderId': id,
      'name': name,
      'createdAt': '2026-10-01T12:00:00Z',
      'parentFolderId': parent,
      'folderColor': '#123456',
    }).copyWith(threadId: thread);
  }

  OrganessoniumFile _add(Map<String, dynamic> json) {
    final id = 'meta-${json['fileId'] ?? json['folderId']}';
    messages['thread-${json['parentFolderId']}']![id] = _message(id, json);
    return const MetadataService()
        .parseMap(json)
        .toOrganessoniumFile(metadataMessageId: id);
  }

  Future<Map<String, dynamic>> metadata(OrganessoniumFile file) async =>
      jsonDecode(
            await MetadataCodec().decode(
              messages['thread-${file.parentFolderId}']![file
                      .namesMessageId]!['content']
                  as String,
            ),
          )
          as Map<String, dynamic>;
  Map<String, dynamic> _message(String id, Object json) => {
    'id': id,
    'content': jsonEncode(json),
    'author': {'bot': true},
    'attachments': [],
  };
  ResponseBody respond(int status, Object? json) => ResponseBody.fromString(
    jsonEncode(json),
    status,
    headers: {
      Headers.contentTypeHeader: ['application/json'],
    },
  );
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.uri.host == 'cdn.discordapp.com') {
      final bytes = attachments[options.uri.pathSegments.last];
      return ResponseBody.fromBytes(bytes ?? [], bytes == null ? 404 : 200);
    }
    await requestStream?.drain<void>();
    operations.add('${options.method} ${options.path}');
    final parts = options.path.split('/');
    final channel = parts[1];
    final items = messages.putIfAbsent(channel, () => {});
    if (parts.length == 3 &&
        parts[2] == 'threads' &&
        options.method == 'POST') {
      final id = '${100000 + nextId++}';
      messages[id] = {};
      return respond(200, {
        'id': id,
        'message': {'id': id},
      });
    }
    if (parts.length == 2) {
      if (options.method == 'DELETE') {
        deletedChannels.add(channel);
      }
      if (options.method == 'PATCH' && options.data is Map) {
        if (options.data['archived'] == true) archived.add(channel);
        if (options.data['archived'] == false) archived.remove(channel);
      }
      return respond(200, {
        'id': channel,
        if (channel.startsWith('thread-')) 'type': 11,
        if (channel.startsWith('thread-'))
          'thread_metadata': {'archived': archived.contains(channel)},
      });
    }
    final messageId = parts.length == 4 ? parts[3] : null;
    if (messageId != null && messageId == forbiddenMessage) {
      return respond(403, {'code': 50013});
    }
    if (options.method == 'GET') {
      if (messageId == null) {
        if (listFailure case (
          final blocked,
          final status,
        ) when blocked == channel) {
          return respond(
            status,
            status == 200
                ? []
                : {'code': status == 404 ? 10003 : 50013, 'retry_after': 0},
          );
        }
        final parameters = options.uri.queryParameters;
        final rows = items.values.toList().reversed.toList();
        final before = rows.indexWhere(
          (row) => row['id'] == parameters['before'],
        );
        final limit = int.tryParse(parameters['limit'] ?? '') ?? 100;
        final response = respond(
          200,
          rows.skip(before + 1).take(limit).toList(),
        );
        afterList?.call(channel);
        return response;
      }
      return items[messageId] == null
          ? respond(404, {'code': 10008})
          : respond(200, items[messageId]);
    }
    if (options.method == 'POST' || options.method == 'PATCH') {
      if (archived.contains(channel)) return respond(400, {'code': 50083});
      final id = messageId ?? '${100000 + nextId++}';
      final data = options.data;
      final payload = data is FormData
          ? jsonDecode(
                  data.fields.singleWhere((f) => f.key == 'payload_json').value,
                )
                as Map
          : data as Map;
      final json = jsonDecode(payload['content']);
      items[id] = _message(id, json);
      if (data is FormData) {
        final uploaded = <Map<String, dynamic>>[];
        for (final file in data.files) {
          final filename = file.value.filename;
          if (filename == null || !filename.endsWith('.bin')) continue;
          final attachmentId = 'attachment-${attachments.length}';
          attachments[attachmentId] = await file.value
              .clone()
              .finalize()
              .expand((chunk) => chunk)
              .toList();
          uploaded.add({
            'id': attachmentId,
            'filename': filename,
            'size': file.value.length,
            'url': 'https://cdn.discordapp.com/$attachmentId',
          });
        }
        items[id]!['attachments'] = uploaded;
      }
      if (options.method == 'POST') {
        final callback = afterWrite;
        afterWrite = null;
        callback?.call();
      }
      if (options.method == 'POST' && channel == postTimeoutChannel) {
        postTimeoutChannel = null;
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.receiveTimeout,
        );
      }
      return respond(200, items[id]);
    }
    if (options.method == 'DELETE') {
      if (archived.contains(channel)) return respond(400, {'code': 50083});
      if (messageId == rejectDeletion) {
        return respond(400, {'code': 50035, 'message': 'Rejected'});
      }
      items.remove(messageId);
      if (messageId == loseDeletionResponse && messageId != null) {
        loseDeletionResponse = null;
        forbiddenMessage = messageId;
        throw DioException(
          requestOptions: options,
          type: DioExceptionType.receiveTimeout,
        );
      }
      return respond(204, null);
    }
    return respond(200, {'id': messageId});
  }

  @override
  void close({bool force = false}) {}
}
