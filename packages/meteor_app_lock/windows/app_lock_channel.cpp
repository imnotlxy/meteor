#include "app_lock_channel.h"

#include <UserConsentVerifierInterop.h>
#include <flutter/standard_method_codec.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Security.Credentials.UI.h>

#include <string>

namespace meteor_app_lock {

namespace {

constexpr char kChannelName[] = "cc.lxy.meteor/app_lock";

using winrt::Windows::Foundation::AsyncStatus;
using winrt::Windows::Foundation::IAsyncOperation;
using winrt::Windows::Security::Credentials::UI::UserConsentVerificationResult;
using winrt::Windows::Security::Credentials::UI::UserConsentVerifier;
using winrt::Windows::Security::Credentials::UI::
    UserConsentVerifierAvailability;

// The same number in every process, and never one another plugin or the
// runner picked for its own messages.
UINT AnswerMessage() {
  static const UINT message =
      ::RegisterWindowMessageW(L"cc.lxy.meteor.app_lock.answer");
  return message;
}

void Wake(HWND window) {
  ::PostMessageW(window, AnswerMessage(), 0, 0);
}

flutter::EncodableValue Encoded(Answer answer) {
  switch (answer) {
    case Answer::kNoBiometrics:
      return flutter::EncodableValue();
    case Answer::kWindowsHello:
      return flutter::EncodableValue("windowsHello");
    case Answer::kSuccess:
      return flutter::EncodableValue("success");
    case Answer::kCancelled:
      return flutter::EncodableValue("cancelled");
    case Answer::kFailed:
      return flutter::EncodableValue("failed");
    case Answer::kUnavailable:
      return flutter::EncodableValue("unavailable");
  }
  return flutter::EncodableValue();
}

Answer AnswerOf(UserConsentVerificationResult result) {
  switch (result) {
    case UserConsentVerificationResult::Verified:
      return Answer::kSuccess;
    case UserConsentVerificationResult::Canceled:
      return Answer::kCancelled;
    case UserConsentVerificationResult::RetriesExhausted:
    case UserConsentVerificationResult::DeviceBusy:
      return Answer::kFailed;
    default:
      return Answer::kUnavailable;
  }
}

}  // namespace

// static
void AppLockChannel::RegisterWithRegistrar(
    flutter::PluginRegistrarWindows* registrar) {
  registrar->AddPlugin(std::make_unique<AppLockChannel>(registrar));
}

AppLockChannel::AppLockChannel(flutter::PluginRegistrarWindows* registrar)
    : registrar_(registrar) {
  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      registrar->messenger(), kChannelName,
      &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    HandleMethodCall(call, std::move(result));
  });
  window_proc_delegate_ = registrar->RegisterTopLevelWindowProcDelegate(
      [this](HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
        return HandleWindowMessage(window, message, wparam, lparam);
      });
}

AppLockChannel::~AppLockChannel() {
  registrar_->UnregisterTopLevelWindowProcDelegate(window_proc_delegate_);
}

void AppLockChannel::HandleMethodCall(
    const flutter::MethodCall<flutter::EncodableValue>& call,
    std::unique_ptr<Result> result) {
  if (call.method_name() == "biometricKind") {
    CheckAvailability(std::move(result));
  } else if (call.method_name() == "authenticate") {
    std::string reason;
    if (const auto* arguments =
            std::get_if<flutter::EncodableMap>(call.arguments())) {
      const auto found = arguments->find(flutter::EncodableValue("reason"));
      if (found != arguments->end()) {
        if (const auto* text = std::get_if<std::string>(&found->second)) {
          reason = *text;
        }
      }
    }
    Authenticate(reason, std::move(result));
  } else if (call.method_name() == "hideFromAppSwitcher") {
    // Task View shows windows as they are, like the desktop itself.
    result->Success();
  } else {
    result->NotImplemented();
  }
}

void AppLockChannel::CheckAvailability(std::unique_ptr<Result> result) {
  const HWND window = TopLevelWindow();
  if (!window) {
    result->Success(Encoded(Answer::kNoBiometrics));
    return;
  }
  try {
    const auto operation = UserConsentVerifier::CheckAvailabilityAsync();
    const auto request =
        Keep(RequestKind::kAvailability, std::move(result));
    operation.Completed([window, request, answers = answers_](
                            const auto& finished, AsyncStatus status) {
      auto answer = Answer::kNoBiometrics;
      if (status == AsyncStatus::Completed &&
          finished.GetResults() == UserConsentVerifierAvailability::Available) {
        answer = Answer::kWindowsHello;
      }
      answers->Complete(request, RequestKind::kAvailability, answer);
      Wake(window);
    });
  } catch (const winrt::hresult_error&) {
    if (result) {
      result->Success(Encoded(Answer::kNoBiometrics));
    }
  }
}

void AppLockChannel::Authenticate(const std::string& reason,
                                  std::unique_ptr<Result> result) {
  const HWND window = TopLevelWindow();
  if (!window) {
    result->Success(Encoded(Answer::kUnavailable));
    return;
  }
  try {
    // The plain RequestVerificationAsync has no window to put its dialog
    // over in a desktop app, and opens it behind the app.
    const auto interop = winrt::get_activation_factory<
        UserConsentVerifier, IUserConsentVerifierInterop>();
    const winrt::hstring message = winrt::to_hstring(reason);
    IAsyncOperation<UserConsentVerificationResult> operation;
    winrt::check_hresult(interop->RequestVerificationForWindowAsync(
        window, static_cast<HSTRING>(winrt::get_abi(message)),
        winrt::guid_of<IAsyncOperation<UserConsentVerificationResult>>(),
        winrt::put_abi(operation)));
    const auto request =
        Keep(RequestKind::kAuthentication, std::move(result));
    operation.Completed([window, request, answers = answers_](
                            const auto& finished, AsyncStatus status) {
      const auto answer = status == AsyncStatus::Completed
                              ? AnswerOf(finished.GetResults())
                              : Answer::kFailed;
      answers->Complete(request, RequestKind::kAuthentication, answer);
      Wake(window);
    });
  } catch (const winrt::hresult_error&) {
    if (result) {
      result->Success(Encoded(Answer::kUnavailable));
    }
  }
}

AnswerQueue::Request AppLockChannel::Keep(RequestKind kind,
                                          std::unique_ptr<Result> result) {
  const auto request = answers_->Begin(kind);
  waiting_[request] = std::move(result);
  return request;
}

std::optional<LRESULT> AppLockChannel::HandleWindowMessage(HWND window,
                                                           UINT message,
                                                           WPARAM wparam,
                                                           LPARAM lparam) {
  if (message != AnswerMessage()) {
    return std::nullopt;
  }
  for (const auto& [request, answer] : answers_->TakeCompleted()) {
    const auto found = waiting_.find(request);
    if (found == waiting_.end()) {
      continue;
    }
    const auto result = std::move(found->second);
    waiting_.erase(found);
    result->Success(Encoded(answer));
  }
  return 0;
}

HWND AppLockChannel::TopLevelWindow() const {
  auto* view = registrar_->GetView();
  return view ? ::GetAncestor(view->GetNativeWindow(), GA_ROOT) : nullptr;
}

}  // namespace meteor_app_lock
