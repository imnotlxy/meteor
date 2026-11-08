#include "toast_history.h"

#include <flutter/standard_method_codec.h>
#include <winrt/Windows.Data.Xml.Dom.h>
#include <winrt/Windows.Foundation.Collections.h>
#include <winrt/Windows.UI.Notifications.h>

#include <string>

namespace {

constexpr char kChannelName[] = "cc.lxy.meteor/toast_history";

using winrt::Windows::UI::Notifications::ToastNotificationManager;

// The history of a packaged app; one without package identity has none
// Windows tells it of, as the plugin does not take its toasts back either.
flutter::EncodableList Delivered() {
  flutter::EncodableList toasts;
  try {
    for (const auto& toast : ToastNotificationManager::History().GetHistory()) {
      flutter::EncodableMap entry;
      entry[flutter::EncodableValue("tag")] =
          flutter::EncodableValue(winrt::to_string(toast.Tag()));
      const auto launch =
          toast.Content().DocumentElement().GetAttribute(L"launch");
      entry[flutter::EncodableValue("launch")] =
          launch.empty() ? flutter::EncodableValue()
                         : flutter::EncodableValue(winrt::to_string(launch));
      toasts.emplace_back(std::move(entry));
    }
  } catch (const winrt::hresult_error&) {
    return flutter::EncodableList();
  }
  return toasts;
}

}  // namespace

void ToastHistory::Attach(flutter::BinaryMessenger* messenger) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, kChannelName, &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [](const flutter::MethodCall<flutter::EncodableValue>& call,
         std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
             result) {
        if (call.method_name() == "delivered") {
          result->Success(flutter::EncodableValue(Delivered()));
        } else {
          result->NotImplemented();
        }
      });
}

void ToastHistory::Detach() {
  if (channel_) {
    channel_->SetMethodCallHandler(nullptr);
  }
  channel_.reset();
}
