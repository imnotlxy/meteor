// Checks for what the app and the notification service extension read of a
// push, which `flutter test` cannot run. On a Mac, from darwin/NotificationService:
//   swiftc PushAccount.swift checks/main.swift \
//     -o /tmp/meteor-push-checks && /tmp/meteor-push-checks
import Foundation

var failures = 0

func check(_ name: String, _ condition: Bool) {
  if !condition {
    failures += 1
    print("FAIL \(name)")
  }
}

let hedwigDevices = #"[{"data":{"default_payload":{"meteor_account":"b"}}}]"#

check("Sygnal names the account at the top level", PushAccount.id(in: ["meteor_account": "a"]) == "a")
check("hedwig names it in the pusher data", PushAccount.id(in: ["devices": hedwigDevices]) == "b")
check("a push may name no account", PushAccount.id(in: ["room_id": "!r"]) == nil)
check("an empty account is none", PushAccount.id(in: ["meteor_account": ""]) == nil)

do {
  let delivered = [
    DeliveredPush(identifier: "a", threadIdentifier: "!r", userInfo: ["meteor_account": "a"]),
    DeliveredPush(identifier: "b", threadIdentifier: "!r", userInfo: ["devices": hedwigDevices]),
    DeliveredPush(
      identifier: "raw-a", threadIdentifier: "", userInfo: ["room_id": "!r", "meteor_account": "a"]),
    DeliveredPush(identifier: "unnamed", threadIdentifier: "!r", userInfo: [:]),
    DeliveredPush(identifier: "other-room", threadIdentifier: "!o", userInfo: ["meteor_account": "a"]),
  ]
  check(
    "the account that read the room clears its pushes of it, and unnamed ones",
    RoomPushes.identifiers(in: delivered, roomId: "!r", accountId: "a") == ["a", "raw-a", "unnamed"]
  )
  check(
    "another account in the room keeps its pushes",
    RoomPushes.identifiers(in: delivered, roomId: "!r", accountId: "b") == ["b", "unnamed"]
  )
  check(
    "without a known account the room goes alone",
    RoomPushes.identifiers(in: delivered, roomId: "!r", accountId: nil) == ["a", "b", "raw-a", "unnamed"]
  )
}

if failures > 0 {
  print("\(failures) check(s) failed")
  exit(1)
}
print("all checks passed")
