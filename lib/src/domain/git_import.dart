import 'library.dart';

class GitImportPreview {
  const GitImportPreview({
    required this.sourceUrl,
    required this.repository,
    required this.ref,
    required this.revision,
    required this.checkoutPath,
    required this.candidates,
  });

  final String sourceUrl;
  final String repository;
  final String ref;
  final String revision;
  final String checkoutPath;
  final List<GitSkillCandidate> candidates;

  bool get isEmpty => candidates.isEmpty;
}

class GitSkillCandidate {
  const GitSkillCandidate({
    required this.name,
    required this.repositoryPath,
    required this.localPath,
    required this.description,
    this.duplicate = false,
    this.tracked = false,
    this.clashes = false,
    this.alternative = false,
    this.blockedReason,
  });

  final String name;
  final String repositoryPath;
  final String localPath;
  final String description;
  // A skill of that name is already in the store. It can still be chosen:
  // the repository's copy then replaces it and is tracked from here on.
  final bool duplicate;
  // The store's copy already comes from this very folder of this repository,
  // so there is nothing to adopt; updates arrive through the update check.
  final bool tracked;
  // Another folder of the repository has the same name, so only one of them
  // can be imported.
  final bool clashes;
  // A clashing copy that is not the default choice: a shallower folder of
  // that name exists, typically the main copy next to an add-on's.
  final bool alternative;
  final String? blockedReason;

  bool get selectable => !tracked && blockedReason == null;
  bool get replaces => duplicate && selectable;
}

class GitSourceRecord {
  const GitSourceRecord({
    required this.skillName,
    required this.sourceUrl,
    required this.ref,
    required this.repositoryPath,
    required this.revision,
    this.lastCheckedAt,
    this.remoteRevision,
    this.lastCheckError,
    this.hasContentChanges,
    this.upstreamName,
  });

  // The name in the store, which is the key of the record.
  final String skillName;
  final String sourceUrl;
  final String ref;
  final String repositoryPath;
  final String revision;
  final DateTime? lastCheckedAt;
  final String? remoteRevision;
  final String? lastCheckError;
  // Null for older repository-only checks; those must be checked against files.
  final bool? hasContentChanges;
  // The repository's name for the skill when it is kept under another one
  // (see skill_rename.dart); null when the two are the same.
  final String? upstreamName;

  // Browser address for HTTPS, SSH, and SCP-style Git remotes.
  String? get repositoryWebUrl {
    final scp = RegExp(r'^git@([^:/\s]+):([^\s]+)$').firstMatch(sourceUrl);
    final uri = scp == null
        ? Uri.tryParse(sourceUrl)
        : Uri(scheme: 'ssh', host: scp.group(1), path: '/${scp.group(2)}');
    if (uri == null || !const {'https', 'ssh'}.contains(uri.scheme) || uri.host.isEmpty) return null;
    return Uri(
      scheme: 'https',
      host: uri.host,
      port: uri.scheme == 'https' && uri.hasPort ? uri.port : null,
      path: uri.path.replaceFirst(RegExp(r'\.git/?$'), ''),
    ).toString();
  }

  GitTrackingState get state {
    if (lastCheckError != null) return GitTrackingState.error;
    if (hasContentChanges == null) return GitTrackingState.tracked;
    return hasContentChanges! ? GitTrackingState.updateAvailable : GitTrackingState.upToDate;
  }

  String get statusLabel => switch (state) {
    GitTrackingState.tracked => 'Tracked · not checked yet',
    GitTrackingState.upToDate => 'Up to date',
    GitTrackingState.updateAvailable => 'Update available',
    GitTrackingState.error => 'Update check failed',
  };

  GitSourceRecord withCheck({DateTime? checkedAt, String? remote, String? error, bool? contentChanges}) =>
      GitSourceRecord(
        skillName: skillName,
        sourceUrl: sourceUrl,
        ref: ref,
        repositoryPath: repositoryPath,
        revision: revision,
        lastCheckedAt: checkedAt,
        remoteRevision: remote ?? remoteRevision,
        lastCheckError: error,
        hasContentChanges: contentChanges ?? hasContentChanges,
        upstreamName: upstreamName,
      );

  GitSourceRecord withRevision(String value, {required DateTime updatedAt}) => GitSourceRecord(
    skillName: skillName,
    sourceUrl: sourceUrl,
    ref: ref,
    repositoryPath: repositoryPath,
    revision: value,
    lastCheckedAt: updatedAt,
    remoteRevision: value,
    hasContentChanges: false,
    upstreamName: upstreamName,
  );

  Map<String, Object> toJson() {
    final json = <String, Object>{
      'skillName': skillName,
      'sourceUrl': sourceUrl,
      'ref': ref,
      'repositoryPath': repositoryPath,
      'revision': revision,
    };
    final checked = lastCheckedAt;
    if (checked != null) json['lastCheckedAt'] = checked.toUtc().toIso8601String();
    final remote = remoteRevision;
    if (remote != null) json['remoteRevision'] = remote;
    final error = lastCheckError;
    if (error != null) json['lastCheckError'] = error;
    final changes = hasContentChanges;
    if (changes != null) json['hasContentChanges'] = changes;
    final upstream = upstreamName;
    if (upstream != null) json['upstreamName'] = upstream;
    return json;
  }

  static GitSourceRecord? fromJson(Object? value) {
    if (value is! Map) return null;
    String? text(String key) => value[key] is String ? value[key] as String : null;
    final skillName = text('skillName');
    final sourceUrl = text('sourceUrl');
    final ref = text('ref');
    final repositoryPath = text('repositoryPath');
    // The GitHub-only prototype called this commitSha. Reading it here makes
    // the metadata migration harmless for anyone who managed an import before
    // the generic Git implementation replaced it.
    final revision = text('revision') ?? text('commitSha');
    if ([skillName, sourceUrl, ref, repositoryPath, revision].any((field) => field == null)) return null;
    return GitSourceRecord(
      skillName: skillName!,
      sourceUrl: sourceUrl!,
      ref: ref!,
      repositoryPath: repositoryPath!,
      revision: revision!,
      lastCheckedAt: DateTime.tryParse(text('lastCheckedAt') ?? ''),
      remoteRevision: text('remoteRevision'),
      lastCheckError: text('lastCheckError'),
      hasContentChanges: value['hasContentChanges'] is bool ? value['hasContentChanges'] as bool : null,
      upstreamName: text('upstreamName'),
    );
  }
}

enum GitTrackingState { tracked, upToDate, updateAvailable, error }

class GitUpdatePreview {
  const GitUpdatePreview({required this.revision, required this.files});

  final String revision;
  final List<GitFileChange> files;
}

enum GitFileChangeKind { added, modified, deleted }

class GitFileChange {
  const GitFileChange({required this.path, required this.kind, required this.diff, this.message});

  final String path;
  final GitFileChangeKind kind;
  final String diff;
  // Binary or large files can be compared without rendering their contents.
  final String? message;
}

class GitUpdateCheckResult {
  const GitUpdateCheckResult({
    required this.records,
    required this.checked,
    required this.updates,
    this.failures = 0,
    this.repositories = const [],
  });

  final Map<String, GitSourceRecord> records;
  final int checked;
  final int updates;
  final int failures;
  final List<GitRepositoryDiscovery> repositories;
}

// Repository paths identify skills independently of their display names.
// Seen paths include skills skipped at import and dismissed discoveries.
class GitRepositoryDiscovery {
  const GitRepositoryDiscovery({
    required this.sourceUrl,
    required this.ref,
    required this.seenPaths,
    this.pending = const [],
  });

  final String sourceUrl;
  final String ref;
  final Set<String> seenPaths;
  final List<GitDiscoveredSkill> pending;

  String get key => '$sourceUrl\u0000$ref';

  Map<String, Object> toJson() => {
    'sourceUrl': sourceUrl,
    'ref': ref,
    'seenPaths': seenPaths.toList()..sort(),
    'pending': [for (final skill in pending) skill.toJson()],
  };

  static GitRepositoryDiscovery? fromJson(Object? value) {
    if (value is! Map || value['sourceUrl'] is! String || value['ref'] is! String || value['seenPaths'] is! List) {
      return null;
    }
    return GitRepositoryDiscovery(
      sourceUrl: value['sourceUrl'] as String,
      ref: value['ref'] as String,
      seenPaths: (value['seenPaths'] as List).whereType<String>().toSet(),
      pending: [
        if (value['pending'] is List)
          for (final entry in value['pending'] as List) ?GitDiscoveredSkill.fromJson(entry),
      ],
    );
  }
}

class GitDiscoveredSkill {
  const GitDiscoveredSkill({required this.name, required this.repositoryPath, required this.description});

  final String name;
  final String repositoryPath;
  final String description;

  Map<String, Object> toJson() => {'name': name, 'repositoryPath': repositoryPath, 'description': description};

  static GitDiscoveredSkill? fromJson(Object? value) {
    if (value is! Map || value['name'] is! String || value['repositoryPath'] is! String) return null;
    return GitDiscoveredSkill(
      name: value['name'] as String,
      repositoryPath: value['repositoryPath'] as String,
      description: value['description'] is String ? value['description'] as String : '',
    );
  }
}

class GitUpdateApplyResult {
  const GitUpdateApplyResult({required this.records, this.updated = const [], this.failures = const {}});

  final Map<String, GitSourceRecord> records;
  final List<String> updated;
  final Map<String, String> failures;
}

// What the import sheet hands back: the folders to import, the store name
// of each one imported under another name, and the skill set to add them
// to (created when missing).
class GitImportChoice {
  const GitImportChoice(this.repositoryPaths, {this.names = const {}, this.setName});

  final List<String> repositoryPaths;
  final Map<String, String> names;
  final String? setName;
}

class GitImportResult {
  const GitImportResult(this.library, {this.sourcesSaved = 0});

  final LibraryImportResult library;
  final int sourcesSaved;
}

// The account part of owner/repo, for suffixing a renamed skill.
String repositoryOwner(String url) {
  final label = repositoryLabel(url);
  return label.contains('/') ? label.split('/').first : label;
}

// owner/repo of a Git URL, for headings.
String repositoryLabel(String url) {
  final path = url.startsWith('git@') ? url.split(':').last : Uri.tryParse(url)?.path ?? url;
  final parts = path.split('/').where((part) => part.isNotEmpty).toList();
  return (parts.length > 1 ? parts.sublist(parts.length - 2).join('/') : path).replaceFirst(RegExp(r'\.git$'), '');
}
