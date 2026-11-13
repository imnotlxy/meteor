import Foundation

/// Keeps Meteor's data directory out of iCloud backups, device migration and
/// Time Machine: it holds the sessions' tokens and the devices' private keys,
/// and a restored copy would be a clone of the device (see docs/backups.md).
/// The flag on the directory covers everything below it, also what is
/// created there later.
enum BackupExclusion {
  /// Creates [directory] when it is missing, as only an existing item can
  /// carry the flag.
  static func exclude(directory: URL) throws {
    try FileManager.default.createDirectory(
      at: directory,
      withIntermediateDirectories: true
    )
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    var target = directory
    try target.setResourceValues(values)
  }
}
