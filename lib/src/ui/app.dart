import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show DefaultMaterialLocalizations, ThemeMode;
import 'package:flutter/services.dart';
import 'package:macos_ui/macos_ui.dart';

import '../app/cabinet_controller.dart';
import '../app/rows.dart';
import 'agents_sheet.dart';
import 'backup_sheet.dart';
import 'import_sheet.dart';
import 'modal.dart';
import 'git_import_sheet.dart';
import 'git_updates_sheet.dart';
import 'preview_pane.dart';
import 'projects_pane.dart';
import 'scope.dart';
import 'sidebar.dart';
import 'skill_pane.dart';
import 'style.dart';
import 'widgets.dart';

class CabinetApp extends StatelessWidget {
  const CabinetApp({super.key, required this.controller, this.themeMode = ThemeMode.system});

  final CabinetController controller;
  final ThemeMode themeMode;

  @override
  Widget build(BuildContext context) => CabinetScope(
    controller: controller,
    child: MacosApp(
      title: 'Skill Cabinet',
      theme: MacosThemeData.light(),
      darkTheme: MacosThemeData.dark(),
      themeMode: themeMode,
      debugShowCheckedModeBanner: false,
      // Text selection menus in the preview come from Material.
      localizationsDelegates: const [
        DefaultMaterialLocalizations.delegate,
        DefaultCupertinoLocalizations.delegate,
        DefaultWidgetsLocalizations.delegate,
      ],
      home: const CabinetShell(),
    ),
  );
}

class CabinetShell extends StatefulWidget {
  const CabinetShell({super.key});

  @override
  State<CabinetShell> createState() => _CabinetShellState();
}

class _CabinetShellState extends State<CabinetShell> {
  final _searchFocus = FocusNode();
  bool _dragging = false;
  static const _updateChannel = MethodChannel('skill_cabinet/app_updates');
  bool _canCheckForUpdates = false;
  // Coming back to the app reads again what may have changed meanwhile.
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onResume: () => unawaited(_controller.refreshOnFocus()));
    _updateChannel.setMethodCallHandler((call) async {
      if (call.method == 'canCheckForUpdatesChanged' && mounted) {
        setState(() => _canCheckForUpdates = call.arguments as bool);
      }
    });
    _connectUpdater();
  }

  Future<void> _connectUpdater() async {
    try {
      final enabled = await _updateChannel.invokeMethod<bool>('canCheckForUpdates') ?? false;
      if (mounted) setState(() => _canCheckForUpdates = enabled);
    } on MissingPluginException {
      // Offscreen Flutter tests do not host the native macOS updater.
    }
  }

  Future<void> _checkForAppUpdates() => _updateChannel.invokeMethod<void>('checkForUpdates');

  @override
  void dispose() {
    _updateChannel.setMethodCallHandler(null);
    _lifecycle.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  CabinetController get _controller => CabinetScope.read(context);

  Future<void> _pickImport() async {
    final paths = await getDirectoryPaths(confirmButtonText: 'Import');
    final picked = paths.whereType<String>().toList();
    if (picked.isNotEmpty) await _import(picked);
  }

  // A folder can be a skill, or hold any number of them (a project's
  // `.agents`, a repository of skills). The search decides which, and the
  // sheet asks whether to copy or move what it found.
  Future<void> _import(List<String> paths) async {
    final controller = _controller;
    final scan = await controller.scanForImport(paths);
    if (!mounted || scan.isEmpty) return;
    final choice = await showImportSheet(context, scan);
    if (choice == null) return;
    await controller.importSkills(choice.paths, move: choice.move);
  }

  // Projects the finders missed: any folders, picked in the open panel
  // or dropped on the projects.
  Future<void> _addProject() async {
    final picked = await getDirectoryPaths(confirmButtonText: 'Add Project');
    await _addProjects(picked.whereType<String>().toList());
  }

  Future<void> _addProjects(List<String> paths) async {
    for (final path in paths) {
      if (FileSystemEntity.isDirectorySync(path)) await _controller.addProject(path);
    }
  }

  // The URL sheet clones before it closes, so it hands back a preview
  // rather than a URL.
  Future<void> _importGit() async {
    final preview = await showGitUrlSheet(context);
    if (preview == null) return;
    if (!mounted) {
      await _controller.discardGitPreview(preview);
      return;
    }
    final choice = await showGitImportSheet(context, preview);
    if (!mounted || choice == null || choice.repositoryPaths.isEmpty) {
      await _controller.discardGitPreview(preview);
      return;
    }
    await _controller.importGit(preview, choice);
  }

  void _find() {
    final field = _controller.searchField;
    _searchFocus.requestFocus();
    field.selection = TextSelection(baseOffset: 0, extentOffset: field.text.length);
  }

  // Rebuilt only when what they show changes: every new list is sent to
  // the system menu bar again.
  List<PlatformMenuItem> _menus(CabinetController controller) {
    final inputs = (_canCheckForUpdates, controller.gitSources.isEmpty);
    if (_menuCache case (final cachedInputs, final menus) when cachedInputs == inputs) return menus;
    final menus = <PlatformMenuItem>[
      PlatformMenu(
        label: 'Skill Cabinet',
        menus: [
          PlatformMenuItemGroup(
            members: [
              const PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.about),
              PlatformMenuItem(
                label: 'Check for App Updates…',
                onSelected: _canCheckForUpdates ? _checkForAppUpdates : null,
              ),
            ],
          ),
          PlatformMenuItemGroup(
            members: [
              PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.hide),
              PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.hideOtherApplications),
              PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.showAllApplications),
            ],
          ),
          PlatformMenuItemGroup(members: [PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.quit)]),
        ],
      ),
      PlatformMenu(
        label: 'File',
        menus: [
          PlatformMenuItemGroup(
            members: [
              PlatformMenuItem(
                label: 'Import Skill Folder…',
                shortcut: const SingleActivator(LogicalKeyboardKey.keyO, meta: true),
                onSelected: _pickImport,
              ),
              PlatformMenuItem(label: 'Import from Git…', onSelected: _importGit),
              PlatformMenuItem(label: 'Add Project Folder…', onSelected: _addProject),
              PlatformMenuItem(label: 'Open Store in Finder', onSelected: controller.openStore),
            ],
          ),
          PlatformMenuItemGroup(
            members: [PlatformMenuItem(label: 'Backup…', onSelected: () => showBackupSheet(context))],
          ),
        ],
      ),
      PlatformMenu(
        label: 'View',
        menus: [
          PlatformMenuItemGroup(
            members: [
              PlatformMenuItem(
                label: 'Find',
                shortcut: const SingleActivator(LogicalKeyboardKey.keyF, meta: true),
                onSelected: _find,
              ),
              PlatformMenuItem(
                label: 'Refresh',
                shortcut: const SingleActivator(LogicalKeyboardKey.keyR, meta: true),
                onSelected: controller.refresh,
              ),
              PlatformMenuItem(
                label: 'Manage Git Updates…',
                onSelected: controller.gitSources.isEmpty ? null : () => showGitUpdatesSheet(context),
              ),
            ],
          ),
          const PlatformMenuItemGroup(
            members: [PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.toggleFullScreen)],
          ),
        ],
      ),
      PlatformMenu(
        label: 'Agents',
        menus: [PlatformMenuItem(label: 'Manage Agents…', onSelected: () => showAgentsSheet(context))],
      ),
      const PlatformMenu(
        label: 'Window',
        menus: [
          PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.minimizeWindow),
          PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.zoomWindow),
        ],
      ),
    ];
    _menuCache = (inputs, menus);
    return menus;
  }

  ((bool, bool), List<PlatformMenuItem>)? _menuCache;

  @override
  Widget build(BuildContext context) {
    final controller = CabinetScope.of(context);
    return PlatformMenuBar(
      menus: _menus(controller),
      child: DropTarget(
        onDragEntered: (_) => setState(() => _dragging = true),
        onDragExited: (_) => setState(() => _dragging = false),
        onDragDone: (details) {
          setState(() => _dragging = false);
          final dropped = [for (final file in details.files) file.path];
          // Over the projects, a folder is a project to add, not skills.
          if (controller.inProjects) {
            _addProjects(dropped);
          } else {
            _import(dropped);
          }
        },
        child: Stack(
          children: [
            MacosWindow(
              sidebar: buildSidebar(),
              child: MacosScaffold(
                toolBar: _toolBar(context, controller),
                children: [
                  ContentArea(
                    minWidth: 420,
                    builder: (context, scroll) => controller.inProjects
                        ? ProjectsPane(scroll: scroll, onAddProject: _addProject)
                        : SkillPane(scroll: scroll, onImport: _pickImport, onImportGit: _importGit),
                  ),
                  if (controller.previewName != null)
                    // noScrollBar: the pane's own scrollbar would span the
                    // whole pane, header included, and double up with the one
                    // MacosScrollBehavior already puts on the list.
                    const ResizablePane.noScrollBar(
                      minSize: 300,
                      startSize: 420,
                      maxSize: 760,
                      resizableSide: ResizableSide.left,
                      child: PreviewPane(),
                    ),
                ],
              ),
            ),
            if (_dragging)
              Positioned.fill(
                child: IgnorePointer(child: _DropOverlay(projects: controller.inProjects)),
              ),
          ],
        ),
      ),
    );
  }

  ToolBar _toolBar(BuildContext context, CabinetController controller) {
    if (controller.inProjects) return _projectsToolBar(context, controller);
    final set = controller.selectedSet;
    final agent = controller.selectedAgent;
    final rows = controller.skillRows;
    final enabled = rows.where((r) => r.active).length;
    final subtitle = agent == null
        ? '${rows.length} skill${rows.length == 1 ? '' : 's'}'
        : 'for ${agent.label} · $enabled of ${rows.length} enabled';

    return ToolBar(
      titleWidth: 320,
      title: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (set != null) ...[
                Container(
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(color: context.setColor(set.color), shape: BoxShape.circle),
                ),
                const SizedBox(width: 7),
              ],
              Flexible(
                child: Text(
                  set?.name ?? 'All skills',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.macos.typography.headline.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.caption.copyWith(fontSize: 11)),
        ],
      ),
      actions: [
        CustomToolbarItem(
          inToolbarBuilder: (context) => _ToolbarMenu(
            icon: CupertinoIcons.plus,
            tooltip: 'Add skills',
            entries: [
              ContextMenuEntry('From Folder…', onSelected: _pickImport),
              ContextMenuEntry('From Git Repository…', onSelected: _importGit),
            ],
          ),
        ),
        CustomToolbarItem(
          inToolbarBuilder: (context) => _ToolbarMenu(
            icon: CupertinoIcons.ellipsis_circle,
            tooltip: 'More actions',
            entries: [
              ContextMenuEntry(
                'Manage Git Updates…',
                enabled: controller.gitSources.isNotEmpty,
                onSelected: () => showGitUpdatesSheet(context),
              ),
              ContextMenuEntry('Backup…', onSelected: () => showBackupSheet(context)),
              ContextMenuEntry('Check for App Updates…', enabled: _canCheckForUpdates, onSelected: _checkForAppUpdates),
            ],
          ),
        ),
        const ToolBarSpacer(spacerUnits: 0.5),
        CustomToolbarItem(
          inToolbarBuilder: (context) => SizedBox(
            width: 220,
            child: MacosSearchField<void>(
              controller: controller.searchField,
              focusNode: _searchFocus,
              placeholderStyle: context.placeholder,
              placeholder: set == null ? 'Search skills' : 'Search ${set.name}',
            ),
          ),
        ),
      ],
    );
  }
}

extension on _CabinetShellState {
  ToolBar _projectsToolBar(BuildContext context, CabinetController controller) {
    final project = controller.selectedProject;
    final all = controller.allProjectRows;
    final withSets = all.where((r) => r.sets.isNotEmpty).length;
    final subtitle = project == null
        ? '${all.length} project${all.length == 1 ? '' : 's'} · $withSets with skill sets'
        : project.sets.isEmpty
        ? 'No skill sets here yet'
        : '${project.sets.length} set${project.sets.length == 1 ? '' : 's'} · ${project.linked} skill links';
    return ToolBar(
      titleWidth: 320,
      title: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (project != null) ...[
                HoverRow(
                  radius: 5,
                  padding: const EdgeInsets.all(2),
                  semanticLabel: 'All projects',
                  onPressed: controller.selectProjects,
                  builder: (context, _) =>
                      MacosIcon(CupertinoIcons.chevron_left, size: 13, color: context.secondaryLabel),
                ),
                const SizedBox(width: 6),
              ],
              Flexible(
                child: Text(
                  project?.name ?? 'Projects',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.macos.typography.headline.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
          Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis, style: context.caption.copyWith(fontSize: 11)),
        ],
      ),
      actions: [
        CustomToolbarItem(
          inToolbarBuilder: (context) =>
              IconAction(icon: CupertinoIcons.plus, tooltip: 'Add a project folder', size: 18, onPressed: _addProject),
        ),
        const ToolBarSpacer(spacerUnits: 0.5),
        CustomToolbarItem(
          inToolbarBuilder: (context) => SizedBox(
            width: 220,
            child: MacosSearchField<void>(
              controller: controller.searchField,
              focusNode: _searchFocus,
              placeholderStyle: context.placeholder,
              placeholder: 'Search projects',
            ),
          ),
        ),
      ],
    );
  }
}

// An icon with a chevron that opens a menu under itself, in place of
// macos_ui's ToolBarPullDownButton (see showContextMenu for why).
class _ToolbarMenu extends StatelessWidget {
  const _ToolbarMenu({required this.icon, required this.tooltip, required this.entries});

  final IconData icon;
  final String tooltip;
  final List<ContextMenuEntry> entries;

  void _open(BuildContext context) {
    final box = context.findRenderObject()! as RenderBox;
    showContextMenu(context: context, position: box.localToGlobal(Offset(0, box.size.height + 4)), entries: entries);
  }

  @override
  Widget build(BuildContext context) {
    final color = context.isDark ? const Color(0x80FFFFFF) : const Color(0x80000000);
    return MacosTooltip(
      message: tooltip,
      useMousePosition: false,
      child: Builder(
        builder: (context) => HoverRow(
          radius: 6,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          semanticLabel: tooltip,
          onPressed: () => _open(context),
          builder: (context, _) => Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              MacosIcon(icon, size: 20, color: color),
              const SizedBox(width: 3),
              MacosIcon(CupertinoIcons.chevron_down, size: 10, color: color),
            ],
          ),
        ),
      ),
    );
  }
}

class _DropOverlay extends StatelessWidget {
  const _DropOverlay({required this.projects});

  // Dropping on the projects adds folders as projects.
  final bool projects;

  @override
  Widget build(BuildContext context) {
    final accent = context.accent;
    return Container(
      color: accent.withValues(alpha: 0.08),
      padding: const EdgeInsets.all(14),
      child: Container(
        decoration: BoxDecoration(
          border: Border.all(color: accent.withValues(alpha: 0.7), width: 2),
          borderRadius: BorderRadius.circular(14),
        ),
        alignment: Alignment.center,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 16),
          decoration: BoxDecoration(
            color: context.resolve(MacosColors.windowBackgroundColor),
            borderRadius: BorderRadius.circular(12),
            boxShadow: const [BoxShadow(color: Color(0x33000000), blurRadius: 24, offset: Offset(0, 8))],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              MacosIcon(CupertinoIcons.square_arrow_down, size: 30, color: accent),
              const SizedBox(height: 8),
              Text(projects ? 'Drop to add projects' : 'Drop to import', style: context.macos.typography.headline),
              const SizedBox(height: 2),
              Text(
                projects
                    ? 'Each folder becomes a project you can give skill sets'
                    : 'Skill folders are copied into the cabinet',
                style: context.caption,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
