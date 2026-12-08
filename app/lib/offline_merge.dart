/// Merges two non-overlapping edits to the same text. Returns null when the
/// edit ranges overlap and need a person to resolve them.
String? mergeThreeWayText(String base, String local, String remote) {
  if (local == remote) return local;
  if (local == base) return remote;
  if (remote == base) return local;

  final original = base.runes.toList();
  final localEdit = _edit(original, local.runes.toList());
  final remoteEdit = _edit(original, remote.runes.toList());
  if (localEdit == null || remoteEdit == null) return null;

  final sameInsertion = localEdit.start == localEdit.end &&
      remoteEdit.start == remoteEdit.end &&
      localEdit.start == remoteEdit.start;
  final overlaps = sameInsertion ||
      (localEdit.start < remoteEdit.end && remoteEdit.start < localEdit.end);
  if (overlaps) return null;

  final edits = [localEdit, remoteEdit]
    ..sort((a, b) => b.start.compareTo(a.start));
  final result = List<int>.from(original);
  for (final edit in edits) {
    result.replaceRange(edit.start, edit.end, edit.replacement);
  }
  return String.fromCharCodes(result);
}

List<String>? mergeThreeWayMediaIds(
  List<String> base,
  List<String> local,
  List<String> remote,
) {
  if (_same(local, remote)) return List<String>.from(local);
  if (_same(local, base)) return List<String>.from(remote);
  if (_same(remote, base)) return List<String>.from(local);

  final baseSet = base.toSet();
  List<String> commonOrder(List<String> side) => side.where(baseSet.contains).toList();
  final baseOrder = List<String>.from(base);
  final localOrder = commonOrder(local);
  final remoteOrder = commonOrder(remote);
  final localReordered = !_same(localOrder, baseOrder.where(local.toSet().contains).toList());
  final remoteReordered = !_same(remoteOrder, baseOrder.where(remote.toSet().contains).toList());
  if (localReordered && remoteReordered && !_same(localOrder, remoteOrder)) return null;

  final removed = <String>{
    ...base.where((id) => !local.contains(id)),
    ...base.where((id) => !remote.contains(id)),
  };
  final preferred = remoteReordered ? remoteOrder : localReordered ? localOrder : baseOrder;
  final result = preferred.where((id) => !removed.contains(id)).toList();
  for (final id in [...remote, ...local]) {
    if (!baseSet.contains(id) && !result.contains(id)) result.add(id);
  }
  return result;
}

bool _same(List<String> first, List<String> second) {
  if (first.length != second.length) return false;
  for (var i = 0; i < first.length; i++) {
    if (first[i] != second[i]) return false;
  }
  return true;
}

class _TextEdit {
  const _TextEdit(this.start, this.end, this.replacement);
  final int start;
  final int end;
  final List<int> replacement;
}

_TextEdit? _edit(List<int> base, List<int> changed) {
  var prefix = 0;
  while (prefix < base.length && prefix < changed.length &&
      base[prefix] == changed[prefix]) {
    prefix++;
  }
  var suffix = 0;
  while (suffix < base.length - prefix && suffix < changed.length - prefix &&
      base[base.length - suffix - 1] == changed[changed.length - suffix - 1]) {
    suffix++;
  }
  return _TextEdit(
    prefix,
    base.length - suffix,
    changed.sublist(prefix, changed.length - suffix),
  );
}
