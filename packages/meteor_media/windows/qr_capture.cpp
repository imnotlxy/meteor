#include "qr_capture.h"

#include <thread>
#include <utility>

namespace meteor_media {

void StopSignal::Set() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    set_ = true;
  }
  changed_.notify_all();
}

bool StopSignal::IsSet() {
  std::lock_guard<std::mutex> lock(mutex_);
  return set_;
}

void StopSignal::Wait() {
  std::unique_lock<std::mutex> lock(mutex_);
  ++waiting_;
  changed_.notify_all();
  changed_.wait(lock, [this] { return set_; });
  --waiting_;
}

void StopSignal::AwaitWaiters(size_t count) {
  std::unique_lock<std::mutex> lock(mutex_);
  changed_.wait(lock, [&] { return set_ || waiting_ >= count; });
}

QrCapture::QrCapture(QrFrameDecoder decoder, std::shared_ptr<Preview> preview,
                     std::shared_ptr<PreviewTarget> target, Report report)
    : decoder_(decoder),
      preview_(std::move(preview)),
      report_(std::move(report)),
      target_(std::move(target)) {}

// static
std::shared_ptr<QrCapture> QrCapture::Start(
    DeviceFactory device, QrFrameDecoder decoder,
    std::shared_ptr<Preview> preview, std::shared_ptr<PreviewTarget> target,
    std::shared_ptr<StopSignal> previous, Report report) {
  auto capture = std::make_shared<QrCapture>(
      decoder, std::move(preview), std::move(target), std::move(report));
  std::thread([capture, device = std::move(device),
               previous = std::move(previous)]() mutable {
    capture->Run(std::move(device), std::move(previous));
  }).detach();
  return capture;
}

void QrCapture::Run(DeviceFactory device_factory,
                    std::shared_ptr<StopSignal> previous) {
  // Opening a camera another capture still holds fails as busy, and its
  // driver may keep it a while after being told to let go.
  if (previous) {
    previous->Wait();
  }
  std::unique_ptr<CaptureDevice> device;
  bool started = false;
  if (!closed()) {
    device = device_factory();
    HRESULT result = device->Start(shared_from_this());
    started = SUCCEEDED(result);
    if (started) {
      {
        std::lock_guard<std::mutex> lock(mutex_);
        device_ = device.get();
      }
      result = device->RequestRead();
    }
    if (FAILED(result)) {
      std::lock_guard<std::mutex> lock(mutex_);
      failure_ = result;
    }
  }
  HRESULT failure;
  {
    std::unique_lock<std::mutex> lock(mutex_);
    changed_.wait(lock, [this] { return closed_ || FAILED(failure_); });
    stopping_ = true;
    changed_.wait(lock, [this] { return reads_running_ == 0; });
    device_ = nullptr;
    failure = failure_;
  }
  if (started) {
    // A read the camera never answers would keep it, and this thread,
    // forever: flushing answers it.
    if (SUCCEEDED(device->Flush())) {
      std::unique_lock<std::mutex> lock(mutex_);
      changed_.wait(lock, [this] { return flushed_; });
    }
  }
  device.reset();
  // No read runs or comes any more, so none reaches the decoder after this.
  decoder_.release(decoder_.handle);
  stopped_->Set();
  if (FAILED(failure) && !closed()) {
    QrCameraReport report;
    report.failed = true;
    report.problem = ProblemOf(failure);
    report_(shared_from_this(), report);
  }
}

void QrCapture::OnRead(HRESULT status, const Nv12Frame* frame) {
  CaptureDevice* device;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (stopping_ || closed_ || FAILED(failure_)) {
      return;
    }
    if (FAILED(status)) {
      failure_ = status;
      changed_.notify_all();
      return;
    }
    ++reads_running_;
    device = device_;
  }
  if (frame) {
    ShowFrame(*frame);
  }
  const HRESULT result = device->RequestRead();
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (FAILED(result) && SUCCEEDED(failure_)) {
      failure_ = result;
    }
    --reads_running_;
  }
  changed_.notify_all();
}

void QrCapture::Flushed() {
  {
    std::lock_guard<std::mutex> lock(mutex_);
    flushed_ = true;
  }
  changed_.notify_all();
}

void QrCapture::ShowFrame(const Nv12Frame& frame) {
  const FrameRegion& region = frame.region;
  decoder_.offer(decoder_.handle,
                 frame.luma + size_t(region.top) * frame.pitch + region.left,
                 frame.pitch * (region.height - 1) + region.width, region.width,
                 region.height, frame.pitch);
  back_.resize(size_t(region.width) * region.height * 4);
  ConvertNv12ToRgba(frame.luma, frame.chroma, frame.pitch, region, frame.matrix,
                    back_.data());
  {
    std::lock_guard<std::mutex> lock(preview_->mutex);
    preview_->frame.swap(back_);
    preview_->width = region.width;
    preview_->height = region.height;
  }
  {
    // Held while the texture hears of the frame, so that closing, which
    // takes the target away under it, never returns while it does.
    std::lock_guard<std::mutex> lock(mutex_);
    if (!target_) {
      return;
    }
    target_->FrameAvailable();
  }
  if (auto size = sizes_.FrameArrived(region.width, region.height)) {
    QrCameraReport report;
    report.width = size->width;
    report.height = size->height;
    report_(shared_from_this(), report);
  }
}

void QrCapture::Close() {
  std::shared_ptr<PreviewTarget> target;
  {
    std::lock_guard<std::mutex> lock(mutex_);
    if (closed_) {
      return;
    }
    closed_ = true;
    target.swap(target_);
  }
  changed_.notify_all();
  if (target) {
    // The engine may copy from the preview until the texture is gone.
    target->Unregister([kept = preview_] { (void)kept; });
  }
}

bool QrCapture::closed() {
  std::lock_guard<std::mutex> lock(mutex_);
  return closed_;
}

QrCaptures::~QrCaptures() { CloseAll(); }

void QrCaptures::Open(int64_t session, const std::wstring& device,
                      bool mirrored, const Starter& start) {
  Close(session);
  for (auto entry = last_on_device_.begin(); entry != last_on_device_.end();) {
    entry = entry->second->IsSet() ? last_on_device_.erase(entry) : ++entry;
  }
  auto last = last_on_device_.find(device);
  std::shared_ptr<QrCapture> capture =
      start(last == last_on_device_.end() ? nullptr : last->second);
  last_on_device_[device] = capture->stopped();
  open_[session] = Session{std::move(capture), mirrored, {}};
}

void QrCaptures::Close(int64_t session) {
  auto open = open_.find(session);
  if (open == open_.end()) {
    return;
  }
  open->second.capture->Close();
  open_.erase(open);
}

void QrCaptures::CloseAll() {
  for (auto& [session, open] : open_) {
    open.capture->Close();
  }
  open_.clear();
}

QrCaptures::Session* QrCaptures::Find(int64_t session) {
  auto open = open_.find(session);
  return open == open_.end() ? nullptr : &open->second;
}

}  // namespace meteor_media
