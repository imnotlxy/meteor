#include "single_instance.h"

#include <sddl.h>
#include <shlobj.h>

#include <cwctype>
#include <string_view>

#include "forwarded_arguments.h"

namespace {

// Tags WM_COPYDATA messages from a later launch, so other senders' data is
// not mistaken for arguments.
constexpr ULONG_PTR kForwardedArgumentsTag = 0x4d455445;

constexpr wchar_t kNamespaceAlias[] = L"cc.lxy.meteor";
constexpr wchar_t kSessionMutexName[] = L"cc.lxy.meteor\\session";
constexpr wchar_t kReadyEventName[] = L"cc.lxy.meteor\\ready";
constexpr wchar_t kWindowMappingName[] = L"cc.lxy.meteor\\window";

// The system's own threshold for calling a window hung. With
// SMTO_NOTIMEOUTIFNOTHUNG the timeout only applies once the receiver is hung,
// so a busy but responsive instance is never cut short.
constexpr UINT kHungWindowTimeoutMs = 5000;

// Applies the same rules as path_provider_windows, which picks the directory
// Dart stores the session and crypto store in.
std::wstring SanitizedDirectoryName(std::wstring name) {
  for (wchar_t& character : name) {
    if (std::wstring_view(L"<>:\"/\\|?*").find(character) !=
        std::wstring_view::npos) {
      character = L'_';
    }
  }
  while (!name.empty() && std::iswspace(name.back())) {
    name.pop_back();
  }
  while (!name.empty() && name.back() == L'.') {
    name.pop_back();
  }
  if (name.size() > 255) {
    name.resize(255);
  }
  return name;
}

std::wstring VersionString(const std::vector<BYTE>& version_info,
                           const wchar_t* key) {
  for (const wchar_t* block : {L"040904e4", L"040904b0"}) {
    const std::wstring query =
        std::wstring(L"\\StringFileInfo\\") + block + L"\\" + key;
    wchar_t* value = nullptr;
    UINT length = 0;
    if (::VerQueryValueW(version_info.data(), query.c_str(),
                         reinterpret_cast<void**>(&value), &length) &&
        length > 0) {
      return value;
    }
  }
  return std::wstring();
}

// Mirrors getApplicationSupportDirectory() of path_provider_windows: the
// roaming application data folder, then the company and product names from
// the VERSIONINFO resource.
std::wstring ApplicationSupportDirectory() {
  wchar_t* roaming_app_data = nullptr;
  if (FAILED(::SHGetKnownFolderPath(FOLDERID_RoamingAppData, KF_FLAG_DEFAULT,
                                    nullptr, &roaming_app_data))) {
    return std::wstring();
  }
  std::wstring directory(roaming_app_data);
  ::CoTaskMemFree(roaming_app_data);

  wchar_t module_path[MAX_PATH + 1] = {};
  if (::GetModuleFileNameW(nullptr, module_path, MAX_PATH) == 0) {
    return std::wstring();
  }
  std::vector<BYTE> version_info;
  DWORD unused = 0;
  const DWORD version_info_size =
      ::GetFileVersionInfoSizeW(module_path, &unused);
  if (version_info_size != 0) {
    version_info.resize(version_info_size);
    if (!::GetFileVersionInfoW(module_path, 0, version_info_size,
                               version_info.data())) {
      version_info.clear();
    }
  }
  std::wstring company_name;
  std::wstring product_name;
  if (!version_info.empty()) {
    company_name =
        SanitizedDirectoryName(VersionString(version_info, L"CompanyName"));
    product_name =
        SanitizedDirectoryName(VersionString(version_info, L"ProductName"));
  }
  if (product_name.empty()) {
    std::wstring_view file_name(module_path);
    file_name = file_name.substr(file_name.find_last_of(L"\\/") + 1);
    product_name = file_name.substr(0, file_name.find_last_of(L'.'));
  }

  if (!company_name.empty()) {
    directory += L"\\" + company_name;
  }
  return directory + L"\\" + product_name;
}

std::vector<BYTE> CurrentTokenUser() {
  std::vector<BYTE> token_user;
  HANDLE token = nullptr;
  if (!::OpenProcessToken(::GetCurrentProcess(), TOKEN_QUERY, &token)) {
    return token_user;
  }
  DWORD size = 0;
  ::GetTokenInformation(token, TokenUser, nullptr, 0, &size);
  token_user.resize(size);
  if (size == 0 || !::GetTokenInformation(token, TokenUser, token_user.data(),
                                          size, &size)) {
    token_user.clear();
  }
  ::CloseHandle(token);
  return token_user;
}

}  // namespace

SingleInstance::SingleInstance() = default;

SingleInstance::~SingleInstance() {
  Retract();
  if (published_window_) {
    ::UnmapViewOfFile(published_window_);
  }
  // Before the session mutex is released, so a later launch that gets the
  // mutex without it being abandoned always finds the lock free.
  if (lock_file_ != INVALID_HANDLE_VALUE) {
    if (locked_) {
      OVERLAPPED range{};
      ::UnlockFileEx(lock_file_, 0, 1, 0, &range);
    }
    ::CloseHandle(lock_file_);
  }
  if (holds_session_mutex_) {
    ::ReleaseMutex(session_mutex_);
  }
  for (HANDLE handle : {window_mapping_, ready_event_, session_mutex_}) {
    if (handle) {
      ::CloseHandle(handle);
    }
  }
  if (namespace_) {
    ::ClosePrivateNamespace(namespace_, 0);
  }
  if (boundary_) {
    ::DeleteBoundaryDescriptor(boundary_);
  }
}

SingleInstance::Outcome SingleInstance::Acquire(
    const std::vector<std::string>& arguments) {
  if (!OpenLockFile()) {
    return Outcome::kLockUnavailable;
  }

  bool previous_holder_died = false;
  if (OpenSessionChannel()) {
    const HANDLE handles[] = {session_mutex_, ready_event_};
    bool waiting = true;
    while (waiting) {
      // The mutex comes first, so an instance that exited or crashed with the
      // ready event still set is taken over rather than forwarded to.
      switch (::WaitForMultipleObjects(2, handles, FALSE, INFINITE)) {
        case WAIT_ABANDONED_0:
          previous_holder_died = true;
          [[fallthrough]];
        case WAIT_OBJECT_0:
          holds_session_mutex_ = true;
          waiting = false;
          break;
        case WAIT_OBJECT_0 + 1:
          if (Forward(arguments) != ForwardResult::kWindowGone) {
            return Outcome::kAlreadyRunning;
          }
          break;
        default:
          // Without the channel only activation is lost; the lock below
          // still decides.
          waiting = false;
          break;
      }
    }
  }
  Retract();

  switch (TryLock(false)) {
    case LockResult::kLocked:
      return Outcome::kAcquired;
    case LockResult::kFailed:
      return Outcome::kLockUnavailable;
    case LockResult::kBusy:
      break;
  }
  if (!holds_session_mutex_) {
    return Outcome::kAlreadyRunning;
  }
  if (previous_holder_died) {
    // A process that exits without running destructors abandons the mutex
    // before the system closes its lock file, so the lock is about to be
    // freed.
    return TryLock(true) == LockResult::kLocked ? Outcome::kAcquired
                                                : Outcome::kLockUnavailable;
  }
  // Every holder in this session with a working channel owns the session
  // mutex, which this process now has.
  return Outcome::kRunningElsewhere;
}

void SingleInstance::Publish(HWND window) {
  if (!locked_ || !holds_session_mutex_ || !published_window_) {
    return;
  }
  *published_window_ = {window, ::GetCurrentProcessId()};
  ::SetEvent(ready_event_);
}

void SingleInstance::Retract() {
  if (!holds_session_mutex_ || !published_window_) {
    return;
  }
  ::ResetEvent(ready_event_);
  *published_window_ = {};
}

bool SingleInstance::DecodeArguments(const COPYDATASTRUCT& data,
                                     std::vector<std::string>* arguments) {
  if (data.dwData != kForwardedArgumentsTag) {
    arguments->clear();
    return false;
  }
  return DecodeForwardedArguments(data.lpData, data.cbData, arguments);
}

bool SingleInstance::OpenLockFile() {
  const std::wstring directory = ApplicationSupportDirectory();
  if (directory.empty()) {
    return false;
  }
  const int created = ::SHCreateDirectoryExW(nullptr, directory.c_str(),
                                             nullptr);
  if (created != ERROR_SUCCESS && created != ERROR_ALREADY_EXISTS &&
      created != ERROR_FILE_EXISTS) {
    return false;
  }
  // Shared access, so that other programs opening the file, such as backup
  // or antivirus tools, never pass for a running instance; the byte range
  // lock alone excludes.
  lock_file_ = ::CreateFileW(
      (directory + L"\\instance.lock").c_str(), GENERIC_READ | GENERIC_WRITE,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
      OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  return lock_file_ != INVALID_HANDLE_VALUE;
}

SingleInstance::LockResult SingleInstance::TryLock(bool wait) {
  OVERLAPPED range{};
  const DWORD flags =
      LOCKFILE_EXCLUSIVE_LOCK | (wait ? 0 : LOCKFILE_FAIL_IMMEDIATELY);
  if (::LockFileEx(lock_file_, flags, 0, 1, 0, &range)) {
    locked_ = true;
    return LockResult::kLocked;
  }
  return ::GetLastError() == ERROR_LOCK_VIOLATION ? LockResult::kBusy
                                                  : LockResult::kFailed;
}

bool SingleInstance::OpenSessionChannel() {
  std::vector<BYTE> token_user = CurrentTokenUser();
  DWORD session_id = 0;
  if (token_user.empty() ||
      !::ProcessIdToSessionId(::GetCurrentProcessId(), &session_id)) {
    return false;
  }
  PSID user = reinterpret_cast<TOKEN_USER*>(token_user.data())->User.Sid;

  // Window handles mean nothing in another session, so the session ID is
  // part of the boundary. The user SID makes the namespace only creatable by
  // processes of this user, and the DACL keeps anyone else from opening it.
  const std::wstring boundary_name =
      L"cc.lxy.meteor." + std::to_wstring(session_id);
  boundary_ = ::CreateBoundaryDescriptorW(boundary_name.c_str(), 0);
  if (!boundary_ || !::AddSIDToBoundaryDescriptor(&boundary_, user)) {
    return false;
  }
  wchar_t* user_string = nullptr;
  if (!::ConvertSidToStringSidW(user, &user_string)) {
    return false;
  }
  const std::wstring sddl = std::wstring(L"D:P(A;;GA;;;") + user_string + L")";
  ::LocalFree(user_string);
  PSECURITY_DESCRIPTOR descriptor = nullptr;
  if (!::ConvertStringSecurityDescriptorToSecurityDescriptorW(
          sddl.c_str(), SDDL_REVISION_1, &descriptor, nullptr)) {
    return false;
  }
  SECURITY_ATTRIBUTES attributes{sizeof(attributes), descriptor, FALSE};

  // Opening can miss a namespace whose last holder just closed it; creating
  // it again then succeeds.
  while (!namespace_) {
    namespace_ =
        ::CreatePrivateNamespaceW(&attributes, boundary_, kNamespaceAlias);
    if (namespace_ || ::GetLastError() != ERROR_ALREADY_EXISTS) {
      break;
    }
    namespace_ = ::OpenPrivateNamespaceW(boundary_, kNamespaceAlias);
    const DWORD error = ::GetLastError();
    if (!namespace_ && error != ERROR_PATH_NOT_FOUND &&
        error != ERROR_FILE_NOT_FOUND) {
      break;
    }
  }
  if (namespace_) {
    session_mutex_ = ::CreateMutexW(&attributes, FALSE, kSessionMutexName);
    ready_event_ = ::CreateEventW(&attributes, TRUE, FALSE, kReadyEventName);
    window_mapping_ = ::CreateFileMappingW(
        INVALID_HANDLE_VALUE, &attributes, PAGE_READWRITE, 0,
        sizeof(PublishedWindow), kWindowMappingName);
  }
  ::LocalFree(descriptor);
  if (!session_mutex_ || !ready_event_ || !window_mapping_) {
    return false;
  }
  published_window_ = static_cast<PublishedWindow*>(::MapViewOfFile(
      window_mapping_, FILE_MAP_ALL_ACCESS, 0, 0, sizeof(PublishedWindow)));
  return published_window_ != nullptr;
}

SingleInstance::ForwardResult SingleInstance::Forward(
    const std::vector<std::string>& arguments) {
  const PublishedWindow published = *published_window_;
  DWORD process_id = 0;
  if (!published.window ||
      !::GetWindowThreadProcessId(published.window, &process_id) ||
      process_id != published.process_id) {
    return ForwardResult::kWindowGone;
  }

  // Windows only lets the process the user just started take the foreground;
  // pass that right on so the running instance can raise its own window.
  ::AllowSetForegroundWindow(process_id);

  std::string payload = EncodeForwardedArguments(arguments);
  COPYDATASTRUCT data{};
  data.dwData = kForwardedArgumentsTag;
  data.cbData = static_cast<DWORD>(payload.size());
  data.lpData = payload.data();
  // Waiting for the reply rather than posting keeps this process, and with it
  // the foreground right, alive until the window has been raised.
  DWORD_PTR reply = 0;
  if (::SendMessageTimeoutW(
          published.window, WM_COPYDATA, 0, reinterpret_cast<LPARAM>(&data),
          SMTO_ABORTIFHUNG | SMTO_NOTIMEOUTIFNOTHUNG | SMTO_ERRORONEXIT,
          kHungWindowTimeoutMs, &reply)) {
    return ForwardResult::kDelivered;
  }
  // A window that is still there but hung, or refused the message because it
  // runs elevated, still belongs to a live instance.
  return ::IsWindow(published.window) ? ForwardResult::kUnreachable
                                      : ForwardResult::kWindowGone;
}
