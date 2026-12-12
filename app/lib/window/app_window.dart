import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:nativeapi/nativeapi.dart' show DisplayManager;
import 'package:window_manager/window_manager.dart';

import '../api/diagnostics.dart';
import '../api/events.dart';
import '../logic/pending_save.dart';
import '../src/rust/api/native.dart' as native;
import '../src/rust/api/window.dart' as rust;
import '../ui/feedback/toast.dart';
import 'process_exit.dart';
import 'tray.dart';

const Size defaultWindowSize = Size(1280, 720);
const Size minimumWindowSize = Size(1180, 680);

/// The saved size always comes back. The saved position only does when it is on a
/// display: Wayland cannot report a window position (it reads as 0,0, which a top
/// panel puts outside the work area), so a position that fails the check must not
/// cost the user their size. Without a usable position the size is kept to the first
/// work area, so a window saved on a display that is gone cannot open off-screen.
({Size size, Offset? position})? restoredWindow({
  required rust.WindowState? saved,
  required double scale,
  required List<Rect> workAreas,
}) {
  if (saved == null || scale <= 0) {
    return null;
  }
  var size = Size(
    math.max(saved.width / scale, minimumWindowSize.width),
    math.max(saved.height / scale, minimumWindowSize.height),
  );
  final position = Offset(saved.x / scale, saved.y / scale);
  final containing = workAreas
      .where((area) => area.contains(position + const Offset(48, 16)))
      .firstOrNull;
  final visible = containing != null;
  if (containing != null) {
    final desktop = workAreas.reduce((a, b) => a.expandToInclude(b));
    const tolerance = 16.0;
    if (desktop.inflate(tolerance).contains(position) &&
        desktop.inflate(tolerance).contains((position & size).bottomRight)) {
      return (size: size, position: position);
    }
    // A window saved on a larger display (or before the taskbar moved) must still fit this one,
    // or its title bar and caption buttons end up off-screen.
    size = fitToArea(size, containing);
    final fitted = Offset(
      position.dx.clamp(
        containing.left,
        math.max(containing.left, containing.right - size.width),
      ),
      position.dy.clamp(
        containing.top,
        math.max(containing.top, containing.bottom - size.height),
      ),
    );
    return (size: size, position: fitted);
  }
  if (!visible && workAreas.isNotEmpty) {
    final area = workAreas.first;
    size = Size(
      math.max(math.min(size.width, area.width), minimumWindowSize.width),
      math.max(math.min(size.height, area.height), minimumWindowSize.height),
    );
  }
  return (size: size, position: visible ? position : null);
}

/// Caps [size] to [area], but never below the minimum window size.
Size fitToArea(Size size, Rect? area) {
  if (area == null) return size;
  return Size(
    math.max(math.min(size.width, area.width), minimumWindowSize.width),
    math.max(math.min(size.height, area.height), minimumWindowSize.height),
  );
}

/// What is saved and restored for a window. On Linux the size is the content size: a window that
/// is not mapped yet knows nothing about its title bar and shadow, so a saved frame size came back
/// that much taller on every launch with OS decorations (about 37px, #352). The position stays
/// the frame's corner, which is what the native side moves.
Rect windowGeometry(Window window) {
  if (!Platform.isLinux) return window.bounds.toRect();
  final position = window.position;
  final size = window.contentSize;
  return Rect.fromLTWH(position.x, position.y, size.width, size.height);
}

void setWindowGeometry(Window window, Rect rect) {
  if (!Platform.isLinux) {
    window.bounds = rect.toNative();
    return;
  }
  window.position = rect.topLeft.toNative();
  window.contentSize = rect.size.toNative();
}

void setWindowSize(Window window, Size size) {
  if (Platform.isLinux) {
    window.contentSize = size.toNative();
  } else {
    window.setSize(size.toNative(), false);
  }
}

rust.WindowState windowStateFrom({
  required Rect bounds,
  required bool maximized,
  required double scale,
}) {
  return rust.WindowState(
    width: (bounds.width * scale).round(),
    height: (bounds.height * scale).round(),
    x: (bounds.left * scale).round(),
    y: (bounds.top * scale).round(),
    maximized: maximized,
  );
}

const windowCloseChannel = MethodChannel('godothub/window-close');

class AppWindow {
  AppWindow._(this._window, this._scale);

  final Window _window;
  final double _scale;
  Rect? _normalBounds;
  Size? _restoredSize;
  Offset? _restoredPosition;
  Rect? _pendingNormal;
  int _restoreRetries = 0;
  int _positionRetries = 0;
  Timer? _settleTimer;
  Timer? _hardStopTimer;
  bool _closing = false;
  bool _nudging = false;
  bool _nudgePending = false;
  Timer? _saveDebounce;
  int _repaintGeneration = 0;
  static const _repaintInterval = Duration(milliseconds: 100);
  static const _repaintWindow = Duration(seconds: 4);
  DateTime? _repaintUntil;
  bool Function()? keepAliveOnClose;
  bool? startedWithOsDecorations;

  /// False hides the app's content. Nothing sets it any more: hiding it left a transparent
  /// window on screen while the size settled.
  static final ValueNotifier<bool> settled = ValueNotifier(true);

  static AppWindow? _instance;

  static AppWindow get instance => _instance!;

  static AppWindow? get maybeInstance => _instance;

  bool get isMac => Platform.isMacOS;

  static Future<AppWindow> start({
    required String title,
    required bool useOsDecorations,
  }) async {
    final window = WindowManager.instance.getCurrent()!;
    final scale = PlatformDispatcher.instance.views.first.devicePixelRatio;
    final app = AppWindow._(window, scale)
      ..startedWithOsDecorations = useOsDecorations;
    _instance = app;

    window.title = title;
    window.minimumSize = minimumWindowSize.toNative();
    if (Platform.isMacOS || !useOsDecorations) {
      window.titleBarStyle = TitleBarStyle.hidden;
    }
    if (!Platform.isMacOS && !useOsDecorations) {
      window.isWindowControlButtonsVisible = false;
    }

    final saved = await rust.loadWindowState();
    // The primary display first: a saved window that is on no display is kept to the first one.
    final primaryArea = DisplayManager.instance.getPrimary()?.workArea.toRect();
    final workAreas = [
      ?primaryArea,
      ...DisplayManager.instance
          .getAll()
          .map((display) => display.workArea.toRect())
          .where((r) => r != primaryArea),
    ];
    final restored = restoredWindow(
      saved: saved,
      scale: scale,
      workAreas: workAreas,
    );
    final position = restored?.position;
    if (restored != null && position != null) {
      setWindowGeometry(window, position & restored.size);
    } else {
      // The default height can be taller than a 150% DPI work area, which would centre the
      // title bar above the top of the screen.
      setWindowSize(
        window,
        fitToArea(restored?.size ?? defaultWindowSize, primaryArea),
      );
      window.center();
    }
    if (restored == null && Platform.isLinux) {
      // Nothing saved: the default size gets held too, or the shadow gutter and the
      // window manager leave it larger than asked, and that size is then saved.
      app._holdRestoredSize(fitToArea(defaultWindowSize, primaryArea));
    }
    if (restored != null && !(saved?.maximized ?? false)) {
      app._holdRestoredSize(restored.size, position: restored.position);
    }
    app._normalBounds = windowGeometry(window);
    if (Platform.isLinux) {
      Diagnostics.record(
        'window',
        'start scale=$scale session=${Platform.environment['XDG_SESSION_TYPE']} osDecorations=$useOsDecorations '
            'saved=${saved == null ? 'none' : '${saved.width}x${saved.height}@${saved.x},${saved.y}${saved.maximized ? ' maximized' : ''}'} '
            'restored=${restored == null ? 'none' : '${restored.size} ${restored.position}'}',
      );
    }
    if (saved?.maximized ?? false) {
      if (Platform.isLinux && restored != null) {
        // The size and position set before the window is mapped are not what the window
        // has when it is un-maximized (with OS decorations it came back 37px taller each
        // time). Keep the saved normal bounds as they are and apply them on un-maximize.
        final normal =
            (restored.position ?? app._normalBounds!.topLeft) & restored.size;
        app._normalBounds = normal;
        app._pendingNormal = restored.position == null ? null : normal;
      }
      window.maximize();
    }

    window.addListener(app._onWindowEvent);
    AppEvents.of(AppEventKind.secondInstance).listen(app._onSecondInstance);
    AppEvents.of(AppEventKind.showMainWindow).listen((_) => app.showAndFocus());
    AppEvents.of(AppEventKind.hideMainWindow).listen((_) => app.hide());
    AppEvents.of(AppEventKind.exitApp).listen((_) => app.quit());
    windowCloseChannel.setMethodCallHandler((call) async {
      if (call.method == 'close') await app.requestClose();
    });

    SchedulerBinding.instance.addPostFrameCallback((_) {
      window.show();
      window.focus();
      app._reassertRestoredSize();
      app._startSettleClock();
    });
    return app;
  }

  /// On Linux the compositor and the window's shadow gutter resize a window again
  /// after it is mapped, so the restored size does not stick (#352). Until the size
  /// has stopped changing, put the restored size back whenever it was changed. The
  /// position gets the same treatment: the window manager places a window by its own
  /// rules when it maps it, and the position set before that is lost (on X11 the
  /// window came up at 0,0 and that was then saved over the real position).
  void _holdRestoredSize(Size size, {Offset? position}) {
    if (!Platform.isLinux) return;
    _restoredSize = size;
    _restoredPosition = position;
    _positionRetries = 6;
    _restoreRetries = 3;
    // Only a failsafe: the settle clock proper starts once the window is shown, because
    // the compositor resizes it after it maps, however long the app took to start.
    _hardStopTimer = Timer(const Duration(seconds: 10), _releaseRestoredSize);
  }

  void _startSettleClock() {
    if (_restoredSize == null) return;
    _settleTimer?.cancel();
    _hardStopTimer?.cancel();
    _settleTimer = Timer(
      const Duration(milliseconds: 1500),
      _releaseRestoredSize,
    );
    _hardStopTimer = Timer(const Duration(seconds: 3), _releaseRestoredSize);
  }

  void _releaseRestoredSize() {
    _settleTimer?.cancel();
    _hardStopTimer?.cancel();
    _restoredSize = null;
    _restoredPosition = null;
    settled.value = true;
  }

  bool _reassertRestoredSize() {
    final target = _restoredSize;
    if (target == null) return false;
    _settleTimer?.cancel();
    _settleTimer = Timer(
      const Duration(milliseconds: 1200),
      _releaseRestoredSize,
    );
    final bounds = windowGeometry(_window);
    final position = _restoredPosition;
    if (position != null) {
      if ((bounds.left - position.dx).abs() >= 1 ||
          (bounds.top - position.dy).abs() >= 1) {
        // Wayland never reports a position, so there the retries run out and the hold ends.
        if (_positionRetries > 0 &&
            !_window.isMaximized &&
            !_window.isMinimized) {
          _positionRetries--;
          setWindowGeometry(_window, position & target);
          return true;
        }
        _restoredPosition = null;
      }
    }
    final current = bounds.size;
    if ((current.width - target.width).abs() < 1 &&
        (current.height - target.height).abs() < 1) {
      return false;
    }
    if (_restoreRetries > 0 && !_window.isMaximized && !_window.isMinimized) {
      _restoreRetries--;
      setWindowSize(_window, target);
      return true;
    }
    _releaseRestoredSize();
    return false;
  }

  Future<void> _onWindowEvent(WindowEvent event) async {
    switch (event) {
      case WindowResizedEvent() || WindowMovedEvent():
        if (Platform.isLinux && _repaintingAfterShow) {
          SchedulerBinding.instance.scheduleForcedFrame();
        }
        if (_nudging) break;
        if (_reassertRestoredSize()) break;
        if (!_window.isMaximized && !_window.isMinimized) {
          _normalBounds = windowGeometry(_window);
          _saveSoon();
        }
      case WindowRestoredEvent():
        final normal = _pendingNormal;
        if (normal != null && !_window.isMaximized) {
          _pendingNormal = null;
          setWindowGeometry(_window, normal);
        }
      case WindowCloseRequestedEvent():
        event.request.cancel();
        await requestClose();
      default:
        break;
    }
  }

  Future<void> requestClose() async {
    if (_closing) return;
    if (Platform.isMacOS || (keepAliveOnClose?.call() ?? false)) {
      await flushPendingSave().catchError((Object _) {});
      await _saveState();
      hide();
    } else {
      await quit();
    }
  }

  /// The bounds are cached from move and resize events, and on Linux a read taken while
  /// the window was not yet mapped can be 0,0, which then got saved over the real
  /// position. A window that is showing is asked directly; a hidden, minimized or
  /// maximized one keeps its cached normal bounds.
  Rect _boundsToSave() {
    if (Platform.isLinux &&
        _window.isVisible &&
        !_window.isMaximized &&
        !_window.isMinimized) {
      final live = windowGeometry(_window);
      if (live.width > 0 && live.height > 0) return live;
    }
    return _normalBounds ?? windowGeometry(_window);
  }

  /// Geometry is also saved a moment after a move or resize, so a kill, crash or logout does not lose it.
  /// Not while the restored size is still being held, hidden, minimized, maximized or nudged:
  /// those are not the user's own sizes.
  void _saveSoon() {
    if (_closing || _nudging || _restoredSize != null) {
      return;
    }
    if (!_window.isVisible || _window.isMaximized || _window.isMinimized) {
      return;
    }
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 800), () {
      if (_closing || _nudging || _restoredSize != null) return;
      if (!_window.isVisible || _window.isMaximized || _window.isMinimized) {
        return;
      }
      unawaited(_saveState());
    });
  }

  Future<void> _saveState() async {
    final bounds = _boundsToSave();
    try {
      await rust.saveWindowState(
        state: windowStateFrom(
          bounds: bounds,
          maximized: _window.isMaximized,
          scale: _scale,
        ),
      );
    } catch (_) {}
  }

  Future<void> _onSecondInstance(AppEvent event) async {
    final opened = await _open(
      () => rust.openFromArgs(args: event.args ?? const []),
    );
    if (!opened) {
      showAndFocus();
    }
  }

  /// A jump-list or command-line open that fails (an unplugged drive, a missing project) is
  /// shown to the user, with the window brought forward so the message can be seen.
  Future<bool> _open(Future<bool> Function() open) async {
    try {
      return await open();
    } catch (error) {
      showAndFocus();
      ghToasts.reportError(error);
      return true;
    }
  }

  void showAndFocus() {
    final wasHidden = !_window.isVisible;
    if (_window.isMinimized) {
      _window.restore();
    }
    _window.show();
    _window.focus();
    native.setMainWindowVisible(visible: true);
    if (Platform.isLinux) {
      _repaintAfterShow();
      if (wasHidden) _nudgeAfterShow();
    }
  }

  /// Forced frames only drive Dart. A surface that was destroyed with the hidden window can
  /// still miss the first frame, and the window stays an empty rectangle. A real resize makes
  /// the engine present a new frame, so the window is made one pixel wider and put back once
  /// it is mapped. It is skipped when the size is not the user's to change.
  void _nudgeAfterShow() {
    if (_nudgePending) return;
    _nudgePending = true;
    Diagnostics.record('window', 'shown again, visible=${_window.isVisible}');
    // A window that was hidden can map well after show() on Wayland, and until it does the
    // native size is only what was last asked for. The last size seen in a resize event is
    // the one that is put back, so a stale launch size can never overwrite the user's.
    Timer(const Duration(milliseconds: 1200), () {
      _nudgePending = false;
      final base = _normalBounds?.size;
      if (base == null || _closing || _nudging) return;
      if (!_window.isVisible ||
          _window.isMaximized ||
          _window.isMinimized ||
          _window.isFullScreen) {
        return;
      }
      _nudging = true;
      _window.contentSize = Size(base.width + 1, base.height).toNative();
      Timer(const Duration(milliseconds: 150), () {
        if (!_closing) _window.contentSize = base.toNative();
        Timer(const Duration(milliseconds: 350), () {
          _nudging = false;
          if (!_closing &&
              _window.isVisible &&
              !_window.isMaximized &&
              !_window.isMinimized) {
            // Whatever the window really is now, including a resize made meanwhile.
            _normalBounds = windowGeometry(_window);
          }
          SchedulerBinding.instance.scheduleForcedFrame();
        });
      });
    });
  }

  /// On Linux a window that was hidden and is shown again comes back as an empty
  /// transparent rectangle: Flutter has nothing new to draw, so no frame reaches the
  /// freshly mapped surface and it stays blank until the app is restarted. The window
  /// is only mapped some time after `show()` (Wayland waits for a configure), so a
  /// frame is forced right away and again a few times while it maps. A forced frame
  /// is drawn even while Flutter thinks the app is hidden.
  ///
  /// A fixed few frames were not enough: on GNOME Wayland the surface can map well after
  /// 600 ms (Godot is loading and the compositor is busy), so every frame had already been
  /// drawn to nothing. Frames are forced every 100 ms for a few seconds instead, and again
  /// whenever the window reports a resize or restore while that period lasts.
  void _repaintAfterShow() {
    final generation = ++_repaintGeneration;
    _repaintUntil = DateTime.now().add(_repaintWindow);
    void tick() {
      if (generation != _repaintGeneration || _closing) return;
      final until = _repaintUntil;
      if (until == null || DateTime.now().isAfter(until)) return;
      SchedulerBinding.instance.scheduleForcedFrame();
      Timer(_repaintInterval, tick);
    }

    tick();
  }

  bool get _repaintingAfterShow {
    final until = _repaintUntil;
    return until != null && DateTime.now().isBefore(until);
  }

  void hide() {
    _window.hide();
    native.setMainWindowVisible(visible: false);
  }

  Future<void> _prepareExit() async {
    _closing = true;
    _saveDebounce?.cancel();
    await flushPendingSave().catchError((Object _) {});
    await _saveState();
    TrayController.instance?.dispose();
  }

  Future<void> quit() async {
    await _prepareExit();
    endProcess(0);
  }

  Future<void> relaunch() async {
    await native.relaunch(args: const []);
    await _prepareExit();
    endProcess(0);
  }

  Future<void> openLaunchArgs() async {
    await _open(rust.openLaunchArgs);
  }
}
