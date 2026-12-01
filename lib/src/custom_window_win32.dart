import 'package:ffi/ffi.dart';
import 'package:flutter/widgets.dart';
import 'package:win32/win32.dart';

import 'custom_window.dart';
import 'win32_extra.dart';
import 'package:flutter/src/widgets/_window_win32.dart' hide HWND;

import 'dart:ffi' hide Size;

import 'win32_util.dart';
import 'widgets.dart' show WindowTrafficLightInactiveConfigration;

// Undocumented messages the theme engine uses to draw the legacy caption /
// frame directly, bypassing WM_NCPAINT. Suppressed on Windows 10 only, where
// otherwise the (buggy) legacy title bar shows on basic DWM rendering (VMs,
// RDP). Windows 11 paints the frame correctly and needs none of this.
const _wmNCUahDrawCaption = 0x00AE;
const _wmNCUahDrawFrame = 0x00AF;

// Windows 11 is build 22000+. The only version-specific tweak: on Windows 10
// the client rect must keep a 1px non-client strip at the top, otherwise a
// white line shows there; on Windows 11 the top can reach the window edge.
// Everything else (frame inset for native shadow/resize, WM_NCACTIVATE, the
// DwmExtendFrameIntoClientArea shadow margin) is identical on both, matching
// what production libraries like window_manager do.
final bool _isWindows11 = () {
  final osvi = calloc<OSVERSIONINFO>()
    ..ref.dwOSVersionInfoSize = sizeOf<OSVERSIONINFO>();
  try {
    RtlGetVersion(osvi);
    return osvi.ref.dwBuildNumber >= 22000;
  } finally {
    calloc.free(osvi);
  }
}();

class SubclassState {
  bool needRearmMouseTracker = false;
}

final _subclassState = <int, SubclassState>{};

int _subclassProc(
  Pointer hwnd,
  int msg,
  int wparam,
  int lparam,
  int idSubclass,
  int refData,
) {
  final state = _subclassState.putIfAbsent(hwnd.address, () => SubclassState());
  if (msg == WM_DESTROY) {
    _subclassState.remove(hwnd.address);
  }
  if (msg == WM_MOUSELEAVE) {
    HWND parentWindow = GetAncestor(HWND(hwnd), GA_ROOT);
    if (parentWindow.isNotNull) {
      final cursorPos = malloc<POINT>();
      GetCursorPos(cursorPos);
      final cursorPosLparam = makeLParam(cursorPos.ref.x, cursorPos.ref.y);
      free(cursorPos);
      final parentHitTest = SendMessage(
        parentWindow,
        WM_NCHITTEST,
        WPARAM(0),
        LPARAM(cursorPosLparam),
      ).value;
      if (parentHitTest == HTMAXBUTTON || parentHitTest == HTCAPTION) {
        state.needRearmMouseTracker = true;
        return 0;
      }
    }
  } else if (msg == WM_NCHITTEST) {
    // NCHITTEST needs to cooperate with parent (top level) window.
    HWND parentWindow = GetAncestor(HWND(hwnd), GA_ROOT);
    if (parentWindow.isNotNull) {
      final parentResult = SendMessage(
        parentWindow,
        msg,
        WPARAM(wparam),
        LPARAM(lparam),
      ).value;
      if (parentResult == HTCLIENT) {
        return HTCLIENT;
      } else {
        return HTTRANSPARENT;
      }
    } else {
      return HTCLIENT;
    }
  } else if (msg == WM_MOUSEMOVE) {
    if (state.needRearmMouseTracker) {
      final trackMouseEvent = malloc<TRACKMOUSEEVENT>();
      trackMouseEvent.ref.cbSize = sizeOf<TRACKMOUSEEVENT>();
      trackMouseEvent.ref.hwndTrack = HWND(hwnd);
      trackMouseEvent.ref.dwFlags = TME_LEAVE;
      TrackMouseEvent(trackMouseEvent);
      malloc.free(trackMouseEvent);
      state.needRearmMouseTracker = false;
    }
  }
  return DefSubclassProc(HWND(hwnd), msg, WPARAM(wparam), LPARAM(lparam));
}

class CustomWindowWin32 extends CustomWindow {
  CustomWindowWin32(this.controller, {required this.onClose}) {
    controller.addWindowsMessageHandler(handleWindowsMessage);
    _makeWindowUndecorated(_hwnd);
    _flutterView = _findFlutterView();
    SetWindowSubclass(
      _flutterView,
      Pointer.fromFunction<SUBCLASSPROC>(_subclassProc, 0),
      0,
      0,
    );
  }

  final VoidCallback onClose;

  late final HWND _flutterView;

  HWND _findFlutterView() {
    final className = "FlutterView".toNativeUtf16();
    final child = FindWindowEx(_hwnd, null, PCWSTR(className), null);
    free(className);
    if (child.value.isNull) {
      throw Exception('Could not find FlutterView child window');
    }
    return child.value;
  }

  final WindowControllerWin32 controller;

  HWND get _hwnd => HWND(controller.windowHandle);

  static final int Function(Pointer<Void>) _getDpiForWindow =
      DynamicLibrary.process().lookupFunction<
        Uint32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('FlutterDesktopGetDpiForHWND');

  static void _makeWindowUndecorated(HWND hwnd) {
    SetWindowLongPtr(
      hwnd,
      GWL_STYLE,
      WS_THICKFRAME |
          WS_CAPTION |
          WS_SYSMENU |
          WS_MAXIMIZEBOX |
          WS_MINIMIZEBOX |
          WS_OVERLAPPED,
    );
    SetWindowPos(
      hwnd,
      null,
      0,
      0,
      0,
      0,
      SWP_FRAMECHANGED |
          SWP_NOMOVE |
          SWP_NOSIZE |
          SWP_NOZORDER |
          SWP_NOACTIVATE,
    );

    // Restore the native drop shadow. A 1px top margin is enough to re-enable
    // it and stays hidden behind opaque content. A negative ("sheet of
    // glass") margin must NOT be used: it bleeds the glass into the client
    // and causes artifacts. Windows 10 only: Windows 11 keeps a real
    // non-client frame (see WM_NCCALCSIZE), so DWM already draws the shadow.
    if (!_isWindows11) {
      final margins = malloc<MARGINS>();
      margins.ref.cxLeftWidth = 0;
      margins.ref.cxRightWidth = 0;
      margins.ref.cyTopHeight = 1;
      margins.ref.cyBottomHeight = 0;
      DwmExtendFrameIntoClientArea(hwnd, margins);
      malloc.free(margins);
    }
  }

  final _dragExcludeRects = <BuildContext, Rect>{};
  final _maximizeButtonRects = <BuildContext, Rect>{};

  @override
  void setDragExcludeRectForElement(BuildContext element, Rect? rect) {
    if (rect == null) {
      _dragExcludeRects.remove(element);
    } else {
      _dragExcludeRects[element] = rect;
    }
  }

  @override
  void setDraggableRectForElement(BuildContext element, Rect? rect) {}

  @override
  void setMaximizeButtonFrame(BuildContext element, Rect? rect) {
    if (rect == null) {
      _maximizeButtonRects.remove(element);
    } else {
      _maximizeButtonRects[element] = rect;
    }
  }

  @override
  Size getTrafficLightSize() {
    return Size.zero;
  }

  @override
  void setTrafficLightConfiguration(
    Offset offset,
    Brightness? brightness,
    WindowTrafficLightInactiveConfigration? inactiveConfigration,
  ) {}

  @override
  void requestClose() {
    PostMessage(_hwnd, WM_CLOSE, WPARAM(0), LPARAM(0));
  }

  bool _trackingMouseLeave = false;

  int? handleWindowsMessage(
    HWND windowHandle,
    int message,
    int wParam,
    int lParam,
  ) {
    switch (message) {
      case WM_DESTROY:
        onClose();
        break;
      case WM_ERASEBKGND:
        return 0;
      case WM_SIZE:
        // This would cause Flutter relayout with a very small size.
        if (wParam == SIZE_MINIMIZED) return 0;
        break;
      case WM_NCACTIVATE:
        // Don't let the default handling draw the (legacy) caption over the
        // client area when activation changes. Returning 1 keeps the window
        // looking active without painting a title bar.
        return 1;
      case WM_NCPAINT:
        // Windows 10 only: suppress legacy caption painting (DWM still draws
        // the frame edge and shadow). On Windows 11 the frame paints fine.
        if (!_isWindows11) return 0;
        break;
      case _wmNCUahDrawCaption:
      case _wmNCUahDrawFrame:
        // Windows 10 only: suppress the theme engine's direct caption / frame
        // painting that bypasses WM_NCPAINT.
        if (!_isWindows11) return 0;
        break;
      case WM_NCCALCSIZE:
        // Windows 11: keep a real (but invisible) non-client frame by
        // insetting the client on left/right/bottom, so DWM draws the native
        // shadow and resizes those edges. Windows 10 would paint a visible
        // border on that frame (the caption suppression leaves it unpainted),
        // so the whole window becomes client area instead; the shadow is
        // restored via DwmExtendFrameIntoClientArea and resizing via
        // WM_NCHITTEST. When maximized, both inset so the offscreen frame
        // doesn't clip content.
        if (wParam != 1) return 0;
        final dpi = _getDpiForWindow(windowHandle.cast());
        final padding = GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi).value;
        final borderLR =
            GetSystemMetricsForDpi(SM_CXFRAME, dpi).value + padding;
        final borderTB =
            GetSystemMetricsForDpi(SM_CYFRAME, dpi).value + padding;
        final rect = Pointer<NCCALCSIZE_PARAMS>.fromAddress(lParam).ref.rgrc[0];
        if (IsZoomed(_hwnd)) {
          rect.top += borderTB;
          rect.left += borderLR;
          rect.right -= borderLR;
          rect.bottom -= borderTB;
        } else if (_isWindows11) {
          rect.left += borderLR;
          rect.right -= borderLR;
          rect.bottom -= borderTB;
        }
        // Windows 10 windowed: rect left untouched (full client area).
        return 0;
      case WM_NCHITTEST:
        final (xPos, yPos) = splitLParam(lParam);
        final (xClient, yClient) = screenToClient(_hwnd, xPos, yPos);

        double scale = _getDpiForWindow(windowHandle.cast()) / 96.0;
        double x = xClient / scale;
        double y = yClient / scale;

        final rect = malloc<RECT>();
        GetClientRect(_hwnd, rect);
        final width = (rect.ref.right - rect.ref.left) / scale;
        final height = (rect.ref.bottom - rect.ref.top) / scale;
        malloc.free(rect);

        // Windows 11 keeps a real frame, so the system resizes sides/bottom
        // natively and only the top edge needs an in-client grip. Windows 10
        // is full client area, so every edge relies on this in-client zone
        // (~8px, the native resize border width). No resize when maximized.
        final edgeSize = _isWindows11 ? 1 : 8;
        final topEdgeSize = _isWindows11 ? 3 : 8;

        if (_maximizeButtonRects.values.any((r) => r.contains(Offset(x, y)))) {
          return HTMAXBUTTON;
        }

        if (!IsZoomed(_hwnd)) {
          if (y < topEdgeSize) {
            if (x < topEdgeSize) {
              return HTTOPLEFT;
            } else if (x > width - topEdgeSize) {
              return HTTOPRIGHT;
            } else {
              return HTTOP;
            }
          } else if (y > height - edgeSize) {
            if (x < edgeSize) {
              return HTBOTTOMLEFT;
            } else if (x > width - edgeSize) {
              return HTBOTTOMRIGHT;
            } else {
              return HTBOTTOM;
            }
          } else if (x < edgeSize) {
            return HTLEFT;
          } else if (x > width - edgeSize) {
            return HTRIGHT;
          }
        }

        for (final excludeRect in _dragExcludeRects.values) {
          if (excludeRect.contains(Offset(x, y))) {
            return HTCLIENT;
          }
        }
        return HTCLIENT;
      case WM_NCMOUSEMOVE:
        if (wParam == HTMAXBUTTON || wParam == HTCAPTION) {
          final (x, y) = splitLParam(lParam);
          final (flutterX, flutterY) = screenToClient(_flutterView, x, y);

          SendMessage(
            _flutterView,
            WM_MOUSEMOVE,
            WPARAM(0),
            LPARAM(makeLParam(flutterX, flutterY)),
          );

          if (!_trackingMouseLeave) {
            final trackMouseEvent = malloc<TRACKMOUSEEVENT>();
            trackMouseEvent.ref.cbSize = sizeOf<TRACKMOUSEEVENT>();
            trackMouseEvent.ref.hwndTrack = _hwnd;
            trackMouseEvent.ref.dwFlags = TME_LEAVE | TME_NONCLIENT;
            TrackMouseEvent(trackMouseEvent);
            malloc.free(trackMouseEvent);
            _trackingMouseLeave = true;
          }
          return 0;
        }
      case WM_NCLBUTTONDOWN:
        if (wParam == HTMAXBUTTON) {
          final (x, y) = splitLParam(lParam);
          final (flutterX, flutterY) = screenToClient(_flutterView, x, y);
          SendMessage(
            _flutterView,
            WM_LBUTTONDOWN,
            WPARAM(0),
            LPARAM(makeLParam(flutterX, flutterY)),
          );
          return 0;
        }
        return null;
      case WM_NCLBUTTONUP:
        if (wParam == HTMAXBUTTON) {
          final (x, y) = splitLParam(lParam);
          final (flutterX, flutterY) = screenToClient(_flutterView, x, y);
          SendMessage(
            _flutterView,
            WM_LBUTTONUP,
            WPARAM(0),
            LPARAM(makeLParam(flutterX, flutterY)),
          );
          return 0;
        }
        return null;
      case WM_NCMOUSELEAVE:
        _trackingMouseLeave = false;
        final cursorPos = malloc<POINT>();
        GetCursorPos(cursorPos);
        final cursorPosLparam = makeLParam(cursorPos.ref.x, cursorPos.ref.y);
        free(cursorPos);
        final flutterHitTest = SendMessage(
          _flutterView,
          WM_NCHITTEST,
          WPARAM(0),
          LPARAM(cursorPosLparam),
        ).value;
        if (flutterHitTest != HTCLIENT) {
          SendMessage(_flutterView, WM_MOUSELEAVE, WPARAM(0), LPARAM(0));
        }
        return 0;
    }
    return null;
  }

  @override
  bool windowNeedsCustomBorder() {
    return false;
  }

  @override
  bool windowNeedsMoveDragDetector() {
    return true;
  }

  @override
  void setCustomBorderShadowWidth(
    double top,
    double left,
    double bottom,
    double right,
  ) {}

  @override
  void startWindowMoveDrag(Offset globalPosition) {
    ReleaseCapture();
    SendMessage(_hwnd, WM_NCLBUTTONDOWN, WPARAM(HTCAPTION), LPARAM(0));
  }

  @override
  void startWindowResizeDrag(Offset globalPosition, WindowEdge edge) {}

  @override
  bool titlebarNeedsDoubleClickDetector() {
    return true;
  }
}
