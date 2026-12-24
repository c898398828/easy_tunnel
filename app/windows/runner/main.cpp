#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>
#include <cstdint>
#include <memory>
#include <string>

#include "flutter_window.h"
#include "utils.h"

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  wchar_t executable_path[32768];
  const DWORD path_length =
      ::GetModuleFileNameW(nullptr, executable_path, 32768);
  if (path_length == 0 || path_length >= 32768) {
    return EXIT_FAILURE;
  }
  ::CharLowerBuffW(executable_path, path_length);
  std::uint64_t instance_hash = 14695981039346656037ULL;
  for (DWORD path_index = 0; path_index < path_length; ++path_index) {
    instance_hash ^= static_cast<std::uint64_t>(executable_path[path_index]);
    instance_hash *= 1099511628211ULL;
  }
  const std::wstring mutex_name =
      L"Local\\EasyTunnel." + std::to_wstring(instance_hash);
  const HANDLE mutex_handle = ::CreateMutexW(nullptr, FALSE, mutex_name.c_str());
  const DWORD mutex_error = ::GetLastError();
  std::unique_ptr<void, decltype(&::CloseHandle)> instance_mutex(
      mutex_handle, &::CloseHandle);
  if (!instance_mutex) {
    return EXIT_FAILURE;
  }
  if (mutex_error == ERROR_ALREADY_EXISTS) {
    const wchar_t* window_titles[] = {L"Easy Tunnel", L"easy_tunnel"};
    for (const wchar_t* window_title : window_titles) {
      HWND existing_window = nullptr;
      while ((existing_window = ::FindWindowExW(
                  nullptr, existing_window, nullptr, window_title)) != nullptr) {
        DWORD owner_pid = 0;
        ::GetWindowThreadProcessId(existing_window, &owner_pid);
        std::unique_ptr<void, decltype(&::CloseHandle)> owner_process(
            ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, owner_pid),
            &::CloseHandle);
        if (!owner_process) {
          continue;
        }
        wchar_t owner_path[32768];
        DWORD owner_length = 32768;
        if (!::QueryFullProcessImageNameW(owner_process.get(), 0, owner_path,
                                         &owner_length)) {
          continue;
        }
        if (::CompareStringOrdinal(executable_path, -1, owner_path, -1, TRUE) ==
            CSTR_EQUAL) {
          ::ShowWindow(existing_window, SW_RESTORE);
          ::SetForegroundWindow(existing_window);
          return EXIT_SUCCESS;
        }
      }
    }
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(L"easy_tunnel", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
