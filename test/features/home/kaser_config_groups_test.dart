import 'package:flutter_test/flutter_test.dart';
import 'package:hiddify/features/home/widget/kaser_config_groups.dart';

/// The panel's group names and the app's config names come from two places, and the app
/// used to require them to be identical. These are the differences that were not identical
/// and still meant the same config: a doubled space, a taa marbuta, an alef with a hamza,
/// Arabic-Indic digits, a name the panel keeps a suffix on.
void main() {
  setUp(() {
    kaserPanelGroups.value = <String, String>{};
    kaserGroups.value = <String, List<String>>{};
  });
  tearDown(() {
    kaserPanelGroups.value = <String, String>{};
    kaserGroups.value = <String, List<String>>{};
  });

  test('a panel name with a space and a digit finds its config', () {
    kaserPanelGroups.value = {'كاسر 250 ميجا': 'خط اتصالات'};
    expect(kaserPanelGroupOf('كاسر 250 ميجا', 'كاسر 250 ميجا'), 'خط اتصالات');
  });

  test('Arabic-Indic digits in the panel match Latin digits in the app', () {
    kaserPanelGroups.value = {'كاسر ٢٥٠ ميجا': 'خط اتصالات'};
    expect(kaserPanelGroupOf('كاسر 250 ميجا', 'كاسر 250 ميجا'), 'خط اتصالات');
  });

  test('an alef with a hamza and a taa marbuta are the same name', () {
    kaserPanelGroups.value = {'أحمد ٥٠٠ ميجا': 'خط اتصالات'};
    expect(kaserPanelGroupOf('احمد 500 ميجا', 'احمد 500 ميجا'), 'خط اتصالات');
  });

  test('a doubled space and Latin case do not hide a config', () {
    kaserPanelGroups.value = {'Kaser  250  ميجا': 'خط اتصالات'};
    expect(kaserPanelGroupOf('kaser 250 ميجا', 'kaser 250 ميجا'), 'خط اتصالات');
  });

  test('a suffix the app strips still finds the group', () {
    kaserPanelGroups.value = {'كاسر 250 ميجا': 'خط اتصالات'};
    expect(kaserPanelGroupOf('كاسر 250 ميجا §hide§', 'كاسر 250 ميجا'), 'خط اتصالات');
  });

  test('the group tab holds the config on the compared name', () {
    kaserPanelGroups.value = {'كاسر ٢٥٠ ميجا': 'خط اتصالات'};
    expect(
      kaserTabHasTag({}, '$kaserGroupPrefixخط اتصالات', 'كاسر 250 ميجا', display: 'كاسر 250 ميجا'),
      isTrue,
    );
  });

  test('the exact name wins when a longer panel name also contains it', () {
    kaserPanelGroups.value = {
      'كاسر 250 ميجا': 'خط اتصالات',
      'كاسر 250 ميجا ريسيلر': 'خط فودافون',
    };
    expect(kaserPanelGroupOf('كاسر 250 ميجا', 'كاسر 250 ميجا'), 'خط اتصالات');
  });

  test('two groups that could both match leave the config out rather than guess', () {
    kaserPanelGroups.value = {
      'كاسر 250 ميجا': 'خط اتصالات',
      'كاسر 250 ميجا ريسيلر': 'خط فودافون',
    };
    // "كاسر 250" is a prefix of both panel names: no single answer, so no group at all.
    expect(kaserPanelGroupOf('كاسر 250', 'كاسر 250'), isNull);
    // and the config stays out of either tab rather than sitting in the wrong one
    expect(kaserTabHasTag({}, '$kaserGroupPrefixخط اتصالات', 'كاسر 250', display: 'كاسر 250'), isFalse);
    expect(kaserTabHasTag({}, '$kaserGroupPrefixخط فودافون', 'كاسر 250', display: 'كاسر 250'), isFalse);
  });

  test('a config the panel gave no group is in none', () {
    kaserPanelGroups.value = {'كاسر 250 ميجا': 'خط اتصالات'};
    expect(kaserPanelGroupOf('كاسر 900 ميجا', 'كاسر 900 ميجا'), isNull);
  });

  test('a group made on the phone still matches by tag', () {
    kaserGroups.value = {'راوتر اتصالات': ['كاسر 250 ميجا']};
    expect(kaserGroupOf('كاسر 250 ميجا', 'كاسر 250 ميجا'), 'راوتر اتصالات');
    expect(kaserTabHasTag(kaserGroups.value, '$kaserGroupPrefixراوتر اتصالات', 'كاسر 250 ميجا'), isTrue);
  });
}
