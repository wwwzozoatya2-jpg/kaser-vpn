/// Kaser: the family protection level. It switches the built-in family rules
/// (adult sites, ads and malicious sites) and widens or narrows their lists, so a
/// family member never sets anything up: the default, medium, already protects.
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
    FamilyBlockLevel.off => 'بدون حظر: كل المواقع تعمل كما هي.',
    FamilyBlockLevel.low => 'يحظر المواقع الإباحية فقط، من غير ما يأثر على أي موقع آخر.',
    FamilyBlockLevel.medium => 'يحظر المواقع الإباحية والإعلانات والمواقع الخبيثة. الاختيار المناسب لمعظم الأجهزة.',
    FamilyBlockLevel.high =>
      'حظر أوسع: قوائم إضافية للمواقع الإباحية وقائمة الإعلانات الكاملة، وقد يؤثر على بعض المواقع.',
  };
}
