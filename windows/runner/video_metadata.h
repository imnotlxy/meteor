#ifndef RUNNER_VIDEO_METADATA_H_
#define RUNNER_VIDEO_METADATA_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>

// Reads a video's displayed size, length and a JPEG still frame for sending,
// with Media Foundation, for the `meteor/video_metadata` channel. Each read
// runs on its own thread and its reply is posted back to |window|, because
// Flutter replies must be sent from the platform thread.
class VideoMetadataChannel {
 public:
  static constexpr UINT kReadFinishedMessage = WM_APP + 0x4d;

  VideoMetadataChannel(flutter::BinaryMessenger* messenger, HWND window);

  // Takes the read |lparam| carries, if |message| is a finished read, and
  // replies to it unless the engine it came from is gone.
  static bool HandleReadFinished(UINT message, LPARAM lparam,
                                 bool engine_running);

 private:
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  HWND window_;
};

#endif  // RUNNER_VIDEO_METADATA_H_
