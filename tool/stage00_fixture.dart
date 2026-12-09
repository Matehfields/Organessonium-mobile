import 'dart:async';

import 'package:organessonium/src/models/app_settings.dart';
import 'package:organessonium/src/models/organessonium_file.dart';
import 'package:organessonium/src/models/transfer_task.dart';
import 'package:organessonium/src/services/preview_load_coordinator.dart';
import 'package:organessonium/src/state/app_state.dart';

/// Synthetic library for the existing shell. It never initializes an account.
class Stage00Fixture extends AppState {
  Stage00Fixture({
    required int fileCount,
    this.thumbnailPaths = const [],
    this.slowReads = false,
    this.showOffline = false,
    bool simultaneousTransfers = false,
    Duration? transferTick = const Duration(milliseconds: 500),
  }) : super(
         settings: const AppSettings(language: 'pt-BR', themeMode: 'dark'),
       ) {
    showLibrary(fileCount);
    if (simultaneousTransfers) {
      _simulatedTransfers = [
        TransferTask.create(
          id: 'fixture-upload',
          title: 'Envio de teste',
          direction: TransferDirection.upload,
          sizeBytes: 1024 * 1024,
        ).copyWith(status: TransferStatus.active, message: 'Enviando'),
        TransferTask.create(
          id: 'fixture-download',
          title: 'Download de teste',
          direction: TransferDirection.download,
          sizeBytes: 1024 * 1024,
        ).copyWith(status: TransferStatus.active, message: 'Baixando'),
      ];
      if (transferTick != null) {
        _transferTimer = Timer.periodic(transferTick, (timer) {
          _simulatedTransfers = [
            for (final transfer in _simulatedTransfers)
              transfer.copyWith(progress: (timer.tick % 120) / 120),
          ];
          notifyListeners();
        });
      }
    }
  }

  final List<String> thumbnailPaths;
  final bool slowReads;
  final bool showOffline;
  final _thumbnails = PreviewLoadCoordinator(
    maxConcurrency: 2,
    localConcurrency: 2,
  );
  List<TransferTask> _simulatedTransfers = const [];
  Timer? _transferTimer;
  bool _homeReady = false;

  @override
  bool get initialized => _homeReady;

  @override
  bool get startupLoading => !_homeReady;

  @override
  bool get libraryLoading => startupLoading;

  @override
  bool get offline => showOffline;

  @override
  List<TransferTask> get transfers => _simulatedTransfers;

  @override
  Future<List<OrganessoniumFile>> loadFavoriteSerial({
    bool refresh = false,
  }) async => files.where((file) => file.favorite).toList(growable: false);

  void showHome() {
    _homeReady = true;
    notifyListeners();
  }

  /// Replaces the fixture catalog and returns to its root.
  void showLibrary(int fileCount) {
    final folder = OrganessoniumFile.folder(
      'Pasta de teste',
      '/',
    ).copyWith(id: 'mock_fixture_folder');
    enterDemoMode(
      fixtureFiles: [
        if (fileCount > 0) folder,
        for (var index = 0; index < fileCount; index++) _file(index),
        if (fileCount > 0)
          _file(fileCount).copyWith(
            name: 'Imagem da pasta.png',
            path: '/Pasta de teste',
            parentFolderId: folder.id,
          ),
      ],
    );
  }

  OrganessoniumFile _file(int index) {
    return OrganessoniumFile(
      id: 'mock_fixture_$index',
      name: 'Imagem ${index.toString().padLeft(5, '0')}.png',
      threadId: 'mock_fixture_payload',
      namesMessageId: 'mock_fixture_message_$index',
      path: '/',
      type: OrganessoniumEntryType.file,
      sizeBytes: 1024 * (index + 1),
      uploadedAt: DateTime.utc(2026, 1, 1).add(Duration(seconds: index)),
      mimeType: 'image/png',
      favorite: index % 20 == 0,
      thumbnailPath: thumbnailPaths.isEmpty
          ? ''
          : thumbnailPaths[index % thumbnailPaths.length],
    );
  }

  @override
  PreviewLoadHandle requestThumbnail(
    OrganessoniumFile file, {
    PreviewLoadPriority priority = PreviewLoadPriority.distant,
    double order = double.maxFinite,
    bool allowLocalSource = false,
    bool allowOriginalDownload = true,
  }) {
    if (file.thumbnailPath.isEmpty) return PreviewLoadHandle.completed();
    _thumbnails.setLimits(
      remote: performanceProfile.maxConcurrentPreviewLoads,
      local: performanceProfile.localPreviewLoads,
    );
    return _thumbnails.request(
      key: file.id,
      priority: priority,
      order: order,
      localLookup: () async {
        if (slowReads) {
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
        return file.thumbnailPath;
      },
      remoteLoad: (_) async => null,
    );
  }

  @override
  void dispose() {
    _transferTimer?.cancel();
    unawaited(_thumbnails.dispose());
    super.dispose();
  }
}
