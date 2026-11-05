#include "taskbar_badge.h"

#include <flutter/standard_method_codec.h>

#include <algorithm>

// GDI+ expects the min and max macros that NOMINMAX turns off.
using std::max;
using std::min;
#include <gdiplus.h>

namespace {

constexpr char kChannelName[] = "cc.lxy.meteor/taskbar_badge";

const Gdiplus::Color kBadgeColor(255, 211, 47, 47);
const Gdiplus::Color kLabelColor(255, 255, 255, 255);

// Of the icon's width, what the label may take up inside the round badge.
constexpr float kLabelWidthShare = 0.86f;
constexpr float kLabelHeightShare = 0.72f;

std::wstring WideFromUtf8(const std::string& text) {
  if (text.empty()) {
    return std::wstring();
  }
  const int size = ::MultiByteToWideChar(
      CP_UTF8, 0, text.data(), static_cast<int>(text.size()), nullptr, 0);
  std::wstring wide(size, L'\0');
  ::MultiByteToWideChar(CP_UTF8, 0, text.data(), static_cast<int>(text.size()),
                        wide.data(), size);
  return wide;
}

std::string StringArgument(const flutter::EncodableMap& arguments,
                           const char* name) {
  const auto entry = arguments.find(flutter::EncodableValue(name));
  if (entry == arguments.end()) {
    return std::string();
  }
  const auto* value = std::get_if<std::string>(&entry->second);
  return value ? *value : std::string();
}

// Returns null if GDI+ could not make the icon; the caller owns the result.
HICON DrawBadge(const std::wstring& label, int size) {
  Gdiplus::Bitmap bitmap(size, size, PixelFormat32bppARGB);
  Gdiplus::Graphics graphics(&bitmap);
  graphics.SetSmoothingMode(Gdiplus::SmoothingModeAntiAlias);
  graphics.SetTextRenderingHint(Gdiplus::TextRenderingHintAntiAlias);

  const Gdiplus::SolidBrush badge_brush(kBadgeColor);
  graphics.FillEllipse(&badge_brush, 0, 0, size, size);

  Gdiplus::StringFormat format(Gdiplus::StringFormat::GenericTypographic());
  format.SetAlignment(Gdiplus::StringAlignmentCenter);
  format.SetLineAlignment(Gdiplus::StringAlignmentCenter);
  format.SetFormatFlags(format.GetFormatFlags() |
                        Gdiplus::StringFormatFlagsNoWrap);

  const Gdiplus::FontFamily family(L"Segoe UI");
  const float full_size = size * kLabelHeightShare;
  const Gdiplus::Font full_font(&family, full_size, Gdiplus::FontStyleBold,
                                Gdiplus::UnitPixel);
  Gdiplus::RectF measured;
  graphics.MeasureString(label.c_str(), -1, &full_font, Gdiplus::PointF(0, 0),
                         &format, &measured);
  const float widest = size * kLabelWidthShare;
  const float fitting_size =
      measured.Width > widest ? full_size * widest / measured.Width : full_size;
  const Gdiplus::Font font(&family, fitting_size, Gdiplus::FontStyleBold,
                           Gdiplus::UnitPixel);

  const Gdiplus::SolidBrush label_brush(kLabelColor);
  const Gdiplus::RectF area(0, 0, static_cast<float>(size),
                            static_cast<float>(size));
  graphics.DrawString(label.c_str(), -1, &font, area, &format, &label_brush);

  HICON icon = nullptr;
  bitmap.GetHICON(&icon);
  return icon;
}

}  // namespace

TaskbarBadge::TaskbarBadge()
    : taskbar_button_created_message_(
          ::RegisterWindowMessage(L"TaskbarButtonCreated")) {}

TaskbarBadge::~TaskbarBadge() = default;

void TaskbarBadge::Attach(flutter::BinaryMessenger* messenger, HWND window) {
  window_ = window;
  Gdiplus::GdiplusStartupInput startup_input;
  Gdiplus::GdiplusStartup(&gdiplus_token_, &startup_input, nullptr);

  channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      messenger, kChannelName, &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>>
                 result) {
        const auto* arguments =
            std::get_if<flutter::EncodableMap>(call.arguments());
        if (call.method_name() != "show" || !arguments) {
          result->NotImplemented();
          return;
        }
        label_ = WideFromUtf8(StringArgument(*arguments, "label"));
        description_ = WideFromUtf8(StringArgument(*arguments, "description"));
        Apply();
        result->Success();
      });
}

void TaskbarBadge::Detach() {
  channel_ = nullptr;
  taskbar_ = nullptr;
  window_ = nullptr;
  if (gdiplus_token_) {
    Gdiplus::GdiplusShutdown(gdiplus_token_);
    gdiplus_token_ = 0;
  }
}

void TaskbarBadge::OnWindowMessage(UINT message) {
  if (!window_) {
    return;
  }
  if (message == taskbar_button_created_message_) {
    taskbar_ = nullptr;
    Microsoft::WRL::ComPtr<ITaskbarList3> taskbar;
    if (SUCCEEDED(::CoCreateInstance(CLSID_TaskbarList, nullptr,
                                     CLSCTX_INPROC_SERVER,
                                     IID_PPV_ARGS(&taskbar))) &&
        SUCCEEDED(taskbar->HrInit())) {
      taskbar_ = taskbar;
      Apply();
    }
  } else if (message == WM_DPICHANGED) {
    Apply();
  }
}

void TaskbarBadge::Apply() {
  if (!taskbar_) {
    return;
  }
  if (label_.empty()) {
    taskbar_->SetOverlayIcon(window_, nullptr, nullptr);
    return;
  }
  const int size =
      ::GetSystemMetricsForDpi(SM_CXSMICON, ::GetDpiForWindow(window_));
  HICON icon = DrawBadge(label_, size);
  if (icon) {
    taskbar_->SetOverlayIcon(window_, icon, description_.c_str());
    ::DestroyIcon(icon);
  }
}
