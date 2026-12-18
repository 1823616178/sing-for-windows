#include "flutter_window.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>
#include <shellapi.h>

#include <optional>

#include "flutter/generated_plugin_registrant.h"

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());
  flutter::MethodChannel<flutter::EncodableValue> notifications(
      flutter_controller_->engine()->messenger(), "chengliu/notifications",
      &flutter::StandardMethodCodec::GetInstance());
  notifications.SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() != "notifyTunReconnect") {
      result->NotImplemented();
      return;
    }
    // Match tray_manager's existing icon and callback. Clicking a reminder
    // only opens the window, so an old notification cannot start a session.
    NOTIFYICONDATAW info{};
    info.cbSize = sizeof(info);
    info.hWnd = GetHandle();
    info.uID = 1;
    info.uFlags = NIF_INFO;
    info.dwInfoFlags = NIIF_INFO;
    wcscpy_s(info.szInfoTitle, L"澄流 · TUN 已断开");
    wcscpy_s(info.szInfo, L"内核异常退出。点击返回澄流，确认重连后再授权。");
    if (Shell_NotifyIconW(NIM_MODIFY, &info)) {
      result->Success();
    } else {
      result->Error("notify_failed", "Unable to show tray reminder");
    }
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  // Destroying the child HWND synchronously sends WM_PARENTNOTIFY back to
  // this window. Clear the pointer before the controller releases its view.
  flutter_controller_.reset();
  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_USER + 1 && wparam == 1 && lparam == NIN_BALLOONUSERCLICK) {
    ShowWindow(hwnd, SW_RESTORE);
    SetForegroundWindow(hwnd);
    return 0;
  }
  if (!flutter_controller_) {
    return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
  }
  // Give Flutter, including plugins, an opportunity to handle window messages.
  std::optional<LRESULT> result =
      flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                    lparam);
  if (result) {
    return *result;
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
