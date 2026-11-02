#include "system_links.h"

#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <cctype>

namespace {

constexpr char kChannelName[] = "cc.lxy.meteor/system_links";

bool StartsWithIgnoringCase(const std::string& text,
                            const std::string& prefix) {
  return text.size() >= prefix.size() &&
         std::equal(prefix.begin(), prefix.end(), text.begin(),
                    [](char a, char b) {
                      return std::tolower(static_cast<unsigned char>(a)) ==
                             std::tolower(static_cast<unsigned char>(b));
                    });
}

// Dart decides whether a URL names something in Matrix; this only keeps
// options and file paths out.
bool IsLinkArgument(const std::string& argument) {
  return StartsWithIgnoringCase(argument, "matrix:") ||
         StartsWithIgnoringCase(argument, "https:") ||
         StartsWithIgnoringCase(argument, "http:");
}

}  // namespace

SystemLinks::SystemLinks() = default;

SystemLinks::~SystemLinks() = default;

void SystemLinks::Attach(flutter::BinaryMessenger* messenger) {
  is_dart_listening_ = false;
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, kChannelName, &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        if (call.method_name() != "listen") {
          result->NotImplemented();
          return;
        }
        is_dart_listening_ = true;
        if (pending_link_) {
          result->Success(flutter::EncodableValue(*pending_link_));
          pending_link_.reset();
        } else {
          result->Success();
        }
      });
}

void SystemLinks::Detach() {
  channel_ = nullptr;
  is_dart_listening_ = false;
}

void SystemLinks::ReceiveArguments(const std::vector<std::string>& arguments) {
  auto link = std::find_if(arguments.rbegin(), arguments.rend(), IsLinkArgument);
  if (link != arguments.rend()) {
    Deliver(*link);
  }
}

void SystemLinks::Deliver(const std::string& link) {
  if (!channel_ || !is_dart_listening_) {
    pending_link_ = link;
    return;
  }
  channel_->InvokeMethod("open", std::make_unique<flutter::EncodableValue>(link));
}
