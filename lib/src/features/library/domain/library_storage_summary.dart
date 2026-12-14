import '../../../models/folder_serial.dart';
import '../../../models/organessonium_file.dart';
import 'file_classification.dart';

/// Library totals derived from file entries or from a cached folder serial.
class LibraryStorageSummary {
  const LibraryStorageSummary({
    required this.totalItems,
    required this.fileCount,
    required this.folderCount,
    required this.totalBytes,
    required this.imageCount,
    required this.videoCount,
    required this.typeCounts,
  });

  /// Tallies a flat listing, preserving duplicate entries in the input.
  factory LibraryStorageSummary.fromFiles(Iterable<OrganessoniumFile> files) {
    final tally = LibrarySummaryAccumulator._flat();
    for (final file in files) {
      tally.add(file);
    }
    return tally.toSummary();
  }

  /// Copies the reported totals of a serial without reclassifying its entries.
  factory LibraryStorageSummary.fromSerialAggregate(
    FolderSerialAggregate aggregate,
  ) => LibraryStorageSummary(
    totalItems: aggregate.totalItems,
    fileCount: aggregate.fileCount,
    folderCount: aggregate.folderCount,
    totalBytes: aggregate.totalBytes,
    imageCount: aggregate.imageCount,
    videoCount: aggregate.videoCount,
    typeCounts: _sortedTypeCounts(aggregate.typeCounts),
  );

  final int totalItems;
  final int fileCount;
  final int folderCount;
  final int totalBytes;
  final int imageCount;
  final int videoCount;
  final List<FileTypeCount> typeCounts;

  /// Applies a change to one folder's immediate entries to the known totals.
  ///
  /// Descendant totals are preserved. Missing contributions are bounded at zero.
  LibraryStorageSummary replacingFolderChildren(
    FolderSerial previous,
    FolderSerial current,
  ) {
    LibraryStorageSummary directSummary(FolderSerial serial) =>
        LibraryStorageSummary.fromFiles(
          serial.children.map((child) => child.toFile(parentPath: '/')),
        );
    final before = directSummary(previous);
    final after = directSummary(current);
    int adjust(int known, int removed, int added) =>
        (known - removed + added).clamp(0, known + added);
    final types = {for (final type in typeCounts) type.extension: type.count};
    for (final type in before.typeCounts) {
      types.update(
        type.extension,
        (count) => count - type.count,
        ifAbsent: () => 0,
      );
    }
    for (final type in after.typeCounts) {
      types.update(
        type.extension,
        (count) => count + type.count,
        ifAbsent: () => type.count,
      );
    }
    types.removeWhere((_, count) => count <= 0);
    return LibraryStorageSummary(
      totalItems: adjust(totalItems, before.totalItems, after.totalItems),
      fileCount: adjust(fileCount, before.fileCount, after.fileCount),
      folderCount: adjust(folderCount, before.folderCount, after.folderCount),
      totalBytes: adjust(
        totalBytes,
        previous.aggregate.totalBytes,
        current.aggregate.totalBytes,
      ),
      imageCount: adjust(imageCount, before.imageCount, after.imageCount),
      videoCount: adjust(videoCount, before.videoCount, after.videoCount),
      typeCounts: _sortedTypeCounts(types),
    );
  }

  /// Adds or removes an entry and its descendants from the known totals.
  ///
  /// [descendants] excludes [entry]. Callers determine whether the entry has
  /// moved into or out of the counted library.
  LibraryStorageSummary adjustingSubtree(
    OrganessoniumFile entry,
    FolderSerialAggregate descendants, {
    required bool add,
  }) {
    final direct = LibraryStorageSummary.fromFiles([entry]);
    final sign = add ? 1 : -1;
    int adjust(int known, int change) =>
        (known + sign * change).clamp(0, 1 << 62);
    final types = {for (final type in typeCounts) type.extension: type.count};
    void adjustType(String extension, int count) {
      final delta = sign * count;
      types.update(extension, (known) => known + delta, ifAbsent: () => delta);
    }

    for (final type in direct.typeCounts) {
      adjustType(type.extension, type.count);
    }
    descendants.typeCounts.forEach(adjustType);
    types.removeWhere((_, count) => count <= 0);
    return LibraryStorageSummary(
      totalItems: adjust(
        totalItems,
        direct.totalItems + descendants.totalItems,
      ),
      fileCount: adjust(fileCount, direct.fileCount + descendants.fileCount),
      folderCount: adjust(
        folderCount,
        direct.folderCount + descendants.folderCount,
      ),
      totalBytes: adjust(
        totalBytes,
        direct.totalBytes + descendants.totalBytes,
      ),
      imageCount: adjust(
        imageCount,
        direct.imageCount + descendants.imageCount,
      ),
      videoCount: adjust(
        videoCount,
        direct.videoCount + descendants.videoCount,
      ),
      typeCounts: _sortedTypeCounts(types),
    );
  }
}

/// A file count grouped by extension. The empty extension is its own group.
class FileTypeCount {
  const FileTypeCount(this.extension, this.count);

  final String extension;
  final int count;
}

String libraryEntryIdentity(bool isFolder, String id) =>
    '${isFolder ? 'folder' : 'file'}:$id';

/// Builds a library summary from entries read incrementally.
///
/// Each ID contributes at most once. Folders count as items and do not add bytes
/// or file types.
class LibrarySummaryAccumulator {
  LibrarySummaryAccumulator() : _seenIds = <String>{}, _forSerial = false;

  LibrarySummaryAccumulator._flat({this._forSerial = false}) : _seenIds = null;

  final Set<String>? _seenIds;
  final bool _forSerial;
  final _extensionCounts = <String, int>{};
  int _totalItems = 0;
  int _fileCount = 0;
  int _folderCount = 0;
  int _imageCount = 0;
  int _videoCount = 0;

  /// Known bytes. Cached folder aggregates can supply sizes missing from entries.
  int totalBytes = 0;

  /// Adds [item] and returns false if its ID has already been counted.
  bool add(OrganessoniumFile item) {
    if (_seenIds?.add(libraryEntryIdentity(item.isFolder, item.id)) == false) {
      return false;
    }
    _totalItems++;
    if (item.isFolder) {
      _folderCount++;
      return true;
    }
    _fileCount++;
    // A zero-sized serial entry can stand for a file whose size is unknown.
    if (item.sizeBytes > 0) totalBytes += item.storedSizeBytes;
    final extension = _forSerial ? item.extension : item.extension.trim();
    final classification = classifyFile(
      extension: extension,
      mimeType: item.mimeType,
    );
    _extensionCounts.update(extension, (count) => count + 1, ifAbsent: () => 1);
    if (_forSerial ? classification.isSerialImage : classification.isImage) {
      _imageCount++;
    }
    if (classification.isVideo) _videoCount++;
    return true;
  }

  /// Takes a snapshot sorted by count descending and extension ascending.
  LibraryStorageSummary toSummary() =>
      LibraryStorageSummary.fromSerialAggregate(_toAggregate());

  FolderSerialAggregate _toAggregate() => FolderSerialAggregate(
    totalItems: _totalItems,
    fileCount: _fileCount,
    folderCount: _folderCount,
    totalBytes: totalBytes,
    imageCount: _imageCount,
    videoCount: _videoCount,
    typeCounts: Map.unmodifiable(_extensionCounts),
  );
}

/// Tallies direct entries using the existing folder serial counting rules.
///
/// The serial writer supplies its selected entries. Each one contributes to
/// the result, including multiple entries with the same ID.
FolderSerialAggregate aggregateSerialEntries(
  Iterable<OrganessoniumFile> entries,
) {
  final tally = LibrarySummaryAccumulator._flat(forSerial: true);
  for (final entry in entries) {
    tally.add(entry);
  }
  return tally._toAggregate();
}

List<FileTypeCount> _sortedTypeCounts(Map<String, int> counts) {
  final types =
      [
        for (final entry in counts.entries)
          FileTypeCount(entry.key, entry.value),
      ]..sort((a, b) {
        final count = b.count.compareTo(a.count);
        return count != 0 ? count : a.extension.compareTo(b.extension);
      });
  return List.unmodifiable(types);
}
