#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <stdio.h>
#include <stdlib.h>

#include <cwchar>
#include <string>

#include "flutter_window.h"
#include "utils.h"
#include "app_links/app_links_plugin_c_api.h"
// #include <protocol_handler_windows/protocol_handler_windows_plugin_c_api.h>

namespace {

// A launch that dies before the window exists leaves nothing behind: no window, no message, and
// nothing for the user to report. Every step of the startup writes one line here first, so a
// silent exit always leaves a trail, and a failed step puts a message on screen instead of
// returning quietly.
std::wstring StartupLogPath()
{
  wchar_t *buffer = nullptr;
  size_t length = 0;
  std::wstring path;
  if (_wdupenv_s(&buffer, &length, L"LOCALAPPDATA") == 0 && buffer != nullptr)
  {
    path = buffer;
    free(buffer);
  }
  if (path.empty())
  {
    wchar_t module[MAX_PATH] = {0};
    ::GetModuleFileNameW(nullptr, module, MAX_PATH);
    path = module;
    const size_t slash = path.find_last_of(L"\\/");
    if (slash != std::wstring::npos)
    {
      path = path.substr(0, slash);
    }
  }
  ::CreateDirectoryW(path.c_str(), nullptr);
  path += L"\\KaserVPN";
  ::CreateDirectoryW(path.c_str(), nullptr);
  path += L"\\startup.log";
  return path;
}

void StartupLog(const std::wstring &message)
{
  const std::wstring path = StartupLogPath();
  HANDLE file = ::CreateFileW(path.c_str(), FILE_APPEND_DATA, FILE_SHARE_READ, nullptr,
                              OPEN_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE)
  {
    return;
  }

  SYSTEMTIME now;
  ::GetLocalTime(&now);
  wchar_t line[2048] = {0};
  int written = _snwprintf_s(line, _countof(line), _TRUNCATE,
                             L"%04d-%02d-%02d %02d:%02d:%02d  %s\r\n", now.wYear, now.wMonth,
                             now.wDay, now.wHour, now.wMinute, now.wSecond, message.c_str());
  if (written > 0)
  {
    DWORD bytes = 0;
    ::WriteFile(file, line, static_cast<DWORD>(written) * sizeof(wchar_t), &bytes, nullptr);
  }
  ::CloseHandle(file);
}

void StartupFailed(const std::wstring &message)
{
  const std::wstring log = StartupLogPath();
  StartupLog(L"FAILED: " + message);
  const std::wstring text = message + L"\n\nKaser VPN could not start. Details were written to:\n" +
                            log + L"\n\nSend that file to support.";
  ::MessageBoxW(nullptr, text.c_str(), L"Kaser VPN could not start", MB_OK | MB_ICONERROR);
}

}  // namespace

bool SendAppLinkToInstance(const std::wstring &title)
{
  // Find our exact window
  HWND hwnd = ::FindWindow(L"FLUTTER_RUNNER_WIN32_WINDOW", title.c_str());

  if (hwnd)
  {
    // Dispatch new link to current window
    SendAppLink(hwnd);

    // (Optional) Restore our window to front in same state
    WINDOWPLACEMENT place = {sizeof(WINDOWPLACEMENT)};
    GetWindowPlacement(hwnd, &place);

    switch (place.showCmd)
    {
    case SW_SHOWMAXIMIZED:
      ShowWindow(hwnd, SW_SHOWMAXIMIZED);
      break;
    case SW_SHOWMINIMIZED:
      ShowWindow(hwnd, SW_RESTORE);
      break;
    default:
      ShowWindow(hwnd, SW_NORMAL);
      break;
    }

    SetWindowPos(0, HWND_TOP, 0, 0, 0, 0, SWP_SHOWWINDOW | SWP_NOSIZE | SWP_NOMOVE);
    SetForegroundWindow(hwnd);
    // END (Optional) Restore

    // Window has been found, don't create another one.
    return true;
  }

  return false;
}

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command)
{
  StartupLog(L"wWinMain entered");

  // A launch at login (the Run key, the Startup folder shortcut or the MSIX startup task) can
  // find a copy that another of those entries already started. Showing that copy's window, as a
  // second launch by hand does, would undo a silent start, so this one just leaves.
  if (wcsstr(command_line, L"--autostart") != nullptr &&
      ::FindWindow(L"FLUTTER_RUNNER_WIN32_WINDOW", L"Kaser VPN") != nullptr)
  {
    StartupLog(L"autostart launch found a running copy, leaving");
    return EXIT_SUCCESS;
  }

  // Replace "example" with the generated title found as parameter of `window.Create` in this file.
  // You may ignore the result if you need to create another window.
  if (SendAppLinkToInstance(L"Kaser VPN"))
  {
    StartupLog(L"app link sent to a running copy, leaving");
    return EXIT_SUCCESS;
  }

  // The error has to be read straight after CreateMutex: anything in between (FindWindow, a
  // message box) overwrites it and the single-instance branch never runs.
  HANDLE hMutexInstance = CreateMutex(NULL, TRUE, L"KaserVpnMutex");
  const DWORD mutexError = GetLastError();
  StartupLog(L"mutex created, error " + std::to_wstring(mutexError));

  if (mutexError == ERROR_ALREADY_EXISTS)
  {
    HWND handle = FindWindowA(NULL, "Kaser VPN");
    if (handle != nullptr)
    {
      WINDOWPLACEMENT place = {sizeof(WINDOWPLACEMENT)};
      GetWindowPlacement(handle, &place);
      ShowWindow(handle, SW_NORMAL);
      StartupLog(L"another copy is running, showed its window");
      return EXIT_SUCCESS;
    }
    StartupLog(L"another copy holds the mutex but has no window yet");
    ::MessageBoxW(nullptr,
                  L"Kaser VPN is already starting. If no window appears after a minute, end "
                  L"KaserVPN.exe in Task Manager and open it again.",
                  L"Kaser VPN", MB_OK | MB_ICONINFORMATION);
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent())
  {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  // Explicit paths instead of DartProject(L"data"): the ICU table ships as
  // data\icudtl.bin (not .dat), because antivirus sandboxes feed every *.dat in
  // an archive to rundll32 and trip "DLL with spoofed extension" rules.
  flutter::DartProject project(L"data\\flutter_assets", L"data\\icudtl.bin",
                               L"data\\app.so");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  StartupLog(L"creating the window");
  if (!window.Create(L"Kaser VPN", origin, size))
  {
    StartupFailed(L"The app could not create its window (Windows error " +
                  std::to_wstring(::GetLastError()) +
                  L"). The files next to the app may be incomplete, or another program may be "
                  L"blocking it.");
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);
  StartupLog(L"window created");

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0))
  {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  StartupLog(L"message loop ended");
  ::CoUninitialize();
  ReleaseMutex(hMutexInstance);
  return EXIT_SUCCESS;
}
