#ifndef METEOR_MEDIA_QR_CAPTURE_H_
#define METEOR_MEDIA_QR_CAPTURE_H_

// How one open camera of the QR scanner runs, from opening to having let go
// of everything, without Media Foundation or Flutter: the camera and the
// preview's texture are interfaces, so that `checks/main.cpp` can drive
// every step of it from threads of its own.

#include <windows.h>

#include <condition_variable>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "qr_camera_logic.h"

namespace meteor_media {

// A handle to the hub's QR decoder (`native/hub/src/ffi/qr.rs`) with the
// functions that offer it a frame and give the handle up. The plugin does
// not link the hub, so Dart hands over their addresses.
struct QrFrameDecoder {
  using Offer = bool (*)(const void* decoder, const uint8_t* data, size_t len,
                         uint32_t width, uint32_t height, size_t stride);
  using Release = void (*)(const void* decoder);

  const void* handle;
  Offer offer;
  Release release;
};

// What reading a camera reports: frames of a size arrive, first or after a
// change of size, or reading stopped for good.
struct QrCameraReport {
  bool failed = false;
  uint32_t width = 0;
  uint32_t height = 0;
  QrCameraProblem problem = QrCameraProblem::kFailed;
};

// An NV12 frame as it lies in the camera's buffer, valid during the call it
// is handed to: the planes' rows are `pitch` bytes apart, and the buffer
// holds every byte of `region` (see `Nv12Holds`).
struct Nv12Frame {
  const uint8_t* luma;
  const uint8_t* chroma;
  size_t pitch;
  FrameRegion region;
  YuvMatrix matrix;
};

// Set once, when a capture let go of its camera and its decoder.
class StopSignal {
 public:
  void Set();
  bool IsSet();
  void Wait();
  // Returns once `count` threads wait for it, or it is set: for checks to
  // know a capture is held back by it.
  void AwaitWaiters(size_t count);

 private:
  std::mutex mutex_;
  std::condition_variable changed_;
  bool set_ = false;
  size_t waiting_ = 0;
};

// The newest RGBA frame, which the texture copies from. It outlives the
// capture until the texture is unregistered, as the engine may still copy
// from it until then.
struct Preview {
  std::mutex mutex;
  std::vector<uint8_t> frame;
  uint32_t width = 0;
  uint32_t height = 0;
};

// The texture a capture shows its frames in.
class PreviewTarget {
 public:
  virtual ~PreviewTarget() = default;

  // From any thread: a new frame is in the preview. Never called once
  // `Unregister` was.
  virtual void FrameAvailable() = 0;

  // On the platform thread, once: `done` runs when nothing reads the
  // preview any more.
  virtual void Unregister(std::function<void()> done) = 0;
};

// Where a camera's reads go. Each comes from a callback of the camera's,
// which only returns once `OnRead` did.
class CaptureReads {
 public:
  virtual ~CaptureReads() = default;

  // The read asked for completed: failed when the camera stopped, with a
  // frame or, for a moment without one, with none.
  virtual void OnRead(HRESULT status, const Nv12Frame* frame) = 0;

  // A flush asked for completed: no read asked for before it will complete.
  virtual void Flushed() = 0;
};

// A camera being read. Destroying it lets go of the camera, on the thread
// that created it.
class CaptureDevice {
 public:
  virtual ~CaptureDevice() = default;

  // Opens the camera for `reads`. May take as long as its driver.
  virtual HRESULT Start(std::shared_ptr<CaptureReads> reads) = 0;

  // Asks for the next read; one is asked for at a time.
  virtual HRESULT RequestRead() = 0;

  // Cancels the read asked for: `Flushed` follows unless this fails.
  virtual HRESULT Flush() = 0;
};

// One open camera, read on a thread of its own after every capture opened
// before on the same camera let go of it. Its frames are offered to the
// decoder as they lie in the camera's buffer and shown converted to RGBA.
//
// Closing only asks the thread to stop and returns: the texture is
// unregistered at once, nothing reaches it or is reported any more, and
// the thread lets go of the camera and then of the decoder when the
// camera's pending read is cancelled, setting `stopped()` after.
class QrCapture : public CaptureReads,
                  public std::enable_shared_from_this<QrCapture> {
 public:
  using DeviceFactory = std::function<std::unique_ptr<CaptureDevice>()>;
  // From the capture's thread. One may cross closing, so the receiver
  // drops what reaches it from a closed capture.
  using Report = std::function<void(std::shared_ptr<QrCapture> capture,
                                    const QrCameraReport& report)>;

  // `device` runs on the capture's thread once `previous`, if any, is set.
  // The capture owns `decoder` from now on.
  static std::shared_ptr<QrCapture> Start(DeviceFactory device,
                                          QrFrameDecoder decoder,
                                          std::shared_ptr<Preview> preview,
                                          std::shared_ptr<PreviewTarget> target,
                                          std::shared_ptr<StopSignal> previous,
                                          Report report);

  // On the platform thread; again does nothing.
  void Close();
  bool closed();

  const std::shared_ptr<StopSignal>& stopped() const { return stopped_; }

  void OnRead(HRESULT status, const Nv12Frame* frame) override;
  void Flushed() override;

  // Use `Start`.
  QrCapture(QrFrameDecoder decoder, std::shared_ptr<Preview> preview,
            std::shared_ptr<PreviewTarget> target, Report report);

 private:
  void Run(DeviceFactory device_factory, std::shared_ptr<StopSignal> previous);
  void ShowFrame(const Nv12Frame& frame);

  const QrFrameDecoder decoder_;
  const std::shared_ptr<Preview> preview_;
  const Report report_;
  const std::shared_ptr<StopSignal> stopped_ = std::make_shared<StopSignal>();

  std::mutex mutex_;
  std::condition_variable changed_;
  // Null once closed: nothing reaches the texture after.
  std::shared_ptr<PreviewTarget> target_;
  bool closed_ = false;
  // Reads that complete from now on are dropped and ask for no other.
  bool stopping_ = false;
  bool flushed_ = false;
  size_t reads_running_ = 0;
  HRESULT failure_ = S_OK;
  // Set before the first read is asked for, gone only once none runs.
  CaptureDevice* device_ = nullptr;

  // Only touched by reads, which follow one another.
  std::vector<uint8_t> back_;
  ScanProgress sizes_;
};

// The captures of the open sessions, on the platform thread. A session's
// capture is closed before it leaves, so none is left untracked that could
// still reach the texture registrar, and destroying this closes them all.
class QrCaptures {
 public:
  struct Session {
    std::shared_ptr<QrCapture> capture;
    bool mirrored = false;
    ScanProgress progress;
  };

  using Starter = std::function<std::shared_ptr<QrCapture>(
      std::shared_ptr<StopSignal> previous)>;

  QrCaptures() = default;
  ~QrCaptures();

  QrCaptures(const QrCaptures&) = delete;
  QrCaptures& operator=(const QrCaptures&) = delete;

  // Closes the capture `session` had, then starts the one `start` makes,
  // after the last capture of `device` let go of it.
  void Open(int64_t session, const std::wstring& device, bool mirrored,
            const Starter& start);
  void Close(int64_t session);
  void CloseAll();
  Session* Find(int64_t session);

 private:
  std::map<int64_t, Session> open_;
  // When the last capture of each camera let go of it.
  std::map<std::wstring, std::shared_ptr<StopSignal>> last_on_device_;
};

}  // namespace meteor_media

#endif  // METEOR_MEDIA_QR_CAPTURE_H_
