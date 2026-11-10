// Checks of the portal code in the patched libwebrtc.so, through the same
// meteor_* functions the app calls, against a portal played by this program
// on a session bus of its own. Each check is a process of its own, as the
// library keeps its bus connection and its state for good: run.py starts
// `portal_test <check>` once for each name `portal_test --list` prints.
//
// A check that waits for something the library never does ends when run.py
// gives up on the process.
#include <gio/gio.h>
#include <gio/gunixfdlist.h>
#include <signal.h>
#include <sys/socket.h>
#include <unistd.h>

#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <deque>
#include <functional>
#include <future>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

extern "C" {
int64_t meteor_camera_access(void* post_cobject, int64_t port);
void meteor_camera_cancel(int64_t request);
void meteor_camera_forget();
void meteor_camera_watch(void* post_cobject, int64_t port);
int32_t meteor_camera_when_answered(void (*answered)(void* data), void* data);
int64_t meteor_screencast_open(void* post_cobject,
                               int64_t port,
                               int32_t show_cursor);
void meteor_screencast_close(int64_t share);
void meteor_screencast_forget();
}

namespace {

constexpr char kDesktop[] = "org.freedesktop.portal.Desktop";
constexpr char kDesktopPath[] = "/org/freedesktop/portal/desktop";
constexpr int kAllowed = 1, kDenied = 2, kFailed = 3;
constexpr int kReady = 1, kCancelled = 2, kShareFailed = 3, kEnded = 4;

[[noreturn]] void Fail(const std::string& what) {
  fprintf(stderr, "FAILED: %s\n", what.c_str());
  _exit(1);
}

void Check(bool holds, const std::string& what) {
  if (!holds) Fail(what);
}

// What happened, in order, for the check to wait for.
class Events {
 public:
  void Add(const std::string& event) {
    std::lock_guard<std::mutex> guard(lock_);
    fprintf(stderr, "  %s\n", event.c_str());
    events_.push_back(event);
    changed_.notify_all();
  }

  // Waits for the next event and has it be |event|.
  void Expect(const std::string& event) {
    const std::string next = Next();
    Check(next == event, "expected " + event + ", got " + next);
  }

  std::string Next() {
    std::unique_lock<std::mutex> guard(lock_);
    changed_.wait(guard, [this] { return !events_.empty(); });
    std::string event = events_.front();
    events_.pop_front();
    return event;
  }

  // Whether nothing happened that was not waited for.
  bool Empty() {
    std::lock_guard<std::mutex> guard(lock_);
    return events_.empty();
  }

 private:
  std::mutex lock_;
  std::condition_variable changed_;
  std::deque<std::string> events_;
};

Events g_events;

// The layout of the Dart_CObject the library posts.
struct Message {
  int32_t type;
  int64_t value;
};

// Stands in for Dart_PostCObject: |port| 1 hears outcomes, as
// "outcome <number> <outcome>", and port 2 the camera watch.
bool Post(int64_t port, Message* message) {
  if (port == 2) {
    g_events.Add("cameras changed");
  } else {
    g_events.Add("outcome " + std::to_string(message->value / 8) + " " +
                 std::to_string(message->value % 8));
  }
  return true;
}

std::string Outcome(int64_t number, int outcome) {
  return "outcome " + std::to_string(number) + " " + std::to_string(outcome);
}

constexpr char kInterfaces[] = R"(
<node>
  <interface name="org.freedesktop.portal.Camera">
    <method name="AccessCamera">
      <arg type="a{sv}" direction="in"/><arg type="o" direction="out"/>
    </method>
    <method name="OpenPipeWireRemote">
      <arg type="a{sv}" direction="in"/><arg type="h" direction="out"/>
    </method>
    <property name="IsCameraPresent" type="b" access="read"/>
    <property name="version" type="u" access="read"/>
  </interface>
  <interface name="org.freedesktop.portal.ScreenCast">
    <method name="CreateSession">
      <arg type="a{sv}" direction="in"/><arg type="o" direction="out"/>
    </method>
    <method name="SelectSources">
      <arg type="o" direction="in"/><arg type="a{sv}" direction="in"/>
      <arg type="o" direction="out"/>
    </method>
    <method name="Start">
      <arg type="o" direction="in"/><arg type="s" direction="in"/>
      <arg type="a{sv}" direction="in"/><arg type="o" direction="out"/>
    </method>
    <method name="OpenPipeWireRemote">
      <arg type="o" direction="in"/><arg type="a{sv}" direction="in"/>
      <arg type="h" direction="out"/>
    </method>
    <property name="AvailableSourceTypes" type="u" access="read"/>
    <property name="AvailableCursorModes" type="u" access="read"/>
    <property name="version" type="u" access="read"/>
  </interface>
</node>)";

// The portal: answers every method with its request's path, tells the check
// of the call, and leaves the request's response to the check. Like the real
// one, it sends its signals to the caller alone.
class Portal {
 public:
  bool camera_present = true;
  // What AvailableSourceTypes says: monitors are 1, windows 2, virtual 4.
  uint32_t source_types = 7;

  Portal() {
    std::thread([this] { Run(); }).detach();
    std::unique_lock<std::mutex> guard(lock_);
    changed_.wait(guard, [this] { return named_; });
  }

  // The request of the last call, as the portal named it.
  std::string request() {
    std::lock_guard<std::mutex> guard(lock_);
    return request_;
  }

  // The types the last SelectSources asked for.
  uint32_t selected_types() {
    std::lock_guard<std::mutex> guard(lock_);
    return selected_types_;
  }

  // With |stream_type|, the response is that of a Start whose one stream is
  // of that source type.
  void Respond(uint32_t response, uint32_t stream_type = 0) {
    const std::string path = request();
    Call([this, path, response, stream_type] {
      GVariantBuilder results;
      g_variant_builder_init(&results, G_VARIANT_TYPE_VARDICT);
      g_variant_builder_add(&results, "{sv}", "session_handle",
                            g_variant_new_string(session_.c_str()));
      if (stream_type) {
        GVariantBuilder stream;
        g_variant_builder_init(&stream, G_VARIANT_TYPE_VARDICT);
        g_variant_builder_add(&stream, "{sv}", "source_type",
                              g_variant_new_uint32(stream_type));
        GVariantBuilder streams;
        g_variant_builder_init(&streams, G_VARIANT_TYPE("a(ua{sv})"));
        g_variant_builder_add(&streams, "(ua{sv})", 42, &stream);
        g_variant_builder_add(&results, "{sv}", "streams",
                              g_variant_builder_end(&streams));
      }
      g_dbus_connection_emit_signal(
          bus_, caller_.c_str(), path.c_str(), "org.freedesktop.portal.Request",
          "Response", g_variant_new("(ua{sv})", response, &results), nullptr);
    });
  }

  // The system closes the session that CreateSession made.
  void CloseSession() {
    Call([this] {
      GVariantBuilder details;
      g_variant_builder_init(&details, G_VARIANT_TYPE_VARDICT);
      g_dbus_connection_emit_signal(
          bus_, caller_.c_str(), session_.c_str(), "org.freedesktop.portal.Session",
          "Closed", g_variant_new("(a{sv})", &details), nullptr);
    });
  }

  // The portal's process goes away, with whatever it was asked.
  void Vanish() {
    Call([this] {
      // Closing drops what is not sent yet, and the library would hear of
      // a call without a reply rather than of a portal that went away.
      g_dbus_connection_flush_sync(bus_, nullptr, nullptr);
      g_dbus_connection_close_sync(bus_, nullptr, nullptr);
      g_main_loop_quit(loop_);
    });
    std::unique_lock<std::mutex> guard(lock_);
    changed_.wait(guard, [this] { return !named_; });
  }

  // Waits for the library to start talking on the PipeWire connection it
  // was given, which nothing ever answers.
  void AwaitPipeWireClient() {
    char byte;
    Check(read(pipewire_, &byte, 1) == 1, "nothing came on the PipeWire fd");
  }

  // The PipeWire server goes away.
  void HangUpPipeWire() { close(pipewire_); }

 private:
  void Run() {
    GMainContext* context = g_main_context_new();
    g_main_context_push_thread_default(context);
    loop_ = g_main_loop_new(context, false);
    GError* error = nullptr;
    bus_ = g_dbus_connection_new_for_address_sync(
        getenv("DBUS_SESSION_BUS_ADDRESS"),
        static_cast<GDBusConnectionFlags>(
            G_DBUS_CONNECTION_FLAGS_AUTHENTICATION_CLIENT |
            G_DBUS_CONNECTION_FLAGS_MESSAGE_BUS_CONNECTION),
        nullptr, nullptr, &error);
    if (!bus_) Fail(std::string("no bus for the portal: ") + error->message);
    GDBusNodeInfo* node = g_dbus_node_info_new_for_xml(kInterfaces, nullptr);
    static const GDBusInterfaceVTable vtable = {OnCall, OnGet, nullptr, {}};
    for (GDBusInterfaceInfo** interface = node->interfaces; *interface;
         interface++) {
      g_dbus_connection_register_object(bus_, kDesktopPath, *interface,
                                        &vtable, this, nullptr, nullptr);
    }
    GVariant* owned = g_dbus_connection_call_sync(
        bus_, "org.freedesktop.DBus", "/org/freedesktop/DBus",
        "org.freedesktop.DBus", "RequestName",
        g_variant_new("(su)", kDesktop, 0), nullptr, G_DBUS_CALL_FLAGS_NONE,
        -1, nullptr, &error);
    if (!owned) Fail(std::string("no name for the portal: ") + error->message);
    g_variant_unref(owned);
    SetNamed(true);
    g_main_loop_run(loop_);
    SetNamed(false);
  }

  void SetNamed(bool named) {
    std::lock_guard<std::mutex> guard(lock_);
    named_ = named;
    changed_.notify_all();
  }

  void Call(std::function<void()> task) {
    g_main_context_invoke_full(
        g_main_loop_get_context(loop_), G_PRIORITY_DEFAULT,
        [](gpointer data) -> gboolean {
          (*static_cast<std::function<void()>*>(data))();
          return G_SOURCE_REMOVE;
        },
        new std::function<void()>(std::move(task)),
        [](gpointer data) { delete static_cast<std::function<void()>*>(data); });
  }

  static std::string Token(GVariant* options, const char* key) {
    const char* token = "";
    g_variant_lookup(options, key, "&s", &token);
    return token;
  }

  static void OnCall(GDBusConnection*,
                     const char* sender,
                     const char*,
                     const char* interface,
                     const char* method,
                     GVariant* parameters,
                     GDBusMethodInvocation* invocation,
                     gpointer data) {
    Portal* that = static_cast<Portal*>(data);
    const std::string name = method;
    if (name == "OpenPipeWireRemote") {
      int ends[2];
      Check(socketpair(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0, ends) == 0,
            "socketpair");
      that->pipewire_ = ends[0];
      GUnixFDList* fds = g_unix_fd_list_new_from_array(&ends[1], 1);
      g_dbus_method_invocation_return_value_with_unix_fd_list(
          invocation, g_variant_new("(h)", 0), fds);
      g_object_unref(fds);
      g_events.Add(name);
      return;
    }
    GVariant* options = g_variant_get_child_value(
        parameters, g_variant_n_children(parameters) - 1);
    std::string caller = sender + 1;
    for (char& c : caller) {
      if (c == '.') c = '_';
    }
    const std::string base = "/org/freedesktop/portal/desktop/";
    {
      std::lock_guard<std::mutex> guard(that->lock_);
      that->caller_ = sender;
      that->request_ =
          base + "request/" + caller + "/" + Token(options, "handle_token");
      if (name == "CreateSession") {
        that->session_ = base + "session/" + caller + "/" +
                         Token(options, "session_handle_token");
      }
      if (name == "SelectSources") {
        that->selected_types_ = 0;
        g_variant_lookup(options, "types", "u", &that->selected_types_);
      }
      g_dbus_method_invocation_return_value(
          invocation, g_variant_new("(o)", that->request_.c_str()));
    }
    g_variant_unref(options);
    g_events.Add(name);
  }

  static GVariant* OnGet(GDBusConnection*,
                         const char*,
                         const char*,
                         const char*,
                         const char* property,
                         GError**,
                         gpointer data) {
    if (std::string(property) == "IsCameraPresent") {
      return g_variant_new_boolean(static_cast<Portal*>(data)->camera_present);
    }
    if (std::string(property) == "AvailableSourceTypes") {
      return g_variant_new_uint32(static_cast<Portal*>(data)->source_types);
    }
    // Every cursor mode, a current version.
    return g_variant_new_uint32(std::string(property) == "version" ? 5 : 7);
  }

  std::mutex lock_;
  std::condition_variable changed_;
  bool named_ = false;
  GMainLoop* loop_ = nullptr;
  GDBusConnection* bus_ = nullptr;
  std::string caller_;
  std::string request_;
  std::string session_;
  uint32_t selected_types_ = 0;
  int pipewire_ = -1;
};

int64_t AskForCameras() {
  const int64_t request = meteor_camera_access(reinterpret_cast<void*>(&Post), 1);
  Check(request > 0, "the library asks for no cameras: not in a sandbox?");
  return request;
}

int64_t OpenShare() {
  const int64_t share =
      meteor_screencast_open(reinterpret_cast<void*>(&Post), 1, 1);
  Check(share > 0, "the library opens no share: not a Wayland session?");
  return share;
}

// Asks, is allowed by the user, and gets a PipeWire connection.
int64_t AskUntilPipeWire(Portal& portal) {
  const int64_t request = AskForCameras();
  g_events.Expect("AccessCamera");
  portal.Respond(0);
  g_events.Expect("OpenPipeWireRemote");
  portal.AwaitPipeWireClient();
  return request;
}

// Waits until the library's connection, which is this process's one to the
// session bus, got every reply the portal sent so far.
void AwaitRepliesSoFar() {
  GDBusConnection* bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  GVariant* reply = g_dbus_connection_call_sync(
      bus, kDesktop, kDesktopPath, "org.freedesktop.DBus.Properties", "Get",
      g_variant_new("(ss)", "org.freedesktop.portal.Camera", "version"),
      nullptr, G_DBUS_CALL_FLAGS_NONE, -1, nullptr, nullptr);
  Check(reply, "the portal does not answer");
  g_variant_unref(reply);
  g_object_unref(bus);
}

void Answered(void* data) {
  g_events.Add(static_cast<const char*>(data));
}

void CameraDenied() {
  Portal portal;
  const int64_t request = AskForCameras();
  g_events.Expect("AccessCamera");
  portal.Respond(1);
  g_events.Expect(Outcome(request, kDenied));
}

void CameraWithoutCameras() {
  Portal portal;
  portal.camera_present = false;
  const int64_t request = AskForCameras();
  // Without asking the user.
  g_events.Expect(Outcome(request, kFailed));
}

void CameraWithoutPortal() {
  const int64_t request = AskForCameras();
  g_events.Expect(Outcome(request, kFailed));
}

// The PipeWire server goes away before it listed anything.
void CameraPipeWireGoneBeforeListing() {
  Portal portal;
  const int64_t request = AskUntilPipeWire(portal);
  portal.HangUpPipeWire();
  g_events.Expect(Outcome(request, kFailed));
  // The next request starts over, and so does not wait for the lost one.
  const int64_t again = AskUntilPipeWire(portal);
  portal.HangUpPipeWire();
  g_events.Expect(Outcome(again, kFailed));
}

void CameraPortalGoneWhileAsked() {
  auto portal = std::make_unique<Portal>();
  const int64_t request = AskForCameras();
  g_events.Expect("AccessCamera");
  portal->Vanish();
  g_events.Expect(Outcome(request, kFailed));
  Portal restarted;
  const int64_t again = AskForCameras();
  g_events.Expect("AccessCamera");
  restarted.Respond(1);
  g_events.Expect(Outcome(again, kDenied));
}

// The app gave up while the user was asked, which leaves the question open.
void CameraPortalGoneAfterGivingUp() {
  auto portal = std::make_unique<Portal>();
  const int64_t request = AskForCameras();
  g_events.Expect("AccessCamera");
  meteor_camera_cancel(request);
  portal->Vanish();
  Portal restarted;
  const int64_t again = AskForCameras();
  g_events.Expect("AccessCamera");
  restarted.Respond(1);
  g_events.Expect(Outcome(again, kDenied));
}

void CameraPortalGoneWhileConnecting() {
  auto portal = std::make_unique<Portal>();
  const int64_t request = AskUntilPipeWire(*portal);
  portal->Vanish();
  g_events.Expect(Outcome(request, kFailed));
}

void CameraBusGoneWhileAsked() {
  // GLib tells of a closed connection on the main loop of the thread that
  // made it, which in the app is the one GTK runs.
  std::promise<void> connected;
  std::thread([&connected] {
    GDBusConnection* bus =
        g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
    // GLib would end the process with the bus.
    g_dbus_connection_set_exit_on_close(bus, false);
    connected.set_value();
    g_main_loop_run(g_main_loop_new(nullptr, false));
  }).detach();
  connected.get_future().wait();
  Portal portal;
  const int64_t request = AskForCameras();
  g_events.Expect("AccessCamera");
  // Otherwise the call fails for its reply, rather than the question for
  // its answer.
  AwaitRepliesSoFar();
  kill(atoi(getenv("METEOR_TEST_BUS_PID")), SIGKILL);
  g_events.Expect(Outcome(request, kFailed));
  const int64_t again = AskForCameras();
  g_events.Expect(Outcome(again, kFailed));
}

void CameraQuestionIsToldOf() {
  static char first[] = "answered first", second[] = "answered second";
  auto portal = std::make_unique<Portal>();
  Check(meteor_camera_when_answered(Answered, first) == 0,
        "asked before anything was");
  const int64_t given_up = AskForCameras();
  const int64_t request = AskForCameras();
  g_events.Expect("AccessCamera");
  Check(meteor_camera_when_answered(Answered, first) == 1, "not asked");
  // Giving up does not take the question off the screen.
  meteor_camera_cancel(given_up);
  Check(meteor_camera_when_answered(Answered, second) == 1,
        "not asked after giving up");
  Check(g_events.Empty(), "answered before the user did");
  portal->Respond(1);
  g_events.Expect(first);
  g_events.Expect(second);
  g_events.Expect(Outcome(request, kDenied));
  Check(meteor_camera_when_answered(Answered, first) == 0,
        "still asked after the answer");

  const int64_t again = AskForCameras();
  g_events.Expect("AccessCamera");
  Check(meteor_camera_when_answered(Answered, first) == 1, "not asked again");
  portal->Vanish();
  // In either order: they are told on different threads.
  std::vector<std::string> heard = {g_events.Next(), g_events.Next()};
  const std::string failed = Outcome(again, kFailed);
  Check((heard[0] == first && heard[1] == failed) ||
            (heard[0] == failed && heard[1] == first),
        "expected the failure and the answer, got " + heard[0] + ", " +
            heard[1]);
}

// The question is off the screen once the user allowed, however long the
// cameras take from there.
void CameraQuestionEndsWhenAllowed() {
  static char answered[] = "answered";
  Portal portal;
  const int64_t request = AskForCameras();
  g_events.Expect("AccessCamera");
  Check(meteor_camera_when_answered(Answered, answered) == 1, "not asked");
  portal.Respond(0);
  g_events.Expect(answered);
  g_events.Expect("OpenPipeWireRemote");
  Check(meteor_camera_when_answered(Answered, answered) == 0,
        "still asked while connecting");
  portal.AwaitPipeWireClient();
  portal.HangUpPipeWire();
  g_events.Expect(Outcome(request, kFailed));
}

constexpr const char* kShareSteps[] = {"CreateSession", "SelectSources",
                                       "Start"};
constexpr uint32_t kMonitors = 1, kWindows = 2, kVirtual = 4;

// Opens a share and answers the portal's steps with success up to |step|,
// which is left to the check.
int64_t OpenShareUntil(Portal& portal, const std::string& step) {
  const int64_t share = OpenShare();
  for (const char* reached : kShareSteps) {
    g_events.Expect(reached);
    if (step == reached) return share;
    portal.Respond(0);
  }
  Fail("no step is " + step);
}

// Opens a share of a stream of |stream_type| and waits for it to be ready.
int64_t OpenShareUntilReady(Portal& portal, uint32_t stream_type) {
  const int64_t share = OpenShareUntil(portal, "Start");
  portal.Respond(0, stream_type);
  g_events.Expect("OpenPipeWireRemote");
  g_events.Expect(Outcome(share, kReady));
  return share;
}

// A portal asks the user at the step its picker belongs to, which is not
// the same for every one of them.
void ShareCancelledByUser() {
  Portal portal;
  for (const char* step : kShareSteps) {
    const int64_t share = OpenShareUntil(portal, step);
    portal.Respond(1);
    g_events.Expect(Outcome(share, kCancelled));
  }
}

void ShareRefusedByPortal() {
  Portal portal;
  for (const char* step : kShareSteps) {
    // "Ended in some other way", and a response the portal has no name for.
    for (uint32_t response : {2, 3}) {
      const int64_t share = OpenShareUntil(portal, step);
      portal.Respond(response);
      g_events.Expect(Outcome(share, kShareFailed));
    }
  }
}

// The picker offers what the share asks for: monitors and windows, as far
// as the portal has them.
void ShareAsksForSourceTypesPortalHas() {
  Portal portal;
  const std::map<uint32_t, uint32_t> asked_of = {
      {kMonitors | kWindows | kVirtual, kMonitors | kWindows},
      {kMonitors | kWindows, kMonitors | kWindows},
      {kMonitors, kMonitors},
      {kWindows | kVirtual, kWindows},
      // Nothing to pick from: left to the portal to refuse.
      {kVirtual, kMonitors | kWindows},
  };
  for (const auto& [available, asked] : asked_of) {
    portal.source_types = available;
    const int64_t share = OpenShareUntil(portal, "SelectSources");
    Check(portal.selected_types() == asked,
          "of the types " + std::to_string(available) + " asked for " +
              std::to_string(portal.selected_types()));
    meteor_screencast_close(share);
  }
}

// A window that is closed takes its stream and its session with it.
void ShareOfWindowEndsWithIt() {
  Portal portal;
  const int64_t share = OpenShareUntilReady(portal, kWindows);
  portal.CloseSession();
  g_events.Expect(Outcome(share, kEnded));
}

// The system closes the session before the user picked anything.
void ShareClosedWhileOpening() {
  Portal portal;
  const int64_t share = OpenShare();
  g_events.Expect("CreateSession");
  portal.Respond(0);
  g_events.Expect("SelectSources");
  portal.CloseSession();
  g_events.Expect(Outcome(share, kShareFailed));
  meteor_screencast_close(share);
}

void SharePortalGoneWhileOpening() {
  auto portal = std::make_unique<Portal>();
  const int64_t share = OpenShare();
  g_events.Expect("CreateSession");
  portal->Respond(0);
  g_events.Expect("SelectSources");
  portal->Vanish();
  g_events.Expect(Outcome(share, kShareFailed));
  Portal restarted;
  const int64_t again = OpenShare();
  g_events.Expect("CreateSession");
  restarted.Respond(0);
  g_events.Expect("SelectSources");
  restarted.Respond(0);
  g_events.Expect("Start");
  restarted.Respond(1);
  g_events.Expect(Outcome(again, kCancelled));
}

const std::map<std::string, void (*)()> kChecks = {
    {"camera_denied", CameraDenied},
    {"camera_without_cameras", CameraWithoutCameras},
    {"camera_without_portal", CameraWithoutPortal},
    {"camera_pipewire_gone_before_listing", CameraPipeWireGoneBeforeListing},
    {"camera_portal_gone_while_asked", CameraPortalGoneWhileAsked},
    {"camera_portal_gone_after_giving_up", CameraPortalGoneAfterGivingUp},
    {"camera_portal_gone_while_connecting", CameraPortalGoneWhileConnecting},
    {"camera_bus_gone_while_asked", CameraBusGoneWhileAsked},
    {"camera_question_is_told_of", CameraQuestionIsToldOf},
    {"camera_question_ends_when_allowed", CameraQuestionEndsWhenAllowed},
    {"share_cancelled_by_user", ShareCancelledByUser},
    {"share_refused_by_portal", ShareRefusedByPortal},
    {"share_asks_for_source_types_portal_has", ShareAsksForSourceTypesPortalHas},
    {"share_of_window_ends_with_it", ShareOfWindowEndsWithIt},
    {"share_closed_while_opening", ShareClosedWhileOpening},
    {"share_portal_gone_while_opening", SharePortalGoneWhileOpening},
};

}  // namespace

int main(int argc, char** argv) {
  const std::string name = argc > 1 ? argv[1] : "";
  if (name == "--list") {
    for (const auto& check : kChecks) printf("%s\n", check.first.c_str());
    return 0;
  }
  auto check = kChecks.find(name);
  if (check == kChecks.end()) {
    fprintf(stderr, "usage: portal_test --list | <check>\n");
    return 2;
  }
  check->second();
  // Nothing else was heard, such as a second outcome of one request.
  if (!g_events.Empty()) Fail("unexpected " + g_events.Next());
  printf("ok\n");
  // Not exit(): the library's threads are still running.
  fflush(stdout);
  _exit(0);
}
