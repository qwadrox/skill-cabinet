// The app's core: one slice per bounded context (each a copy of its
// service's last snapshot), the view state, and one method per user
// intent. This is the only place contexts meet: when an intent spans them
// (a reclaimed foreign skill is relinked for its agent; a deleted skill
// leaves every set and agent), the controller reads one slice and commands another
// service. Services never call each other.

import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:path/path.dart' as p;

import '../domain/backup.dart';
import '../domain/collections.dart';
import '../domain/deployment.dart';
import '../domain/git_import.dart';
import '../domain/library.dart';
import '../domain/notice.dart';
import '../domain/projects.dart';
import '../services/backup_service.dart';
import '../services/cabinet_paths.dart';
import 'backend.dart';

class CabinetController extends ChangeNotifier {
  // autoBackupDelay: how long after the last change a backup point is
  // made; null leaves backups to explicit calls (tests, screenshots).
  CabinetController(CabinetPaths paths, {this.autoBackupDelay}) : _backend = CabinetBackend(paths) {
    // Every edit of the field is a change of the filter, however it was
    // made: typed, cleared with the ⓧ, or dropped by a view change.
    searchField.addListener(notifyListeners);
  }

  @override
  void dispose() {
    searchField.removeListener(notifyListeners);
    searchField.dispose();
    _backupTimer?.cancel();
    super.dispose();
  }

  final CabinetBackend _backend;
  final Duration? autoBackupDelay;

  LibrarySnapshot library = LibrarySnapshot.empty;
  Map<String, GitSourceRecord> gitSources = const {};
  List<GitRepositoryDiscovery> gitRepositories = const [];

  int get newGitSkills => gitRepositories.fold(0, (count, repository) => count + repository.pending.length);
  CollectionsSnapshot collections = CollectionsSnapshot.empty;
  DeploymentSnapshot deployment = DeploymentSnapshot.empty;
  // Projects found on this Mac, and the ones the deployment lists.
  List<ProjectInfo> discoveredProjects = const [];
  bool loaded = false;

  // The selected skill set, by name; null = all skills.
  String? _selectedSet;
  // The projects overview, or one project by folder, in place of the
  // skill list. Selecting a set or "All skills" leaves them.
  bool _showingProjects = false;
  String? _selectedProject;
  // The agent whose assignments the switches edit, by key.
  String? _selectedAgent;
  // The search field's own controller: the query has one home, so an
  // empty field and an empty filter cannot drift apart.
  final TextEditingController searchField = TextEditingController();
  // The "add to set" list narrowed to the skills that are in no skill
  // set at all, for finding what has not been filed anywhere yet.
  bool looseOnly = false;
  // Skill sets opened in the sectioned "All skills" view.
  final Set<String> expandedSets = {};
  // Repositories opened among the skills in no set, by source URL.
  final Set<String> expandedRepos = {};
  // The skill whose SKILL.md is shown beside the list, and its contents
  // once read (null while loading, never another skill's).
  String? previewName;
  SkillPreview? preview;
  Notice notice = Notice.none;
  bool checkingGitUpdates = false;
  bool applyingGitUpdates = false;
  BackupStatus backup = BackupStatus.empty;
  // Why the last backup or push failed; empty when it went through.
  String backupError = '';
  bool backingUp = false;
  bool _backupAgain = false;
  Timer? _backupTimer;

  String get search => searchField.text;

  SkillSet? get selectedSet => _selectedSet == null || inProjects ? null : collections.named(_selectedSet!);

  // The projects overview or a project is shown instead of skills.
  bool get inProjects => _showingProjects || _selectedProject != null;
  String? get selectedProjectPath => _selectedProject;

  Agent? get selectedAgent {
    final agents = deployment.agents;
    if (agents.isEmpty) return null;
    return deployment.agent(_selectedAgent ?? '') ?? agents.first;
  }

  // ---- loading ----------------------------------------------------------------

  // One load at a time: a focus while loading joins the running one.
  Future<void> load() => _start(full: true);

  Future<void> _start({required bool full}) => _loading ??= _load(full: full).whenComplete(() {
    _loading = null;
    _loadedAt = DateTime.now();
  });

  Future<void>? _loading;
  DateTime? _loadedAt;
  DateTime? _projectsAt;

  // A focus load reads only what is likely to change outside the app:
  // the store, the sets and the agents' folders. Projects are looked for
  // again while they are shown, or once the last look is old.
  Future<void> _load({required bool full}) async {
    final first = !loaded;
    final before = _stateKey;
    final projectsAt = _projectsAt;
    final discover =
        full || inProjects || projectsAt == null || DateTime.now().difference(projectsAt) > const Duration(minutes: 5);
    try {
      await Future.wait([
        _backend.scan().then((s) => _libraryLoaded(s, backup: false)),
        if (full) _backend.gitSources().then((s) => _gitSourcesLoaded(s, backup: false)),
        if (full) _backend.gitRepositories().then((r) => _gitRepositoriesLoaded(r, backup: false)),
        _backend.listSets().then((s) => _collectionsLoaded(s, backup: false)),
        _backend.sync().then((s) => _deploymentLoaded(s, backup: false)).then((_) {
          if (discover) return _discoverProjects();
        }),
        if (full) _backend.backupStatus().then(_backupLoaded),
        if (previewName != null) _backend.preview(previewName!).then(_previewLoaded),
      ]);
    } catch (e) {
      _failed(e);
    }
    // A change left when the app quit is backed up by the launch's load;
    // later loads back up only what changed outside meanwhile.
    if (first || _stateKey != before) _backupSoon();
    loaded = true;
    notifyListeners();
    // Each repository is checked at most once a day; this only asks.
    unawaited(checkGitUpdates(force: false, quiet: true));
  }

  // The app came to the front: what changed meanwhile (an agent, another
  // copy of the app, a project's folders, a new day for Git updates) shows
  // without asking. Quiet, and not more often than [focusRefreshInterval].
  Future<void> refreshOnFocus() async {
    final last = _loadedAt;
    if (!loaded || (last != null && DateTime.now().difference(last) < focusRefreshInterval)) return;
    await _start(full: false);
  }

  // What the backup holds, as far as the loaded slices show it.
  String get _stateKey => [
    for (final skill in library.skills) '${skill.name}\u0001${skill.description}',
    for (final set in collections.sets) '${set.name}\u0001${set.color}\u0001${set.skills.join('\u0001')}',
    for (final agent in deployment.agents)
      '${agent.key}\u0001${agent.dir}\u0001${agent.enabled}\u0001${agent.sets.join('\u0001')}\u0002${agent.skills.join('\u0001')}',
    for (final project in deployment.projects) '${project.path}\u0001${project.sets.join('\u0001')}',
  ].join('\u0000');

  Duration focusRefreshInterval = const Duration(seconds: 10);

  // Re-reads everything, the previewed SKILL.md included (it may have
  // been edited outside the app).
  Future<void> refresh() {
    _clearNotice();
    return load();
  }

  void _libraryLoaded(LibrarySnapshot snapshot, {bool backup = true}) {
    library = snapshot;
    if (backup) _backupSoon();
    // The previewed skill left the store: close the preview.
    if (previewName != null && !snapshot.has(previewName!)) {
      previewName = null;
      preview = null;
    }
    _noticed(snapshot.notice);
    notifyListeners();
  }

  void _collectionsLoaded(CollectionsSnapshot snapshot, {bool backup = true}) {
    collections = snapshot;
    if (backup) _backupSoon();
    if (_selectedSet != null && snapshot.named(_selectedSet!) == null) _selectedSet = null;
    expandedSets.retainWhere((name) => snapshot.named(name) != null);
    _noticed(snapshot.notice);
    notifyListeners();
  }

  void _gitSourcesLoaded(Map<String, GitSourceRecord> sources, {bool backup = true}) {
    gitSources = sources;
    if (backup) _backupSoon();
    notifyListeners();
  }

  void _gitRepositoriesLoaded(List<GitRepositoryDiscovery> repositories, {bool backup = true}) {
    gitRepositories = repositories;
    if (backup) _backupSoon();
    notifyListeners();
  }

  void _deploymentLoaded(DeploymentSnapshot snapshot, {bool backup = true}) {
    // Removing the selected agent selects the one that takes its place.
    final before = deployment.agents.indexWhere((a) => a.key == _selectedAgent);
    deployment = snapshot;
    if (backup) _backupSoon();
    if (snapshot.agent(_selectedAgent ?? '') == null) {
      final agents = snapshot.agents;
      _selectedAgent = agents.isEmpty ? null : agents[before.clamp(0, agents.length - 1)].key;
    }
    _noticed(snapshot.notice);
    notifyListeners();
  }

  Future<void> _discoverProjects() async {
    discoveredProjects = await _backend.discoverProjects([for (final p in deployment.projects) p.path]);
    _projectsAt = DateTime.now();
    notifyListeners();
  }

  void _backupLoaded(BackupStatus status) {
    backup = status;
    notifyListeners();
  }

  void _previewLoaded(SkillPreview result) {
    // A result for anything but the current selection is stale.
    if (result.name != previewName) return;
    preview = result;
    notifyListeners();
  }

  void _failed(Object error) {
    notice = Notice.error('Error: $error');
    notifyListeners();
  }

  // A result's notice replaces the current one only when it says something,
  // so the other contexts' empty notices don't wipe it.
  void _noticed(Notice text) {
    if (text.isNotEmpty) notice = text;
  }

  // A user intent that reaches a service clears the previous notice.
  void _clearNotice() {
    notice = Notice.none;
    notifyListeners();
  }

  void dismissNotice() => _clearNotice();

  // ---- view state -------------------------------------------------------------

  // Changing the view drops the search with it: a query belongs to the
  // list it was typed over, and a filter the user cannot see is the one
  // thing worse than no filter.
  void selectAll() {
    _selectedSet = null;
    _leaveProjects();
    _clearQueries();
    notifyListeners();
  }

  void selectSet(String name) {
    _selectedSet = name;
    _leaveProjects();
    _clearQueries();
    notifyListeners();
  }

  void selectProjects() {
    _showingProjects = true;
    _selectedProject = null;
    previewName = null;
    preview = null;
    _clearQueries();
    notifyListeners();
  }

  void selectProject(String path) {
    _showingProjects = false;
    _selectedProject = path;
    previewName = null;
    preview = null;
    _clearQueries();
    notifyListeners();
  }

  void _leaveProjects() {
    _showingProjects = false;
    _selectedProject = null;
  }

  void selectAgent(String key) {
    _selectedAgent = key;
    notifyListeners();
  }

  // Changing the view drops the query and the filter with it: both
  // belong to the list they were set over.
  void _clearQueries() {
    looseOnly = false;
    if (searchField.text.isNotEmpty) searchField.clear();
  }

  void toggleLooseOnly() {
    looseOnly = !looseOnly;
    notifyListeners();
  }

  void toggleSection(String set) {
    if (!expandedSets.remove(set)) expandedSets.add(set);
    notifyListeners();
  }

  void toggleRepoSection(String sourceUrl) {
    if (!expandedRepos.remove(sourceUrl)) expandedRepos.add(sourceUrl);
    notifyListeners();
  }

  // Pressing the previewed skill again closes the preview.
  void togglePreview(String name) {
    if (previewName == name) return closePreview();
    previewName = name;
    preview = null;
    notifyListeners();
    _backend
        .preview(name)
        .then(
          _previewLoaded,
          onError: (Object e) {
            // A failed read must not leave the pane loading for good.
            if (previewName != name) return;
            preview = SkillPreview(name: name, found: false, problem: '$e');
            notifyListeners();
          },
        );
  }

  void closePreview() {
    previewName = null;
    preview = null;
    notifyListeners();
  }

  // ---- library ----------------------------------------------------------------

  // Folders dropped on the window or picked in the open panel are
  // searched for skills; the user then chooses which of them to take, and
  // whether to copy or move. Nothing is written by this call.
  Future<ImportScan> scanForImport(Iterable<String> paths) async {
    _clearNotice();
    try {
      final scan = await _backend.scanForImport(paths.toList());
      if (scan.notice.isNotEmpty) {
        notice = scan.notice;
        notifyListeners();
      }
      return scan;
    } catch (e) {
      _failed(e);
      return ImportScan.empty;
    }
  }

  // Copies (or moves, leaving nothing behind) chosen skill folders into
  // the store. An import lands in the library and nowhere else: which
  // agents get it is always a separate, explicit choice in the UI.
  Future<void> importSkills(Iterable<String> paths, {required bool move}) {
    _clearNotice();
    return _imported(_backend.importSkills(paths.toList(), move: move));
  }

  // A skill found in an agent's folder is moved into the store, which takes
  // it out of that folder; it is relinked when the user enables it, like any
  // other skill in the library.
  Future<void> importForeign(ForeignSkill skill) => importSkills([skill.path], move: true);

  // The clone runs while the URL sheet is still open, so what went wrong
  // belongs to that sheet, not to the pane's notice banner.
  Future<GitPreviewOutcome> previewGit(String url) async {
    _clearNotice();
    try {
      final preview = await _backend.previewGit(url);
      if (preview.isEmpty) {
        await _backend.discardGitPreview(preview);
        return const GitPreviewOutcome.failed('No skill folder (a folder with a SKILL.md) in that repository.');
      }
      return GitPreviewOutcome.found(preview);
    } catch (e) {
      return GitPreviewOutcome.failed('$e');
    }
  }

  Future<void> importGit(GitImportPreview preview, GitImportChoice choice) async {
    _clearNotice();
    try {
      final result = await _backend.importGit(preview, choice);
      _libraryLoaded(result.library.snapshot);
      final set = choice.setName;
      if (set != null && result.library.imported.isNotEmpty) {
        _collectionsLoaded(await _backend.addToSet(set, result.library.imported));
      }
      _gitSourcesLoaded(await _backend.gitSources());
      _gitRepositoriesLoaded(await _backend.gitRepositories());
      // A replaced skill may be the one open in the preview.
      final previewed = previewName;
      if (previewed != null && result.library.imported.contains(previewed)) {
        _previewLoaded(await _backend.preview(previewed));
      }
    } catch (e) {
      _failed(e);
    }
  }

  Future<void> checkGitUpdates({bool force = true, bool quiet = false}) async {
    if (checkingGitUpdates) return;
    if (gitSources.isEmpty) {
      if (!quiet) {
        notice = const Notice.info('No Git-tracked skills to check');
        notifyListeners();
      }
      return;
    }
    checkingGitUpdates = true;
    if (!quiet) {
      notice = const Notice.info('Checking Git repositories for updates…');
      notifyListeners();
    }
    try {
      final result = await _backend.checkGitUpdates(force: force);
      gitSources = result.records;
      _gitRepositoriesLoaded(result.repositories, backup: result.checked > 0);
      if (!quiet || result.updates > 0 || newGitSkills > 0 || result.failures > 0) {
        notice = _gitCheckNotice(result.updates, result.failures);
      }
    } catch (e) {
      if (!quiet) notice = Notice.error('Error checking Git updates: $e');
    } finally {
      checkingGitUpdates = false;
      notifyListeners();
    }
  }

  Future<GitUpdatePreview> previewGitUpdate(String skillName) => _backend.previewGitUpdate(skillName);

  Notice _gitCheckNotice(int updates, int failures) {
    final available = [
      if (updates > 0) '$updates Git update${updates == 1 ? '' : 's'} available',
      if (newGitSkills > 0) '$newGitSkills new skill${newGitSkills == 1 ? '' : 's'} available',
    ];
    if (available.isNotEmpty) return Notice.info(available.join(' · '));
    if (failures > 0) {
      return Notice.warning('Could not check $failures Git ${failures == 1 ? 'repository' : 'repositories'}');
    }
    return const Notice.info('All Git-tracked skills are up to date');
  }

  Future<GitPreviewOutcome> previewGitRepository(GitRepositoryDiscovery repository) async {
    try {
      return GitPreviewOutcome.found(await _backend.previewGitRepository(repository.sourceUrl, repository.ref));
    } catch (error) {
      return GitPreviewOutcome.failed('$error');
    }
  }

  Future<void> dismissGitDiscovery(GitRepositoryDiscovery repository, GitDiscoveredSkill skill) async {
    try {
      await _backend.dismissGitDiscovery(repository.sourceUrl, repository.ref, skill.repositoryPath);
      _gitRepositoriesLoaded(await _backend.gitRepositories());
      notice = _gitCheckNotice(
        gitSources.values.where((source) => source.state == GitTrackingState.updateAvailable).length,
        gitSources.values
            .where((source) => source.state == GitTrackingState.error)
            .map((source) => '${source.sourceUrl}\u0000${source.ref}')
            .toSet()
            .length,
      );
    } catch (error) {
      _failed(error);
    }
    notifyListeners();
  }

  Future<GitUpdateApplyResult> applyGitUpdates(
    Iterable<String> skillNames, {
    Map<String, String> reviewedRevisions = const {},
  }) async {
    final names = skillNames.toSet().toList();
    if (names.isEmpty || applyingGitUpdates) return GitUpdateApplyResult(records: gitSources);
    _clearNotice();
    applyingGitUpdates = true;
    notifyListeners();
    try {
      final result = await _backend.applyGitUpdates(names, reviewedRevisions: reviewedRevisions);
      gitSources = result.records;
      _gitRepositoriesLoaded(await _backend.gitRepositories());
      _libraryLoaded(await _backend.scan());
      final previewed = previewName;
      if (previewed != null && result.updated.contains(previewed)) {
        _previewLoaded(await _backend.preview(previewed));
      }
      notice = switch ((result.updated.length, result.failures.length)) {
        (final count, 0) => Notice.info('Updated $count Git-tracked skill${count == 1 ? '' : 's'}'),
        (0, final count) => Notice.error('Could not update $count skill${count == 1 ? '' : 's'}'),
        (final done, final failed) => Notice.warning('Updated $done skill${done == 1 ? '' : 's'} · $failed failed'),
      };
      return result;
    } catch (error) {
      notice = Notice.error('Error applying Git updates: $error');
      return GitUpdateApplyResult(records: gitSources, failures: {for (final name in names) name: error.toString()});
    } finally {
      applyingGitUpdates = false;
      notifyListeners();
    }
  }

  Future<void> discardGitPreview(GitImportPreview preview) async {
    try {
      await _backend.discardGitPreview(preview);
    } catch (_) {
      // The checkout lives under the system temp directory and is harmless if
      // it was already removed or the OS cleans it up later.
    }
  }

  Future<void> _imported(Future<LibraryImportResult> pending) async {
    try {
      _libraryLoaded((await pending).snapshot);
    } catch (e) {
      _failed(e);
    }
  }

  Future<void> deleteSkill(String name) async {
    _clearNotice();
    try {
      final result = await _backend.deleteSkill(name);
      _libraryLoaded(result.snapshot);
      final deleted = result.deleted;
      if (deleted == null) return;
      try {
        await _backend.removeGitSource(deleted);
        final sources = {...gitSources}..remove(deleted);
        gitSources = sources;
        _gitRepositoriesLoaded(await _backend.gitRepositories());
        notifyListeners();
      } catch (e) {
        _noticed(Notice.warning('Skill deleted, but Git tracking could not be cleared: $e'));
      }
      // The folder is gone: drop the name from every skill set and agent,
      // which also removes its now-dangling agent links.
      await Future.wait([
        _backend.dropSkill(deleted).then(_collectionsLoaded),
        _backend.unassignSkill(deleted).then(_deploymentLoaded),
      ]);
    } catch (e) {
      _failed(e);
    }
  }

  // Finder and the default editor. The store folder itself is opened, not
  // just selected in its parent.
  Future<void> openStore() async {
    await Directory(library.rootPath).create(recursive: true);
    await _open([library.rootPath]);
  }

  Future<void> revealSkill(String name) => _open(['-R', p.join(library.rootPath, name, 'SKILL.md')]);

  Future<void> openSkillFile(String name) => _open([p.join(library.rootPath, name, 'SKILL.md')]);

  Future<void> revealPath(String path) => _open(['-R', path]);

  // Links in a previewed SKILL.md.
  Future<void> openUrl(String url) => _open([url]);

  // A relative link in a skill's SKILL.md (references/forms.md), resolved
  // against the skill's folder. Only paths inside the store are followed;
  // a folder opens in Finder, a file in its default app, except anything
  // that would run (an app, a script) which is only shown in Finder.
  Future<void> openSkillLink(String name, String href) async {
    final target = skillLinkPath(library.rootPath, name, href);
    if (target == null) return;
    final type = FileSystemEntity.typeSync(target);
    if (type == FileSystemEntityType.notFound) {
      _failed('$href does not exist in $name');
      return;
    }
    final runnable = _runnableExtensions.contains(p.extension(target).toLowerCase());
    await _open([if (runnable) '-R', target]);
  }

  static const _runnableExtensions = {
    '.app', '.command', '.tool', '.terminal', '.sh', '.zsh', '.bash', '.workflow', '.scpt', '.applescript', //
    '.pkg', '.mpkg', '.dmg', '.jar', '.prefpane', '.webloc', '.inetloc', '.fileloc',
  };

  Future<void> _open(List<String> args) async {
    final result = await Process.run('/usr/bin/open', args);
    if (result.exitCode != 0) _failed('could not open ${args.last}: ${result.stderr}'.trim());
  }

  // ---- collections ------------------------------------------------------------

  // Creates a set and shows it.
  Future<void> createSet(String rawName) async {
    final name = rawName.trim();
    if (name.isEmpty) return;
    _clearNotice();
    _selectedSet = name;
    await _backend.createSet(name).then(_collectionsLoaded, onError: _failed);
  }

  Future<void> deleteSet(String name) async {
    _clearNotice();
    if (_selectedSet == name) _selectedSet = null;
    await _backend.deleteSet(name).then(_collectionsLoaded, onError: _failed);
  }

  // Skills of a set that no other set holds: the ones deleting the set
  // together with its skills removes from the library.
  List<String> skillsOnlyIn(String setName) {
    final set = collections.named(setName);
    if (set == null) return const [];
    final inLibrary = {for (final skill in library.skills) skill.name};
    return [
      for (final skill in set.skills)
        if (inLibrary.contains(skill) && !collections.sets.any((other) => other.name != setName && other.has(skill)))
          skill,
    ];
  }

  // Deletes the set, then each of its skills no other set holds, which also
  // clears their Git tracking and agent links.
  Future<void> deleteSetWithSkills(String name) async {
    final skills = skillsOnlyIn(name);
    await deleteSet(name);
    for (final skill in skills) {
      await deleteSkill(skill);
    }
  }

  Future<void> renameSet(String oldName, String rawName) async {
    final name = rawName.trim();
    if (name.isEmpty || name == oldName) return;
    _clearNotice();
    try {
      final result = await _backend.renameSet(oldName, name);
      if (result.notice.isNotEmpty) {
        _collectionsLoaded(result);
        return;
      }

      if (_selectedSet == oldName) _selectedSet = name;
      if (expandedSets.remove(oldName)) expandedSets.add(name);
      _collectionsLoaded(result);
      await _backend.renameSetAssignments(oldName, name).then(_deploymentLoaded, onError: _failed);
    } catch (e) {
      _failed(e);
    }
  }

  Future<void> setMembership(String set, String skill, {required bool member}) async {
    _clearNotice();
    await _backend.setMembership(set, skill, member: member).then(_collectionsLoaded, onError: _failed);
  }

  // ---- deployment -------------------------------------------------------------

  // A skill's own switch for the selected agent. Locked while an assigned
  // set holds the skill (the view disables it).
  Future<void> setSkillEnabled(String skill, bool enabled) async {
    final agent = selectedAgent;
    if (agent == null) return;
    deployment = deployment.withAgentSkill(agent.key, skill, enabled);
    _clearNotice();
    await _backend.setAgentSkill(agent.key, skill, enabled: enabled).then(_deploymentLoaded, onError: _failed);
  }

  // Skill sets are atomic: assigned or not, as a whole, per agent.
  Future<void> setSetEnabled(String set, bool enabled) async {
    final agent = selectedAgent;
    if (agent == null) return;
    deployment = deployment.withAgentSet(agent.key, set, enabled);
    _clearNotice();
    await _backend.setAgentSet(agent.key, set, enabled: enabled).then(_deploymentLoaded, onError: _failed);
  }

  Future<void> setAgentEnabled(String key, bool enabled) async {
    _clearNotice();
    await _backend.setAgentEnabled(key, enabled: enabled).then(_deploymentLoaded, onError: _failed);
  }

  // A newly added agent becomes the selected one.
  Future<void> addAgent(String key) async {
    _clearNotice();
    try {
      final snapshot = await _backend.addAgent(key);
      if (snapshot.agent(key) != null) _selectedAgent = key;
      _deploymentLoaded(snapshot);
    } catch (e) {
      _failed(e);
    }
  }

  // Same, for an agent the catalog does not know.
  Future<void> addCustomAgent(String label, String dir) async {
    _clearNotice();
    try {
      final before = {for (final a in deployment.agents) a.key};
      final snapshot = await _backend.addCustomAgent(label, dir);
      final added = snapshot.agents.where((a) => !before.contains(a.key)).toList();
      if (added.isNotEmpty) _selectedAgent = added.last.key;
      _deploymentLoaded(snapshot);
    } catch (e) {
      _failed(e);
    }
  }

  Future<void> setAgentPath(String key, String dir) async {
    _clearNotice();
    await _backend.setAgentPath(key, dir).then(_deploymentLoaded, onError: _failed);
  }

  Future<void> removeAgent(String key) async {
    _clearNotice();
    await _backend.removeAgent(key).then(_deploymentLoaded, onError: _failed);
  }

  // ---- projects ---------------------------------------------------------------

  // A set on or off for a project, for every agent that reads project
  // skills. Independent of the selected agent's global switches.
  Future<void> setProjectSet(String path, String set, bool enabled) async {
    deployment = deployment.withProjectSet(path, _tilde(path), set, enabled);
    _clearNotice();
    await _backend.setProjectSet(path, set, enabled: enabled).then(_deploymentLoaded, onError: _failed);
  }

  // A folder picked by hand is listed and shown.
  Future<void> addProject(String path) async {
    _clearNotice();
    try {
      final snapshot = await _backend.addProject(path);
      _deploymentLoaded(snapshot);
      final full = p.normalize(path);
      if (snapshot.project(full) != null) selectProject(full);
      await _discoverProjects();
    } catch (e) {
      _failed(e);
    }
  }

  // Forgets a project's sets and unlinks them. A found project stays
  // listed, with nothing on.
  Future<void> removeProject(String path) async {
    _clearNotice();
    if (_selectedProject == path) selectProjects();
    try {
      _deploymentLoaded(await _backend.removeProject(path));
      await _discoverProjects();
    } catch (e) {
      _failed(e);
    }
  }

  // Pictures in the project that could be its icon, for the picker.
  Future<List<ProjectIcon>> projectIconChoices(String path) => _backend.projectIconChoices(path);

  // The icon the user chose for a project; null goes back to the one
  // found in it.
  Future<void> setProjectIcon(String path, String? file) async {
    _clearNotice();
    try {
      await _backend.setProjectIcon(path, file);
      await _discoverProjects();
      _backupSoon();
    } catch (e) {
      _failed(e);
    }
  }

  String _tilde(String path) => _backend.paths.tilde(path);

  // ---- backup -----------------------------------------------------------------

  // Every change lands in the cabinet's state files, and every one of those
  // passes through a *Loaded handler, which calls this (a load calls it
  // once, and only when what it read differs). The backup point is made
  // once things settle; a change left when the app quits is picked up by
  // the next launch's load.
  void _backupSoon() {
    final delay = autoBackupDelay;
    if (delay == null) return;
    _backupTimer?.cancel();
    _backupTimer = Timer(delay, () => unawaited(backUpNow()));
  }

  // Makes a backup point (when anything changed) and sends it to the
  // remote. Quiet: a failure shows in the Backup sheet, not over the list.
  Future<void> backUpNow() async {
    if (backingUp) {
      _backupAgain = true;
      return;
    }
    backingUp = true;
    notifyListeners();
    try {
      backup = await _backend.backUp();
      if (backup.hasRemote && backup.unpushed > 0) {
        await _backend.pushBackup();
        backup = await _backend.backupStatus();
      }
      backupError = '';
    } catch (e) {
      backupError = '$e';
    } finally {
      backingUp = false;
      notifyListeners();
    }
    if (_backupAgain) {
      _backupAgain = false;
      await backUpNow();
    }
  }

  // Connects a remote. An empty one gets this Mac's history; one that
  // already holds a backup is left alone until the user chooses to
  // restore it (restoreFromRemote).
  Future<BackupConnectResult> connectBackup(String rawUrl) async {
    final url = rawUrl.trim();
    if (url.isEmpty) {
      return const BackupConnectResult(BackupConnectOutcome.failed, message: 'Enter the repository URL.');
    }
    try {
      backup = await _backend.backUp();
      switch (await _backend.probeBackupRemote(url)) {
        case RemoteContents.other:
          return const BackupConnectResult(
            BackupConnectOutcome.failed,
            message: 'That repository already holds something else. Use an empty repository for backups.',
          );
        case RemoteContents.backup:
          return const BackupConnectResult(BackupConnectOutcome.holdsBackup);
        case RemoteContents.empty:
          await _backend.setBackupRemote(url);
          try {
            await _backend.pushBackup();
          } catch (_) {
            backup = await _backend.removeBackupRemote();
            rethrow;
          }
          backup = await _backend.backupStatus();
          backupError = '';
          return const BackupConnectResult(BackupConnectOutcome.connected);
      }
    } catch (e) {
      return BackupConnectResult(BackupConnectOutcome.failed, message: '$e');
    } finally {
      notifyListeners();
    }
  }

  // Replaces this Mac's cabinet with the backup connectBackup found, and
  // backs up there from now on. Reloading relinks every agent, creating
  // agent folders this Mac does not have yet.
  Future<void> restoreFromRemote(String url) async {
    _clearNotice();
    try {
      backup = await _backend.adoptBackupRemote(url.trim());
      backupError = '';
      await load();
      notice = Notice.info('Restored the backup from ${backup.remote}');
      notifyListeners();
    } catch (e) {
      _failed(e);
    }
  }

  Future<void> disconnectBackup() async {
    try {
      backup = await _backend.removeBackupRemote();
      backupError = '';
    } catch (e) {
      backupError = '$e';
    }
    notifyListeners();
  }

  // Puts the cabinet back to a backup point, then relinks every agent.
  Future<void> restoreBackup(BackupEntry entry) async {
    _clearNotice();
    try {
      backup = await _backend.restoreBackup(entry.id);
      await load();
      notice = Notice.info('Restored the backup of ${backupDateLabel(entry.date)}');
      notifyListeners();
      if (backup.hasRemote) unawaited(backUpNow());
    } catch (e) {
      _failed(e);
    }
  }
}

// What a clone turned up: a preview to choose from, or why it failed.
class GitPreviewOutcome {
  const GitPreviewOutcome.found(GitImportPreview this.preview) : error = null;
  const GitPreviewOutcome.failed(String this.error) : preview = null;

  final GitImportPreview? preview;
  final String? error;
}

// The file a relative markdown link in a skill's SKILL.md points at, or
// null for anchors (#section) and paths that leave the store. A query or
// fragment is dropped and %-escapes are decoded.
String? skillLinkPath(String rootPath, String name, String href) {
  var path = href.trim();
  if (path.startsWith('<') && path.endsWith('>')) path = path.substring(1, path.length - 1);
  final cut = path.indexOf(RegExp('[?#]'));
  if (cut >= 0) path = path.substring(0, cut);
  if (path.isEmpty) return null;
  try {
    path = Uri.decodeComponent(path);
  } on ArgumentError {
    // Not an escape after all: keep the text as written.
  }
  final root = p.normalize(p.absolute(rootPath));
  final skillDir = p.join(root, name);
  final target = p.normalize(p.join(skillDir, path));
  return p.isWithin(root, target) ? target : null;
}
