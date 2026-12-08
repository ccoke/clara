import 'package:clara_app/offline_merge.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('merges independent edits and keeps unicode intact', () {
    expect(
      mergeThreeWayText('早餐很好吃，今天下雨。', '早餐很好吃，今天下雨☔。', '早餐真的很好吃，今天下雨。'),
      '早餐真的很好吃，今天下雨☔。',
    );
  });

  test('returns null for overlapping edits', () {
    expect(mergeThreeWayText('今天很开心', '今天特别开心', '今天非常开心'), isNull);
  });

  test('uses the changed side when the other side kept the base', () {
    expect(mergeThreeWayText('原文', '本机新文', '原文'), '本机新文');
  });

  test('merges independent media additions and removals by stable ID', () {
    expect(
      mergeThreeWayMediaIds(['a', 'b'], ['a', 'b', 'local'], ['a', 'remote']),
      ['a', 'remote', 'local'],
    );
  });
}
