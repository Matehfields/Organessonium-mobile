import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../l10n/app_strings.dart';
import '../../models/organessonium_file.dart';
import '../../services/preview_diagnostics.dart';
import '../../state/file_selection_controller.dart';
import 'file_item_selection.dart';
import 'file_icons.dart';
import 'file_thumbnail.dart';

const _thumbnailRadius = 7.0;

class FileItemCard extends StatelessWidget {
  const FileItemCard({
    required this.file,
    required this.onOpen,
    required this.onMore,
    this._selectionMode = false,
    this._selected = false,
    this.selectionController,
    this.onToggleSelected,
    this.onLongPress,
    this.allowLongPressInSelection = false,
    this.leadingIcon,
    this.previewIcon,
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
  final IconData? leadingIcon;
  final IconData? previewIcon;
  final bool showMore;

  @override
  Widget build(BuildContext context) {
    PreviewDiagnostics.instance.uiBuild(UiBuildRegion.fileCard);
    final strings = AppStrings.of(context);
    final theme = Theme.of(context);
    final preview = Expanded(
      child: Stack(
        children: [
          Positioned.fill(
            child: _FileCardPreview(file: file, overrideIcon: previewIcon),
          ),
          if (file.favorite)
            Positioned(
              right: 6,
              bottom: 6,
              child: Icon(
                Icons.star_rounded,
                size: 20,
                color: theme.colorScheme.primary,
              ),
            ),
        ],
      ),
    );
    Widget buildItem(
      BuildContext context,
      FileItemSelectionValue selection,
      Widget? content,
    ) {
      final selectedColor = selection.selected
          ? theme.colorScheme.primary.withValues(alpha: 0.18)
          : null;
      return Card(
        clipBehavior: Clip.antiAlias,
        color: selectedColor,
        child: InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: selection.active ? onToggleSelected : onOpen,
          onLongPress:
              selectionController != null &&
                  selection.active &&
                  !allowLongPressInSelection
              ? null
              : onLongPress,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 10, 10, 11),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 40),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      _FileTypeIcon(file: file, overrideIcon: leadingIcon),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          file.name,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            fontSize: 13,
                            height: 1.16,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (selection.active)
                        _SelectionCircle(selected: selection.selected)
                      else if (showMore)
                        IconButton(
                          tooltip: strings.moreOptions,
                          onPressed: onMore,
                          visualDensity: VisualDensity.compact,
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                            width: 32,
                            height: 32,
                          ),
                          icon: const Icon(
                            Symbols.more_vert_rounded,
                            size: 22,
                            fill: 0,
                            weight: 400,
                            opticalSize: 24,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 8),
                content!,
              ],
            ),
          ),
        ),
      );
    }

    final controller = selectionController;
    if (controller == null) {
      return buildItem(context, (
        active: _selectionMode,
        selected: _selected,
      ), preview);
    }
    return FileItemSelection(
      controller: controller,
      fileId: file.id,
      builder: buildItem,
      child: preview,
    );
  }
}

class _FileCardPreview extends StatelessWidget {
  const _FileCardPreview({required this.file, this.overrideIcon});

  final OrganessoniumFile file;
  final IconData? overrideIcon;

  @override
  Widget build(BuildContext context) {
    if (overrideIcon != null) {
      return LayoutBuilder(
        builder: (context, constraints) {
          final shortest = constraints.biggest.shortestSide;
          final iconSize = (shortest * 0.58).clamp(72.0, 128.0).toDouble();
          return Center(
            child: Icon(
              overrideIcon,
              size: iconSize,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          );
        },
      );
    }
    if (file.isFolder) {
      return LayoutBuilder(
        builder: (context, constraints) {
          final shortest = constraints.biggest.shortestSide;
          final iconSize = (shortest * 1.02).clamp(96.0, 156.0).toDouble();
          return Center(
            child: FileThumbnail(file: file, size: iconSize, borderRadius: 0),
          );
        },
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) => FileThumbnail(
        file: file,
        width: constraints.maxWidth,
        height: constraints.maxHeight,
        borderRadius: _thumbnailRadius,
      ),
    );
  }
}

class _FileTypeIcon extends StatelessWidget {
  const _FileTypeIcon({required this.file, this.overrideIcon});

  final OrganessoniumFile file;
  final IconData? overrideIcon;

  @override
  Widget build(BuildContext context) {
    final icon = iconForFile(file);
    final color = icon.color;
    return SizedBox(
      width: 24,
      height: 24,
      child: Center(
        child: Icon(overrideIcon ?? icon.icon, color: color, size: 22),
      ),
    );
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
