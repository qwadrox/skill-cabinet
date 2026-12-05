import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../domain/frontmatter.dart';
import '../domain/git_import.dart';
import '../domain/library.dart';
import '../domain/skill_rename.dart';
import 'cabinet_paths.dart';
import 'fs_util.dart';
import 'library_service.dart';
import '../domain/notice.dart';

class GitImportException implements Exception {
  const GitImportException(this.message);

  final String message;

  @override
  String toString() => message;
}

// What an update check found, before it is saved: the records as checked,
// and the skills each cloned repository holds (by sourceUrl\0ref).
class GitUpdateCheck {
  const GitUpdateCheck({this.checked = const {}, this.observed = const {}, this.repositories = 0, this.failures = 0});

  final Map<String, GitSourceRecord> checked;
  final Map<String, List<GitDiscoveredSkill>> observed;
  final int repositories;
  final int failures;
}

// Fresh checkouts for an update, waiting to be installed.
class GitUpdateDownload {
  const GitUpdateDownload({this.checkouts = const [], this.failures = const {}});

  final List<GitUpdateCheckout> checkouts;
  final Map<String, String> failures;
}

class GitUpdateCheckout {
  const GitUpdateCheckout({
    required this.sourceUrl,
    required this.ref,
    required this.path,
    required this.revision,
    required this.names,
  });

  final String sourceUrl;
  final String ref;
  final String path;
  final String revision;
  final List<String> names;
}

// A shallow checkout is the remote adapter: discovery and import work for any
// ordinary Git server and need no host-specific API or token.
class GitImportService {
  const GitImportService(this.paths);

  static const _git = '/usr/bin/git';
  static const _tempPrefix = 'skill-cabinet-git-';
  static const maxCandidates = 200;

  final CabinetPaths paths;

  Future<GitImportPreview> preview(String rawUrl) async {
    final sourceUrl = validateRemoteUrl(rawUrl);
    final session = Directory.systemTemp.createTempSync(_tempPrefix);
    final checkout = p.join(session.path, 'repository');
    try {
      final clone = await _runGit([
        '-c',
        'http.lowSpeedLimit=1000',
        '-c',
        'http.lowSpeedTime=30',
        'clone',
        '--depth',
        '1',
        '--no-tags',
        '--',
        sourceUrl,
        checkout,
      ], timeout: const Duration(minutes: 3));
      if (clone.exitCode != 0) throw GitImportException(_cloneError(clone.stderr));

      final revision = _gitValue(checkout, ['rev-parse', 'HEAD']);
      final branch = _gitValue(checkout, ['branch', '--show-current']);
      return _previewCheckout(sourceUrl, branch.isEmpty ? 'HEAD' : branch, revision, checkout);
    } catch (_) {
      if (session.existsSync()) session.deleteSync(recursive: true);
      rethrow;
    }
  }

  // Discovery imports must use the same ref as the skills already tracked.
  Future<GitImportPreview> previewRepository(String sourceUrl, String ref) async {
    final source = _readSources().values.where((s) => s.sourceUrl == sourceUrl && s.ref == ref).firstOrNull;
    if (source == null) throw const GitImportException('This repository is no longer tracked');
    final session = Directory.systemTemp.createTempSync(_tempPrefix);
    final checkout = p.join(session.path, 'repository');
    try {
      await _cloneSource(source, checkout);
      return _previewCheckout(sourceUrl, ref, _gitValue(checkout, ['rev-parse', 'HEAD']), checkout);
    } catch (_) {
      if (session.existsSync()) session.deleteSync(recursive: true);
      rethrow;
    }
  }

  GitImportPreview _previewCheckout(String sourceUrl, String ref, String revision, String checkout) {
    final repository = _repositoryName(sourceUrl);
    final sources = _readSources();
    final candidates = <GitSkillCandidate>[];
    for (final path in findSkillDirs(checkout, limit: maxCandidates)) {
      final relative = _repositoryPath(checkout, path);
      final name = relative.isEmpty ? repository : p.basename(path);
      // Tracked under whatever name it was kept as.
      final tracked = sources.values.any(
        (source) =>
            source.sourceUrl == sourceUrl &&
            source.ref == ref &&
            (source.repositoryPath == '.' ? '' : source.repositoryPath) == relative &&
            lexists(p.join(paths.storeDir, source.skillName)),
      );
      candidates.add(
        GitSkillCandidate(
          name: name,
          repositoryPath: relative,
          localPath: path,
          description: _descriptionAt(path),
          duplicate: lexists(p.join(paths.storeDir, name)),
          tracked: tracked,
          blockedReason: _blockedReason(path),
        ),
      );
    }
    candidates.sort((a, b) => a.repositoryPath.compareTo(b.repositoryPath));
    return GitImportPreview(
      sourceUrl: sourceUrl,
      repository: repository,
      ref: ref,
      revision: revision,
      checkoutPath: checkout,
      candidates: markClashes(candidates),
    );
  }

  String _repositoryPath(String checkout, String path) =>
      p.equals(path, checkout) ? '' : p.relative(path, from: checkout).replaceAll('\\', '/');

  // Folders sharing a name would land on the same store folder. The
  // shallowest is offered by default: a repository's main copy usually
  // sits above the ones bundled with optional add-ons.
  static List<GitSkillCandidate> markClashes(List<GitSkillCandidate> candidates) {
    final byName = <String, List<GitSkillCandidate>>{};
    for (final candidate in candidates) {
      byName.putIfAbsent(candidate.name, () => []).add(candidate);
    }
    int depth(GitSkillCandidate candidate) =>
        candidate.repositoryPath.isEmpty ? 0 : candidate.repositoryPath.split('/').length;
    final preferred = {
      for (final entry in byName.entries)
        if (entry.value.length > 1)
          entry.key: (entry.value.toList()..sort((a, b) => depth(a).compareTo(depth(b)))).first.repositoryPath,
    };
    return [
      for (final candidate in candidates)
        preferred.containsKey(candidate.name)
            ? GitSkillCandidate(
                name: candidate.name,
                repositoryPath: candidate.repositoryPath,
                localPath: candidate.localPath,
                description: candidate.description,
                duplicate: candidate.duplicate,
                tracked: candidate.tracked,
                clashes: true,
                alternative: preferred[candidate.name] != candidate.repositoryPath,
                blockedReason: candidate.blockedReason,
              )
            : candidate,
    ];
  }

  // [names] keeps a skill under another name than its folder's (keyed by
  // repository path); without one, a skill of a name the store already
  // has replaces the store's copy.
  GitImportResult importSelected(
    GitImportPreview preview,
    Iterable<String> pathsToImport, {
    Map<String, String> names = const {},
  }) {
    final session = _validatedSession(preview.checkoutPath);
    final selectedPaths = pathsToImport.toSet();
    final selected = preview.candidates
        .where((candidate) => selectedPaths.contains(candidate.repositoryPath) && candidate.selectable)
        .toList();
    String target(GitSkillCandidate candidate) => names[candidate.repositoryPath] ?? candidate.name;
    final targets = <String>{};
    for (final candidate in selected) {
      final name = target(candidate);
      if (!targets.add(name)) {
        throw GitImportException('Two selected skills would both be named $name; rename one of them');
      }
      if (name == candidate.name) continue;
      if (!isValidSkillName(name) || !isPlainName(name)) {
        throw GitImportException('"$name" is not a valid skill name: use lowercase letters, digits and hyphens');
      }
      if (lexists(p.join(paths.storeDir, name))) {
        throw GitImportException('A skill named $name is already in the library; choose another name');
      }
    }
    final existing = _readSources();
    final renames = {
      ..._renamesFor(existing, preview.sourceUrl, preview.ref),
      for (final candidate in selected)
        if (target(candidate) != candidate.name) candidate.name: target(candidate),
    };
    if (selected.isEmpty) {
      discard(preview);
      return GitImportResult(LibraryImportResult(LibraryService(paths).scan()));
    }

    final staging = Directory(p.join(session.path, 'selected'))..createSync();
    try {
      final fresh = <String>[];
      final replacing = <String, String>{};
      for (final candidate in selected) {
        final source = _validatedCandidate(preview.checkoutPath, candidate.localPath);
        final name = target(candidate);
        final destination = p.join(staging.path, name);
        _copyTreeSafe(source, destination);
        _rewriteNames(destination, ownName: name == candidate.name ? null : name, renames: renames);
        if (name == candidate.name && candidate.duplicate) {
          replacing[candidate.name] = destination;
        } else {
          fresh.add(destination);
        }
      }

      final replaced = <String>[];
      final problems = <String>[];
      for (final entry in replacing.entries) {
        try {
          _replaceInStore(entry.key, entry.value);
          replaced.add(entry.key);
        } catch (error) {
          problems.add('${entry.key} could not be replaced: $error');
        }
      }
      var result = LibraryService(paths).importSkills(fresh, move: true);
      if (replacing.isNotEmpty) {
        final text = [
          if (result.snapshot.notice.isNotEmpty) result.snapshot.notice.text,
          if (replaced.length == 1) 'Replaced ${replaced.first} with the Git version',
          if (replaced.length > 1) 'Replaced ${replaced.length} skills with their Git versions',
          if (problems.length == 1) problems.first,
          if (problems.length > 1) '${problems.length} skills could not be replaced',
        ].join(' · ');
        final notice = problems.isEmpty ? Notice(text, result.snapshot.notice.level) : Notice.warning(text);
        result = LibraryImportResult(_withNotice(result.snapshot, notice), imported: [...result.imported, ...replaced]);
      }
      var saved = 0;
      if (result.imported.isNotEmpty) {
        final records = <String, GitSourceRecord>{
          ...existing,
          for (final candidate in selected)
            if (result.imported.contains(target(candidate)))
              target(candidate): GitSourceRecord(
                skillName: target(candidate),
                sourceUrl: preview.sourceUrl,
                ref: preview.ref,
                repositoryPath: candidate.repositoryPath,
                revision: preview.revision,
                upstreamName: target(candidate) == candidate.name ? null : candidate.name,
              ),
        };
        try {
          _writeSources(records);
          final repositories = _readRepositories();
          final skills = [
            for (final candidate in preview.candidates)
              GitDiscoveredSkill(
                name: candidate.name,
                repositoryPath: candidate.repositoryPath,
                description: candidate.description,
              ),
          ];
          // A check may have found more skills while the import picker was
          // open. Its discoveries must survive an older import snapshot.
          _observeRepository(repositories, preview.sourceUrl, preview.ref, skills, records, preserveMissing: true);
          _writeRepositories(repositories);
          saved = result.imported.length;
        } catch (error) {
          final notice = Notice.warning(
            result.snapshot.notice.isEmpty
                ? 'Imported, but Git tracking could not be saved: $error'
                : '${result.snapshot.notice.text} · Git tracking could not be saved: $error',
          );
          return GitImportResult(LibraryImportResult(_withNotice(result.snapshot, notice), imported: result.imported));
        }
      }
      return GitImportResult(result, sourcesSaved: saved);
    } finally {
      if (session.existsSync()) session.deleteSync(recursive: true);
    }
  }

  // Swaps the store's copy of a skill for the staged one under the same
  // name, so agent links and skill-set memberships keep pointing at it.
  // The old copy is set aside first and put back if the swap fails.
  void _replaceInStore(String name, String staged) {
    if (!isPlainName(name)) throw GitImportException('Invalid skill name "$name"');
    final dest = p.join(paths.storeDir, name);
    // Hidden, so a scan meanwhile does not list it as a skill.
    final backup = p.join(paths.storeDir, '.$name.replaced');
    if (lexists(backup)) _removeEntry(backup);
    _renameEntry(dest, backup);
    try {
      try {
        Directory(staged).renameSync(dest);
      } on FileSystemException {
        // Another volume: copy, then remove the staged copy.
        copyTree(staged, dest);
        Directory(staged).deleteSync(recursive: true);
      }
    } catch (_) {
      if (lexists(dest)) _removeEntry(dest);
      _renameEntry(backup, dest);
      rethrow;
    }
    _removeEntry(backup);
  }

  void _renameEntry(String from, String to) => switch (FileSystemEntity.typeSync(from, followLinks: false)) {
    FileSystemEntityType.link => Link(from).renameSync(to),
    FileSystemEntityType.directory => Directory(from).renameSync(to),
    _ => File(from).renameSync(to),
  };

  // A linked-in skill loses only the link; its folder is left alone.
  void _removeEntry(String path) => switch (FileSystemEntity.typeSync(path, followLinks: false)) {
    FileSystemEntityType.link => Link(path).deleteSync(),
    FileSystemEntityType.directory => Directory(path).deleteSync(recursive: true),
    _ => File(path).deleteSync(),
  };

  void discard(GitImportPreview preview) {
    final session = _validatedSession(preview.checkoutPath);
    if (session.existsSync()) session.deleteSync(recursive: true);
  }

  void removeSource(String skillName) {
    final records = _readSources();
    if (records.remove(skillName) != null) {
      _writeSources(records);
      _writeRepositories(_readRepositories());
    }
  }

  Map<String, GitSourceRecord> sources() => _readSources();

  // Checks each unique repository/ref once. Git handles authentication through
  // the user's existing SSH agent or credential helper; no provider API or
  // token is involved.
  Future<GitUpdateCheckResult> checkForUpdates({bool force = false}) async =>
      saveUpdateCheck(await fetchUpdateCheck(force: force));

  // The network half of a check: reads the cabinet but writes nothing, so
  // it runs outside the backend's queue. A remote whose ref has not moved
  // is not cloned again; a forced check always clones, to compare local
  // edits.
  Future<GitUpdateCheck> fetchUpdateCheck({bool force = false}) async {
    final records = _readSources();
    final repositories = _readRepositories();
    final now = DateTime.now().toUtc();
    final groups = <String, List<String>>{};
    for (final entry in records.entries) {
      final source = entry.value;
      final key = '${source.sourceUrl}\u0000${source.ref}';
      if (!force && _checkedRecently(source, repositories.containsKey(key), now)) continue;
      groups.putIfAbsent(key, () => []).add(entry.key);
    }

    final checked = <String, GitSourceRecord>{};
    final observed = <String, List<GitDiscoveredSkill>>{};
    var failures = 0;
    final keys = groups.keys.toList();
    await _eachLimited(keys.length, (index) async {
      final key = keys[index];
      final names = groups[key]!;
      final source = records[names.first]!;
      final unchanged =
          !force &&
          source.remoteRevision != null &&
          repositories.containsKey(key) &&
          names.every((name) {
            final record = records[name]!;
            return record.remoteRevision == source.remoteRevision &&
                record.hasContentChanges != null &&
                record.lastCheckError == null;
          });
      if (unchanged) {
        try {
          if (await _remoteRevision(source) == source.remoteRevision) {
            for (final name in names) {
              checked[name] = records[name]!.withCheck(checkedAt: now);
            }
            return;
          }
        } catch (error) {
          failures++;
          for (final name in names) {
            checked[name] = records[name]!.withCheck(checkedAt: now, error: error.toString());
          }
          return;
        }
      }

      final session = Directory.systemTemp.createTempSync(_tempPrefix);
      final checkout = p.join(session.path, 'repository');
      var failed = false;
      try {
        await _cloneSource(source, checkout);
        final revision = _gitValue(checkout, ['rev-parse', 'HEAD']);
        observed[key] = _skillsIn(checkout, source.sourceUrl);
        for (final name in names) {
          final record = records[name]!;
          try {
            final (local, incoming) = _snapshotUpdate(name, record, checkout, session.path);
            checked[name] = record.withCheck(
              checkedAt: now,
              remote: revision,
              contentChanges: !_matchingFiles(local, incoming),
            );
          } catch (error) {
            failed = true;
            checked[name] = record.withCheck(checkedAt: now, remote: revision, error: error.toString());
          }
        }
      } catch (error) {
        failed = true;
        for (final name in names) {
          checked[name] = records[name]!.withCheck(checkedAt: now, error: error.toString());
        }
      } finally {
        if (session.existsSync()) session.deleteSync(recursive: true);
      }
      if (failed) failures++;
    });
    return GitUpdateCheck(checked: checked, observed: observed, repositories: groups.length, failures: failures);
  }

  // A repository is checked once a day. One that could not be checked is
  // tried again after a while, not on every load.
  static bool _checkedRecently(GitSourceRecord source, bool observed, DateTime now) {
    final checkedAt = source.lastCheckedAt;
    if (checkedAt == null) return false;
    final age = now.difference(checkedAt.toUtc());
    if (source.lastCheckError != null) return age < const Duration(minutes: 15);
    return observed && source.hasContentChanges != null && age < const Duration(hours: 24);
  }

  // The quick half of a check, run in the backend's queue: merges the
  // results into the state files as they are now, so an edit made while
  // the check was out is kept. A record that was updated, re-imported or
  // removed meanwhile keeps its own state.
  GitUpdateCheckResult saveUpdateCheck(GitUpdateCheck check) {
    final records = _readSources();
    final repositories = _readRepositories();
    if (check.repositories > 0) {
      for (final entry in check.checked.entries) {
        final current = records[entry.key];
        if (current != null && _sameTracking(current, entry.value)) records[entry.key] = entry.value;
      }
      for (final entry in check.observed.entries) {
        final source = records.values
            .where((record) => '${record.sourceUrl}\u0000${record.ref}' == entry.key)
            .firstOrNull;
        if (source == null) continue;
        _observeRepository(repositories, source.sourceUrl, source.ref, entry.value, records);
      }
      _writeSources(records);
      _writeRepositories(repositories);
    }
    return GitUpdateCheckResult(
      records: records,
      checked: check.repositories,
      repositories: repositories.values.toList(),
      updates: records.values.where((record) => record.state == GitTrackingState.updateAvailable).length,
      failures: check.failures,
    );
  }

  static bool _sameTracking(GitSourceRecord a, GitSourceRecord b) =>
      a.sourceUrl == b.sourceUrl &&
      a.ref == b.ref &&
      a.repositoryPath == b.repositoryPath &&
      a.revision == b.revision &&
      a.upstreamName == b.upstreamName;

  // Review compares snapshots of the actual local folder and incoming folder.
  // All temporary data is removed before returning; the cabinet is never edited.
  Future<GitUpdatePreview> previewUpdate(String skillName) async {
    if (!isPlainName(skillName)) throw const GitImportException('Invalid skill name');
    final source = _readSources()[skillName];
    if (source == null) throw const GitImportException('This skill is no longer Git-tracked');
    final session = Directory.systemTemp.createTempSync(_tempPrefix);
    final checkout = p.join(session.path, 'repository');
    try {
      await _cloneSource(source, checkout);
      final revision = _gitValue(checkout, ['rev-parse', 'HEAD']);
      final (local, incoming) = _snapshotUpdate(skillName, source, checkout, session.path);
      final before = _filesAt(local);
      final after = _filesAt(incoming);
      final names = {...before.keys, ...after.keys}.toList()..sort();
      final changes = <GitFileChange>[];
      for (final name in names) {
        final oldFile = before[name];
        final newFile = after[name];
        final oldBytes = oldFile?.readAsBytesSync() ?? const <int>[];
        final newBytes = newFile?.readAsBytesSync() ?? const <int>[];
        final sameContent = oldFile != null && newFile != null && _sameBytes(oldBytes, newBytes);
        final wasExecutable = oldFile != null && oldFile.statSync().mode & 0x49 != 0;
        final isExecutable = newFile != null && newFile.statSync().mode & 0x49 != 0;
        if (sameContent && wasExecutable == isExecutable) continue;
        final kind = oldFile == null
            ? GitFileChangeKind.added
            : newFile == null
            ? GitFileChangeKind.deleted
            : GitFileChangeKind.modified;
        String? message;
        var diff = '';
        if (sameContent) {
          message = isExecutable ? 'Executable permission added' : 'Executable permission removed';
        } else if (oldBytes.contains(0) || newBytes.contains(0)) {
          message = 'Binary file';
        } else if (oldBytes.length + newBytes.length > 256 * 1024) {
          message = 'File too large to preview';
        } else if (!_isUtf8(oldBytes) || !_isUtf8(newBytes)) {
          message = 'Binary file';
        } else {
          final result = await Process.run(_git, [
            'diff',
            '--no-index',
            '--no-ext-diff',
            '--no-textconv',
            '--no-color',
            '--',
            oldFile?.path ?? '/dev/null',
            newFile?.path ?? '/dev/null',
          ], environment: _gitEnvironment);
          if (result.exitCode != 0 && result.exitCode != 1) {
            throw const GitImportException('Could not compare skill files');
          }
          // The file list supplies the path. Show only hunks and their lines.
          final output = result.stdout.toString();
          final start = RegExp(r'^@@ ', multiLine: true).firstMatch(output)?.start;
          if (start != null) {
            diff = output.substring(start);
          } else if (output.startsWith('diff') && output.contains('Binary files')) {
            message = 'Binary file';
          } else {
            message = kind == GitFileChangeKind.added ? 'Empty file added' : 'Empty file removed';
          }
        }
        changes.add(GitFileChange(path: name, kind: kind, diff: diff, message: message));
      }
      changes.sort((a, b) {
        if (a.path == 'SKILL.md') return -1;
        if (b.path == 'SKILL.md') return 1;
        return a.path.compareTo(b.path);
      });
      return GitUpdatePreview(revision: revision, files: changes);
    } finally {
      if (session.existsSync()) session.deleteSync(recursive: true);
    }
  }

  (String, String) _snapshotUpdate(String name, GitSourceRecord source, String checkout, String session) {
    if (!isPlainName(name)) throw const GitImportException('Invalid skill name');
    final incoming = p.join(session, 'incoming', name);
    final local = p.join(session, 'local', name);
    _copyTreeSafe(_trackedSkill(checkout, source), incoming);
    _rewriteFor(incoming, source, _readSources());
    _copyTreeSafe(p.join(paths.storeDir, name), local);
    return (local, incoming);
  }

  static Map<String, File> _filesAt(String root) => {
    for (final file in Directory(root).listSync(recursive: true).whereType<File>())
      p.relative(file.path, from: root): file,
  };

  static bool _matchingFiles(String local, String incoming) {
    final before = _filesAt(local);
    final after = _filesAt(incoming);
    if (before.length != after.length) return false;
    for (final entry in before.entries) {
      final other = after[entry.key];
      if (other == null || !_sameBytes(entry.value.readAsBytesSync(), other.readAsBytesSync())) return false;
      if ((entry.value.statSync().mode & 0x49 != 0) != (other.statSync().mode & 0x49 != 0)) return false;
    }
    return true;
  }

  static bool _sameBytes(List<int> a, List<int> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool _isUtf8(List<int> bytes) {
    try {
      utf8.decode(bytes);
      return true;
    } on FormatException {
      return false;
    }
  }

  Future<void> _cloneSource(GitSourceRecord source, String checkout) async {
    final result = await _runGit([
      '-c',
      'http.lowSpeedLimit=1000',
      '-c',
      'http.lowSpeedTime=30',
      'clone',
      '--depth',
      '1',
      '--no-tags',
      if (source.ref != 'HEAD') ...['--branch', source.ref],
      '--',
      source.sourceUrl,
      checkout,
    ]);
    if (result.exitCode != 0) throw GitImportException(_cloneError(result.stderr));
  }

  // The commit the tracked ref points at on the remote, without cloning;
  // null when the listing does not name it plainly.
  Future<String?> _remoteRevision(GitSourceRecord source) async {
    final result = await _runGit(['ls-remote', source.sourceUrl, source.ref], timeout: const Duration(seconds: 30));
    if (result.exitCode != 0) throw GitImportException(_cloneError(result.stderr));
    final refs = <String, String>{};
    for (final line in result.stdout.toString().split('\n')) {
      final parts = line.trim().split('\t');
      if (parts.length == 2) refs[parts[1]] = parts[0];
    }
    final ref = source.ref;
    if (ref == 'HEAD') return refs['HEAD'];
    return refs['refs/heads/$ref'] ?? refs['refs/tags/$ref^{}'] ?? refs['refs/tags/$ref'];
  }

  // A remote that stops answering is stopped with its git, not left
  // running in the background after the timeout.
  static Future<ProcessResult> _runGit(List<String> arguments, {Duration timeout = const Duration(seconds: 90)}) async {
    final process = await Process.start(_git, arguments, environment: _gitEnvironment);
    final stdout = process.stdout.transform(const Utf8Decoder(allowMalformed: true)).join();
    final stderr = process.stderr.transform(const Utf8Decoder(allowMalformed: true)).join();
    try {
      final exitCode = await process.exitCode.timeout(timeout);
      return ProcessResult(process.pid, exitCode, await stdout, await stderr);
    } on TimeoutException {
      process.kill();
      await process.exitCode.timeout(
        const Duration(seconds: 5),
        onTimeout: () {
          process.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
      throw const GitImportException('The Git server took too long to answer. Try again later.');
    }
  }

  static Future<void> _eachLimited(int count, Future<void> Function(int index) action, {int width = 4}) async {
    var next = 0;
    Future<void> worker() async {
      while (next < count) {
        await action(next++);
      }
    }

    await Future.wait([for (var i = 0; i < width; i++) worker()]);
  }

  // Replaces selected tracked skills from fresh shallow checkouts. Skills
  // from the same repository/ref share a checkout, so updating a large
  // collection does not clone the same repository once per skill.
  Future<GitUpdateApplyResult> applyUpdates(
    Iterable<String> skillNames, {
    Map<String, String> reviewedRevisions = const {},
  }) async => installUpdates(await downloadUpdates(skillNames), reviewedRevisions: reviewedRevisions);

  // The network half of an update: clones into temporary folders and
  // writes nothing else, so it runs outside the backend's queue.
  Future<GitUpdateDownload> downloadUpdates(Iterable<String> skillNames) async {
    final records = _readSources();
    final groups = <String, List<String>>{};
    for (final name in skillNames.toSet().where(records.containsKey)) {
      final source = records[name]!;
      groups.putIfAbsent('${source.sourceUrl}\u0000${source.ref}', () => []).add(name);
    }
    final names = groups.values.toList();
    final checkouts = List<GitUpdateCheckout?>.filled(names.length, null);
    final failures = <String, String>{};
    await _eachLimited(names.length, (index) async {
      final source = records[names[index].first]!;
      final session = Directory.systemTemp.createTempSync(_tempPrefix);
      final checkout = p.join(session.path, 'repository');
      try {
        await _cloneSource(source, checkout);
        checkouts[index] = GitUpdateCheckout(
          sourceUrl: source.sourceUrl,
          ref: source.ref,
          path: checkout,
          revision: _gitValue(checkout, ['rev-parse', 'HEAD']),
          names: names[index],
        );
      } catch (error) {
        if (session.existsSync()) session.deleteSync(recursive: true);
        for (final name in names[index]) {
          failures[name] = error.toString();
        }
      }
    });
    return GitUpdateDownload(checkouts: checkouts.nonNulls.toList(), failures: failures);
  }

  // The store half, run in the backend's queue against the records as they
  // are now. Removes the download's checkouts.
  GitUpdateApplyResult installUpdates(GitUpdateDownload download, {Map<String, String> reviewedRevisions = const {}}) {
    final records = _readSources();
    final updated = <String>[];
    final failures = <String, String>{...download.failures};
    final nextRecords = <String, GitSourceRecord>{...records};
    try {
      if (download.checkouts.isEmpty && failures.isEmpty) return GitUpdateApplyResult(records: records);
      final repositories = _readRepositories();
      for (final fetched in download.checkouts) {
        final checkout = fetched.path;
        try {
          final tracked = records.values
              .where((record) => record.sourceUrl == fetched.sourceUrl && record.ref == fetched.ref)
              .firstOrNull;
          if (tracked != null) _observeCheckout(repositories, tracked, checkout, records);
          final staging = Directory(p.join(p.dirname(checkout), 'selected'))..createSync();

          for (final name in fetched.names) {
            try {
              final record = records[name];
              if (record == null || record.sourceUrl != fetched.sourceUrl || record.ref != fetched.ref) {
                throw const GitImportException('This skill is no longer Git-tracked');
              }
              final reviewed = reviewedRevisions[name];
              if (reviewed != null && reviewed != fetched.revision) {
                throw const GitImportException('The remote changed since review. Review the changes again.');
              }
              final skill = _trackedSkill(checkout, record);
              final staged = p.join(staging.path, name);
              _copyTreeSafe(skill, staged);
              _rewriteFor(staged, record, records);
              _replaceInStore(name, staged);
              nextRecords[name] = record.withRevision(fetched.revision, updatedAt: DateTime.now().toUtc());
              updated.add(name);
            } catch (error) {
              failures[name] = error.toString();
            }
          }
        } catch (error) {
          for (final name in fetched.names) {
            failures[name] = error.toString();
          }
        }
      }
      if (updated.isNotEmpty) _writeSources(nextRecords);
      _writeRepositories(repositories);
      return GitUpdateApplyResult(records: nextRecords, updated: updated, failures: failures);
    } finally {
      for (final fetched in download.checkouts) {
        final session = Directory(p.dirname(fetched.path));
        if (p.basename(session.path).startsWith(_tempPrefix) && session.existsSync()) {
          session.deleteSync(recursive: true);
        }
      }
    }
  }

  static Map<String, String> get _gitEnvironment => {...Platform.environment, 'GIT_TERMINAL_PROMPT': '0'};

  String validateRemoteUrl(String raw) {
    final value = raw.trim();
    if (value.isEmpty || value.startsWith('-') || value.contains(RegExp(r'[\r\n\x00]'))) {
      throw const GitImportException('Paste a Git repository URL');
    }
    if (RegExp(r'^git@[^:/\s]+:[^\s]+$').hasMatch(value)) return value;

    final uri = Uri.tryParse(value);
    if (uri == null || !const {'https', 'ssh'}.contains(uri.scheme) || uri.host.isEmpty) {
      throw const GitImportException('Use an HTTPS or SSH Git repository URL');
    }
    if (uri.query.isNotEmpty || uri.fragment.isNotEmpty) {
      throw const GitImportException('The repository URL must not contain a query or fragment');
    }
    if (uri.userInfo.contains(':')) {
      throw const GitImportException('Do not put a password or token in the repository URL');
    }
    if (uri.pathSegments.isEmpty || uri.pathSegments.every((segment) => segment.isEmpty)) {
      throw const GitImportException('The repository URL has no repository path');
    }
    if (uri.host.toLowerCase() == 'github.com' && uri.pathSegments.contains('tree')) {
      throw const GitImportException('Paste the repository URL, not a GitHub folder page');
    }
    return value;
  }

  Directory _validatedSession(String checkoutPath) {
    final checkout = Directory(checkoutPath);
    if (!checkout.existsSync()) throw const GitImportException('The Git preview expired. Try again.');
    final canonicalCheckout = checkout.resolveSymbolicLinksSync();
    final session = Directory(p.dirname(canonicalCheckout));
    final temp = Directory.systemTemp.resolveSymbolicLinksSync();
    if (!p.isWithin(temp, canonicalCheckout) || !p.basename(session.path).startsWith(_tempPrefix)) {
      throw const GitImportException('Invalid Git preview directory');
    }
    return session;
  }

  // The remote can still be reachable while the tracked folder was moved or
  // deleted upstream; say so instead of surfacing a filesystem error.
  String _trackedSkill(String checkout, GitSourceRecord source) {
    final relative = source.repositoryPath;
    final atRoot = relative.isEmpty || relative == '.';
    final candidate = atRoot ? checkout : p.joinAll([checkout, ...p.posix.split(relative)]);
    if (!Directory(candidate).existsSync()) {
      throw GitImportException('"$relative" no longer exists on ${source.ref}. It was moved or removed upstream.');
    }
    return _validatedCandidate(checkout, candidate);
  }

  String _validatedCandidate(String checkoutPath, String candidatePath) {
    final checkout = Directory(checkoutPath).resolveSymbolicLinksSync();
    final candidate = Directory(candidatePath).resolveSymbolicLinksSync();
    if (candidate != checkout && !p.isWithin(checkout, candidate)) {
      throw const GitImportException('A selected skill escaped the repository checkout');
    }
    if (!isSkillDir(candidate)) throw const GitImportException('A selected folder is no longer a skill');
    return candidate;
  }

  void _copyTreeSafe(String source, String destination) {
    void copy(String from, String to) {
      Directory(to).createSync(recursive: true);
      for (final entity in Directory(from).listSync(followLinks: false)) {
        final name = p.basename(entity.path);
        if (name == '.git') continue;
        final target = p.join(to, name);
        switch (FileSystemEntity.typeSync(entity.path, followLinks: false)) {
          case FileSystemEntityType.directory:
            copy(entity.path, target);
          case FileSystemEntityType.file:
            File(entity.path).copySync(target);
          case FileSystemEntityType.link:
            throw const GitImportException('Symlinks inside skills are not supported');
          case FileSystemEntityType.notFound:
          case FileSystemEntityType.pipe:
          case FileSystemEntityType.unixDomainSock:
          default:
            throw const GitImportException('A selected skill contains an unsupported file');
        }
      }
    }

    copy(source, destination);
  }

  String? _blockedReason(String directory) {
    try {
      for (final entity in Directory(directory).listSync(recursive: true, followLinks: false)) {
        if (p.basename(entity.path) == '.git' || entity.path.contains('${p.separator}.git${p.separator}')) continue;
        final type = FileSystemEntity.typeSync(entity.path, followLinks: false);
        if (type == FileSystemEntityType.link) return 'Symlinks are not supported';
      }
      return null;
    } catch (_) {
      return 'Could not inspect this folder';
    }
  }

  String _gitValue(String checkout, List<String> arguments) {
    final result = Process.runSync(_git, ['-C', checkout, ...arguments]);
    if (result.exitCode != 0) throw GitImportException('Could not inspect the cloned repository: ${result.stderr}');
    return result.stdout.toString().trim();
  }

  String _descriptionAt(String directory) {
    try {
      return splitFrontmatter(File(p.join(directory, 'SKILL.md')).readAsStringSync()).field('description');
    } catch (_) {
      return '';
    }
  }

  String _repositoryName(String sourceUrl) {
    final path = sourceUrl.startsWith('git@')
        ? sourceUrl.substring(sourceUrl.indexOf(':') + 1)
        : Uri.parse(sourceUrl).path;
    final name = p.posix.basename(path.replaceFirst(RegExp(r'/$'), ''));
    return name.endsWith('.git') ? name.substring(0, name.length - 4) : name;
  }

  String _cloneError(Object stderr) {
    final message = stderr
        .toString()
        .trim()
        .replaceAll(RegExp(r'\s+'), ' ')
        // git narrates the checkout it was making; that is our temp
        // directory, which says nothing to whoever pasted the URL.
        .replaceAll(RegExp(r"Cloning into '[^']*'\.\.\. ?"), '')
        .replaceAll(RegExp(r'^fatal: '), '')
        .trim();
    if (message.contains('Could not resolve host')) {
      return 'That host could not be reached. Check the URL and your connection.';
    }
    if (message.contains('Authentication failed') ||
        message.contains('Permission denied') ||
        message.contains('could not read Username')) {
      return 'Git authentication failed. Check your existing Git credentials or SSH key.';
    }
    if (message.contains('not found') || message.contains('does not exist')) {
      return 'The Git repository was not found, or you do not have access.';
    }
    return message.isEmpty ? 'Git could not clone the repository' : 'Git clone failed: $message';
  }

  Map<String, GitSourceRecord> _readSources() {
    Object? value = readJson(paths.gitSourcesFile);
    value ??= readJson(paths.githubSourcesFile);
    if (value is! Map) return {};
    final records = <String, GitSourceRecord>{};
    for (final entry in value.entries) {
      final record = GitSourceRecord.fromJson(entry.value);
      if (record != null) records[entry.key.toString()] = record;
    }
    return records;
  }

  List<GitRepositoryDiscovery> repositories() => _readRepositories().values.toList();

  // Repository name → store name for the skills of one repository kept
  // under another name.
  static Map<String, String> _renamesFor(Map<String, GitSourceRecord> records, String sourceUrl, String ref) => {
    for (final record in records.values)
      if (record.sourceUrl == sourceUrl && record.ref == ref && record.upstreamName != null)
        record.upstreamName!: record.skillName,
  };

  void _rewriteFor(String dir, GitSourceRecord record, Map<String, GitSourceRecord> records) => _rewriteNames(
    dir,
    ownName: record.upstreamName == null ? null : record.skillName,
    renames: _renamesFor(records, record.sourceUrl, record.ref),
  );

  // Carries renames into a staged copy's Markdown; see skill_rename.dart.
  static void _rewriteNames(String dir, {String? ownName, required Map<String, String> renames}) {
    if (ownName == null && renames.isEmpty) return;
    for (final file in Directory(dir).listSync(recursive: true).whereType<File>()) {
      if (p.extension(file.path).toLowerCase() != '.md') continue;
      final String before;
      try {
        before = utf8.decode(file.readAsBytesSync());
      } on FormatException {
        continue;
      }
      final isSkillFile = p.equals(file.path, p.join(dir, 'SKILL.md'));
      final after = renameSkillText(before, ownName: isSkillFile ? ownName : null, renames: renames);
      if (after != before) file.writeAsStringSync(after);
    }
  }

  Map<String, GitRepositoryDiscovery> _readRepositories() {
    final active = {for (final source in _readSources().values) '${source.sourceUrl}\u0000${source.ref}'};
    final value = readJson(paths.gitRepositoriesFile);
    return {
      if (value is List)
        for (final entry in value)
          if (GitRepositoryDiscovery.fromJson(entry) case final repository?)
            if (active.contains(repository.key)) repository.key: repository,
    };
  }

  void _writeRepositories(Map<String, GitRepositoryDiscovery> repositories) =>
      writeJsonAtomic(paths.gitRepositoriesFile, [for (final repository in repositories.values) repository.toJson()]);

  void dismissDiscovery(String sourceUrl, String ref, String repositoryPath) {
    final repositories = _readRepositories();
    final key = '$sourceUrl\u0000$ref';
    final repository = repositories[key];
    if (repository == null) return;
    repositories[key] = GitRepositoryDiscovery(
      sourceUrl: sourceUrl,
      ref: ref,
      seenPaths: repository.seenPaths,
      pending: repository.pending.where((skill) => skill.repositoryPath != repositoryPath).toList(),
    );
    _writeRepositories(repositories);
  }

  void _observeCheckout(
    Map<String, GitRepositoryDiscovery> repositories,
    GitSourceRecord source,
    String checkout,
    Map<String, GitSourceRecord> records,
  ) => _observeRepository(repositories, source.sourceUrl, source.ref, _skillsIn(checkout, source.sourceUrl), records);

  List<GitDiscoveredSkill> _skillsIn(String checkout, String sourceUrl) => [
    for (final path in findSkillDirs(checkout, limit: maxCandidates))
      GitDiscoveredSkill(
        name: p.equals(path, checkout) ? _repositoryName(sourceUrl) : p.basename(path),
        repositoryPath: _repositoryPath(checkout, path),
        description: _descriptionAt(path),
      ),
  ];

  void _observeRepository(
    Map<String, GitRepositoryDiscovery> repositories,
    String sourceUrl,
    String ref,
    List<GitDiscoveredSkill> skills,
    Map<String, GitSourceRecord> records, {
    bool preserveMissing = false,
  }) {
    final key = '$sourceUrl\u0000$ref';
    final previous = repositories[key];
    final pendingPaths = {
      if (previous != null)
        for (final skill in previous.pending) skill.repositoryPath,
    };
    final trackedPaths = {
      for (final source in records.values)
        if (source.sourceUrl == sourceUrl && source.ref == ref)
          source.repositoryPath == '.' ? '' : source.repositoryPath,
    };
    repositories[key] = GitRepositoryDiscovery(
      sourceUrl: sourceUrl,
      ref: ref,
      seenPaths: {...?previous?.seenPaths, for (final skill in skills) skill.repositoryPath},
      pending: [
        for (final skill in skills)
          if (previous != null &&
              !trackedPaths.contains(skill.repositoryPath) &&
              (pendingPaths.contains(skill.repositoryPath) || !previous.seenPaths.contains(skill.repositoryPath)))
            skill,
        if (preserveMissing && previous != null)
          for (final skill in previous.pending)
            if (!trackedPaths.contains(skill.repositoryPath) &&
                !skills.any((current) => current.repositoryPath == skill.repositoryPath))
              skill,
      ],
    );
  }

  void _writeSources(Map<String, GitSourceRecord> records) {
    writeJsonAtomic(paths.gitSourcesFile, {for (final entry in records.entries) entry.key: entry.value.toJson()});
  }

  LibrarySnapshot _withNotice(LibrarySnapshot snapshot, Notice notice) => LibrarySnapshot(
    root: snapshot.root,
    rootPath: snapshot.rootPath,
    skills: snapshot.skills,
    issues: snapshot.issues,
    notice: notice,
  );
}
