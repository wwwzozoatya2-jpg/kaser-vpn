/// Kaser: the family protection level. Adult sites are always blocked, at every level, so a
/// family member never sets anything up; the level only adds ad and malware lists on top.
enum FamilyBlockLevel {
  off,
  low,
  medium,
  high;

  /// Arabic, like the rest of the Kaser interface.
  String get presentName => switch (this) {
    FamilyBlockLevel.off => 'متوقف',
    FamilyBlockLevel.low => 'منخفض',
    FamilyBlockLevel.medium => 'متوسط',
    FamilyBlockLevel.high => 'عالي',
  };

  String get description => switch (this) {
    FamilyBlockLevel.off => 'المواقع الإباحية محظورة دايمًا. ده بس بيوقف قوائم الإعلانات والمواقع الخبيثة.',
    FamilyBlockLevel.low => 'المواقع الإباحية محظورة، من غير قوائم إضافية. مش بيأثر على أي موقع آخر.',
    FamilyBlockLevel.medium => 'يحظر المواقع الإباحية والإعلانات والمواقع الخبيثة. الاختيار المناسب لمعظم الأجهزة.',
    FamilyBlockLevel.high =>
      'حظر أوسع: قوائم إضافية للمواقع الإباحية وقائمة الإعلانات الكاملة، وقد يؤثر على بعض المواقع.',
  };
}
