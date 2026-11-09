#ifndef METEOR_MEDIA_VIDEO_METADATA_H_
#define METEOR_MEDIA_VIDEO_METADATA_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/plugin_registrar_windows.h>
#include <windows.h>

#include <memory>

namespace meteor_media {

struct ReplyTarget;

// Reads a video's displayed size, length and a JPEG still frame for sending,
// with Media Foundation, for the `cc.lxy.meteor/video_metadata` channel. Each
// read runs on its own thread and its reply is posted back to a message-only
// window, because Flutter replies must be sent from the platform thread.
// Reads that finish after the plugin is gone are dropped unanswered.
class VideoMetadataPlugin : public flutter::Plugin {
 public:
  static void RegisterWithRegistrar(flutter::PluginRegistrarWindows* registrar);

  explicit VideoMetadataPlugin(flutter::BinaryMessenger* messenger);
  ~VideoMetadataPlugin() override;

  VideoMetadataPlugin(const VideoMetadataPlugin&) = delete;
  VideoMetadataPlugin& operator=(const VideoMetadataPlugin&) = delete;

 private:
  static LRESULT CALLBACK ReplyWindowProc(HWND window, UINT message,
                                          WPARAM wparam, LPARAM lparam);

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  HWND reply_window_ = nullptr;
  std::shared_ptr<ReplyTarget> reply_target_;
};

}  // namespace meteor_media

#endif  // METEOR_MEDIA_VIDEO_METADATA_H_
