import 'package:freezed_annotation/freezed_annotation.dart';
import 'package:hiddify/core/localization/translations.dart';
import 'package:hiddify/core/model/failures.dart';

part 'app_update_failure.freezed.dart';

@freezed
sealed class AppUpdateFailure with _$AppUpdateFailure, Failure {
  const AppUpdateFailure._();

  @With<UnexpectedFailure>()
  const factory AppUpdateFailure.unexpected([Object? error, StackTrace? stackTrace]) = AppUpdateUnexpectedFailure;

  /// GitHub answers an unauthenticated release feed with 403 once an IP has used its hour's
  /// requests. It is worth its own message: nothing is broken, and it clears by itself.
  const factory AppUpdateFailure.rateLimited() = AppUpdateRateLimitedFailure;

  @override
  ({String type, String? message}) present(TranslationsEn t) {
    return switch (this) {
      AppUpdateUnexpectedFailure() => (type: t.pages.about.checkFailed, message: null),
      AppUpdateRateLimitedFailure() => (type: t.errors.updateRateLimited, message: null),
    };
  }
}
