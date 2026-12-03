// Skills imported from Git can be kept under a name other than their
// folder's in the repository, so two repositories may both ship, say, a
// "prototype". Agents list a skill by the `name:` line of its SKILL.md,
// and skills of one repository call each other by name ("detour through
// `/prototype`"), so a rename is carried into the files: the renamed
// skill's own `name:` line, and the unambiguous references to it in every
// skill of the same repository, a slash command (/prototype) or the bare
// name in backticks (`prototype`). Prose ("build a prototype") is left
// alone. The rewrite is applied on import and again on every update, so
// the store's copy always reads as the repository's with the renames in.

// The Agent Skills naming rule: lowercase letters, digits and single
// hyphens, at most 64 characters.
bool isValidSkillName(String name) => name.length <= 64 && RegExp(r'^[a-z0-9]+(-[a-z0-9]+)*$').hasMatch(name);

// `<name>-<owner>`, numbered when that is taken too. The owner is the
// repository's account (emilkowalski of emilkowalski/skills).
String suggestedSkillName(String name, String owner, bool Function(String) taken) {
  final suffix = owner.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '-').replaceAll(RegExp(r'^-+|-+$'), '');
  var base = suffix.isEmpty ? '$name-git' : '$name-$suffix';
  if (base.length > 60) base = base.substring(0, 60).replaceFirst(RegExp(r'-+$'), '');
  if (!taken(base)) return base;
  for (var i = 2; ; i++) {
    if (!taken('$base-$i')) return '$base-$i';
  }
}

// [ownName] replaces the frontmatter `name:` value (SKILL.md of a renamed
// skill only); [renames] maps repository names to stored names.
String renameSkillText(String content, {String? ownName, Map<String, String> renames = const {}}) {
  var text = content;
  if (ownName != null) text = _withFrontmatterName(text, ownName);
  if (renames.isEmpty) return text;
  final names = (renames.keys.toList()..sort((a, b) => b.length.compareTo(a.length))).map(RegExp.escape).join('|');
  // One pass per form, so a rename never feeds another (a → b, b → c).
  // A slash command is not part of a path or URL: nothing word-like, no
  // dot, colon or slash right before the slash, and no more name after it.
  text = text.replaceAllMapped(
    RegExp('(?<![\\w./:-])/($names)(?![\\w/-])'),
    (match) => '/${renames[match.group(1)]}',
  );
  return text.replaceAllMapped(RegExp('`($names)`'), (match) => '`${renames[match.group(1)]}`');
}

String _withFrontmatterName(String content, String name) {
  final lines = content.split('\n');
  if (lines.isEmpty || lines.first.trim() != '---') return content;
  for (var i = 1; i < lines.length; i++) {
    final line = lines[i];
    if (line.trim() == '---') break;
    if (!line.startsWith('name:')) continue;
    lines[i] = 'name: $name${line.endsWith('\r') ? '\r' : ''}';
    return lines.join('\n');
  }
  return content;
}
