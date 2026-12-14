import 'package:flutter/material.dart';

import '../../state/app_scope.dart';
import '../../l10n/app_locale.dart';
import '../../l10n/app_strings.dart';
import '../../l10n/localized_error.dart';
import '../../models/app_settings.dart';
import '../../services/maintenance_metadata_snapshot.dart';
import '../../services/performance_manager.dart';
import '../../state/app_state.dart';
import '../../theme/app_theme.dart';
import '../../utils/file_formatters.dart';
import '../widgets/custom_passphrase_dialog.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  AppState? _state;
  AppSettings? _observedSettings;
  bool _preview = true;
  bool _keepPreviewThumbnails = true;
  int _previewConcurrency = 1;
  double _threads = 4;
  double _uploads = 2;
  bool _autoResumeTransfers = false;
  bool _transferNotificationsEnabled = true;
  bool _keepTransferHistory = true;
  bool _cleanTemporaryOnCancel = true;
  ThemeMode _themeMode = ThemeMode.system;
  String _language = 'system';
  String _videoPreviewQuality = 'low';
  int _videoPrefetchChunks = 1;
  String _fileEncryptionMode = 'standard';
  PerformanceMode _performanceMode = PerformanceMode.automatic;
  bool _encryptionBusy = false;
  Future<int>? _cacheSizeFuture;
  bool _cacheSizeLoadScheduled = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final state = AppScope.watch(context, AppAspect.settings);
    final settings = state.settings;
    if (identical(state, _state) && identical(settings, _observedSettings)) {
      return;
    }
    _state = state;
    _observedSettings = settings;
    _preview = settings.previewEnabled;
    _keepPreviewThumbnails = settings.keepPreviewThumbnails;
    _previewConcurrency = settings.previewLoadConcurrency;
    _threads = settings.downloadThreads.toDouble();
    _uploads = settings.maxParallelUploads.toDouble();
    _autoResumeTransfers = settings.autoResumeTransfers;
    _transferNotificationsEnabled = settings.transferNotificationsEnabled;
    _keepTransferHistory = settings.keepTransferHistory;
    _cleanTemporaryOnCancel = settings.cleanTemporaryOnCancel;
    _themeMode = state.themeMode;
    final locale = preferredAppLocale(settings.language);
    _language = locale == null ? 'system' : appLanguagePreference(locale);
    _videoPreviewQuality = settings.videoPreviewQuality;
    _videoPrefetchChunks = settings.videoPrefetchChunks;
    _fileEncryptionMode = settings.fileEncryptionMode;
    _performanceMode = performanceModeFromStorage(settings.performanceMode);
  }

  void _scheduleCacheSizeLoad() {
    if (_cacheSizeLoadScheduled) {
      return;
    }
    _cacheSizeLoadScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      final future = AppScope.read(context).previewCacheSizeBytes();
      setState(() {
        _cacheSizeFuture = future;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final useColumns = constraints.maxWidth >= 760;
        final horizontalPadding = useColumns ? 24.0 : 16.0;
        return Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: useColumns ? 1040 : 680),
            child: !useColumns
                ? ListView.builder(
                    padding: EdgeInsets.fromLTRB(
                      horizontalPadding,
                      10,
                      horizontalPadding,
                      24,
                    ),
                    itemCount: 9,
                    itemBuilder: (context, index) => switch (index) {
                      0 => _buildAppearanceSection(context),
                      2 => _buildAppSettingsSection(context),
                      4 => _buildFileProtectionSection(context),
                      6 => _buildCacheAndDataSection(context),
                      8 => _buildConnectionStatus(context),
                      _ => SizedBox(
                        height: index == 1
                            ? 24
                            : index == 7
                            ? 18
                            : 22,
                      ),
                    },
                  )
                : ListView(
                    padding: EdgeInsets.fromLTRB(
                      horizontalPadding,
                      10,
                      horizontalPadding,
                      24,
                    ),
                    children: [
                      if (useColumns)
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  _buildAppearanceSection(context),
                                  const SizedBox(height: 26),
                                  _buildCacheAndDataSection(context),
                                  const SizedBox(height: 18),
                                  _buildConnectionStatus(context),
                                ],
                              ),
                            ),
                            const SizedBox(width: 36),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  _buildAppSettingsSection(context),
                                  const SizedBox(height: 26),
                                  _buildFileProtectionSection(context),
                                ],
                              ),
                            ),
                          ],
                        ),
                    ],
                  ),
          ),
        );
      },
    );
  }

  Widget _buildAppearanceSection(BuildContext context) {
    final state = AppScope.read(context);
    final strings = AppStrings.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionTitle(strings.appearance),
        Text(strings.theme),
        const SizedBox(height: 8),
        SegmentedButton<ThemeMode>(
          segments: [
            ButtonSegment(
              value: ThemeMode.system,
              icon: const Icon(Icons.brightness_auto_outlined),
              label: Text(strings.system),
            ),
            ButtonSegment(
              value: ThemeMode.dark,
              icon: const Icon(Icons.dark_mode_outlined),
              label: Text(strings.dark),
            ),
            ButtonSegment(
              value: ThemeMode.light,
              icon: const Icon(Icons.light_mode_outlined),
              label: Text(strings.light),
            ),
          ],
          selected: {_themeMode},
          onSelectionChanged: (value) {
            final selected = value.first;
            setState(() => _themeMode = selected);
            state.setThemeMode(selected);
          },
        ),
        const SizedBox(height: 16),
        Text(strings.language),
        const SizedBox(height: 8),
        SegmentedButton<String>(
          segments: [
            ButtonSegment(value: 'system', label: Text(strings.system)),
            for (final locale in AppLocalizations.supportedLocales.reversed)
              ButtonSegment(
                value: appLanguagePreference(locale),
                label: Text(
                  strings.languageOption(
                    locale.toLanguageTag(),
                    lookupAppLocalizations(locale).languageAutonym,
                  ),
                ),
              ),
          ],
          selected: {_language},
          onSelectionChanged: (value) {
            final selected = value.first;
            setState(() => _language = selected);
            state.setLanguage(selected);
          },
        ),
      ],
    );
  }

  Widget _buildAppSettingsSection(BuildContext context) {
    final state = AppScope.read(context);
    final strings = AppStrings.of(context);
    final status = switch (state.resourceBudgetStatus) {
      ResourceBudgetStatus.measuring => strings.performanceMeasuring,
      ResourceBudgetStatus.ready => strings.performanceReady,
      ResourceBudgetStatus.constrained => strings.performanceConstrained,
      ResourceBudgetStatus.network => strings.performanceNetworkLimited,
      ResourceBudgetStatus.offline => strings.performanceOffline,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionTitle(strings.appSettings),
        Text(
          _performanceLabel(_performanceMode, strings),
          style: Theme.of(context).textTheme.titleMedium,
        ),
        const SizedBox(height: 4),
        Text(status),
        Text(strings.performanceSummary),
        ExpansionTile(
          key: const PageStorageKey('performance-advanced'),
          tilePadding: EdgeInsets.zero,
          title: Text(strings.performanceAdvanced),
          children: [_buildAdvancedPerformance(context, state, strings)],
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(strings.autoResumeTransfers),
          value: _autoResumeTransfers,
          onChanged: (value) {
            setState(() => _autoResumeTransfers = value);
            state.setAutoResumeTransfers(value);
          },
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(strings.transferNotifications),
          subtitle: Text(strings.transferNotificationsDescription),
          value: _transferNotificationsEnabled,
          onChanged: (value) async {
            final enabled = await state.setTransferNotificationsEnabled(value);
            if (!mounted) return;
            setState(() => _transferNotificationsEnabled = enabled);
          },
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(strings.keepTransferHistory),
          value: _keepTransferHistory,
          onChanged: (value) {
            setState(() => _keepTransferHistory = value);
            state.setKeepTransferHistory(value);
          },
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(strings.cleanTemporaryOnCancel),
          value: _cleanTemporaryOnCancel,
          onChanged: (value) {
            setState(() => _cleanTemporaryOnCancel = value);
            state.setCleanTemporaryOnCancel(value);
          },
        ),
      ],
    );
  }

  Widget _buildAdvancedPerformance(
    BuildContext context,
    AppState state,
    AppLocalizations strings,
  ) {
    final profile = state.performanceProfile;
    final manual = _performanceMode == PerformanceMode.manual;
    final previewEnabled = manual ? _preview : profile.previewsEnabled;
    final previewConcurrency = manual
        ? _previewConcurrency
        : profile.maxConcurrentPreviewLoads;
    final downloadThreads = manual
        ? _threads.round()
        : profile.maxConcurrentDownloads;
    final parallelUploads = manual
        ? _uploads.round()
        : profile.maxConcurrentUploads;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildPerformanceSelector(state, strings),
        const SizedBox(height: 14),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(strings.previews),
          subtitle: Text(strings.previewsDescription),
          value: previewEnabled,
          onChanged: manual
              ? (value) {
                  setState(() => _preview = value);
                  state.setPreviewEnabled(value);
                }
              : null,
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(strings.keepPreviewThumbnails),
          subtitle: Text(strings.keepPreviewThumbnailsDescription),
          value: _keepPreviewThumbnails,
          onChanged: profile.previewsEnabled
              ? (value) {
                  setState(() => _keepPreviewThumbnails = value);
                  state.setKeepPreviewThumbnails(value);
                }
              : null,
        ),
        const SizedBox(height: 10),
        Text(strings.previewLoadConcurrency(previewConcurrency)),
        const SizedBox(height: 8),
        Slider(
          value: previewConcurrency.toDouble(),
          min: 1,
          max: AppSettings.maxPreviewLoadConcurrency.toDouble(),
          divisions: AppSettings.maxPreviewLoadConcurrency - 1,
          label: previewConcurrency.toString(),
          onChanged: manual && previewEnabled
              ? (value) => setState(() => _previewConcurrency = value.round())
              : null,
          onChangeEnd: manual && previewEnabled
              ? (value) => state.setPreviewLoadConcurrency(value.round())
              : null,
        ),
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            strings.previewLoadConcurrencyDescription,
            style: TextStyle(color: Theme.of(context).hintColor, fontSize: 12),
          ),
        ),
        const SizedBox(height: 18),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(strings.generateVideoPreviews480p),
          subtitle: Text(strings.generateVideoPreviews480pDescription),
          value: state.settings.generateVideoPreviews480p,
          onChanged: state.setGenerateVideoPreviews480p,
        ),
        const SizedBox(height: 12),
        Text(strings.videoPreviewQuality),
        const SizedBox(height: 8),
        SegmentedButton<String>(
          segments: [
            ButtonSegment(
              value: 'low',
              icon: const Icon(Icons.network_check_outlined),
              label: Text(strings.videoPreviewLow),
            ),
            ButtonSegment(
              value: 'original',
              icon: const Icon(Icons.high_quality_outlined),
              label: Text(strings.videoPreviewOriginal),
            ),
          ],
          selected: {_videoPreviewQuality},
          onSelectionChanged: (value) {
            final selected = value.first;
            setState(() => _videoPreviewQuality = selected);
            state.setVideoPreviewQuality(selected);
          },
        ),
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            strings.videoPreviewQualityDescription,
            style: TextStyle(color: Theme.of(context).hintColor, fontSize: 12),
          ),
        ),
        const SizedBox(height: 18),
        Text(strings.videoPrefetchSetting(_videoPrefetchChunks)),
        Slider(
          value: _videoPrefetchChunks.toDouble(),
          min: 0,
          max: 6,
          divisions: 6,
          label: _videoPrefetchChunks.toString(),
          onChanged: (value) =>
              setState(() => _videoPrefetchChunks = value.round()),
          onChangeEnd: (value) => state.setVideoPrefetchChunks(value.round()),
        ),
        Text(
          strings.videoPrefetchDescription,
          style: TextStyle(color: Theme.of(context).hintColor, fontSize: 12),
        ),
        const SizedBox(height: 18),
        Text(strings.parallelDownloads(downloadThreads)),
        Slider(
          value: downloadThreads.toDouble(),
          min: 1,
          max: 16,
          divisions: 15,
          label: downloadThreads.toString(),
          onChanged: manual
              ? (value) => setState(() => _threads = value)
              : null,
          onChangeEnd: manual
              ? (value) => state.setDownloadThreads(value.round())
              : null,
        ),
        const SizedBox(height: 6),
        Text(strings.maxParallelUploads(parallelUploads)),
        Slider(
          value: parallelUploads.toDouble(),
          min: 1,
          max: 16,
          divisions: 15,
          label: parallelUploads.toString(),
          onChanged: manual
              ? (value) => setState(() => _uploads = value)
              : null,
          onChangeEnd: manual
              ? (value) => state.setMaxParallelUploads(value.round())
              : null,
        ),
        if (_performanceMode != PerformanceMode.automatic)
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: TextButton(
              onPressed: () =>
                  _selectPerformance(state, PerformanceMode.automatic),
              child: Text(strings.performanceRestoreAutomatic),
            ),
          ),
      ],
    );
  }

  String _performanceLabel(PerformanceMode mode, AppLocalizations strings) =>
      switch (mode) {
        PerformanceMode.automatic => strings.performanceAutomatic,
        PerformanceMode.minimum => strings.performanceMinimum,
        PerformanceMode.standard => strings.performanceStandard,
        PerformanceMode.balanced => strings.performanceBalanced,
        PerformanceMode.full => strings.performanceFull,
        PerformanceMode.manual => strings.performanceManual,
      };

  void _selectPerformance(AppState state, PerformanceMode mode) {
    setState(() => _performanceMode = mode);
    state.setPerformanceMode(mode);
  }

  Widget _buildPerformanceSelector(AppState state, AppLocalizations strings) {
    final profile = state.performanceProfile;
    final totalRam = state.runtimeMemoryInfo?.totalBytes ?? 0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButtonFormField<PerformanceMode>(
          key: ValueKey(_performanceMode),
          initialValue: _performanceMode,
          decoration: InputDecoration(labelText: strings.performanceMode),
          items: PerformanceMode.values
              .map(
                (mode) => DropdownMenuItem<PerformanceMode>(
                  value: mode,
                  child: Text(_performanceLabel(mode, strings)),
                ),
              )
              .toList(growable: false),
          onChanged: (value) {
            if (value == null) return;
            _selectPerformance(state, value);
          },
        ),
        const SizedBox(height: 8),
        if (totalRam > 0)
          Text(
            strings.performanceDetectedRam(
              '${(totalRam / (1024 * 1024 * 1024)).toStringAsFixed(1)} GB',
            ),
          ),
        Text(
          strings.performanceEffectiveLimits(
            profile.maxConcurrentUploadParts,
            profile.maxConcurrentDownloadParts,
            profile.previewsEnabled ? profile.maxConcurrentPreviewLoads : 0,
            profile.videoPrefetchChunks,
          ),
        ),
        if (_performanceMode == PerformanceMode.manual)
          Text(strings.performanceManualLimits),
      ],
    );
  }

  Widget _buildFileProtectionSection(BuildContext context) {
    final strings = AppStrings.of(context);
    final standardAvailable = AppScope.read(
      context,
    ).standardFileProtectionAvailable;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionTitle(strings.fileProtection),
        if (standardAvailable)
          SegmentedButton<String>(
            segments: [
              ButtonSegment<String>(
                value: 'standard',
                icon: const Icon(Icons.shield_outlined),
                label: Text(strings.standardProtection),
              ),
              ButtonSegment<String>(
                value: 'custom',
                icon: const Icon(Icons.key_outlined),
                label: Text(strings.customProtection),
              ),
            ],
            selected: {_fileEncryptionMode},
            onSelectionChanged: _encryptionBusy
                ? null
                : (selection) => _selectEncryptionMode(selection.first),
          )
        else
          OutlinedButton.icon(
            onPressed: _encryptionBusy
                ? null
                : () => _selectEncryptionMode('custom'),
            icon: const Icon(Icons.key_outlined),
            label: Text(strings.customProtection),
          ),
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
            !standardAvailable || _fileEncryptionMode == 'custom'
                ? strings.customProtectionDescription
                : strings.standardProtectionDescription,
            style: TextStyle(color: Theme.of(context).hintColor),
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            OutlinedButton.icon(
              onPressed: _encryptionBusy ? null : _importCustomKey,
              icon: const Icon(Icons.file_open_outlined),
              label: Text(strings.importRecoveryKey),
            ),
            if (_fileEncryptionMode == 'custom')
              OutlinedButton.icon(
                onPressed: _encryptionBusy ? null : _exportCustomKey,
                icon: const Icon(Icons.download_outlined),
                label: Text(strings.exportRecoveryKey),
              ),
          ],
        ),
        if (_encryptionBusy) ...[
          const SizedBox(height: 12),
          const LinearProgressIndicator(),
        ],
      ],
    );
  }

  Future<void> _selectEncryptionMode(String mode) async {
    final state = AppScope.read(context);
    if (mode == 'standard') {
      await state.setFileEncryptionMode('standard');
      if (mounted) {
        setState(() => _fileEncryptionMode = 'standard');
      }
      return;
    }

    _setEncryptionBusy(true);
    try {
      if (!await state.hasActiveCustomEncryptionKey()) {
        if (!mounted) return;
        final passphrase = await requestCustomPassphrase(context);
        if (passphrase == null || !mounted) {
          return;
        }
        await state.createCustomEncryptionKey(passphrase);
      } else {
        await state.setFileEncryptionMode('custom');
      }
      if (!mounted) return;
      setState(() => _fileEncryptionMode = 'custom');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppStrings.of(context).customKeyEnabled)),
      );
    } catch (error) {
      _showEncryptionError(error);
    } finally {
      _setEncryptionBusy(false);
    }
  }

  Future<void> _importCustomKey() async {
    final state = AppScope.read(context);
    _setEncryptionBusy(true);
    try {
      final imported = await state.importCustomEncryptionKey(
        authorize: (protected) => mounted
            ? requestRecoveryPassword(context, legacy: !protected)
            : Future<String?>.value(),
      );
      if (!imported || !mounted) return;
      setState(() => _fileEncryptionMode = 'custom');
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppStrings.of(context).customKeyImported)),
      );
    } catch (error) {
      _showEncryptionError(error);
    } finally {
      _setEncryptionBusy(false);
    }
  }

  Future<void> _exportCustomKey() async {
    final password = await requestRecoveryPassword(context, export: true);
    if (password == null || !mounted) return;

    _setEncryptionBusy(true);
    try {
      await AppScope.read(context).exportCustomEncryptionKey(password);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppStrings.of(context).recoveryKeyExported)),
      );
    } catch (error) {
      _showEncryptionError(error);
    } finally {
      _setEncryptionBusy(false);
    }
  }

  void _setEncryptionBusy(bool value) {
    if (mounted && _encryptionBusy != value) {
      setState(() => _encryptionBusy = value);
    }
  }

  void _showEncryptionError(Object error) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(localizedError(error, AppStrings.of(context)))),
    );
  }

  Widget _buildCacheAndDataSection(BuildContext context) {
    _scheduleCacheSizeLoad();
    final state = AppScope.read(context);
    final strings = AppStrings.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionTitle(strings.cacheAndData),
        OutlinedButton.icon(
          onPressed: () async {
            await state.clearPreviewCache();
            if (mounted) {
              setState(() {
                _cacheSizeFuture = state.previewCacheSizeBytes();
              });
            }
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(strings.previewCacheCleared)),
            );
          },
          icon: const Icon(Icons.cleaning_services_outlined),
          label: Text(strings.clearPreviewCache),
        ),
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text(
            strings.clearPreviewCacheDescription,
            style: TextStyle(color: Theme.of(context).hintColor, fontSize: 12),
          ),
        ),
        const SizedBox(height: 8),
        FutureBuilder<int>(
          future: _cacheSizeFuture,
          builder: (context, snapshot) {
            final size = FileFormatters.bytes(snapshot.data ?? 0);
            return Text(
              strings.previewCacheSize(size),
              style: TextStyle(color: Theme.of(context).hintColor),
            );
          },
        ),
      ],
    );
  }

  Widget _buildConnectionStatus(BuildContext context) {
    final state = AppScope.read(context);
    final strings = AppStrings.of(context);
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Theme.of(context).cardColor,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Theme.of(context).dividerColor),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(
                state.settings.isConfigured
                    ? Icons.cloud_done
                    : Icons.cloud_off,
                color: state.settings.isConfigured
                    ? AppColors.success
                    : AppColors.warning,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  state.settings.isConfigured
                      ? strings.readyConfig
                      : strings.pendingConfig,
                ),
              ),
            ],
          ),
          if (state.settings.isConfigured) ...[
            const Divider(),
            AnimatedBuilder(
              animation: Listenable.merge([state, state.indexAuditProgress]),
              builder: (context, _) {
                final audit = state.latestIndexAudit;
                final progress = state.indexAuditProgress.value;
                final locale = MaterialLocalizations.of(context);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      strings.indexAuditTitle,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    if (progress != null)
                      _IndexAuditProgressView(progress)
                    else if (state.indexAuditError case final message?)
                      Text(
                        message,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      )
                    else if (audit == null)
                      Text(strings.indexAuditEmpty),
                    if (audit != null && progress == null) ...[
                      Text(
                        '${locale.formatShortDate(audit.completedAt)} · ${locale.formatTimeOfDay(TimeOfDay.fromDateTime(audit.completedAt))}',
                      ),
                      for (final (label, count) in [
                        (strings.indexAuditItemsFound, audit.itemsFound),
                        (strings.indexAuditFolders, audit.folders),
                        (
                          strings.indexAuditRepairedSerials,
                          audit.serialsRepaired,
                        ),
                        (
                          strings.indexAuditPendingSerials,
                          audit.serialsPending,
                        ),
                        (strings.indexAuditFiles, audit.files),
                        (strings.indexAuditPayloads, audit.filesWithPayload),
                        (strings.indexAuditDuplicates, audit.duplicateRecords),
                        (
                          strings.indexAuditDestinations,
                          audit.wrongDestinations,
                        ),
                        (strings.indexAuditOrphans, audit.orphanRecords),
                        (strings.indexAuditSerials, audit.serialDifferences),
                        (strings.indexAuditUnverified, audit.unverified),
                        (strings.indexAuditPending, audit.pendingOperations),
                        if (audit.journalMessages case final count?)
                          (strings.indexAuditJournal, count),
                      ])
                        Row(
                          children: [
                            Expanded(child: Text(label)),
                            Text(locale.formatDecimal(count)),
                          ],
                        ),
                    ],
                    if (state.canRunIndexAudit)
                      TextButton(
                        onPressed: state.indexAuditRunning
                            ? null
                            : state.requestIndexAudit,
                        child: Text(strings.indexAuditRun),
                      ),
                  ],
                );
              },
            ),
          ],
        ],
      ),
    );
  }
}

class _IndexAuditProgressView extends StatelessWidget {
  const _IndexAuditProgressView(this.progress);

  final MaintenanceAuditProgress progress;

  @override
  Widget build(BuildContext context) {
    final strings = AppStrings.of(context);
    final locale = MaterialLocalizations.of(context);
    final phase = switch (progress.phase) {
      MaintenanceAuditPhase.preparing => strings.indexAuditRunning,
      MaintenanceAuditPhase.readingMetadata =>
        strings.indexAuditReadingMetadata,
      MaintenanceAuditPhase.repairingSerials =>
        strings.indexAuditRepairingSerials,
      MaintenanceAuditPhase.checkingSerials =>
        strings.indexAuditCheckingSerials,
      MaintenanceAuditPhase.listingThreads => strings.indexAuditListingThreads,
      MaintenanceAuditPhase.checkingThreads =>
        strings.indexAuditCheckingThreads,
    };
    final processed = locale.formatDecimal(progress.processed);
    final total = locale.formatDecimal(progress.total);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(phase),
        if (progress.total > 0) ...[
          const SizedBox(height: 8),
          LinearProgressIndicator(
            value: (progress.processed / progress.total).clamp(0.0, 1.0),
            semanticsLabel: phase,
            semanticsValue: '$processed / $total',
          ),
        ],
        const SizedBox(height: 8),
        for (final (label, value) in [
          if (progress.total > 0)
            (
              progress.phase == MaintenanceAuditPhase.checkingThreads
                  ? strings.indexAuditProcessedThreads
                  : strings.indexAuditProcessedFolders,
              '$processed / $total',
            ),
          (strings.indexAuditItemsFound, locale.formatDecimal(progress.items)),
          (
            strings.indexAuditRepairedSerials,
            locale.formatDecimal(progress.serialsRepaired),
          ),
          (
            strings.indexAuditPendingSerials,
            locale.formatDecimal(progress.serialsPending),
          ),
          (strings.indexAuditFiles, locale.formatDecimal(progress.files)),
          (
            strings.indexAuditMessagesRead,
            locale.formatDecimal(progress.metadataMessages),
          ),
          (
            strings.indexAuditStorageFound,
            FileFormatters.bytes(progress.storedBytes),
          ),
        ])
          Row(
            children: [
              Expanded(child: Text(label)),
              Text(value),
            ],
          ),
      ],
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Text(
        text,
        style: Theme.of(
          context,
        ).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700),
      ),
    );
  }
}
