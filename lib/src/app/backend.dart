import 'dart:isolate';

import '../domain/backup.dart';
import '../domain/collections.dart';
import '../domain/deployment.dart';
import '../domain/git_import.dart';
import '../domain/library.dart';
import '../domain/projects.dart';
import '../services/backup_service.dart';
import '../services/cabinet_paths.dart';
import '../services/collections_service.dart';
import '../services/deployment_service.dart';
import '../services/library_service.dart';
import '../services/project_service.dart';
import '../services/git_import_service.dart';

// The services, run off the UI isolate. Holds nothing but the paths, so
// every closure below is cheap to send. Calls are serialized: each
// operation reads a state file, edits and rewrites it, so two in flight
// could lose an edit.
class CabinetBackend {
  CabinetBackend(this.paths);

  final CabinetPaths paths;
  Future<void> _tail = Future.value();
  // Each repository's found icon by the time of its Git index, kept here
  // because the isolates that look for icons do not outlive one call.
  Map<String, (int, String?)> _projectIcons = const {};

  LibraryService get _library => LibraryService(paths);
  GitImportService get _git => GitImportService(paths);
  CollectionsService get _collections => CollectionsService(paths);
  DeploymentService get _deployment => DeploymentService(paths);
  BackupService get _backup => BackupService(paths);
  ProjectService get _projects => ProjectService(paths);

  Future<T> _run<T>(T Function() op) {
    final result = _tail.then((_) => Isolate.run(op));
    _tail = result.then((_) {}, onError: (_) {});
    return result;
  }

  // Reads and network work that write no state file: kept out of the queue
  // so a slow remote never holds up an edit, nor an edit a read.
  Future<T> _runOffQueue<T>(Future<T> Function() op) => Isolate.run(op);

  // Library
  Future<LibrarySnapshot> scan() {
    final s = _library;
    return _run(s.scan);
  }

  Future<ImportScan> scanForImport(List<String> paths) {
    final s = _library;
    return _run(() => s.scanForImport(paths));
  }

  Future<LibraryImportResult> importSkills(List<String> paths, {required bool move}) {
    final s = _library;
    return _run(() => s.importSkills(paths, move: move));
  }

  Future<GitImportPreview> previewGit(String url) {
    final service = _git;
    return _runOffQueue(() => service.preview(url));
  }

  Future<GitImportResult> importGit(GitImportPreview preview, GitImportChoice choice) {
    final service = _git;
    return _run(() => service.importSelected(preview, choice.repositoryPaths, names: choice.names));
  }

  Future<void> discardGitPreview(GitImportPreview preview) {
    final service = _git;
    return _run(() => service.discard(preview));
  }

  Future<void> removeGitSource(String skillName) {
    final service = _git;
    return _run(() => service.removeSource(skillName));
  }

  Future<Map<String, GitSourceRecord>> gitSources() {
    final service = _git;
    return _run(service.sources);
  }

  Future<List<GitRepositoryDiscovery>> gitRepositories() {
    final service = _git;
    return _run(service.repositories);
  }

  Future<GitImportPreview> previewGitRepository(String sourceUrl, String ref) {
    final service = _git;
    return _runOffQueue(() => service.previewRepository(sourceUrl, ref));
  }

  Future<void> dismissGitDiscovery(String sourceUrl, String ref, String repositoryPath) {
    final service = _git;
    return _run(() => service.dismissDiscovery(sourceUrl, ref, repositoryPath));
  }

  // Cloned and compared off the queue; only the merge into the state files
  // waits its turn.
  Future<GitUpdateCheckResult> checkGitUpdates({bool force = false}) async {
    final service = _git;
    final check = await _runOffQueue(() => service.fetchUpdateCheck(force: force));
    return _run(() => service.saveUpdateCheck(check));
  }

  Future<GitUpdatePreview> previewGitUpdate(String skillName) {
    final service = _git;
    return _runOffQueue(() => service.previewUpdate(skillName));
  }

  Future<GitUpdateApplyResult> applyGitUpdates(
    List<String> skillNames, {
    Map<String, String> reviewedRevisions = const {},
  }) async {
    final service = _git;
    final download = await _runOffQueue(() => service.downloadUpdates(skillNames));
    return _run(() => service.installUpdates(download, reviewedRevisions: reviewedRevisions));
  }

  Future<LibraryDeleteResult> deleteSkill(String name) {
    final s = _library;
    return _run(() => s.deleteSkill(name));
  }

  // Reads one file, so a queued Git merge or edit never holds it up.
  Future<SkillPreview> preview(String name) {
    final s = _library;
    return _runOffQueue(() async => s.preview(name));
  }

  // Collections
  Future<CollectionsSnapshot> listSets() {
    final s = _collections;
    return _run(s.list);
  }

  Future<CollectionsSnapshot> createSet(String name) {
    final s = _collections;
    return _run(() => s.createSet(name));
  }

  Future<CollectionsSnapshot> deleteSet(String name) {
    final s = _collections;
    return _run(() => s.deleteSet(name));
  }

  Future<CollectionsSnapshot> renameSet(String oldName, String newName) {
    final s = _collections;
    return _run(() => s.renameSet(oldName, newName));
  }

  Future<CollectionsSnapshot> addToSet(String set, List<String> skills) {
    final s = _collections;
    return _run(() => s.addToSet(set, skills));
  }

  Future<CollectionsSnapshot> setMembership(String set, String skill, {required bool member}) {
    final s = _collections;
    return _run(() => s.setMembership(set, skill, member: member));
  }

  Future<CollectionsSnapshot> dropSkill(String skill) {
    final s = _collections;
    return _run(() => s.dropSkill(skill));
  }

  // Deployment
  Future<DeploymentSnapshot> sync() {
    final s = _deployment;
    return _run(s.sync);
  }

  Future<DeploymentSnapshot> setAgentSet(String agent, String set, {required bool enabled}) {
    final s = _deployment;
    return _run(() => s.setAgentSet(agent, set, enabled: enabled));
  }

  Future<DeploymentSnapshot> renameSetAssignments(String oldName, String newName) {
    final s = _deployment;
    return _run(() => s.renameSet(oldName, newName));
  }

  Future<DeploymentSnapshot> setAgentSkill(String agent, String skill, {required bool enabled}) {
    final s = _deployment;
    return _run(() => s.setAgentSkill(agent, skill, enabled: enabled));
  }

  Future<DeploymentSnapshot> setAgentEnabled(String key, {required bool enabled}) {
    final s = _deployment;
    return _run(() => s.setAgentEnabled(key, enabled: enabled));
  }

  Future<DeploymentSnapshot> unassignSkill(String skill) {
    final s = _deployment;
    return _run(() => s.unassignSkill(skill));
  }

  Future<DeploymentSnapshot> addAgent(String key) {
    final s = _deployment;
    return _run(() => s.addAgent(key));
  }

  Future<DeploymentSnapshot> addCustomAgent(String label, String dir) {
    final s = _deployment;
    return _run(() => s.addCustomAgent(label, dir));
  }

  Future<DeploymentSnapshot> setAgentPath(String key, String dir) {
    final s = _deployment;
    return _run(() => s.setAgentPath(key, dir));
  }

  Future<DeploymentSnapshot> removeAgent(String key) {
    final s = _deployment;
    return _run(() => s.removeAgent(key));
  }

  Future<DeploymentSnapshot> addProject(String path) {
    final s = _deployment;
    return _run(() => s.addProject(path));
  }

  Future<DeploymentSnapshot> setProjectSet(String path, String set, {required bool enabled}) {
    final s = _deployment;
    return _run(() => s.setProjectSet(path, set, enabled: enabled));
  }

  Future<DeploymentSnapshot> removeProject(String path) {
    final s = _deployment;
    return _run(() => s.removeProject(path));
  }

  // Projects: reads other tools' files and runs bb, writes nothing, so it
  // stays off the queue.
  Future<List<ProjectInfo>> discoverProjects(List<String> extra) async {
    final s = _projects;
    final cache = _projectIcons;
    final (projects, icons) = await _runOffQueue(() async {
      final icons = {...cache};
      return (s.discover(extra, iconCache: icons), icons);
    });
    _projectIcons = icons;
    return projects;
  }

  Future<List<ProjectIcon>> projectIconChoices(String path) {
    final s = _projects;
    return _runOffQueue(() async => s.iconChoices(path));
  }

  // Writes the cabinet's projects.json, so it is queued.
  Future<void> setProjectIcon(String path, String? file) {
    final s = _projects;
    return _run(() => s.setIcon(path, file));
  }

  // Backup
  Future<BackupStatus> backupStatus() {
    final s = _backup;
    return _run(s.status);
  }

  Future<BackupStatus> backUp() {
    final s = _backup;
    return _run(s.backUp);
  }

  Future<BackupStatus> restoreBackup(String id) {
    final s = _backup;
    return _run(() => s.restore(id));
  }

  Future<void> setBackupRemote(String url) {
    final s = _backup;
    return _run(() => s.setRemote(url));
  }

  Future<BackupStatus> removeBackupRemote() {
    final s = _backup;
    return _run(s.removeRemote);
  }

  Future<BackupStatus> adoptBackupRemote(String url) {
    final s = _backup;
    return _run(() => s.adoptRemote(url));
  }

  Future<RemoteContents> probeBackupRemote(String url) {
    final s = _backup;
    return _runOffQueue(() => s.probe(url));
  }

  Future<void> pushBackup() {
    final s = _backup;
    return _runOffQueue(s.push);
  }
}
