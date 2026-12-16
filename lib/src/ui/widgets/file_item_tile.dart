import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../l10n/app_strings.dart';
import '../../models/organessonium_file.dart';
import '../../services/preview_diagnostics.dart';
import '../../state/file_selection_controller.dart';
import 'file_item_selection.dart';
import 'file_thumbnail.dart';

class FileItemTile extends StatelessWidget {
  const FileItemTile({
    required this.file,
    required this.onOpen,
    required this.onMore,
    this._selectionMode = false,
    this._selected = false,
    this.selectionController,
    this.onToggleSelected,
    this.onLongPress,
    this.allowLongPressInSelection = false,
    this.showMore = true,
    super.key,
  });

  final OrganessoniumFile file;
  final VoidCallback onOpen;
  final VoidCallback onMore;
  final bool _selectionMode;
  final bool _selected;
  final FileSelectionController? selectionController;
  bool get selectionMode => selectionController?.active ?? _selectionMode;
  bool get selected => selectionController?.contains(file.id) ?? _selected;
  final VoidCallback? onToggleSelected;
  final VoidCallback? onLongPress;
  final bool allowLongPressInSelection;
  final bool showMore;

  @override
  Widget build(BuildContext context) {
    PreviewDiagnostics.instance.uiBuild(UiBuildRegion.fileTile);
    final strings = AppStrings.of(context);
    final theme = Theme.of(context);
    final thumbnail = FileThumbnail(file: file);
    Widget buildItem(
      BuildContext context,
      FileItemSelectionValue selection,
      Widget? content,
    ) {
      return ListTile(
        titleAlignment: ListTileTitleAlignment.center,
        selected: selection.selected,
        selectedTileColor: theme.colorScheme.primary.withValues(alpha: 0.12),
        contentPadding: const EdgeInsets.symmetric(horizontal: 4, vertical: 4),
        onTap: selection.active ? onToggleSelected : onOpen,
        onLongPress:
            selectionController != null &&
                selection.active &&
                !allowLongPressInSelection
            ? null
            : onLongPress,
        leading: content,
        title: Text(file.name, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          file.isFolder ? strings.folder : _fileKind(file, strings),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(color: theme.hintColor),
        ),
        trailing: selection.active
            ? _SelectionCircle(selected: selection.selected)
            : !showMore
            ? null
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (file.favorite)
                    Icon(
                      Icons.star_rounded,
                      size: 20,
                      color: theme.colorScheme.primary,
                    ),
                  IconButton(
                    tooltip: strings.moreOptions,
                    onPressed: onMore,
                    icon: const Icon(
                      Symbols.more_vert_rounded,
                      fill: 0,
                      weight: 400,
                      opticalSize: 24,
                    ),
                  ),
                ],
              ),
      );
    }

    final controller = selectionController;
    if (controller == null) {
      return buildItem(context, (
        active: _selectionMode,
        selected: _selected,
      ), thumbnail);
    }
    return FileItemSelection(
      controller: controller,
      fileId: file.id,
      builder: buildItem,
      child: thumbnail,
    );
  }

  String _fileKind(OrganessoniumFile file, AppLocalizations strings) {
    if (file.extension.isNotEmpty) {
      return file.extension.toUpperCase();
    }
    if (file.mimeType.isNotEmpty) {
      return file.mimeType;
    }
    return strings.file;
  }
}

class _SelectionCircle extends StatelessWidget {
  const _SelectionCircle({required this.selected});

  final bool selected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final color = selected
        ? theme.colorScheme.primary
        : theme.colorScheme.outline;
    return Container(
      width: 28,
      height: 28,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: selected ? color : Colors.transparent,
        border: Border.all(color: color, width: 2),
      ),
      child: selected
          ? Icon(Icons.check, size: 18, color: theme.colorScheme.onPrimary)
          : null,
    );
  }
}
