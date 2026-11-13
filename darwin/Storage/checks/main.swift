// Checks BackupExclusion, which `flutter test` cannot run. On a Mac, from
// darwin/Storage:
//   swiftc BackupExclusion.swift checks/main.swift \
//     -o /tmp/meteor-storage-checks && /tmp/meteor-storage-checks
import Foundation

var failures = 0

func check(_ name: String, _ condition: Bool) {
  if !condition {
    failures += 1
    print("FAIL \(name)")
  }
}

func isExcluded(_ url: URL) -> Bool {
  (try? url.resourceValues(forKeys: [.isExcludedFromBackupKey]))?
    .isExcludedFromBackup ?? false
}

let root = FileManager.default.temporaryDirectory
  .appendingPathComponent("meteor-storage-checks-\(UUID().uuidString)")
defer { try? FileManager.default.removeItem(at: root) }

let missing = root.appendingPathComponent("missing/meteor")
do {
  try BackupExclusion.exclude(directory: missing)
  var isDirectory: ObjCBool = false
  check(
    "creates a missing directory",
    FileManager.default.fileExists(atPath: missing.path, isDirectory: &isDirectory)
      && isDirectory.boolValue
  )
  check("excludes a directory it created", isExcluded(missing))
  check("leaves the parent in backups", !isExcluded(missing.deletingLastPathComponent()))
} catch {
  check("excludes a missing directory: \(error)", false)
}

let existing = root.appendingPathComponent("existing")
do {
  try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: true)
  let session = existing.appendingPathComponent("meteor_session.json")
  try Data("{}".utf8).write(to: session)
  check("starts out in backups", !isExcluded(existing))
  try BackupExclusion.exclude(directory: existing)
  check("excludes an existing directory", isExcluded(existing))
  check(
    "keeps what the directory held",
    FileManager.default.fileExists(atPath: session.path)
  )
  try BackupExclusion.exclude(directory: existing)
  check("excludes it again", isExcluded(existing))
} catch {
  check("excludes an existing directory: \(error)", false)
}

if failures > 0 {
  print("\(failures) check(s) failed")
  exit(1)
}
print("all checks passed")
