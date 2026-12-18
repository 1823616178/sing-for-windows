#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <shobjidl.h>
#include <windows.h>

#include "flutter_window.h"
#include "utils.h"

namespace {
// Share one account owner across installed and portable editions in this
// Windows session. A second launch brings back the existing tray window.
constexpr wchar_t kInstanceName[] = L"Local\\dev.chengliu.Chengliu.Desktop";
constexpr wchar_t kWindowMarker[] = L"dev.chengliu.Chengliu.MainWindow";

BOOL CALLBACK ActivateExistingWindow(HWND hwnd, LPARAM) {
  if (!::GetPropW(hwnd, kWindowMarker)) {
    return TRUE;
  }
  ::ShowWindowAsync(hwnd, ::IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
  ::SetForegroundWindow(hwnd);
  return FALSE;
}
}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Keep the first handle alive for the lifetime of this process, including
  // Flutter teardown. Windows releases it automatically on an abnormal exit.
  HANDLE instance_lock = ::CreateMutexW(nullptr, FALSE, kInstanceName);
  if (!instance_lock) {
    return EXIT_FAILURE;
  }
  if (::GetLastError() == ERROR_ALREADY_EXISTS) {
    ::CloseHandle(instance_lock);
    ::EnumWindows(ActivateExistingWindow, 0);
    return EXIT_SUCCESS;
  }

  // Match the MSI shortcut System.AppUserModel.ID for clean taskbar pinning/grouping.
  ::SetCurrentProcessExplicitAppUserModelID(L"dev.chengliu.Chengliu");

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  const HRESULT com = ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1080, 740);
  int exit_code = EXIT_FAILURE;
  if (window.Create(L"\x6F84\x6D41", origin, size)) {
    ::SetPropW(window.GetHandle(), kWindowMarker, window.GetHandle());
    window.SetQuitOnClose(true);

    ::MSG msg;
    BOOL status;
    while ((status = ::GetMessage(&msg, nullptr, 0, 0)) > 0) {
      ::TranslateMessage(&msg);
      ::DispatchMessage(&msg);
    }
    if (status == 0) {
      exit_code = EXIT_SUCCESS;
    }
  }

  // window_manager posts WM_QUIT without destroying the HWND. Run OnDestroy
  // while the derived window and the COM apartment are both still alive.
  if (window.GetHandle()) {
    ::ShowWindow(window.GetHandle(), SW_HIDE);
  }
  window.Destroy();
  if (SUCCEEDED(com)) {
    ::CoUninitialize();
  }
  return exit_code;
}
