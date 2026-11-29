import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

class WinSingleInstance {
  WinSingleInstance._();

  static const _mutexName = r'Local\MoneyFly_SingleInstance';
  static const _errorAlreadyExists = 183; // ERROR_ALREADY_EXISTS

  static bool get _enabled =>
      Platform.isWindows && !Platform.environment.containsKey('FLUTTER_TEST');

  static bool ensure() {
    if (!_enabled) return false;
    try {
      final name = _mutexName.toNativeUtf16();
      // 句柄不 CloseHandle：进程生命周期内持有命名 mutex（进程退出时系统
      // 自动释放，不会残留"假锁"）；Dart FFI 指针无自动回收，安全。
      final h = _Kernel32.createMutexW(nullptr, 0, name);
      malloc.free(name);
      if (h == nullptr) return false; // 创建失败不拦截，避免误判
      final err = _Kernel32.getLastError();
      if (err == _errorAlreadyExists) {
        _activateExistingWindow();
        return true;
      }
      return false;
    } catch (_) {
      return false; // FFI 异常时不拦截启动（宁可双开也不误杀）
    }
  }

  static void _activateExistingWindow() {
    try {
      final title = 'MoneyFly'.toNativeUtf16();
      final hwnd = _User32.findWindowW(nullptr, title);
      malloc.free(title);
      if (hwnd == nullptr) return;
      _User32.showWindow(hwnd, 9 /* SW_RESTORE */);
      _User32.setForegroundWindow(hwnd);
    } catch (_) {}
  }
}

final class _Kernel32 {
  _Kernel32._();
  static final DynamicLibrary _lib = DynamicLibrary.open('kernel32.dll');

  static final createMutexW = _lib
      .lookup<
          NativeFunction<Pointer<Void> Function(
              Pointer<Void>, Uint32, Pointer<Utf16>)>>('CreateMutexW')
      .asFunction<Pointer<Void> Function(Pointer<Void>, int, Pointer<Utf16>)>();

  static final getLastError = _lib
      .lookup<NativeFunction<Int32 Function()>>('GetLastError')
      .asFunction<int Function()>();
}

final class _User32 {
  _User32._();
  static final DynamicLibrary _lib = DynamicLibrary.open('user32.dll');

  static final findWindowW = _lib
      .lookup<
          NativeFunction<
              Pointer<Void> Function(Pointer<Utf16>, Pointer<Utf16>)>>(
      'FindWindowW')
      .asFunction<Pointer<Void> Function(Pointer<Utf16>, Pointer<Utf16>)>();

  static final showWindow = _lib
      .lookup<NativeFunction<Int32 Function(Pointer<Void>, Int32)>>(
          'ShowWindow')
      .asFunction<int Function(Pointer<Void>, int)>();

  static final setForegroundWindow = _lib
      .lookup<NativeFunction<Int32 Function(Pointer<Void>)>>(
          'SetForegroundWindow')
      .asFunction<int Function(Pointer<Void>)>();
}
