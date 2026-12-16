import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/metadata_entry.dart';
import '../models/organessonium_file.dart';
import '../models/synchronized_device.dart';
import '../repositories/device_repository.dart';
import '../services/debug_log_service.dart';

enum DevicesViewStatus { loading, empty, loaded, error }

class DevicesViewModel extends ChangeNotifier {
  DevicesViewModel(this._repository);

  final DeviceRepository _repository;
  final List<_DevicePage> _pages = [];
  List<SynchronizedDevice> _devices = const [];
  DevicesViewStatus _status = DevicesViewStatus.loading;
  Object? _error;
  Future<void> Function()? _retryOperation;
  bool _disposed = false;
  int _navigationRequest = 0;
  OrganessoniumFile? _openingFolder;

  DevicesViewStatus get status => _status;
  Object? get error => _error;
  bool get atRoot => _pages.isEmpty;
  List<SynchronizedDevice> get devices => _devices;
  List<OrganessoniumFile> get currentItems =>
      atRoot ? const [] : _pages.last.contents.entries;
  OrganessoniumFile? get currentFolder =>
      atRoot ? null : _pages.last.contents.parent;

  /// The requested folder remains visible in the header while its serial loads.
  OrganessoniumFile? get displayedFolder => _openingFolder ?? currentFolder;

  String get currentParentId =>
      currentFolder?.id ?? organessoniumSynchronizedRootFolderId;

  SynchronizedDevice? deviceById(String id) {
    for (final device in _devices) {
      if (device.id == id) return device;
    }
    return null;
  }

  Future<void> loadDevices({bool refresh = false}) async {
    _openingFolder = null;
    final request = _setLoading();
    try {
      final devices = refresh
          ? await _repository.refreshDevices()
          : await _repository.loadDevices();
      if (!_isCurrent(request)) return;
      _devices = devices;
      _pages.clear();
      _error = null;
      _retryOperation = null;
      _status = devices.isEmpty
          ? DevicesViewStatus.empty
          : DevicesViewStatus.loaded;
      _notify();
    } catch (error, stackTrace) {
      if (!_isCurrent(request)) return;
      _setError(error, stackTrace, () => loadDevices(refresh: refresh));
    }
  }

  Future<void> openDevice(SynchronizedDevice device) {
    return _openFolder(device.folder);
  }

  Future<void> openFolder(OrganessoniumFile folder) {
    return _openFolder(folder);
  }

  Future<void> reloadCurrent({bool refresh = true}) async {
    if (_openingFolder case final folder?) {
      await _openFolder(folder, refresh: refresh);
      return;
    }
    if (atRoot) {
      await loadDevices(refresh: refresh);
      return;
    }
    final parent = _pages.last.contents.parent;
    final request = _setLoading();
    try {
      final contents = refresh
          ? await _repository.refreshContents(parent)
          : await _repository.loadContents(parent);
      if (!_isCurrent(request)) return;
      _pages[_pages.length - 1] = _DevicePage(contents);
      _error = null;
      _retryOperation = null;
      _status = DevicesViewStatus.loaded;
      _notify();
    } catch (error, stackTrace) {
      if (!_isCurrent(request)) return;
      _setError(error, stackTrace, reloadCurrent);
    }
  }

  Future<void> retry() async {
    final operation = _retryOperation;
    if (operation != null) {
      await operation();
    }
  }

  void goBack() {
    _navigationRequest++;
    _retryOperation = null;
    if (_openingFolder != null || _status == DevicesViewStatus.error) {
      _openingFolder = null;
      _error = null;
      _status = atRoot
          ? (_devices.isEmpty
                ? DevicesViewStatus.empty
                : DevicesViewStatus.loaded)
          : DevicesViewStatus.loaded;
      _notify();
      return;
    }
    if (_pages.isEmpty) return;
    _pages.removeLast();
    _status = atRoot && _devices.isEmpty
        ? DevicesViewStatus.empty
        : DevicesViewStatus.loaded;
    _notify();
  }

  Future<void> _openFolder(
    OrganessoniumFile folder, {
    bool refresh = false,
  }) async {
    _openingFolder = folder;
    final request = _setLoading();
    try {
      final contents = refresh
          ? await _repository.refreshContents(folder)
          : await _repository.loadContents(folder);
      if (!_isCurrent(request)) return;
      _openingFolder = null;
      _pages.add(_DevicePage(contents));
      _error = null;
      _retryOperation = null;
      _status = DevicesViewStatus.loaded;
      _notify();
    } catch (error, stackTrace) {
      if (!_isCurrent(request)) return;
      _setError(error, stackTrace, () => _openFolder(folder, refresh: refresh));
    }
  }

  bool _isCurrent(int request) => !_disposed && request == _navigationRequest;

  int _setLoading() {
    final request = ++_navigationRequest;
    _status = DevicesViewStatus.loading;
    _error = null;
    _retryOperation = null;
    _notify();
    return request;
  }

  void _setError(
    Object error,
    StackTrace stackTrace,
    Future<void> Function() retryOperation,
  ) {
    unawaited(
      DebugLogService.instance.log(
        'devices.error',
        error: error,
        stackTrace: stackTrace,
      ),
    );
    _error = error;
    _retryOperation = retryOperation;
    _status = DevicesViewStatus.error;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

class _DevicePage {
  const _DevicePage(this.contents);

  final DeviceFolderContents contents;
}
