import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:organessonium/src/models/encryption_metadata.dart';
import 'package:organessonium/src/models/metadata_entry.dart';
import 'package:organessonium/src/models/organessonium_file.dart';
import 'package:organessonium/src/repositories/folder_serial_repository.dart';
import 'package:organessonium/src/services/serial_index_service.dart';

void main() {
  late Directory temporary;
  late FolderSerialRepository repository;
  late SerialIndexService service;

  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('serial_index_');
    repository = FolderSerialRepository(baseDirectory: temporary);
    service = SerialIndexService(repository);
  });

  tearDown(() async {
    if (await temporary.exists()) {
      await temporary.delete(recursive: true);
    }
  });

  test(
    'reconciles only direct children into the requested folder serial',
    () async {
      final photos = _folder(id: 'photos', name: 'Fotos');
      final rootFile = _file(
        id: 'root-file',
        name: 'readme.txt',
        parentId: organessoniumRootFolderId,
        size: 12,
      );
      final nestedFile = _file(
        id: 'nested-file',
        name: 'image.jpg',
        parentId: photos.id,
        size: 50,
      );

      final result = await service.reconcileFolder(
        folderId: organessoniumRootFolderId,
        parentFolderId: organessoniumRootFolderId,
        folderName: 'root',
        children: [photos, rootFile, nestedFile],
      );

      expect(result.changed, isTrue);
      expect(result.serial.children.map((entry) => entry.id), [
        'photos',
        'root-file',
      ]);
      expect(result.serial.aggregate.totalItems, 2);
      expect(result.serial.aggregate.totalBytes, 12);
      expect(await repository.loadFolder('photos'), isNull);
    },
  );

  test(
    'creates a subfolder serial only when that folder is requested',
    () async {
      final photos = _folder(id: 'photos', name: 'Fotos');
      final image = _file(
        id: 'image',
        name: 'image.jpg',
        parentId: photos.id,
        size: 50,
      );

      await service.reconcileFolder(
        folderId: organessoniumRootFolderId,
        parentFolderId: organessoniumRootFolderId,
        folderName: 'root',
        children: [photos],
      );
      expect(await repository.loadFolder(photos.id), isNull);

      final result = await service.reconcileFolder(
        folderId: photos.id,
        parentFolderId: organessoniumRootFolderId,
        folderName: photos.name,
        children: [image],
      );

      expect(result.serial.children.single.id, image.id);
      expect(
        (await repository.loadFolder(photos.id))?.aggregate.totalBytes,
        50,
      );
    },
  );

  test('keeps parent aggregates limited to direct children', () async {
    final image = _file(
      id: 'image',
      name: 'image.jpg',
      parentId: 'photos',
      size: 50,
    );
    final photos = _folder(id: 'photos', name: 'Fotos');

    await service.reconcileFolder(
      folderId: photos.id,
      parentFolderId: organessoniumRootFolderId,
      folderName: photos.name,
      children: [image],
    );
    final first = await service.reconcileFolder(
      folderId: organessoniumRootFolderId,
      parentFolderId: organessoniumRootFolderId,
      folderName: 'root',
      children: [photos],
    );

    final repeated = await service.reconcileFolder(
      folderId: organessoniumRootFolderId,
      parentFolderId: organessoniumRootFolderId,
      folderName: 'root',
      children: [photos],
    );

    expect(first.serial.aggregate.fileCount, 0);
    expect(first.serial.aggregate.folderCount, 1);
    expect(first.serial.aggregate.totalBytes, 0);
    expect(repeated.changed, isFalse);
    expect(repeated.serial.aggregate.totalBytes, 0);
  });

  test(
    'updates only the serial for the folder whose direct metadata changed',
    () async {
      final root = await service.reconcileFolder(
        folderId: organessoniumRootFolderId,
        parentFolderId: organessoniumRootFolderId,
        folderName: 'root',
        children: [_folder(id: 'photos', name: 'Fotos')],
      );
      final initial = await service.reconcileFolder(
        folderId: 'photos',
        parentFolderId: organessoniumRootFolderId,
        folderName: 'Fotos',
        children: [
          _file(id: 'image', name: 'image.jpg', parentId: 'photos', size: 10),
        ],
      );

      final changed = await service.reconcileFolder(
        folderId: 'photos',
        parentFolderId: organessoniumRootFolderId,
        folderName: 'Fotos',
        children: [
          _file(id: 'image', name: 'image.jpg', parentId: 'photos', size: 20),
        ],
      );

      expect(changed.changed, isTrue);
      expect(changed.sha256, isNot(initial.sha256));
      expect((await repository.loadCachedSerial('root'))?.sha256, root.sha256);
    },
  );

  test(
    'updates the virtual favorites serial from explicit favorite actions',
    () async {
      final first = _file(
        id: 'first',
        name: 'first.jpg',
        parentId: organessoniumRootFolderId,
        size: 10,
      );
      final second = _file(
        id: 'second',
        name: 'second.txt',
        parentId: organessoniumRootFolderId,
        size: 5,
      );

      await service.updateFavorite(first, favorite: true);
      await service.updateFavorite(second, favorite: true);
      final removed = await service.updateFavorite(first, favorite: false);

      expect(await repository.loadFolder(organessoniumRootFolderId), isNull);
      expect(removed.serial.children.map((entry) => entry.id), ['second']);
      expect(removed.serial.aggregate.fileCount, 1);
      expect(removed.serial.aggregate.totalBytes, 5);
    },
  );

  test('keeps a known thumbnail when a later metadata read omits it', () async {
    final image = _file(
      id: 'image',
      name: 'image.jpg',
      parentId: 'photos',
      size: 20,
      previewMessageId: 'thumbnail-message',
      encryption: const EncryptionMetadata(
        version: 1,
        mode: EncryptionMode.standard,
        salt: 'AAECAwQFBgcICQoLDA0ODw',
      ),
    );

    await service.reconcileFolder(
      folderId: 'photos',
      parentFolderId: organessoniumRootFolderId,
      folderName: 'Fotos',
      children: [image],
    );
    final partial = await service.reconcileFolder(
      folderId: 'photos',
      parentFolderId: organessoniumRootFolderId,
      folderName: 'Fotos',
      children: [image.copyWith(previewMessageId: '')],
    );

    expect(partial.changed, isFalse);
    expect(
      partial.serial.children.single.previewMessageId,
      'thumbnail-message',
    );
  });

  test(
    'concurrent uploads and deletion persist only the affected serial',
    () async {
      final root = await service.reconcileFolder(
        folderId: organessoniumRootFolderId,
        parentFolderId: organessoniumRootFolderId,
        folderName: 'root',
        children: [_folder(id: 'photos', name: 'Fotos')],
      );
      final existing = _file(
        id: 'existing',
        name: 'existing.jpg',
        parentId: 'photos',
        size: 20,
        previewMessageId: 'preview-existing',
        encryption: const EncryptionMetadata(
          version: 1,
          mode: EncryptionMode.standard,
          salt: 'AAECAwQFBgcICQoLDA0ODw',
        ),
      );
      await service.reconcileFolder(
        folderId: 'photos',
        parentFolderId: 'root',
        folderName: 'Fotos',
        children: [
          existing,
          _file(
            id: 'deleted',
            name: 'deleted.txt',
            parentId: 'photos',
            size: 10,
          ),
        ],
      );
      await Future.wait([
        service.applyFolderChanges(
          folderId: 'photos',
          upserts: [
            _file(
              id: 'upload-one',
              name: 'one.jpg',
              parentId: 'photos',
              size: 30,
            ),
          ],
        ),
        service.applyFolderChanges(
          folderId: 'photos',
          upserts: [
            _file(
              id: 'upload-two',
              name: 'two.txt',
              parentId: 'photos',
              size: 40,
            ),
          ],
        ),
        service.applyFolderChanges(
          folderId: 'photos',
          removedIds: {'deleted'},
          previousEntries: [
            _file(
              id: 'deleted',
              name: 'deleted.txt',
              parentId: 'photos',
              size: 10,
            ),
          ],
        ),
      ]);
      final reopened = await FolderSerialRepository(
        baseDirectory: temporary,
      ).loadFolder('photos');
      expect(reopened!.children.map((entry) => entry.id).toSet(), {
        'existing',
        'upload-one',
        'upload-two',
      });
      expect(reopened.aggregate.fileCount, 3);
      expect(reopened.aggregate.totalBytes, 90);
      expect(reopened.aggregate.imageCount, 2);
      final preserved = reopened.children.singleWhere(
        (entry) => entry.id == 'existing',
      );
      expect(preserved.previewMessageId, existing.previewMessageId);
      expect(preserved.encryption, existing.encryption);
      expect((await repository.loadCachedSerial('root'))!.sha256, root.sha256);
      expect(
        await service.applyFolderChanges(
          folderId: 'uncached',
          upserts: [existing.copyWith(parentFolderId: 'uncached')],
        ),
        isNull,
      );
      expect(await repository.loadFolder('uncached'), isNull);
    },
  );
}

OrganessoniumFile _folder({
  required String id,
  required String name,
  String parentId = organessoniumRootFolderId,
}) {
  return OrganessoniumFile(
    id: id,
    name: name,
    threadId: 'thread-$id',
    namesMessageId: 'metadata-$id',
    path: '/',
    parentFolderId: parentId,
    type: OrganessoniumEntryType.folder,
    sizeBytes: 0,
    uploadedAt: DateTime.utc(2026, 7, 19),
  );
}

OrganessoniumFile _file({
  required String id,
  required String name,
  required String parentId,
  required int size,
  String previewMessageId = '',
  EncryptionMetadata encryption = const EncryptionMetadata.legacy(),
}) {
  final extension = name.split('.').last.toLowerCase();
  final mimeType = switch (extension) {
    'jpg' => 'image/jpeg',
    _ => 'text/plain',
  };
  return OrganessoniumFile(
    id: id,
    name: name,
    threadId: 'thread-$id',
    namesMessageId: 'metadata-$id',
    path: '/',
    parentFolderId: parentId,
    type: OrganessoniumEntryType.file,
    sizeBytes: size,
    uploadedAt: DateTime.utc(2026, 7, 19),
    mimeType: mimeType,
    chunkMessageIds: ['chunk-$id'],
    chunkCount: 1,
    previewMessageId: previewMessageId,
    encryption: encryption,
  );
}
