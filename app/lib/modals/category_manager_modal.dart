import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../design/design.dart';
import '../motion/motion.dart';
import '../src/rust/api/types.dart';
import '../state/drag_sort.dart' show arrayMove;
import '../ui/controls/dashed_box.dart';
import '../ui/controls/text_input.dart';
import '../ui/core/button.dart';
import '../ui/core/i18n.dart';
import '../ui/core/tooltip.dart';
import '../ui/core/interaction.dart';
import '../ui/dnd/sortable.dart';
import '../ui/feedback/confirm_dialog.dart';
import '../ui/feedback/modal_shell.dart';
import '../ui/reusables/modal_kit.dart';
import '../ui/reusables/path_field.dart';
import '../ui/reusables/state_panel.dart';
import '../ui/shell/color_swatch_picker.dart';

String normalizeCategoryName(String value) => value.trim().toLowerCase();

class CategoryManagerModal extends StatefulWidget {
  const CategoryManagerModal({
    super.key,
    required this.categories,
    required this.onClose,
    required this.onCreate,
    required this.onUpdate,
    required this.onDelete,
    required this.onReorder,
    required this.onAssignFolder,
    required this.onUnassignFolder,
    this.projects = const [],
    this.pickFolder,
  });

  final List<Category> categories;
  final List<Project> projects;
  final VoidCallback onClose;
  final Future<Category> Function(String name, String color) onCreate;
  final Future<Category> Function(String id, String? name, String? color) onUpdate;
  final Future<void> Function(String id) onDelete;
  final Future<void> Function(List<String> orderedIds) onReorder;
  final Future<Category> Function(String id, String folder) onAssignFolder;
  final Future<Category> Function(String id, String folder) onUnassignFolder;
  final Future<String?> Function()? pickFolder;

  @override
  State<CategoryManagerModal> createState() => _CategoryManagerModalState();
}

class _CategoryManagerModalState extends State<CategoryManagerModal> {
  final TextEditingController _name = TextEditingController();
  String _color = categoryColors.first;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _name.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _submitNew() async {
    if (_busy) return;
    final trimmed = _name.text.trim();
    if (trimmed.isEmpty) {
      setState(() => _error = ghTr('category_name_required'));
      return;
    }
    if (widget.categories.any((c) => normalizeCategoryName(c.name) == normalizeCategoryName(trimmed))) {
      setState(() => _error = ghTr('category_name_taken'));
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.onCreate(trimmed, _color);
      if (mounted) {
        _name.clear();
        setState(() => _color = categoryColors.first);
      }
    } catch (e) {
      if (mounted) setState(() => _error = '$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final tr = context.tr.common;
    final count = widget.categories.length;
    final total = widget.projects.length;
    final addEnabled = !_busy && _name.text.trim().isNotEmpty;
    final radiusXl = BorderRadius.circular(theme.radiusXl / 2);
    return GhModalShell(
      icon: GhIcon(GhIcons.tags, size: theme.space(5), color: theme.accentBright),
      title: tr.manage_categories,
      maxWidth: GhModalWidth.x2l,
      onClose: _busy ? null : widget.onClose,
      footer: ghModalActions(
        leading: [
          Flexible(
            child: Text(
              count == 0 ? tr.no_categories_yet : '${ghTr('n_categories', count: count)} · ${ghTr('n_projects', count: total)}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.text(size: GhTextSize.xs, color: theme.muted),
            ),
          ),
        ],
        primary: GhButton(
          key: const ValueKey('categories-done'),
          onPressed: widget.onClose,
          label: tr.done,
          variant: GhButtonVariant.primary,
        ),
      ),
      child: Padding(
        padding: EdgeInsets.fromLTRB(theme.space(6), 0, theme.space(6), theme.space(6)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: theme.space(5),
          children: [
            Row(
              spacing: theme.space(2.5),
              children: [
                Expanded(
                  child: _FocusWithinBox(
                    builder: (focused) => GhAnimatedBox(
                      color: theme.raised,
                      borderRadius: radiusXl,
                      border: Border.all(color: focused ? theme.accentDim : theme.line),
                      child: Row(
                        children: [
                          Padding(
                            padding: EdgeInsetsDirectional.only(start: theme.space(3)),
                            child: GhColorSwatchPicker(
                              value: _color,
                              onChanged: (value) => setState(() => _color = value),
                              presets: categoryColors,
                              trigger: (context, open, toggle) => GhPressable(
                                onPressed: toggle,
                                expanded: open,
                                semanticLabel: tr.color_label,
                                borderRadius: BorderRadius.circular(999),
                                builder: (context, states) => AnimatedScale(
                                  scale: states.active ? 1.1 : 1,
                                  duration: GhMotion.of(context).css(GhDurations.interactive),
                                  child: Container(
                                    width: theme.space(6),
                                    height: theme.space(6),
                                    decoration: BoxDecoration(
                                      color: colorFromHex(_color),
                                      shape: BoxShape.circle,
                                      border: Border.all(color: theme.outline),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                          Expanded(
                            child: GhTextInput(
                              controller: _name,
                              placeholder: tr.new_category_placeholder,
                              onSubmitted: (_) => _submitNew(),
                              bordered: false,
                              padding: EdgeInsets.symmetric(horizontal: theme.space(3), vertical: theme.space(3)),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                GhButton(
                  key: const ValueKey('categories-add'),
                  onPressed: addEnabled ? _submitNew : null,
                  label: tr.add,
                  icon: GhIcons.plus,
                  variant: GhButtonVariant.primary,
                ),
              ],
            ),
            if (_error != null) GhAlertBox(tone: GhAlertTone.danger, text: _error),
            if (count == 0)
              GhStatePanel.empty(title: tr.no_categories_yet, message: tr.category_empty_hint, icon: GhIcons.tags)
            else
              SortableCategoryList(
                categories: widget.categories,
                projects: widget.projects,
                onUpdate: widget.onUpdate,
                onDelete: widget.onDelete,
                onReorder: widget.onReorder,
                onAssignFolder: widget.onAssignFolder,
                onUnassignFolder: widget.onUnassignFolder,
                onError: (message) => setState(() => _error = message),
                pickFolder: widget.pickFolder,
              ),
            if (count > 0)
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: theme.space(2),
                children: [
                  Padding(
                    padding: EdgeInsets.only(top: theme.space(0.5)),
                    child: GhIcon(GhIcons.folder, size: theme.space(3), color: theme.mutedText(0.6)),
                  ),
                  Expanded(
                    child: Text(
                      tr.category_folders_hint,
                      style: theme.text(size: GhTextSize.x2s, color: theme.mutedText(0.7), lineHeight: 1.625),
                    ),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

class GhDashedCircleBox extends StatelessWidget {
  const GhDashedCircleBox({super.key, required this.size, required this.child});

  final double size;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return GhDashedBox(
      color: theme.outline.withValues(alpha: 0.4),
      radius: BorderRadius.circular(theme.radiusCard),
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(color: theme.overlay, borderRadius: BorderRadius.circular(theme.radiusCard)),
        child: child,
      ),
    );
  }
}

class _FocusWithinBox extends StatefulWidget {
  const _FocusWithinBox({required this.builder});

  final Widget Function(bool focused) builder;

  @override
  State<_FocusWithinBox> createState() => _FocusWithinBoxState();
}

class _FocusWithinBoxState extends State<_FocusWithinBox> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onFocusChange: (value) => setState(() => _focused = value),
    child: widget.builder(_focused),
  );
}

class SortableCategoryList extends StatefulWidget {
  const SortableCategoryList({
    super.key,
    required this.categories,
    required this.onUpdate,
    required this.onDelete,
    required this.onReorder,
    required this.onAssignFolder,
    required this.onUnassignFolder,
    required this.onError,
    this.projects = const [],
    this.pickFolder,
  });

  final List<Category> categories;
  final List<Project> projects;
  final Future<Category> Function(String id, String? name, String? color) onUpdate;
  final Future<void> Function(String id) onDelete;
  final Future<void> Function(List<String> orderedIds) onReorder;
  final Future<Category> Function(String id, String folder) onAssignFolder;
  final Future<Category> Function(String id, String folder) onUnassignFolder;
  final ValueChanged<String?> onError;
  final Future<String?> Function()? pickFolder;

  @override
  State<SortableCategoryList> createState() => _SortableCategoryListState();
}

class _SortableCategoryListState extends State<SortableCategoryList> {
  late List<Category> _ordered = widget.categories;
  bool _dragging = false;
  bool _busy = false;
  String? _folderBusyId;
  String? _editingId;
  String? _addingFolderId;
  final TextEditingController _editName = TextEditingController();
  String _editColor = '';

  @override
  void didUpdateWidget(SortableCategoryList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_dragging) _ordered = widget.categories;
  }

  @override
  void dispose() {
    _editName.dispose();
    super.dispose();
  }

  void _reorder(String activeId, String? overId) {
    setState(() => _dragging = false);
    if (overId == null || overId == activeId) return;
    final ids = [for (final c in _ordered) c.id];
    final from = ids.indexOf(activeId);
    final to = ids.indexOf(overId);
    if (from < 0 || to < 0) return;
    final next = arrayMove(ids, from, to);
    final previous = _ordered;
    final rank = {for (var i = 0; i < next.length; i++) next[i]: i};
    setState(() => _ordered = [..._ordered]..sort((a, b) => (rank[a.id] ?? 0).compareTo(rank[b.id] ?? 0)));
    widget.onReorder(next).catchError((Object e) {
      if (mounted) setState(() => _ordered = previous);
      widget.onError('$e');
    });
  }

  Future<void> _assignFolder(Category category, String folder) async {
    setState(() {
      _folderBusyId = category.id;
      _addingFolderId = null;
    });
    widget.onError(null);
    try {
      await widget.onAssignFolder(category.id, folder);
    } catch (e) {
      widget.onError('$e');
    } finally {
      if (mounted) setState(() => _folderBusyId = null);
    }
  }

  Future<void> _removeFolder(Category category, String folder) async {
    setState(() => _folderBusyId = category.id);
    widget.onError(null);
    try {
      await widget.onUnassignFolder(category.id, folder);
    } catch (e) {
      widget.onError('$e');
    } finally {
      if (mounted) setState(() => _folderBusyId = null);
    }
  }

  void _startEdit(Category c) {
    setState(() {
      _editingId = c.id;
      _editColor = c.color;
    });
    _editName.text = c.name;
    widget.onError(null);
  }

  Future<void> _submitEdit(String id) async {
    final trimmed = _editName.text.trim();
    if (trimmed.isEmpty) {
      widget.onError(ghTr('category_name_required'));
      return;
    }
    if (widget.categories.any((c) => c.id != id && normalizeCategoryName(c.name) == normalizeCategoryName(trimmed))) {
      widget.onError(ghTr('category_name_taken'));
      return;
    }
    setState(() => _busy = true);
    widget.onError(null);
    try {
      Category? current;
      for (final c in widget.categories) {
        if (c.id == id) current = c;
      }
      await widget.onUpdate(id, trimmed != current?.name ? trimmed : null, _editColor != current?.color ? _editColor : null);
      if (mounted) setState(() => _editingId = null);
    } catch (e) {
      widget.onError('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmDelete(Category category) async {
    final tr = context.tr.common;
    final ok = await showGhConfirmDialog(
      context,
      title: tr.delete_category_title,
      description: tr.delete_category_desc.args({'name': category.name}),
      confirmLabel: tr.delete,
      variant: GhConfirmVariant.danger,
    );
    if (!ok || _busy) return;
    setState(() => _busy = true);
    widget.onError(null);
    try {
      await widget.onDelete(category.id);
    } catch (e) {
      widget.onError('$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _row(Category category, {bool first = false}) => _CategoryRow(
    category: category,
    first: first,
    projects: [
      for (final p in widget.projects)
        if (p.category == category.name) p,
    ],
    editing: _editingId == category.id,
    busy: _folderBusyId == category.id,
    editName: _editName,
    editColor: _editingId == category.id ? _editColor : '',
    onStartEdit: () => _startEdit(category),
    onSubmitEdit: () => _submitEdit(category.id),
    onCancelEdit: () => setState(() => _editingId = null),
    onEditColorChange: (value) => setState(() => _editColor = value),
    onConfirmDelete: () => _confirmDelete(category),
    onAssignFolder: (folder) => _assignFolder(category, folder),
    addingFolder: _addingFolderId == category.id,
    onAddingFolderChange: (adding) => setState(() => _addingFolderId = adding ? category.id : null),
    pickFolder: widget.pickFolder,
    onRemoveFolder: (folder) => _removeFolder(category, folder),
  );

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    return GhDndScope(
      onDragStart: (_) => setState(() => _dragging = true),
      onDragCancel: () => setState(() => _dragging = false),
      onDragEnd: _reorder,
      overlayBuilder: (context, id) {
        for (final c in _ordered) {
          if (c.id == id) {
            return DecoratedBox(
              decoration: BoxDecoration(
                color: theme.raised,
                borderRadius: BorderRadius.circular(theme.radiusLg),
                border: Border.all(color: theme.outline),
              ),
              child: _row(c, first: true),
            );
          }
        }
        return const SizedBox.shrink();
      },
      child: GhSortableContext(
        items: [for (final c in _ordered) c.id],
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: theme.raised,
            borderRadius: BorderRadius.circular(theme.radiusLg),
            border: Border.all(color: theme.line),
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(theme.radiusLg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < _ordered.length; i++)
                  GhSortableItem(
                    key: ValueKey(_ordered[i].id),
                    id: _ordered[i].id,
                    semanticLabel: _ordered[i].name,
                    disabled: _editingId == _ordered[i].id || _addingFolderId == _ordered[i].id,
                    child: _row(_ordered[i], first: i == 0),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CategoryRow extends StatefulWidget {
  const _CategoryRow({
    required this.category,
    required this.projects,
    required this.editing,
    required this.busy,
    required this.editName,
    required this.editColor,
    required this.onStartEdit,
    required this.onSubmitEdit,
    required this.onCancelEdit,
    required this.onEditColorChange,
    required this.onConfirmDelete,
    required this.onAssignFolder,
    required this.onRemoveFolder,
    this.first = false,
    this.pickFolder,
    this.addingFolder = false,
    this.onAddingFolderChange,
  });

  final bool first;
  final Category category;
  final List<Project> projects;
  final bool editing;
  final bool busy;
  final TextEditingController editName;
  final String editColor;
  final VoidCallback onStartEdit;
  final VoidCallback onSubmitEdit;
  final VoidCallback onCancelEdit;
  final ValueChanged<String> onEditColorChange;
  final VoidCallback onConfirmDelete;
  final ValueChanged<String> onAssignFolder;
  final ValueChanged<String> onRemoveFolder;
  final Future<String?> Function()? pickFolder;
  final bool addingFolder;
  final ValueChanged<bool>? onAddingFolderChange;

  @override
  State<_CategoryRow> createState() => _CategoryRowState();
}

class _CategoryRowState extends State<_CategoryRow> {
  bool _hovered = false;
  final TextEditingController _folder = TextEditingController();
  final FocusNode _folderNode = FocusNode(debugLabel: 'category folder');

  @override
  void didUpdateWidget(_CategoryRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Move focus into the new field so Enter and Escape reach it.
    if (widget.addingFolder && !oldWidget.addingFolder) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _folderNode.requestFocus();
      });
    }
  }

  @override
  void dispose() {
    _folder.dispose();
    _folderNode.dispose();
    super.dispose();
  }

  bool get _addingFolder => widget.addingFolder;

  Widget _folderField(GhTheme theme) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.escape): () {
        _folder.clear();
        widget.onAddingFolderChange?.call(false);
      },
    },
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: theme.space(1),
      children: [
        Expanded(
          child: GhPathField(
            key: ValueKey('category-folder-${widget.category.id}'),
            controller: _folder,
            kind: GhPathKind.folder,
            pick: widget.pickFolder,
            focusNode: _folderNode,
            showApply: true,
            applyLabel: context.tr.common.assign_folder,
            clearOnCommit: true,
            compactBrowse: true,
            enabled: !widget.busy,
            onCommitted: widget.onAssignFolder,
          ),
        ),
        _icon(theme, GhIcons.x, context.tr.common.cancel, () {
          _folder.clear();
          widget.onAddingFolderChange?.call(false);
        }),
      ],
    ),
  );

  Widget _icon(
    GhTheme theme,
    FaIconData icon,
    String label,
    VoidCallback onPressed, {
    Color? hoverColor,
    Color? hoverBackground,
    double size = 3.5,
    Color? color,
  }) {
    final radius = BorderRadius.circular(theme.radiusLg / 1.4);
    return GhPressable(
      onPressed: onPressed,
      semanticLabel: label,
      tooltip: label,
      borderRadius: radius,
      builder: (context, states) => GhAnimatedBox(
        color: states.active ? (hoverBackground ?? theme.base) : (hoverBackground ?? theme.base).withValues(alpha: 0),
        borderRadius: radius,
        padding: EdgeInsets.all(theme.space(2)),
        child: GhIcon(icon, size: theme.space(size), color: color ?? (states.active ? (hoverColor ?? theme.ink) : theme.muted)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = GhTheme.of(context);
    final category = widget.category;
    final color = colorFromHex(category.color);
    final projects = widget.projects;
    final indent = EdgeInsetsDirectional.only(start: theme.space(11), end: theme.space(4));
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: AnimatedContainer(
        duration: GhMotion.of(context).css(GhDurations.interactive),
        decoration: BoxDecoration(
          color: widget.editing
              ? theme.overlay.withValues(alpha: 0.5)
              : (_hovered ? theme.overlay.withValues(alpha: 0.35) : theme.raised.withValues(alpha: 0)),
          border: widget.first ? null : Border(top: BorderSide(color: theme.line)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                theme.space(4),
                theme.space(3),
                theme.space(4),
                widget.editing ? theme.space(3) : theme.space(1.5),
              ),
              child: widget.editing ? _editRow(theme) : _viewRow(theme, category, color, projects),
            ),
            if (!widget.editing)
              Padding(
                padding: indent.add(EdgeInsets.only(bottom: theme.space(_addingFolder ? 2 : 3))),
                child: Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: theme.space(1.5),
                  runSpacing: theme.space(1.5),
                  children: [for (final folder in category.folders) _folderChip(theme, folder), if (!_addingFolder) _assignButton(theme)],
                ),
              ),
            if (!widget.editing && _addingFolder)
              Padding(
                padding: indent.add(EdgeInsets.only(bottom: theme.space(3))),
                child: _folderField(theme),
              ),
          ],
        ),
      ),
    );
  }

  Widget _editRow(GhTheme theme) {
    final tr = context.tr.common;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: theme.space(3),
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: theme.space(2.5),
            children: [
              GhTextInput(
                controller: widget.editName,
                autofocus: true,
                onSubmitted: (_) => widget.onSubmitEdit(),
                onKeyEvent: (node, event) {
                  if (event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.escape) {
                    widget.onCancelEdit();
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                background: theme.base,
                borderColor: theme.accent.withValues(alpha: 0.4),
                focusBorderColor: theme.accentDim,
                borderRadius: BorderRadius.circular(theme.radiusLg),
                padding: EdgeInsets.symmetric(horizontal: theme.space(3), vertical: theme.space(2)),
              ),
              GhColorSwatchPicker(label: '', value: widget.editColor, onChanged: widget.onEditColorChange, presets: categoryColors),
            ],
          ),
        ),
        Column(
          spacing: theme.space(1.5),
          children: [
            _icon(
              theme,
              GhIcons.check,
              tr.save,
              widget.onSubmitEdit,
              size: 4,
              color: theme.mint,
              hoverBackground: theme.mint.withValues(alpha: 0.1),
            ),
            _icon(theme, GhIcons.x, tr.cancel, widget.onCancelEdit, hoverBackground: theme.raised),
          ],
        ),
      ],
    );
  }

  Widget _viewRow(GhTheme theme, Category category, Color color, List<Project> projects) {
    final tr = context.tr.common;
    final names = projects.take(3).map((p) => p.name).join(', ');
    final more = projects.length > 3 ? '  +${projects.length - 3}' : '';
    return Row(
      spacing: theme.space(3),
      children: [
        ExcludeSemantics(
          child: AnimatedOpacity(
            opacity: _hovered ? 1 : 0.4,
            duration: GhMotion.of(context).css(GhDurations.interactive),
            child: GhIcon(GhIcons.grip, size: theme.space(3.5), color: theme.muted),
          ),
        ),
        Container(
          width: theme.space(3),
          height: theme.space(3),
          decoration: BoxDecoration(color: color, shape: BoxShape.circle),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: theme.space(0.5),
            children: [
              Text(
                category.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.text(size: GhTextSize.sm, weight: GhWeight.medium, color: theme.ink),
              ),
              if (projects.isNotEmpty)
                Text(
                  '$names$more',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text(size: GhTextSize.x2s, color: theme.mutedText(0.7)),
                ),
            ],
          ),
        ),
        if (projects.isNotEmpty)
          Text(
            '${projects.length}',
            style: theme.text(size: GhTextSize.xs, mono: true, color: theme.mutedText(0.7)),
          ),
        AnimatedOpacity(
          opacity: _hovered ? 1 : 0.6,
          duration: GhMotion.of(context).css(GhDurations.interactive),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: theme.space(1),
            children: [
              _icon(theme, GhIcons.pencil, tr.edit_category.args({'name': category.name}), widget.onStartEdit),
              _icon(
                theme,
                GhIcons.trash,
                tr.delete_category.args({'name': category.name}),
                widget.onConfirmDelete,
                hoverColor: theme.danger,
                hoverBackground: theme.danger.withValues(alpha: 0.1),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _folderChip(GhTheme theme, String folder) {
    final tr = context.tr.common;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 240),
      child: Container(
        padding: EdgeInsetsDirectional.only(start: theme.space(2.5), end: theme.space(1), top: theme.space(1), bottom: theme.space(1)),
        decoration: BoxDecoration(
          color: theme.base.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(theme.radiusLg),
          border: Border.all(color: theme.outline.withValues(alpha: 0.25)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: theme.space(1.5),
          children: [
            GhIcon(GhIcons.folder, size: theme.space(3), color: theme.muted.withValues(alpha: 0.6)),
            Flexible(
              child: GhTooltip(
                message: folder,
                child: Text(
                  folder,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.text(size: GhTextSize.x2s, mono: true, color: theme.muted),
                ),
              ),
            ),
            GhPressable(
              onPressed: widget.busy ? null : () => widget.onRemoveFolder(folder),
              semanticLabel: tr.unassign_folder_aria.args({'folder': folder}),
              tooltip: tr.unassign_folder_aria.args({'folder': folder}),
              borderRadius: BorderRadius.circular(theme.radiusSm),
              builder: (context, states) => GhAnimatedBox(
                color: states.active ? theme.danger.withValues(alpha: 0.1) : theme.danger.withValues(alpha: 0),
                borderRadius: BorderRadius.circular(theme.radiusSm),
                padding: EdgeInsets.all(theme.space(1)),
                child: GhIcon(GhIcons.x, size: theme.space(2.5), color: states.active ? theme.danger : theme.muted.withValues(alpha: 0.5)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _assignButton(GhTheme theme) {
    final tr = context.tr.common;
    final radius = BorderRadius.circular(theme.radiusLg);
    return GhPressable(
      onPressed: widget.busy ? null : () => widget.onAddingFolderChange?.call(true),
      semanticLabel: tr.assign_folder_to_category.args({'name': widget.category.name}),
      borderRadius: radius,
      builder: (context, states) {
        final hover = states.active;
        return Padding(
          padding: EdgeInsets.symmetric(horizontal: theme.space(1), vertical: theme.space(1)),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: theme.space(1.5),
            children: [
              GhIcon(GhIcons.folderPlus, size: theme.space(3), color: hover ? theme.accentBright : theme.muted),
              Text(
                tr.assign_folder,
                style: theme.text(size: GhTextSize.x2s, color: hover ? theme.accentBright : theme.muted),
              ),
            ],
          ),
        );
      },
    );
  }
}
