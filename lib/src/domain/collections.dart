// Collections: named skill sets. Members are skill names; a name the
// Library no longer has is simply not shown. Knows nothing about agents.

import 'notice.dart';

// Sets get one of setColorCount palette slots when created.
const setColorCount = 6;

class SkillSet {
  SkillSet({required this.name, required this.skills, required this.color});

  final String name;
  final List<String> skills;
  // Palette slot, 0 .. setColorCount - 1; the view maps it to a color.
  final int color;

  late final Set<String> _members = skills.toSet();

  bool has(String skill) => _members.contains(skill);
}

class CollectionsSnapshot {
  const CollectionsSnapshot({required this.sets, this.notice = Notice.none});

  static const empty = CollectionsSnapshot(sets: []);

  final List<SkillSet> sets;
  final Notice notice;

  SkillSet? named(String name) {
    for (final set in sets) {
      if (set.name == name) return set;
    }
    return null;
  }
}
