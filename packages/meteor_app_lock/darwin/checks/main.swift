// Checks for the cover's Flutter-free logic, which `flutter test` cannot
// run. On a Mac, from packages/meteor_app_lock/darwin:
//   swiftc meteor_app_lock/Sources/meteor_app_lock/ContentCover.swift \
//     checks/main.swift -o /tmp/meteor-app-lock-checks \
//     && /tmp/meteor-app-lock-checks
var failures = 0

func check(_ name: String, _ holds: Bool) {
  if !holds {
    failures += 1
    print("FAIL \(name)")
  }
}

func enabledCover() -> ContentCover {
  var cover = ContentCover()
  cover.isEnabled = true
  return cover
}

do {
  var cover = ContentCover()
  cover.resignedActive()
  check("nothing is covered while the lock is off", !cover.isCovering)
}

do {
  var cover = enabledCover()
  check("an active app is not covered", !cover.isCovering)
  cover.resignedActive()
  check("resigning active covers", cover.isCovering)
  cover.becameActive()
  check("becoming active alone does not uncover", cover.isCovering)
  cover.showContent()
  check("Flutter uncovers once the app is active", !cover.isCovering)
}

do {
  var cover = enabledCover()
  cover.resignedActive()
  cover.showContent()
  check("what Flutter said while not active does not count", cover.isCovering)
  cover.becameActive()
  check("nor later, once the app is active", cover.isCovering)
}

do {
  var cover = enabledCover()
  cover.resignedActive()
  cover.becameActive()
  cover.showContent()
  cover.resignedActive()
  cover.becameActive()
  check("every time away covers anew", cover.isCovering)
}

do {
  var cover = enabledCover()
  cover.resignedActive()
  cover.isEnabled = false
  check("turning the lock off uncovers", !cover.isCovering)
}

if failures > 0 {
  fatalError("\(failures) check(s) failed")
}
print("meteor_app_lock checks: ok")
