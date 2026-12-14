import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../features/library/domain/library_storage_summary.dart';
import '../models/folder_serial.dart';
import '../models/metadata_entry.dart';
import '../models/organessonium_file.dart';
import '../repositories/folder_serial_repository.dart';
import 'folder_serial_codec.dart';

class FolderSerialReconcileResult {
  const FolderSerialReconcileResult({
    required this.changed,
    required this.serial,
    required this.bytes,
    required this.sha256,
    this.previous,
    this.needsMetadata = false,
  });

  final bool changed;
  final FolderSerial serial;
  final Uint8List bytes;
  final String sha256;
  final FolderSerial? previous;
  final bool needsMetadata;
}

class SerialIndexService {
  SerialIndexService(
    this._repository, {
    this._codec = const FolderSerialCodec(),
  });

  final FolderSerialRepository _repository;
  final FolderSerialCodec _codec;
  Future<void> _favoriteUpdateQueue = Future<void>.value();
  final Map<String, Future<void>> _folderUpdateQueues = {};

  Future<T> _serializeFolderUpdate<T>(
    String folderId,
    Future<T> Function() run,
  ) {
    final operation = (_folderUpdateQueues[folderId] ?? Future<void>.value())
        .then((_) => run());
    late final Future<void> tail;
    tail = operation.then<void>((_) {}, onError: (Object _) {}).whenComplete(
      () {
        if (identical(_folderUpdateQueues[folderId], tail)) {
          _folderUpdateQueues.remove(folderId);
        }
      },
    );
    _folderUpdateQueues[folderId] = tail;
    return operation;
  }

  /// Applies confirmed uploads or locally queued deletions to an existing serial.
  /// A missing cache never becomes a partial replacement for a remote folder.
  Future<FolderSerialReconcileResult?> applyFolderChanges({
    required String folderId,
    Iterable<OrganessoniumFile> upserts = const [],
    Set<String> removedIds = const {},
    Iterable<OrganessoniumFile> previousEntries = const [],
  }) => _serializeFolderUpdate(folderId, () async {
    final cached = await _repository.loadCachedSerial(folderId);
    if (cached == null) return null;
    final previous = cached.serial;
    final children = {
      for (final child in previous.children)
        child.id: child.toFile(parentPath: '/'),
    };
    var aggregate = previous.aggregate;
    if (aggregate.totalItems != previous.children.length ||
        aggregate.fileCount !=
            previous.children.where((entry) => !entry.isFolder).length) {
      return null;
    }
    final knownPrevious = {
      for (final entry in previousEntries) entry.id: entry,
    };
    OrganessoniumFile? completedPrevious(OrganessoniumFile entry) {
      final known = knownPrevious[entry.id];
      final resolved =
          known != null &&
              known.threadId == entry.threadId &&
              known.encryption == entry.encryption &&
              known.type == entry.type
          ? known
          : entry;
      return _needsPayloadDetails(resolved) ? null : resolved;
    }

    for (final id in removedIds) {
      final removed = children.remove(id);
      if (removed != null) {
        final resolved = completedPrevious(removed);
        if (resolved == null) return null;
        aggregate = _adjustAggregate(
          aggregate,
          aggregateSerialEntries([resolved]),
          add: false,
        );
      }
    }
    for (final entry in _dedupe(upserts)) {
      if (entry.parentFolderId != folderId) continue;
      if (_needsPayloadDetails(entry)) return null;
      final replaced = children[entry.id];
      if (replaced != null) {
        final resolved = completedPrevious(replaced);
        if (resolved == null) return null;
        aggregate = _adjustAggregate(
          aggregate,
          aggregateSerialEntries([resolved]),
          add: false,
        );
      }
      children[entry.id] = entry;
      aggregate = _adjustAggregate(
        aggregate,
        aggregateSerialEntries([entry]),
        add: true,
      );
    }
    final ordered = children.values.toList()..sort(_compareStable);
    final candidate = _preservePreviewReferences(
      previous,
      FolderSerial(
        folderId: previous.folderId,
        parentFolderId: previous.parentFolderId,
        folderName: previous.folderName,
        generatedAt: DateTime.now().toUtc(),
        aggregate: aggregate,
        children: List.unmodifiable(ordered.map(FolderSerialEntry.fromFile)),
        kind: previous.kind,
      ),
    );
    final changed = !_sameSerialContent(previous, candidate);
    final serial = changed ? candidate : previous;
    final bytes = changed
        ? await _repository.encodeSerial(serial)
        : cached.bytes;
    if (changed) await _repository.cacheDownloadedSerial(folderId, bytes);
    return FolderSerialReconcileResult(
      changed: changed,
      serial: serial,
      bytes: bytes,
      sha256: sha256.convert(bytes).toString(),
      previous: previous,
    );
  });

  /// Reconciles one folder thread without rebuilding the library-wide index.
  ///
  /// Computes a direct aggregate from verified children. An audit can stage
  /// the result and install it after confirming the remote mapping.
  Future<FolderSerialReconcileResult> reconcileFolder({
    required String folderId,
    required String parentFolderId,
    required String folderName,
    required Iterable<OrganessoniumFile> children,
    bool Function()? isCurrent,
    bool installLocally = true,
  }) => _serializeFolderUpdate(
    folderId,
    () => _reconcileFolder(
      folderId: folderId,
      parentFolderId: parentFolderId,
      folderName: folderName,
      children: children,
      isCurrent: isCurrent,
      installLocally: installLocally,
    ),
  );

  Future<FolderSerialReconcileResult> _reconcileFolder({
    required String folderId,
    required String parentFolderId,
    required String folderName,
    required Iterable<OrganessoniumFile> children,
    bool Function()? isCurrent,
    required bool installLocally,
  }) async {
    final normalizedFolderId = folderId.trim();
    final previous = await _repository.loadCachedSerial(normalizedFolderId);
    final directChildren = _dedupe(
      children.where(
        (entry) => entry.parentFolderId.trim() == normalizedFolderId,
      ),
    )..sort(_compareStable);
    var aggregate = aggregateSerialEntries(directChildren);
    if (directChildren.any(_needsPayloadDetails)) {
      final saved = previous?.serial;
      if (saved == null) {
        throw const FormatException(
          'Folder storage sizes could not be verified.',
        );
      }
      // A descriptor change can reuse confirmed bytes for the same payloads.
      // Any other recomputation waits for complete file metadata.
      final oldFiles = {
        for (final child in saved.children)
          if (!child.isFolder) child.id: child,
      };
      final samePayloads =
          installLocally &&
          oldFiles.length == aggregate.fileCount &&
          saved.aggregate.fileCount == oldFiles.length &&
          saved.aggregate.totalItems == saved.children.length &&
          directChildren.where((file) => file.isFile).every((file) {
            final old = oldFiles[file.id];
            return old != null &&
                old.namesMessageId == file.namesMessageId &&
                old.threadId == file.threadId &&
                old.encryption == file.encryption &&
                old.previewMessageId == file.previewMessageId;
          });
      if (!samePayloads) {
        return FolderSerialReconcileResult(
          changed: false,
          serial: saved,
          bytes: previous!.bytes,
          sha256: previous.sha256,
          previous: saved,
          needsMetadata: true,
        );
      }
      aggregate = FolderSerialAggregate(
        totalItems: aggregate.totalItems,
        fileCount: aggregate.fileCount,
        folderCount: aggregate.folderCount,
        totalBytes: saved.aggregate.totalBytes,
        imageCount: aggregate.imageCount,
        videoCount: aggregate.videoCount,
        typeCounts: aggregate.typeCounts,
      );
    }
    final candidate = FolderSerial(
      folderId: normalizedFolderId,
      parentFolderId: _parentId(parentFolderId),
      folderName: folderName,
      generatedAt: DateTime.now().toUtc(),
      aggregate: aggregate,
      children: List.unmodifiable(
        directChildren.map(FolderSerialEntry.fromFile),
      ),
    );
    final finalized = previous == null
        ? candidate
        : _preservePreviewReferences(previous.serial, candidate);
    final unchanged =
        previous != null && _sameSerialContent(previous.serial, finalized);
    final serial = unchanged ? previous.serial : finalized;
    final bytes = unchanged
        ? previous.bytes
        : await _repository.encodeSerial(serial);
    final hash = sha256.convert(bytes).toString();
    if (!unchanged && installLocally) {
      await _repository.installDownloadedSerial(
        normalizedFolderId,
        bytes,
        isCurrent: isCurrent,
      );
    }
    return FolderSerialReconcileResult(
      changed: !unchanged,
      serial: serial,
      bytes: bytes,
      sha256: hash,
      previous: previous?.serial,
    );
  }

  /// Updates the virtual favorites serial from a single explicit favorite
  /// action. It never scans unrelated folder threads.
  Future<FolderSerialReconcileResult> updateFavorite(
    OrganessoniumFile entry, {
    required bool favorite,
  }) {
    late final Future<FolderSerialReconcileResult> operation;
    operation = _favoriteUpdateQueue.then<FolderSerialReconcileResult>(
      (_) => _updateFavorite(entry, favorite: favorite),
    );
    _favoriteUpdateQueue = operation.then<void>((_) {}, onError: (_, _) {});
    return operation;
  }

  /// Reconciles the virtual serial against a complete folder metadata read.
  Future<FolderSerialReconcileResult> rebuildFavorites(
    Iterable<OrganessoniumFile> favorites, {
    bool Function()? isCurrent,
  }) {
    final operation = _favoriteUpdateQueue.then((_) async {
      final previous = await _repository.loadCachedSerial(favoritesSerialId);
      final entries = favorites.where((entry) => entry.favorite).toList()
        ..sort(_compareStable);
      final candidate = FolderSerial(
        folderId: favoritesSerialId,
        parentFolderId: organessoniumRootFolderId,
        folderName: favoritesSerialId,
        generatedAt: DateTime.now().toUtc(),
        aggregate: aggregateSerialEntries(entries),
        children: List.unmodifiable(entries.map(FolderSerialEntry.fromFile)),
        kind: FolderSerialKind.favorites,
      );
      final unchanged =
          previous != null && _sameSerialContent(previous.serial, candidate);
      final serial = unchanged ? previous.serial : candidate;
      final bytes = unchanged
          ? previous.bytes
          : await _repository.encodeSerial(serial);
      if (!unchanged) {
        await _repository.installDownloadedSerial(
          favoritesSerialId,
          bytes,
          isCurrent: isCurrent,
        );
      }
      return FolderSerialReconcileResult(
        changed: !unchanged,
        serial: serial,
        bytes: bytes,
        sha256: sha256.convert(bytes).toString(),
        previous: previous?.serial,
      );
    });
    _favoriteUpdateQueue = operation.then<void>((_) {}, onError: (_, _) {});
    return operation;
  }

  Future<FolderSerialReconcileResult> _updateFavorite(
    OrganessoniumFile entry, {
    required bool favorite,
  }) async {
    final previous = await _repository.loadCachedSerial(favoritesSerialId);
    final previousSerial = previous?.serial;
    final children = <FolderSerialEntry>[
      if (previousSerial != null) ...previousSerial.children,
    ];
    final existingIndex = children.indexWhere((child) => child.id == entry.id);
    if (favorite) {
      final summary = FolderSerialEntry.fromFile(
        entry.copyWith(favorite: true),
      );
      if (existingIndex < 0) {
        children.add(summary);
      } else {
        children[existingIndex] = summary;
      }
    } else if (existingIndex >= 0) {
      children.removeAt(existingIndex);
    }
    children.sort((left, right) {
      if (left.isFolder != right.isFolder) return left.isFolder ? -1 : 1;
      final name = left.name.toLowerCase().compareTo(right.name.toLowerCase());
      return name != 0 ? name : left.id.compareTo(right.id);
    });
    final candidate = FolderSerial(
      folderId: favoritesSerialId,
      parentFolderId: organessoniumRootFolderId,
      folderName: favoritesSerialId,
      generatedAt: DateTime.now().toUtc(),
      aggregate: _favoriteAggregate(
        previousSerial?.aggregate ?? FolderSerialAggregate.empty,
        entry,
        wasFavorite: existingIndex >= 0,
        isFavorite: favorite,
      ),
      children: List.unmodifiable(children),
      kind: FolderSerialKind.favorites,
    );
    final unchanged =
        previousSerial != null && _sameSerialContent(previousSerial, candidate);
    final serial = unchanged ? previousSerial : candidate;
    final bytes = unchanged
        ? previous!.bytes
        : await _repository.encodeSerial(serial);
    final hash = sha256.convert(bytes).toString();
    if (!unchanged) {
      await _repository.cacheDownloadedSerial(favoritesSerialId, bytes);
    }
    return FolderSerialReconcileResult(
      changed: !unchanged,
      serial: serial,
      bytes: bytes,
      sha256: hash,
    );
  }

  bool _needsPayloadDetails(OrganessoniumFile entry) =>
      entry.isFile &&
      entry.status == OrganessoniumFileStatus.metadataOnly &&
      !entry.hasPayloadChunks;

  FolderSerialAggregate _favoriteAggregate(
    FolderSerialAggregate previous,
    OrganessoniumFile entry, {
    required bool wasFavorite,
    required bool isFavorite,
  }) {
    if (wasFavorite == isFavorite) return previous;
    final delta = aggregateSerialEntries([entry]);
    return _adjustAggregate(previous, delta, add: isFavorite);
  }

  FolderSerialAggregate _adjustAggregate(
    FolderSerialAggregate source,
    FolderSerialAggregate delta, {
    required bool add,
  }) {
    int adjust(int current, int change) =>
        add ? current + change : (current - change).clamp(0, current);
    final typeCounts = <String, int>{...source.typeCounts};
    for (final entry in delta.typeCounts.entries) {
      final next = adjust(typeCounts[entry.key] ?? 0, entry.value);
      if (next == 0) {
        typeCounts.remove(entry.key);
      } else {
        typeCounts[entry.key] = next;
      }
    }
    return FolderSerialAggregate(
      totalItems: adjust(source.totalItems, delta.totalItems),
      fileCount: adjust(source.fileCount, delta.fileCount),
      folderCount: adjust(source.folderCount, delta.folderCount),
      totalBytes: adjust(source.totalBytes, delta.totalBytes),
      imageCount: adjust(source.imageCount, delta.imageCount),
      videoCount: adjust(source.videoCount, delta.videoCount),
      typeCounts: Map.unmodifiable(typeCounts),
    );
  }

  bool _sameSerialContent(FolderSerial previous, FolderSerial candidate) {
    if (previous.children.length != candidate.children.length) return false;
    FolderSerial normalized(FolderSerial serial) {
      final children = serial.children.toList()
        ..sort((left, right) {
          if (left.isFolder != right.isFolder) return left.isFolder ? -1 : 1;
          return left.id.compareTo(right.id);
        });
      return FolderSerial(
        folderId: serial.folderId,
        parentFolderId: serial.parentFolderId,
        folderName: serial.folderName,
        generatedAt: previous.generatedAt,
        aggregate: serial.aggregate,
        children: children,
        kind: serial.kind,
      );
    }

    return sha256.convert(_codec.encodeFolder(normalized(previous))) ==
        sha256.convert(_codec.encodeFolder(normalized(candidate)));
  }

  FolderSerial _preservePreviewReferences(
    FolderSerial previous,
    FolderSerial candidate,
  ) {
    final previousById = <String, FolderSerialEntry>{
      for (final child in previous.children) child.id: child,
    };
    var changed = false;
    final children = candidate.children
        .map((child) {
          if (child.isFolder || child.previewMessageId.trim().isNotEmpty) {
            return child;
          }
          final cached = previousById[child.id];
          if (cached == null ||
              cached.threadId != child.threadId ||
              cached.encryption != child.encryption ||
              cached.previewMessageId.trim().isEmpty) {
            return child;
          }
          changed = true;
          return FolderSerialEntry(
            id: child.id,
            namesMessageId: child.namesMessageId,
            parentFolderId: child.parentFolderId,
            name: child.name,
            threadId: child.threadId,
            type: child.type,
            uploadedAt: child.uploadedAt,
            sizeBytes: child.sizeBytes,
            mimeType: child.mimeType,
            previewMessageId: cached.previewMessageId,
            encryption: child.encryption,
            folderColor: child.folderColor,
            deviceType: child.deviceType,
            favorite: child.favorite,
          );
        })
        .toList(growable: false);
    if (!changed) {
      return candidate;
    }
    return FolderSerial(
      folderId: candidate.folderId,
      parentFolderId: candidate.parentFolderId,
      folderName: candidate.folderName,
      generatedAt: candidate.generatedAt,
      aggregate: candidate.aggregate,
      children: List.unmodifiable(children),
      kind: candidate.kind,
    );
  }

  List<OrganessoniumFile> _dedupe(Iterable<OrganessoniumFile> entries) {
    final byId = <String, OrganessoniumFile>{};
    for (final entry in entries) {
      final id = entry.id.trim();
      if (id.isEmpty || (entry.isFile && entry.namesMessageId.trim().isEmpty)) {
        continue;
      }
      byId[libraryEntryIdentity(entry.isFolder, id)] = entry;
    }
    return byId.values.toList(growable: false);
  }

  String _parentId(String value) {
    final normalized = value.trim();
    return normalized.isEmpty ? organessoniumRootFolderId : normalized;
  }

  static int _compareStable(OrganessoniumFile left, OrganessoniumFile right) {
    if (left.isFolder != right.isFolder) return left.isFolder ? -1 : 1;
    final name = left.name.toLowerCase().compareTo(right.name.toLowerCase());
    return name != 0 ? name : left.id.compareTo(right.id);
  }
}
