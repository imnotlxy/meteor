// Checks of the QR scanner's Windows camera code that needs no camera or
// Flutter: its logic (`qr_camera_logic.cpp`), how a capture runs and stops
// (`qr_capture.cpp`), driven step by step through a camera and a texture
// of its own, and reading frames out of Media Foundation's buffers
// (`qr_frame_buffer.cpp`). On Windows, from a Developer Command Prompt in
// `packages/meteor_media/windows`:
//
//   cl /nologo /EHsc /std:c++17 /W4 /WX checks\main.cpp qr_camera_logic.cpp
//      qr_capture.cpp qr_frame_buffer.cpp mfplat.lib mfuuid.lib ole32.lib
//      /Fe:%TEMP%\qr_camera_checks.exe && %TEMP%\qr_camera_checks.exe
//
// It prints each failed check and exits with 1 when any failed. A capture
// that does not stop when it should keeps it from exiting.

#include <mferror.h>

#include <algorithm>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <string>
#include <thread>
#include <vector>

#include "../qr_camera_logic.h"
#include "../qr_capture.h"
#include "../qr_frame_buffer.h"

using Microsoft::WRL::ComPtr;

using namespace meteor_media;

namespace {

int failures = 0;

void Check(bool holds, const char* what) {
  if (!holds) {
    std::printf("FAILED: %s\n", what);
    ++failures;
  }
}

std::vector<uint8_t> LocationOnPanel(int panel) {
  std::vector<uint8_t> location(20, 0);
  // Neighbouring bits set, so that only the panel's three bits decide.
  location[8] = static_cast<uint8_t>(0xc7 | (panel << 3));
  return location;
}

void ChecksPanels() {
  Check(PanelOfPhysicalLocation(LocationOnPanel(4)) == CameraPanel::kFront,
        "panel 4 faces the user");
  Check(PanelOfPhysicalLocation(LocationOnPanel(5)) == CameraPanel::kBack,
        "panel 5 faces away");
  Check(PanelOfPhysicalLocation(LocationOnPanel(0)) == CameraPanel::kUnknown,
        "the top panel faces neither way");
  Check(PanelOfPhysicalLocation(LocationOnPanel(6)) == CameraPanel::kUnknown,
        "an unknown panel faces neither way");
  Check(PanelOfPhysicalLocation(std::vector<uint8_t>(8, 0xff)) ==
            CameraPanel::kUnknown,
        "a location too short to hold a panel faces neither way");
  Check(PanelOfPhysicalLocation({}) == CameraPanel::kUnknown,
        "no location faces neither way");
}

void ChecksCameraChoice() {
  const std::vector<FoundCamera> found = {
      {L"usb-a", CameraPanel::kUnknown},
      {L"front", CameraPanel::kFront},
      {L"usb-b", CameraPanel::kUnknown},
      {L"back", CameraPanel::kBack},
  };
  const std::vector<CameraChoice> choices = ChooseCameras(found);
  Check(choices.size() == 4, "every camera is offered");
  if (choices.size() == 4) {
    Check(choices[0].index == 3 && choices[0].name == L"back",
          "the camera facing away comes first");
    Check(choices[1].index == 1 && choices[1].name == L"front",
          "the camera facing the user comes second");
    Check(choices[2].index == 0 && choices[3].index == 2,
          "the rest keep the system's order");
    Check(!choices[0].mirrored && choices[1].mirrored && !choices[2].mirrored &&
              !choices[3].mirrored,
          "only the camera facing the user is mirrored");
  }
  Check(ChooseCameras({}).empty(), "no cameras offer nothing");
  Check(CameraToOffer(S_OK, found), "listed cameras offer scanning");
  Check(!CameraToOffer(S_OK, {}),
        "without cameras listed there is no scanning");
  Check(!CameraToOffer(MF_E_PLATFORM_NOT_INITIALIZED, found),
        "nor when Media Foundation could not list them");
}

void ChecksFormatChoice() {
  Check(!ChooseFormat({}).has_value(), "no formats choose nothing");
  Check(!ChooseFormat({{true, 0, 0, 30}}).has_value(),
        "a format without a size is not chosen");
  Check(ChooseFormat({{false, 640, 480, 30},
                      {false, 1280, 720, 30},
                      {false, 1920, 1080, 30}}) == 1,
        "the most pixels up to 1280x720");
  Check(ChooseFormat({{false, 3840, 2160, 30}, {false, 1920, 1080, 30}}) == 1,
        "the fewest pixels when all are larger");
  Check(ChooseFormat({{false, 1280, 720, 30}, {true, 1280, 720, 30}}) == 1,
        "NV12 over a format to convert");
  Check(ChooseFormat({{true, 640, 480, 30}, {false, 1280, 720, 30}}) == 1,
        "pixels over NV12");
  Check(ChooseFormat({{true, 1280, 720, 60},
                      {true, 1280, 720, 30},
                      {true, 1280, 720, 15}}) == 1,
        "30 frames a second over more or fewer");
  Check(ChooseFormat({{true, 1280, 720, 15}, {true, 1280, 720, 60}}) == 1,
        "more than 30 frames a second over fewer");
  Check(ChooseFormat({{true, 1280, 720, 5}, {true, 1280, 720, 15}}) == 1,
        "below 30, the most frames a second");
}

void ChecksProblems() {
  Check(ProblemOf(E_ACCESSDENIED) == QrCameraProblem::kPermissionDenied,
        "access denied is the privacy settings");
  Check(ProblemOf(MF_E_VIDEO_RECORDING_DEVICE_INVALIDATED) ==
            QrCameraProblem::kNoCamera,
        "an invalidated device went away");
  Check(ProblemOf(HRESULT_FROM_WIN32(ERROR_DEVICE_NOT_CONNECTED)) ==
            QrCameraProblem::kNoCamera,
        "a device not connected went away");
  Check(ProblemOf(HRESULT_FROM_WIN32(ERROR_FILE_NOT_FOUND)) ==
            QrCameraProblem::kNoCamera,
        "a device not found went away");
  Check(ProblemOf(MF_E_VIDEO_RECORDING_DEVICE_PREEMPTED) ==
            QrCameraProblem::kBusy,
        "a preempted device is busy");
  Check(ProblemOf(MF_E_HW_MFT_FAILED_START_STREAMING) == QrCameraProblem::kBusy,
        "a device that cannot start streaming is busy");
  Check(ProblemOf(HRESULT_FROM_WIN32(ERROR_SHARING_VIOLATION)) ==
            QrCameraProblem::kBusy,
        "a sharing violation is busy");
  Check(
      ProblemOf(MF_E_PLATFORM_NOT_INITIALIZED) == QrCameraProblem::kUnavailable,
      "Media Foundation that does not start is unavailable");
  Check(ProblemOf(E_FAIL) == QrCameraProblem::kFailed, "anything else failed");
  Check(std::string(WireName(QrCameraProblem::kPermissionDenied)) ==
                "permissionDenied" &&
            std::string(WireName(QrCameraProblem::kNoCamera)) == "noCamera" &&
            std::string(WireName(QrCameraProblem::kBusy)) == "busy" &&
            std::string(WireName(QrCameraProblem::kUnavailable)) ==
                "unavailable" &&
            std::string(WireName(QrCameraProblem::kFailed)) == "failed",
        "problems go by the names Dart knows");
}

struct Rgba {
  int r, g, b, a;
};

Rgba ConvertOne(uint8_t y, uint8_t u, uint8_t v, const YuvMatrix& matrix) {
  const uint8_t luma[2] = {y, y};
  const uint8_t chroma[2] = {u, v};
  uint8_t out[8] = {};
  ConvertNv12ToRgba(luma, chroma, 2, FrameRegion{0, 0, 2, 1}, matrix, out);
  return {out[0], out[1], out[2], out[3]};
}

bool Near(const Rgba& got, int r, int g, int b) {
  return std::abs(got.r - r) <= 2 && std::abs(got.g - g) <= 2 &&
         std::abs(got.b - b) <= 2 && got.a == 255;
}

void ChecksConversion() {
  const YuvMatrix studio601 = MatrixFor(false, false);
  const YuvMatrix full601 = MatrixFor(false, true);
  const YuvMatrix studio709 = MatrixFor(true, false);
  Check(Near(ConvertOne(16, 128, 128, studio601), 0, 0, 0),
        "studio black is black");
  Check(Near(ConvertOne(235, 128, 128, studio601), 255, 255, 255),
        "studio white is white");
  Check(Near(ConvertOne(0, 128, 128, full601), 0, 0, 0),
        "full range black is black");
  Check(Near(ConvertOne(255, 128, 128, full601), 255, 255, 255),
        "full range white is white");
  // Pure red, green and blue as BT.601 and BT.709 encode them.
  Check(Near(ConvertOne(81, 90, 240, studio601), 255, 0, 0), "601 red");
  Check(Near(ConvertOne(145, 54, 34, studio601), 0, 255, 0), "601 green");
  Check(Near(ConvertOne(41, 240, 110, studio601), 0, 0, 255), "601 blue");
  Check(Near(ConvertOne(63, 102, 240, studio709), 255, 0, 0), "709 red");
  Check(Near(ConvertOne(173, 42, 26, studio709), 0, 255, 0), "709 green");
  Check(Near(ConvertOne(32, 240, 118, studio709), 0, 0, 255), "709 blue");

  // An 8x6 frame with rows of 10 bytes, whose picture starts on an odd
  // column and row and has an odd size. The luma outside it is black, and
  // the chroma outside the pairs it reads is green: neither may show.
  constexpr size_t kPitch = 10;
  std::vector<uint8_t> luma(kPitch * 6, 0);
  std::vector<uint8_t> chroma(kPitch * 3, 0);
  for (size_t at = 0; at + 1 < chroma.size(); at += 2) {
    chroma[at] = 54;
    chroma[at + 1] = 34;
  }
  const FrameRegion region{3, 1, 3, 3};
  for (uint32_t y = region.top; y < region.top + region.height; ++y) {
    for (uint32_t x = region.left; x < region.left + region.width; ++x) {
      luma[y * kPitch + x] = 120;
    }
  }
  auto set_chroma = [&](size_t row, size_t pair, uint8_t u, uint8_t v) {
    chroma[row * kPitch + pair * 2] = u;
    chroma[row * kPitch + pair * 2 + 1] = v;
  };
  // Reddish and bluish, swapped between the two chroma rows.
  set_chroma(0, 1, 90, 240);
  set_chroma(0, 2, 240, 110);
  set_chroma(1, 1, 240, 110);
  set_chroma(1, 2, 90, 240);
  std::vector<uint8_t> out(size_t(region.width) * region.height * 4, 0);
  ConvertNv12ToRgba(luma.data(), chroma.data(), kPitch, region, studio601,
                    out.data());
  auto pixel = [&](uint32_t x, uint32_t y) {
    const uint8_t* p =
        &out[((y - region.top) * region.width + (x - region.left)) * 4];
    return Rgba{p[0], p[1], p[2], p[3]};
  };
  const Rgba red = ConvertOne(120, 90, 240, studio601);
  const Rgba blue = ConvertOne(120, 240, 110, studio601);
  auto is = [&](uint32_t x, uint32_t y, const Rgba& expected) {
    const Rgba p = pixel(x, y);
    return p.r == expected.r && p.g == expected.g && p.b == expected.b &&
           p.a == 255;
  };
  auto reddish = [&](uint32_t x, uint32_t y) { return is(x, y, red); };
  auto bluish = [&](uint32_t x, uint32_t y) { return is(x, y, blue); };
  Check(reddish(3, 1), "an odd first column takes the pair it lies in");
  Check(bluish(4, 1) && bluish(5, 1), "the next pair starts on an even column");
  Check(bluish(3, 2) && reddish(4, 2) && reddish(5, 2),
        "an even row takes the chroma row of its own position");
  Check(bluish(3, 3) && reddish(4, 3) && reddish(5, 3),
        "an odd row shares it with the one before");
}

void ChecksRegions() {
  auto same = [](const std::optional<FrameRegion>& got, uint32_t left,
                 uint32_t top, uint32_t width, uint32_t height) {
    return got && got->left == left && got->top == top && got->width == width &&
           got->height == height;
  };
  Check(same(RegionOf(640, 480, std::nullopt), 0, 0, 640, 480),
        "without an aperture the whole frame is the picture");
  Check(!RegionOf(0, 480, std::nullopt), "a frame without width has none");
  Check(same(RegionOf(16, 16, Aperture{3, 0, 5, 0, 7, 9}), 3, 5, 7, 9),
        "an aperture keeps its odd start and size");
  Check(
      same(RegionOf(16, 16, Aperture{2, 0x8000, 1, 0x4000, 7, 9}), 3, 2, 6, 8),
      "a pixel the aperture starts within is left out");
  Check(!RegionOf(16, 16, Aperture{10, 0, 0, 0, 7, 9}),
        "an aperture past the frame's right edge is no picture");
  Check(!RegionOf(16, 16, Aperture{0, 0, 10, 0, 7, 9}),
        "an aperture past its bottom edge is none either");
  Check(!RegionOf(16, 16, Aperture{-1, 0, 0, 0, 7, 9}),
        "an aperture before the frame is none");
  Check(!RegionOf(16, 16, Aperture{0, 0, 0, 0, 0, 9}),
        "an empty aperture is none");
}

void ChecksBufferHolds() {
  const FrameRegion whole{0, 0, 640, 480};
  Check(Nv12Holds(640, 480, 640 * 720, whole),
        "a 640x480 frame fits in one and a half bytes a pixel");
  Check(!Nv12Holds(640, 480, 640 * 720 - 1, whole),
        "a byte less does not hold its last chroma pair");
  Check(Nv12Holds(704, 480, 704 * 720, whole),
        "padded rows count in both planes");
  Check(Nv12Holds(16, 3, 16 * 3 + 16 + 16, FrameRegion{0, 0, 16, 3}) &&
            !Nv12Holds(16, 3, 16 * 3 + 16 + 15, FrameRegion{0, 0, 16, 3}),
        "an odd row count has a chroma row for its last row");
  Check(Nv12Holds(16, 8, 16 * 8 + 16 * 3 + 8, FrameRegion{3, 1, 4, 6}) &&
            !Nv12Holds(16, 8, 16 * 8 + 16 * 3 + 7, FrameRegion{3, 1, 4, 6}),
        "a picture ending on an even column still reads its pair's V");
  Check(!Nv12Holds(7, 8, 1000, FrameRegion{3, 1, 4, 6}),
        "rows shorter than the picture's chroma do not hold it");
  Check(!Nv12Holds(0, 480, 640 * 720, whole), "a pitch of nothing holds none");
  Check(!Nv12Holds(-640, 480, 640 * 720, whole),
        "a bottom-up pitch holds none");
  Check(!Nv12Holds(640, 480, 0, whole), "an empty buffer holds none");
  Check(!Nv12Holds(640, 240, 640 * 720, whole),
        "a picture taller than the frame is not held");
}

void ChecksListings() {
  {
    CameraListings listings;
    const uint64_t first = listings.Begin();
    const uint64_t second = listings.Begin();
    const auto newer =
        listings.Finish(second, {{0, L"back", false}, {1, L"front", true}});
    const auto older = listings.Finish(first, {{0, L"usb", false}});
    Check(newer && newer->size() == 2,
          "the listing begun last keeps its cameras");
    Check(!older, "one begun before it and finished after offers nothing");
    Check(newer && listings.Find((*newer)[0]) &&
              listings.Find((*newer)[0])->name == L"back" &&
              listings.Find((*newer)[1])->name == L"front",
          "its ids open its own cameras");
  }
  {
    CameraListings listings;
    const uint64_t first = listings.Begin();
    const uint64_t second = listings.Begin();
    const auto older = listings.Finish(first, {{0, L"usb", false}});
    const auto newer = listings.Finish(second, {{0, L"back", false}});
    Check(!older, "a superseded listing offers nothing when it finishes first");
    Check(newer && newer->size() == 1 &&
              listings.Find((*newer)[0])->name == L"back",
          "and the later one still finishes");
  }
  {
    CameraListings listings;
    const auto before = listings.Finish(listings.Begin(), {{0, L"a", false}});
    const auto after = listings.Finish(listings.Begin(), {{0, L"b", false}});
    Check(before && after && (*before)[0] != (*after)[0],
          "listings give out ids of their own");
    Check(before && !listings.Find((*before)[0]),
          "an id of a listing before opens nothing");
    const uint64_t running = listings.Begin();
    listings.Reset();
    Check(after && !listings.Find((*after)[0]), "a reset forgets the cameras");
    Check(!listings.Finish(running, {{0, L"c", false}}),
          "a listing running at a reset offers nothing");
  }
}

// What a check waits for, under one lock: every fake below notes what
// happened to it here, and checks wait for that rather than for time.
struct Scene {
  std::mutex mutex;
  std::condition_variable changed;

  void Note(const std::function<void()>& change) {
    {
      std::lock_guard<std::mutex> lock(mutex);
      change();
    }
    changed.notify_all();
  }

  void Await(const std::function<bool()>& holds) {
    std::unique_lock<std::mutex> lock(mutex);
    changed.wait(lock, holds);
  }

  template <typename T>
  T Read(const std::function<T()>& read) {
    std::lock_guard<std::mutex> lock(mutex);
    return read();
  }
};

struct FakeCamera {
  Scene* scene;
  HRESULT start_result = S_OK;
  bool created = false;
  bool started = false;
  bool destroyed = false;
  int reads_asked = 0;
  int flushes = 0;
  std::shared_ptr<CaptureReads> reads;
};

class FakeDevice : public CaptureDevice {
 public:
  explicit FakeDevice(FakeCamera* camera) : camera_(camera) {
    camera_->scene->Note([this] { camera_->created = true; });
  }
  // Lets go of the capture, as the reader lets go of its callback.
  ~FakeDevice() override {
    camera_->scene->Note([this] {
      camera_->destroyed = true;
      camera_->reads = nullptr;
    });
  }
  HRESULT Start(std::shared_ptr<CaptureReads> reads) override {
    camera_->scene->Note([&] {
      camera_->reads = reads;
      camera_->started = SUCCEEDED(camera_->start_result);
    });
    return camera_->start_result;
  }
  HRESULT RequestRead() override {
    camera_->scene->Note([this] { ++camera_->reads_asked; });
    return S_OK;
  }
  HRESULT Flush() override {
    camera_->scene->Note([this] { ++camera_->flushes; });
    return S_OK;
  }

 private:
  FakeCamera* camera_;
};

QrCapture::DeviceFactory FactoryOf(FakeCamera* camera) {
  return [camera] { return std::make_unique<FakeDevice>(camera); };
}

// Answers what the camera was asked, as the reader's own threads would.
void Answer(FakeCamera* camera,
            const std::function<void(CaptureReads*)>& call) {
  std::shared_ptr<CaptureReads> reads =
      camera->scene->Read<std::shared_ptr<CaptureReads>>(
          [camera] { return camera->reads; });
  call(reads.get());
}

struct FakeDecoder {
  Scene* scene;
  bool hold = false;
  bool holding = false;
  int offers = 0;
  bool released = false;
  size_t length = 0;
  uint32_t width = 0;
  uint32_t height = 0;
  size_t stride = 0;
  uint8_t first_byte = 0;

  static bool Offer(const void* handle, const uint8_t* data, size_t len,
                    uint32_t width, uint32_t height, size_t stride) {
    auto* decoder = static_cast<FakeDecoder*>(const_cast<void*>(handle));
    std::unique_lock<std::mutex> lock(decoder->scene->mutex);
    ++decoder->offers;
    decoder->length = len;
    decoder->width = width;
    decoder->height = height;
    decoder->stride = stride;
    decoder->first_byte = data[0];
    decoder->holding = true;
    decoder->scene->changed.notify_all();
    decoder->scene->changed.wait(lock, [decoder] { return !decoder->hold; });
    decoder->holding = false;
    return false;
  }

  static void Release(const void* handle) {
    auto* decoder = static_cast<FakeDecoder*>(const_cast<void*>(handle));
    decoder->scene->Note([decoder] { decoder->released = true; });
  }

  QrFrameDecoder Handle() { return {this, &Offer, &Release}; }
};

class FakeTexture : public PreviewTarget {
 public:
  explicit FakeTexture(Scene* scene) : scene_(scene) {}

  void FrameAvailable() override {
    scene_->Note([this] { ++frames; });
  }
  void Unregister(std::function<void()> unregistered_done) override {
    scene_->Note([&] {
      ++unregistered;
      done = std::move(unregistered_done);
    });
  }

  int frames = 0;
  int unregistered = 0;
  std::function<void()> done;

 private:
  Scene* scene_;
};

// What a capture reported, and whether the capture is gone: it owns the
// function reports go to, which notes its own end.
struct Reports {
  Scene* scene;
  int started = 0;
  uint32_t width = 0;
  uint32_t height = 0;
  int failed = 0;
  QrCameraProblem problem = QrCameraProblem::kFailed;
  bool capture_gone = false;

  QrCapture::Report Receiver() {
    struct Gone {
      Reports* reports;
      ~Gone() {
        reports->scene->Note([this] { reports->capture_gone = true; });
      }
    };
    std::shared_ptr<Gone> gone(new Gone{this});
    return
        [this, gone](std::shared_ptr<QrCapture>, const QrCameraReport& report) {
          scene->Note([&] {
            if (report.failed) {
              ++failed;
              problem = report.problem;
            } else {
              ++started;
              width = report.width;
              height = report.height;
            }
          });
        };
  }
};

// A 6x4 NV12 frame in rows of 8 bytes, whose picture is its 3x3 from (1, 1).
struct SmallFrame {
  std::vector<uint8_t> bytes = std::vector<uint8_t>(8 * 4 + 8 * 2, 128);
  Nv12Frame frame{};

  SmallFrame() {
    bytes[8 * 1 + 1] = 77;
    frame.luma = bytes.data();
    frame.chroma = bytes.data() + 8 * 4;
    frame.pitch = 8;
    frame.region = FrameRegion{1, 1, 3, 3};
    frame.matrix = MatrixFor(false, false);
  }
};

void ChecksFramesShown() {
  Scene scene;
  FakeCamera camera{&scene};
  FakeDecoder decoder{&scene};
  Reports reports{&scene};
  auto texture = std::make_shared<FakeTexture>(&scene);
  auto preview = std::make_shared<Preview>();
  auto capture = QrCapture::Start(FactoryOf(&camera), decoder.Handle(), preview,
                                  texture, nullptr, reports.Receiver());
  scene.Await([&] { return camera.reads_asked == 1; });
  SmallFrame picture;
  Answer(&camera,
         [&](CaptureReads* reads) { reads->OnRead(S_OK, &picture.frame); });
  scene.Await([&] { return camera.reads_asked == 2; });
  scene.Read<int>([&] {
    Check(decoder.offers == 1 && decoder.first_byte == 77 &&
              decoder.stride == 8 && decoder.width == 3 &&
              decoder.height == 3 && decoder.length == 8 * 2 + 3,
          "the decoder gets the picture's luma where it lies");
    Check(texture->frames == 1, "the texture hears of the frame");
    Check(reports.started == 1 && reports.width == 3 && reports.height == 3,
          "the preview starts with the picture's size");
    return 0;
  });
  {
    std::lock_guard<std::mutex> lock(preview->mutex);
    Check(preview->width == 3 && preview->height == 3 &&
              preview->frame.size() == 3 * 3 * 4,
          "the preview holds the picture in RGBA");
  }
  Answer(&camera, [&](CaptureReads* reads) { reads->OnRead(S_OK, nullptr); });
  scene.Await([&] { return camera.reads_asked == 3; });
  Check(scene.Read<int>([&] { return reports.started; }) == 1,
        "a read without a frame starts nothing and asks for the next");
  capture->Close();
  capture->Close();
  scene.Await([&] { return camera.flushes == 1; });
  Answer(&camera, [](CaptureReads* reads) { reads->Flushed(); });
  capture->stopped()->Wait();
  Check(scene.Read<int>([&] { return texture->unregistered; }) == 1,
        "closing twice unregisters the texture once");
  capture.reset();
  scene.Await([&] { return reports.capture_gone; });
}

void ChecksCloseDuringFrame() {
  Scene scene;
  FakeCamera camera{&scene};
  FakeDecoder decoder{&scene};
  decoder.hold = true;
  Reports reports{&scene};
  auto texture = std::make_shared<FakeTexture>(&scene);
  auto preview = std::make_shared<Preview>();
  std::weak_ptr<Preview> preview_left = preview;
  auto captures = std::make_unique<QrCaptures>();
  std::shared_ptr<StopSignal> stopped;
  captures->Open(
      1, L"camera", false, [&](std::shared_ptr<StopSignal> previous) {
        auto capture = QrCapture::Start(FactoryOf(&camera), decoder.Handle(),
                                        std::move(preview), texture, previous,
                                        reports.Receiver());
        stopped = capture->stopped();
        return capture;
      });
  scene.Await([&] { return camera.reads_asked == 1; });
  SmallFrame picture;
  std::thread frame([&] {
    Answer(&camera,
           [&](CaptureReads* reads) { reads->OnRead(S_OK, &picture.frame); });
  });
  // The frame is with the decoder, about to be converted and shown.
  scene.Await([&] { return decoder.holding; });
  captures->Close(1);
  // The engine destroys the plugin.
  captures.reset();
  Check(scene.Read<int>([&] { return texture->unregistered; }) == 1,
        "closing unregisters the texture at once, and only once");
  scene.Note([&] { decoder.hold = false; });
  frame.join();
  scene.Read<int>([&] {
    Check(texture->frames == 0,
          "a frame shown after closing never reaches "
          "the texture");
    Check(reports.started == 0, "nor is it reported");
    Check(camera.reads_asked == 1 || camera.reads_asked == 2,
          "the frame finishes");
    return 0;
  });
  scene.Await([&] { return camera.flushes == 1; });
  Answer(&camera, [](CaptureReads* reads) { reads->Flushed(); });
  stopped->Wait();
  scene.Await([&] { return reports.capture_gone; });
  Check(scene.Read<bool>([&] { return decoder.released && camera.destroyed; }),
        "the capture lets go of the camera and the decoder");
  Check(!preview_left.expired(),
        "the preview outlives the capture until the texture is gone");
  std::function<void()> done =
      scene.Read<std::function<void()>>([&] { return texture->done; });
  texture->done = nullptr;
  done();
  done = nullptr;
  Check(preview_left.expired(), "and is let go of once it is");
}

void ChecksCloseWithoutFrames() {
  Scene scene;
  FakeCamera camera{&scene};
  FakeDecoder decoder{&scene};
  Reports reports{&scene};
  auto capture = QrCapture::Start(
      FactoryOf(&camera), decoder.Handle(), std::make_shared<Preview>(),
      std::make_shared<FakeTexture>(&scene), nullptr, reports.Receiver());
  scene.Await([&] { return camera.reads_asked == 1; });
  // The camera never answers the read.
  capture->Close();
  scene.Await([&] { return camera.flushes == 1; });
  Check(!capture->stopped()->IsSet(), "stopping waits for the flush");
  Answer(&camera, [](CaptureReads* reads) {
    // What the reader answers a read the flush cancelled with, which comes
    // to nothing.
    reads->OnRead(MF_E_NOTACCEPTING, nullptr);
    reads->Flushed();
  });
  capture->stopped()->Wait();
  scene.Read<int>([&] {
    Check(camera.destroyed && decoder.released,
          "a camera that sent no frame is let go of once the read is "
          "cancelled");
    Check(reports.failed == 0, "a closed capture reports no failure");
    return 0;
  });
  capture.reset();
  scene.Await([&] { return reports.capture_gone; });
}

void ChecksReopenWhileClosing() {
  Scene scene;
  FakeCamera first{&scene};
  FakeCamera second{&scene};
  FakeCamera other{&scene};
  FakeDecoder decoders[3] = {{&scene}, {&scene}, {&scene}};
  Reports reports[3] = {{&scene}, {&scene}, {&scene}};
  QrCaptures captures;
  auto starter = [&](FakeCamera* camera, int index) {
    return [&scene, camera, index, &decoders,
            &reports](std::shared_ptr<StopSignal> previous) {
      return QrCapture::Start(FactoryOf(camera), decoders[index].Handle(),
                              std::make_shared<Preview>(),
                              std::make_shared<FakeTexture>(&scene), previous,
                              reports[index].Receiver());
    };
  };
  captures.Open(1, L"camera", false, starter(&first, 0));
  std::shared_ptr<StopSignal> first_stopped =
      captures.Find(1)->capture->stopped();
  scene.Await([&] { return first.reads_asked == 1; });
  // The same session opens the same camera again, as switching back does.
  captures.Open(1, L"camera", false, starter(&second, 1));
  scene.Await([&] { return first.flushes == 1; });
  first_stopped->AwaitWaiters(1);
  Check(!scene.Read<bool>([&] { return second.created; }),
        "a camera is not opened again before it was let go of");
  captures.Open(2, L"another camera", false, starter(&other, 2));
  scene.Await([&] { return other.reads_asked == 1; });
  Check(!scene.Read<bool>([&] { return second.created; }),
        "while another camera opens at once");
  Answer(&first, [](CaptureReads* reads) { reads->Flushed(); });
  scene.Await([&] { return second.reads_asked == 1; });
  Check(scene.Read<bool>([&] { return first.destroyed; }),
        "it opens once the capture before let go of it");
  std::shared_ptr<StopSignal> second_stopped =
      captures.Find(1)->capture->stopped();
  std::shared_ptr<StopSignal> other_stopped =
      captures.Find(2)->capture->stopped();
  captures.CloseAll();
  scene.Await([&] { return second.flushes == 1 && other.flushes == 1; });
  Answer(&second, [](CaptureReads* reads) { reads->Flushed(); });
  Answer(&other, [](CaptureReads* reads) { reads->Flushed(); });
  second_stopped->Wait();
  other_stopped->Wait();
  scene.Await([&] {
    return reports[0].capture_gone && reports[1].capture_gone &&
           reports[2].capture_gone;
  });
}

void ChecksFailures() {
  {
    Scene scene;
    FakeCamera camera{&scene};
    camera.start_result = E_ACCESSDENIED;
    FakeDecoder decoder{&scene};
    Reports reports{&scene};
    auto capture = QrCapture::Start(
        FactoryOf(&camera), decoder.Handle(), std::make_shared<Preview>(),
        std::make_shared<FakeTexture>(&scene), nullptr, reports.Receiver());
    scene.Await([&] { return reports.failed == 1; });
    scene.Read<int>([&] {
      Check(reports.problem == QrCameraProblem::kPermissionDenied,
            "a camera the privacy settings keep fails as denied");
      Check(camera.flushes == 0 && camera.destroyed && decoder.released,
            "a camera that did not start is let go of without a flush");
      return 0;
    });
    Check(capture->stopped()->IsSet(), "the failure is told after stopping");
    capture.reset();
    scene.Await([&] { return reports.capture_gone; });
  }
  {
    Scene scene;
    FakeCamera camera{&scene};
    FakeDecoder decoder{&scene};
    Reports reports{&scene};
    auto capture = QrCapture::Start(
        FactoryOf(&camera), decoder.Handle(), std::make_shared<Preview>(),
        std::make_shared<FakeTexture>(&scene), nullptr, reports.Receiver());
    scene.Await([&] { return camera.reads_asked == 1; });
    Answer(&camera, [](CaptureReads* reads) {
      reads->OnRead(MF_E_VIDEO_RECORDING_DEVICE_INVALIDATED, nullptr);
    });
    scene.Await([&] { return camera.flushes == 1; });
    Check(scene.Read<int>([&] { return camera.reads_asked; }) == 1,
          "a failed read asks for no other");
    Answer(&camera, [](CaptureReads* reads) { reads->Flushed(); });
    scene.Await([&] { return reports.failed == 1; });
    Check(scene.Read<bool>([&] {
      return reports.problem == QrCameraProblem::kNoCamera &&
             camera.destroyed && decoder.released;
    }),
          "a camera that went away is let go of and told as gone");
    capture.reset();
    scene.Await([&] { return reports.capture_gone; });
  }
}

// An NV12 media type of `width` by `height`.
ComPtr<IMFMediaType> Nv12Type(UINT32 width, UINT32 height) {
  ComPtr<IMFMediaType> type;
  ::MFCreateMediaType(&type);
  type->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
  type->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_NV12);
  ::MFSetAttributeSize(type.Get(), MF_MT_FRAME_SIZE, width, height);
  return type;
}

void ChecksLayouts() {
  FrameLayout layout;
  Check(SUCCEEDED(ReadLayout(Nv12Type(640, 480).Get(), &layout)) &&
            layout.stride == 640 && layout.rows == 480 &&
            layout.region.width == 640 && layout.region.height == 480,
        "a type without a stride has rows as wide as its frames");
  ComPtr<IMFMediaType> padded = Nv12Type(640, 480);
  padded->SetUINT32(MF_MT_DEFAULT_STRIDE, 704);
  Check(SUCCEEDED(ReadLayout(padded.Get(), &layout)) && layout.stride == 704,
        "a type's own stride is taken");
  ComPtr<IMFMediaType> bottom_up = Nv12Type(640, 480);
  bottom_up->SetUINT32(MF_MT_DEFAULT_STRIDE, static_cast<UINT32>(-640));
  Check(ReadLayout(bottom_up.Get(), &layout) == MF_E_INVALIDMEDIATYPE,
        "a bottom-up NV12 type is no layout");
  ComPtr<IMFMediaType> cropped = Nv12Type(640, 496);
  MFVideoArea area{};
  area.OffsetX.value = 3;
  area.OffsetY.value = 1;
  area.Area.cx = 635;
  area.Area.cy = 481;
  cropped->SetBlob(MF_MT_MINIMUM_DISPLAY_APERTURE,
                   reinterpret_cast<UINT8*>(&area), sizeof(area));
  Check(SUCCEEDED(ReadLayout(cropped.Get(), &layout)) && layout.rows == 496 &&
            layout.region.left == 3 && layout.region.top == 1 &&
            layout.region.width == 635 && layout.region.height == 481,
        "the aperture is the picture, from where it starts");
  area.Area.cy = 496;
  cropped->SetBlob(MF_MT_MINIMUM_DISPLAY_APERTURE,
                   reinterpret_cast<UINT8*>(&area), sizeof(area));
  Check(ReadLayout(cropped.Get(), &layout) == MF_E_INVALIDMEDIATYPE,
        "an aperture past the frame is no layout");
  ComPtr<IMFMediaType> sizeless;
  ::MFCreateMediaType(&sizeless);
  Check(ReadLayout(sizeless.Get(), &layout) == MF_E_INVALIDMEDIATYPE,
        "a type without a size is no layout");
}

FrameLayout SmallLayout(int64_t stride) {
  FrameLayout layout;
  layout.rows = 6;
  layout.stride = stride;
  layout.region = FrameRegion{3, 1, 5, 4};
  layout.matrix = MatrixFor(false, false);
  return layout;
}

ComPtr<IMFSample> SampleOf(IMFMediaBuffer* buffer) {
  ComPtr<IMFSample> sample;
  ::MFCreateSample(&sample);
  sample->AddBuffer(buffer);
  return sample;
}

// Writes into a 10x6 frame's luma, in rows of `pitch`, the byte each
// position reads back as.
void FillLuma(BYTE* data, size_t pitch) {
  for (size_t y = 0; y < 6; ++y) {
    for (size_t x = 0; x < 10; ++x) {
      data[y * pitch + x] = static_cast<BYTE>(y * 16 + x);
    }
  }
}

bool ReadsBack(const Nv12Frame& frame) {
  return frame.luma[1 * frame.pitch + 3] == 1 * 16 + 3 &&
         frame.luma[4 * frame.pitch + 7] == 4 * 16 + 7 &&
         frame.chroma == frame.luma + frame.pitch * 6;
}

void ChecksBuffers() {
  {
    ComPtr<IMFMediaBuffer> buffer;
    Check(SUCCEEDED(::MFCreate2DMediaBuffer(10, 6, MFVideoFormat_NV12.Data1,
                                            FALSE, &buffer)),
          "a 2D buffer is made");
    ComPtr<IMF2DBuffer> buffer_2d;
    buffer.As(&buffer_2d);
    BYTE* data = nullptr;
    LONG pitch = 0;
    buffer_2d->Lock2D(&data, &pitch);
    FillLuma(data, size_t(pitch));
    buffer_2d->Unlock2D();
    LockedNv12 locked;
    // The type says rows of 12 bytes, which the buffer's own pitch beats.
    Check(
        SUCCEEDED(locked.Lock(SampleOf(buffer.Get()).Get(), SmallLayout(12))) &&
            locked.frame().pitch == size_t(pitch) && ReadsBack(locked.frame()),
        "a 2D buffer is read by its own pitch");
  }
  constexpr DWORD kLength = 12 * 6 + 12 * 3;
  ComPtr<IMFMediaBuffer> contiguous;
  ::MFCreateMemoryBuffer(kLength, &contiguous);
  {
    BYTE* data = nullptr;
    contiguous->Lock(&data, nullptr, nullptr);
    FillLuma(data, 12);
    contiguous->Unlock();
    contiguous->SetCurrentLength(kLength);
    LockedNv12 locked;
    Check(SUCCEEDED(
              locked.Lock(SampleOf(contiguous.Get()).Get(), SmallLayout(12))) &&
              locked.frame().pitch == 12 && ReadsBack(locked.frame()),
          "a plain buffer is read by the type's stride");
  }
  {
    // The picture's last chroma pair ends at byte 7 of chroma row 2.
    contiguous->SetCurrentLength(12 * 6 + 12 * 2 + 8);
    LockedNv12 holds;
    Check(SUCCEEDED(
              holds.Lock(SampleOf(contiguous.Get()).Get(), SmallLayout(12))),
          "a buffer ending with the picture's last chroma pair holds it");
  }
  {
    contiguous->SetCurrentLength(12 * 6 + 12 * 2 + 7);
    LockedNv12 short_by_one;
    Check(short_by_one.Lock(SampleOf(contiguous.Get()).Get(),
                            SmallLayout(12)) == MF_E_BUFFERTOOSMALL,
          "a buffer a byte short fails rather than being skipped");
  }
  {
    contiguous->SetCurrentLength(0);
    LockedNv12 empty;
    Check(empty.Lock(SampleOf(contiguous.Get()).Get(), SmallLayout(12)) ==
              MF_E_BUFFERTOOSMALL,
          "an empty buffer fails");
  }
  {
    contiguous->SetCurrentLength(kLength);
    LockedNv12 narrow;
    Check(narrow.Lock(SampleOf(contiguous.Get()).Get(), SmallLayout(6)) ==
              MF_E_BUFFERTOOSMALL,
          "rows narrower than the picture fail");
  }
  {
    // Unlocked again when done with, or locking it once more would fail.
    LockedNv12 again;
    Check(SUCCEEDED(
              again.Lock(SampleOf(contiguous.Get()).Get(), SmallLayout(12))),
          "a buffer is unlocked after each frame");
  }
}

void ChecksProgress() {
  {
    ScanProgress progress;
    const auto first = progress.FrameArrived(640, 480);
    Check(first && first->width == 640 && first->height == 480,
          "the first frame starts the preview with its size");
    Check(!progress.FrameArrived(640, 480),
          "later frames of the same size say nothing");
    const auto resized = progress.FrameArrived(1280, 720);
    Check(resized && resized->width == 1280,
          "a frame of another size starts it again");
    Check(progress.Fail(), "the first failure is told");
    Check(!progress.Fail(), "a second failure is not");
    Check(!progress.FrameArrived(320, 240), "nothing comes after a failure");
  }
  {
    ScanProgress progress;
    progress.Close();
    Check(!progress.FrameArrived(640, 480), "nothing starts after closing");
    Check(!progress.Fail(), "nothing fails after closing");
  }
}

}  // namespace

int main() {
  ChecksPanels();
  ChecksCameraChoice();
  ChecksFormatChoice();
  ChecksProblems();
  ChecksConversion();
  ChecksRegions();
  ChecksBufferHolds();
  ChecksProgress();
  ChecksListings();
  ChecksFramesShown();
  ChecksCloseDuringFrame();
  ChecksCloseWithoutFrames();
  ChecksReopenWhileClosing();
  ChecksFailures();
  const bool com_ready =
      SUCCEEDED(::CoInitializeEx(nullptr, COINIT_MULTITHREADED));
  if (com_ready && SUCCEEDED(::MFStartup(MF_VERSION))) {
    ChecksLayouts();
    ChecksBuffers();
    ::MFShutdown();
  } else {
    Check(false, "Media Foundation starts");
  }
  if (com_ready) {
    ::CoUninitialize();
  }
  if (failures == 0) {
    std::printf("All checks passed.\n");
  }
  return failures == 0 ? 0 : 1;
}
