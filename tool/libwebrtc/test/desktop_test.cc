// Checks of the patched libwebrtc.so against a real desktop: the portals of
// xdg-desktop-portal, PipeWire with a session manager, and a compositor, all
// of which desktop.py starts for each check and tears down after it. Cameras
// and screens are opened the way the app opens them, through the meteor_*
// functions and the classes of flutter_webrtc's headers, and the pictures
// that arrive are told by their colour.
//
// Where the desktop has to change, the check prints "at <point>" and waits
// for a line from desktop.py, which makes the change first.
#include <unistd.h>

#include <condition_variable>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <deque>
#include <functional>
#include <map>
#include <mutex>
#include <string>

#include "libwebrtc.h"
#include "rtc_desktop_capturer.h"
#include "rtc_desktop_device.h"
#include "rtc_desktop_media_list.h"
#include "rtc_peerconnection_factory.h"
#include "rtc_video_device.h"
#include "rtc_video_frame.h"
#include "rtc_video_renderer.h"
#include "rtc_video_track.h"

extern "C" {
int64_t meteor_camera_access(void* post_cobject, int64_t port);
void meteor_camera_watch(void* post_cobject, int64_t port);
int64_t meteor_screencast_open(void* post_cobject,
                               int64_t port,
                               int32_t show_cursor);
}

namespace {

using libwebrtc::scoped_refptr;

constexpr int kAllowed = 1;
constexpr int kReady = 1, kEnded = 4;
constexpr int64_t kOutcomePort = 1, kWatchPort = 2;

[[noreturn]] void Fail(const std::string& what) {
  fprintf(stderr, "FAILED: %s\n", what.c_str());
  _exit(1);
}

void Check(bool holds, const std::string& what) {
  if (!holds) Fail(what);
}

// Lets desktop.py change the desktop, and goes on when it has.
void Step(const char* point) {
  printf("at %s\n", point);
  fflush(stdout);
  char line[16];
  Check(fgets(line, sizeof line, stdin), std::string("no go at ") + point);
}

std::mutex g_lock;
std::condition_variable g_changed;
std::deque<int64_t> g_outcomes;
uint64_t g_camera_changes = 0;

// The layout of the Dart_CObject the library posts.
struct Message {
  int32_t type;
  int64_t value;
};

// Stands in for Dart_PostCObject.
bool Post(int64_t port, Message* message) {
  std::lock_guard<std::mutex> guard(g_lock);
  if (port == kWatchPort) {
    g_camera_changes++;
  } else {
    g_outcomes.push_back(message->value);
  }
  g_changed.notify_all();
  return true;
}

void ExpectOutcome(int64_t number, int outcome) {
  std::unique_lock<std::mutex> guard(g_lock);
  g_changed.wait(guard, [] { return !g_outcomes.empty(); });
  const int64_t value = g_outcomes.front();
  g_outcomes.pop_front();
  Check(value == number * 8 + outcome,
        "expected outcome " + std::to_string(outcome) + " of " +
            std::to_string(number) + ", got " + std::to_string(value % 8) +
            " of " + std::to_string(value / 8));
}

uint64_t CameraChanges() {
  std::lock_guard<std::mutex> guard(g_lock);
  return g_camera_changes;
}

void WaitForCameraChangeAfter(uint64_t seen) {
  std::unique_lock<std::mutex> guard(g_lock);
  g_changed.wait(guard, [seen] { return g_camera_changes > seen; });
}

struct Colour {
  int y, u, v;
  // BT.601 puts red at 81/90/240, blue at 41/240/110 and green at
  // 145/54/34; black and grey have u and v at 128.
  bool red() const { return v > 200 && u < 120; }
  bool blue() const { return u > 200 && v < 130; }
  bool green() const { return y > 100 && u < 90 && v < 90; }
  std::string text() const {
    return std::to_string(y) + "/" + std::to_string(u) + "/" +
           std::to_string(v);
  }
};

// Counts the frames of a track, and keeps the colour a quarter into the
// latest one, where no pointer is.
class Pictures
    : public libwebrtc::RTCVideoRenderer<scoped_refptr<libwebrtc::RTCVideoFrame>> {
 public:
  void OnFrame(scoped_refptr<libwebrtc::RTCVideoFrame> frame) override {
    const int x = frame->width() / 4, y = frame->height() / 4;
    std::lock_guard<std::mutex> guard(lock_);
    latest_ = {frame->DataY()[y * frame->StrideY() + x],
               frame->DataU()[y / 2 * frame->StrideU() + x / 2],
               frame->DataV()[y / 2 * frame->StrideV() + x / 2]};
    frames_++;
    changed_.notify_all();
  }

  // The colour of the first frame from the |count|th on that |accepted|
  // takes. A screen shows what the compositor had before its background
  // came up; a camera's first frames are its picture already.
  Colour WaitFor(int count, const std::function<bool(const Colour&)>& accepted) {
    std::unique_lock<std::mutex> guard(lock_);
    int told = 0;
    changed_.wait(guard, [&] {
      if (frames_ > told) {
        told = frames_;
        fprintf(stderr, "  frame %d is %s\n", frames_, latest_.text().c_str());
      }
      return frames_ >= count && accepted(latest_);
    });
    return latest_;
  }

  int frames() {
    std::lock_guard<std::mutex> guard(lock_);
    return frames_;
  }

 private:
  std::mutex lock_;
  std::condition_variable changed_;
  int frames_ = 0;
  Colour latest_{0, 0, 0};
};

struct Desktop {
  Desktop() {
    libwebrtc::LibWebRTC::Initialize();
    factory = libwebrtc::LibWebRTC::CreateRTCPeerConnectionFactory();
    factory->Initialize();
    cameras = factory->GetVideoDevice();
  }

  std::string CameraName(uint32_t index) {
    char name[256], id[256];
    cameras->GetDeviceName(index, name, sizeof name, id, sizeof id);
    return name;
  }

  // Waits until the library lists |count| cameras; the watch says when to
  // look again.
  void WaitForCameras(uint32_t count) {
    uint64_t seen = CameraChanges();
    while (cameras->NumberOfDevices() != count) {
      WaitForCameraChangeAfter(seen);
      seen = CameraChanges();
    }
    fprintf(stderr, "  %u cameras\n", count);
  }

  uint32_t CameraNamed(const std::string& name) {
    for (uint32_t index = 0; index < cameras->NumberOfDevices(); index++) {
      if (CameraName(index) == name) return index;
    }
    Fail("no camera is named " + name);
  }

  // The colour of the tenth frame the camera gives.
  Colour CameraColour(uint32_t index) {
    auto capturer =
        cameras->Create(CameraName(index).c_str(), index, 640, 480, 30);
    Check(capturer != nullptr, "the camera could not be opened");
    Check(capturer->StartCapture(), "the camera did not start");
    auto source = factory->CreateVideoSource(
        capturer, "camera", libwebrtc::RTCMediaConstraints::Create());
    auto track = factory->CreateVideoTrack(source, "camera");
    Pictures pictures;
    track->AddRenderer(&pictures);
    const Colour colour = pictures.WaitFor(10, [](const Colour&) { return true; });
    track->RemoveRenderer(&pictures);
    capturer->StopCapture();
    return colour;
  }

  void AllowCameras() {
    const int64_t request = meteor_camera_access(
        reinterpret_cast<void*>(&Post), kOutcomePort);
    Check(request != 0, "the library does not ask the portal for cameras");
    ExpectOutcome(request, kAllowed);
  }

  scoped_refptr<libwebrtc::RTCPeerConnectionFactory> factory;
  scoped_refptr<libwebrtc::RTCVideoDevice> cameras;
};

void camera_gives_its_picture() {
  Desktop desktop;
  desktop.AllowCameras();
  Check(desktop.cameras->NumberOfDevices() == 1, "expected one camera");
  const Colour colour = desktop.CameraColour(0);
  Check(colour.red(), "the red camera gave " + colour.text());
}

void cameras_come_and_go() {
  Desktop desktop;
  meteor_camera_watch(reinterpret_cast<void*>(&Post), kWatchPort);
  desktop.AllowCameras();
  desktop.WaitForCameras(1);
  Step("add blue");
  desktop.WaitForCameras(2);
  const Colour blue = desktop.CameraColour(desktop.CameraNamed("Blue"));
  Check(blue.blue(), "the blue camera gave " + blue.text());
  const Colour red = desktop.CameraColour(desktop.CameraNamed("Red"));
  Check(red.red(), "the red camera gave " + red.text());
  Step("remove blue");
  desktop.WaitForCameras(1);
  Check(desktop.CameraName(0) == "Red", "the camera left is not the red one");
  Step("remove red");
  desktop.WaitForCameras(0);
}

void camera_after_pipewire_restarts() {
  Desktop desktop;
  desktop.AllowCameras();
  const Colour before = desktop.CameraColour(0);
  Check(before.red(), "the red camera gave " + before.text());
  Step("restart pipewire with blue");
  // The app asks again when it opens a camera; nobody is asked twice, as
  // the permission is the portal's.
  desktop.AllowCameras();
  Check(desktop.cameras->NumberOfDevices() == 1, "expected one camera");
  const Colour after = desktop.CameraColour(0);
  Check(after.blue(), "the blue camera gave " + after.text());
}

// Shares the screen the chooser picks, and waits for its green background.
void ShareScreen(Desktop& desktop, const std::function<void(int64_t)>& shared) {
  const int64_t share = meteor_screencast_open(
      reinterpret_cast<void*>(&Post), kOutcomePort, 1);
  Check(share != 0, "the library does not ask the portal for screens");
  ExpectOutcome(share, kReady);
  auto device = desktop.factory->GetDesktopDevice();
  auto list = device->GetDesktopMediaList(libwebrtc::kScreen);
  list->UpdateSourceList(true, false);
  Check(list->GetSourceCount() == 1,
        "expected one screen, got " + std::to_string(list->GetSourceCount()));
  auto capturer = device->CreateDesktopCapturer(list->GetSource(0), true);
  auto source = desktop.factory->CreateDesktopSource(
      capturer, "screen", libwebrtc::RTCMediaConstraints::Create());
  auto track = desktop.factory->CreateVideoTrack(source, "screen");
  Pictures pictures;
  track->AddRenderer(&pictures);
  capturer->Start(30);
  pictures.WaitFor(1, [](const Colour& colour) { return colour.green(); });
  shared(share);
  track->RemoveRenderer(&pictures);
  capturer->Stop();
}

void screen_gives_its_picture() {
  Desktop desktop;
  ShareScreen(desktop, [](int64_t) {});
}

void screen_share_ends_with_its_output() {
  Desktop desktop;
  ShareScreen(desktop, [](int64_t share) {
    Step("unplug the output");
    ExpectOutcome(share, kEnded);
  });
}

const std::map<std::string, void (*)()> kChecks = {
    {"camera_gives_its_picture", camera_gives_its_picture},
    {"cameras_come_and_go", cameras_come_and_go},
    {"camera_after_pipewire_restarts", camera_after_pipewire_restarts},
    {"screen_gives_its_picture", screen_gives_its_picture},
    {"screen_share_ends_with_its_output", screen_share_ends_with_its_output},
};

}  // namespace

int main(int argc, char** argv) {
  const auto check = kChecks.find(argc > 1 ? argv[1] : "");
  if (check == kChecks.end()) {
    fprintf(stderr, "no such check\n");
    return 2;
  }
  check->second();
  printf("passed\n");
  fflush(stdout);
  // The library's threads are not this check's to wind down.
  _exit(0);
}
