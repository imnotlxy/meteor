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
  let covering = cover.resignedActive()
  check("nothing is covered while the lock is off", !cover.isCovering)
  check("and what is not a covering has no number", covering == nil)
}

do {
  var cover = enabledCover()
  check("an active app is not covered", !cover.isCovering)
  let covering = cover.resignedActive()
  check("resigning active covers", cover.isCovering)
  cover.becameActive()
  check("becoming active alone does not uncover", cover.isCovering)
  cover.showContent(covering: nil)
  check("nor does a covering nobody numbered come off", cover.isCovering)
  cover.showContent(covering: covering)
  check("Flutter uncovers once the app is active", !cover.isCovering)
}

do {
  var cover = enabledCover()
  let covering = cover.resignedActive()
  cover.showContent(covering: covering)
  check("what Flutter said while not active does not count", cover.isCovering)
  cover.becameActive()
  check("nor later, once the app is active", cover.isCovering)
}

do {
  var cover = enabledCover()
  let covering = cover.resignedActive()
  cover.becameActive()
  cover.showContent(covering: covering)
  _ = cover.resignedActive()
  cover.becameActive()
  check("every time away covers anew", cover.isCovering)
}

do {
  var cover = enabledCover()
  let earlier = cover.resignedActive()
  cover.becameActive()
  let latest = cover.resignedActive()
  cover.becameActive()
  check("every covering has a number of its own", earlier != latest)
  cover.showContent(covering: earlier)
  check(
    "what Flutter says about an earlier return does not uncover this one",
    cover.isCovering
  )
  cover.showContent(covering: latest)
  check("what it says about this one does", !cover.isCovering)
}

do {
  var cover = enabledCover()
  _ = cover.resignedActive()
  cover.isEnabled = false
  check("turning the lock off uncovers", !cover.isCovering)
}

if failures > 0 {
  fatalError("\(failures) check(s) failed")
}
print("meteor_app_lock checks: ok")
