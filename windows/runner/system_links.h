#ifndef RUNNER_SYSTEM_LINKS_H_
#define RUNNER_SYSTEM_LINKS_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <memory>
#include <optional>
#include <string>
#include <vector>

// Passes the Matrix links Meteor is launched with, or that later launches
// forward with WM_COPYDATA, to Dart on the `cc.lxy.meteor/system_links`
// channel. Until Dart listens, only the latest link is kept.
class SystemLinks {
 public:
  SystemLinks();
  ~SystemLinks();

  SystemLinks(const SystemLinks&) = delete;
  SystemLinks& operator=(const SystemLinks&) = delete;

  void Attach(flutter::BinaryMessenger* messenger);
  void Detach();

  // Takes the link, if any, from a launch's arguments, excluding the binary
  // name.
  void ReceiveArguments(const std::vector<std::string>& arguments);

 private:
  void Deliver(const std::string& link);

  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> channel_;
  bool is_dart_listening_ = false;
  std::optional<std::string> pending_link_;
};

#endif  // RUNNER_SYSTEM_LINKS_H_
