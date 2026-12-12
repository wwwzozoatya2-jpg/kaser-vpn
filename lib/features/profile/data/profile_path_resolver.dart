import 'dart:io';

import 'package:path/path.dart' as p;

/// Where a profile's config lives: one folder per profile, so an update writes inside its own
/// profile and never next to another one.
///
/// A profile saved before the folders existed sits at `configs/<id>.json`; it is copied into its own
/// folder the first time it is touched, and the old file is left where it is, so nothing is lost if
/// the app is closed in the middle.
class ProfilePathResolver {
  const ProfilePathResolver(this._workingDir);

  final Directory _workingDir;

  Directory get directory => Directory(p.join(_workingDir.path, "configs"));

  Directory folder(String id) => Directory(p.join(directory.path, id));

  File file(String id) {
    final dir = folder(id);
    final target = File(p.join(dir.path, "$id.json"));
    if (!dir.existsSync()) dir.createSync(recursive: true);
    if (!target.existsSync()) {
      final legacy = File(p.join(directory.path, "$id.json"));
      if (legacy.existsSync()) {
        try {
          legacy.copySync(target.path);
        } catch (error) {
          // unreadable old file: the profile reads as missing rather than as replaced
          return target;
        }
      }
    }
    return target;
  }

  File tempFile(String id) {
    final dir = folder(id);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    return File(p.join(dir.path, "$id.tmp"));
  }
}
