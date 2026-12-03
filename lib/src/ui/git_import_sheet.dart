import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:path/path.dart' as p;

import '../app/cabinet_controller.dart';
import '../domain/git_import.dart';
import '../domain/library.dart';
import '../domain/skill_rename.dart';
import 'modal.dart';
import 'scope.dart';
import 'style.dart';
import 'widgets.dart';

// Asks for a repository URL and clones it while the dialog stays up: the
// wait and anything that goes wrong belong here, next to the field that
// caused them, not in the pane's notice banner after the dialog closed.
Future<GitImportPreview?> showGitUrlSheet(BuildContext context) => showAppModal<GitImportPreview>(
  context: context,
  builder: (_) => const AppDialogCard(child: _GitUrlSheet()),
);

class _GitUrlSheet extends StatefulWidget {
  const _GitUrlSheet();

  @override
  State<_GitUrlSheet> createState() => _GitUrlSheetState();
}

class _GitUrlSheetState extends State<_GitUrlSheet> {
  final _url = TextEditingController();
  bool _cloning = false;
  String? _error;

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final value = _url.text.trim();
    if (value.isEmpty || _cloning) return;
    // Held across the await: the dialog may be gone by the time the clone
    // lands, and the checkout still has to be cleaned up.
    final controller = CabinetScope.read(context);
    setState(() {
      _cloning = true;
      _error = null;
    });
    final outcome = await controller.previewGit(value);
    final preview = outcome.preview;
    if (!mounted) {
      if (preview != null) await controller.discardGitPreview(preview);
      return;
    }
    if (preview == null) {
      setState(() {
        _cloning = false;
        _error = outcome.error;
      });
      return;
    }
    Navigator.of(context).pop(preview);
  }

  @override
  Widget build(BuildContext context) {
    final empty = _url.text.trim().isEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(22, 20, 22, 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Import from Git', style: context.macos.typography.headline.copyWith(fontWeight: FontWeight.w700)),
              const SizedBox(height: 4),
              Text(
                'Paste an HTTPS or SSH repository URL. GitHub, GitLab, Bitbucket, and self-hosted Git work.',
                style: context.caption,
              ),
              const SizedBox(height: 14),
              MacosTextField(
                controller: _url,
                autofocus: true,
                // Not `enabled: false` while cloning: macos_ui paints a
                // disabled field with its light-mode background, which flashes
                // white in dark mode. Read-only keeps the field's own colors.
                readOnly: _cloning,
                placeholder: 'https://git.example.com/team/skills.git',
                placeholderStyle: context.placeholder,
                onChanged: (_) => setState(() => _error = null),
                onSubmitted: (_) => _submit(),
              ),
              if (_error != null) ...[const SizedBox(height: 12), _ErrorNote(_error!)],
            ],
          ),
        ),
        AppDialogActions(
          children: [
            Expanded(
              child: !_cloning
                  ? const SizedBox.shrink()
                  : Row(
                      children: [
                        const ProgressCircle(radius: 8),
                        const SizedBox(width: 8),
                        Flexible(child: Text('Cloning repository…', style: context.caption)),
                      ],
                    ),
            ),
            PushButton(
              controlSize: ControlSize.large,
              secondary: true,
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            const SizedBox(width: 10),
            PushButton(
              controlSize: ControlSize.large,
              onPressed: empty || _cloning ? null : _submit,
              child: const Text('Find skills'),
            ),
          ],
        ),
      ],
    );
  }
}

// Why the clone failed, kept in the dialog so the URL can be fixed and
// tried again. Same tint and shape as the pane's notice banner.
class _ErrorNote extends StatelessWidget {
  const _ErrorNote(this.message);

  final String message;

  @override
  Widget build(BuildContext context) {
    final tint = context.resolve(MacosColors.systemRedColor);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: tint.withValues(alpha: 0.1),
        border: Border.all(color: tint.withValues(alpha: 0.3)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          MacosIcon(CupertinoIcons.xmark_octagon, size: 14, color: tint),
          const SizedBox(width: 8),
          Expanded(
            child: Text(message, maxLines: 4, overflow: TextOverflow.ellipsis, style: context.caption),
          ),
        ],
      ),
    );
  }
}

Future<GitImportChoice?> showGitImportSheet(BuildContext context, GitImportPreview preview, {Set<String>? onlyPaths}) =>
    showAppModal<GitImportChoice>(
      context: context,
      builder: (_) => AppDialogCard(
        width: 720,
        maxHeight: 680,
        child: _GitImportSheet(preview: preview, onlyPaths: onlyPaths),
      ),
    );

class _GitImportSheet extends StatefulWidget {
  const _GitImportSheet({required this.preview, this.onlyPaths});

  final GitImportPreview preview;
  final Set<String>? onlyPaths;

  @override
  State<_GitImportSheet> createState() => _GitImportSheetState();
}

// A skill whose name the library already has starts checked under a new
// name (<name>-<owner>, editable), so both are kept; replacing the
// library's copy takes a deliberate choice on that row. The alternative
// copies of a name the repository holds twice start unchecked and stay out
// of "Select all"; choosing one drops the other.
class _GitImportSheetState extends State<_GitImportSheet> {
  late final Set<String> _selected = {for (final candidate in _new) candidate.repositoryPath};
  // Store names for the rows that keep both, by repository path.
  late final Map<String, TextEditingController> _renames = {
    for (final candidate in _candidates)
      if (candidate.replaces)
        candidate.repositoryPath: TextEditingController(
          text: suggestedSkillName(
            candidate.name,
            repositoryOwner(widget.preview.sourceUrl),
            (name) => _library.has(name) || widget.preview.candidates.any((other) => other.name == name),
          ),
        ),
  };
  // Rows set to replace the library's copy instead.
  final Set<String> _replace = {};
  // Null: no set.
  late String? _set = _defaultSet();

  CabinetController get _controller => CabinetScope.read(context);
  LibrarySnapshot get _library => _controller.library;
  String get _repositorySet => repositoryLabel(widget.preview.sourceUrl);

  @override
  void dispose() {
    for (final field in _renames.values) {
      field.dispose();
    }
    super.dispose();
  }

  // The whole repository goes into a set of its own. One skill picked from
  // it later joins the set its siblings are in.
  String? _defaultSet() {
    final collections = _controller.collections;
    if (widget.onlyPaths != null) {
      final siblings = {
        for (final source in _controller.gitSources.values)
          if (source.sourceUrl == widget.preview.sourceUrl && source.ref == widget.preview.ref) source.skillName,
      };
      for (final set in collections.sets) {
        if (set.skills.any(siblings.contains)) return set.name;
      }
      return collections.named(_repositorySet)?.name;
    }
    return _candidates.length > 1 || collections.named(_repositorySet) != null ? _repositorySet : null;
  }

  Iterable<GitSkillCandidate> get _candidates => widget.preview.candidates.where(
    (candidate) => widget.onlyPaths == null || widget.onlyPaths!.contains(candidate.repositoryPath),
  );
  Iterable<GitSkillCandidate> get _new => _candidates.where((candidate) => candidate.selectable && !candidate.alternative);
  int get _replacing => _candidates
      .where((candidate) => _replaces(candidate) && _selected.contains(candidate.repositoryPath))
      .length;

  bool _replaces(GitSkillCandidate candidate) => candidate.replaces && _replace.contains(candidate.repositoryPath);
  bool _renamed(GitSkillCandidate candidate) => candidate.replaces && !_replace.contains(candidate.repositoryPath);
  String _target(GitSkillCandidate candidate) =>
      _renamed(candidate) ? _renames[candidate.repositoryPath]!.text.trim() : candidate.name;

  // Why the new name of a selected row cannot be used, if it cannot.
  String? _nameProblem(GitSkillCandidate candidate) {
    if (!_renamed(candidate) || !_selected.contains(candidate.repositoryPath)) return null;
    final name = _target(candidate);
    if (name.isEmpty) return 'Give it a name';
    if (!isValidSkillName(name)) return 'Lowercase letters, digits and hyphens only';
    if (_library.has(name)) return 'The library has a $name already';
    final twice = _candidates.any(
      (other) =>
          other.repositoryPath != candidate.repositoryPath &&
          _selected.contains(other.repositoryPath) &&
          _target(other) == name,
    );
    return twice ? 'Another selected skill has this name' : null;
  }

  void _toggle(GitSkillCandidate candidate) {
    if (!candidate.selectable) return;
    setState(() {
      if (!_selected.remove(candidate.repositoryPath)) _select(candidate);
    });
  }

  void _select(GitSkillCandidate candidate) => _selected
    ..removeAll(_candidates.where((other) => other.name == candidate.name).map((other) => other.repositoryPath))
    ..add(candidate.repositoryPath);

  // Grouped by the folder holding them, relative to the repository. A
  // repository that is itself one skill gets no header.
  List<(String, List<GitSkillCandidate>)> get _groups {
    final root = '${widget.preview.repository}/';
    final groups = groupByFolder(_candidates, (candidate) {
      final folder = p.posix.dirname(candidate.repositoryPath);
      return candidate.repositoryPath.isEmpty || folder == '.' ? root : '$folder/';
    });
    if (groups.length == 1 && _candidates.length == 1 && _candidates.single.repositoryPath.isEmpty) {
      return [('', groups.single.$2)];
    }
    // The add-ons nested deeper hold the alternative copies.
    return groups..sortShallowestFirst();
  }

  Widget _row(GitSkillCandidate candidate, Color warning) {
    final selected = _selected.contains(candidate.repositoryPath);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        HoverRow(
          semanticLabel: candidate.name,
          onPressed: candidate.selectable ? () => _toggle(candidate) : null,
          builder: (context, _) => Opacity(
            opacity: candidate.selectable ? 1 : 0.5,
            child: Row(
              children: [
                MacosCheckbox(value: selected, onChanged: candidate.selectable ? (_) => _toggle(candidate) : null),
                const SizedBox(width: 12),
                Expanded(
                  child: SkillCandidateText(
                    name: candidate.name,
                    description: candidate.description,
                    path: candidate.repositoryPath.isEmpty
                        ? '${widget.preview.repository}/'
                        : candidate.repositoryPath,
                  ),
                ),
                const SizedBox(width: 10),
                if (candidate.clashes) ...[
                  MacosTooltip(
                    message:
                        'The repository has more than one folder named ${candidate.name}. '
                        'Only one can be imported; choosing this one leaves the other out.',
                    child: Pill(candidate.alternative ? 'Alternative copy' : 'Main copy'),
                  ),
                  const SizedBox(width: 6),
                ],
                if (candidate.tracked)
                  const Pill('Already tracked')
                else if (candidate.replaces)
                  selected && _replaces(candidate)
                      ? Pill('Replaces local copy', color: warning)
                      : const Pill('Name in library'),
                if (candidate.blockedReason != null) Pill(candidate.blockedReason!),
              ],
            ),
          ),
        ),
        if (candidate.replaces && selected) _nameChoice(candidate),
      ],
    );
  }

  // Keep both under a new name, or replace the library's copy.
  Widget _nameChoice(GitSkillCandidate candidate) {
    final problem = _nameProblem(candidate);
    return Padding(
      // Lines up with the skill name, past the checkbox.
      padding: const EdgeInsets.fromLTRB(42, 0, 10, 10),
      child: Row(
        children: [
          MacosPopupButton<bool>(
            value: _replaces(candidate),
            items: const [
              MacosPopupMenuItem(value: false, child: Text('Keep both, import as')),
              MacosPopupMenuItem(value: true, child: Text('Replace the library’s copy')),
            ],
            onChanged: (replace) => setState(() {
              if (replace == true) {
                _replace.add(candidate.repositoryPath);
              } else {
                _replace.remove(candidate.repositoryPath);
              }
            }),
          ),
          if (_renamed(candidate)) ...[
            const SizedBox(width: 8),
            SizedBox(
              width: 240,
              child: MacosTooltip(
                message:
                    'Agents see the skill under this name. Mentions of /${candidate.name} and '
                    '`${candidate.name}` in this repository’s skills are renamed with it, and '
                    'updates still come from ${candidate.repositoryPath.isEmpty ? 'the repository' : candidate.repositoryPath}.',
                child: MacosTextField(
                  controller: _renames[candidate.repositoryPath],
                  onChanged: (_) => setState(() {}),
                ),
              ),
            ),
            if (problem != null) ...[
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  problem,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.caption.copyWith(color: context.resolve(MacosColors.systemRedColor)),
                ),
              ),
            ],
          ] else ...[
            const SizedBox(width: 8),
            Flexible(
              child: Text(
                'Agents and skill sets keep it; local edits are lost.',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.caption,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _setChoice() {
    final sets = _controller.collections.sets.map((set) => set.name).toList();
    const none = '';
    return Row(
      children: [
        Text('Add to skill set', style: context.caption),
        const SizedBox(width: 8),
        MacosPopupButton<String>(
          value: _set ?? none,
          items: [
            if (!sets.contains(_repositorySet))
              MacosPopupMenuItem(value: _repositorySet, child: Text('New set “$_repositorySet”')),
            for (final name in sets) MacosPopupMenuItem(value: name, child: Text(name)),
            const MacosPopupMenuItem(value: none, child: Text('None')),
          ],
          onChanged: (value) => setState(() => _set = value == null || value == none ? null : value),
        ),
      ],
    );
  }

  GitImportChoice get _choice => GitImportChoice(
    _selected.toList(),
    names: {
      for (final candidate in _candidates)
        if (_selected.contains(candidate.repositoryPath) && _renamed(candidate))
          candidate.repositoryPath: _target(candidate),
    },
    setName: _set,
  );

  @override
  Widget build(BuildContext context) {
    final all = _new.isNotEmpty && _new.every((candidate) => _selected.contains(candidate.repositoryPath));
    final replacing = _replacing;
    final renaming = _candidates.where((c) => _selected.contains(c.repositoryPath) && _renamed(c)).length;
    final blocked = _candidates.any((candidate) => _nameProblem(candidate) != null);
    final warning = context.resolve(MacosColors.systemOrangeColor);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(22, 20, 22, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Found ${_candidates.length} skills',
                style: context.macos.typography.headline.copyWith(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 4),
              Text(
                '${widget.preview.repository} · ${widget.preview.ref} · select skills to import and track',
                style: context.mono,
              ),
              const SizedBox(height: 12),
              _setChoice(),
            ],
          ),
        ),
        Container(height: 1, color: context.separator),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
            children: [
              SectionLabel(
                'SKILLS FOUND · ${_candidates.length}',
                trailing: _new.length < 2
                    ? null
                    : PushButton(
                        controlSize: ControlSize.small,
                        secondary: true,
                        onPressed: () => setState(() {
                          if (all) {
                            _selected.clear();
                          } else {
                            _new.forEach(_select);
                          }
                        }),
                        child: Text(all ? 'Deselect all' : 'Select all'),
                      ),
              ),
              for (final (folder, candidates) in _groups) ...[
                if (folder.isNotEmpty) FolderHeader(folder, count: candidates.length),
                for (final candidate in candidates) _row(candidate, warning),
              ],
            ],
          ),
        ),
        AppDialogActions(
          children: [
            Expanded(
              child: Text.rich(
                TextSpan(
                  text: '${_selected.length} selected',
                  children: [
                    if (renaming > 0) TextSpan(text: ' · $renaming renamed'),
                    if (replacing > 0)
                      TextSpan(
                        text: ' · replaces $replacing local skill${replacing == 1 ? '' : 's'}',
                        style: TextStyle(color: warning),
                      ),
                  ],
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.caption,
              ),
            ),
            PushButton(
              controlSize: ControlSize.large,
              secondary: true,
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('Cancel'),
            ),
            const SizedBox(width: 10),
            PushButton(
              controlSize: ControlSize.large,
              onPressed: _selected.isEmpty || blocked ? null : () => Navigator.of(context).pop(_choice),
              child: const Text('Import & track'),
            ),
          ],
        ),
      ],
    );
  }
}
