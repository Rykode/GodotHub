import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../../i18n/i18n.dart';

enum GhToastType { success, error, info }

@immutable
class GhToastAction {
  const GhToastAction({required this.label, required this.onClick});

  final String label;
  final VoidCallback onClick;
}

@immutable
class GhToastItem {
  const GhToastItem({required this.id, required this.type, required this.message, this.action});

  final int id;
  final GhToastType type;
  final String message;
  final GhToastAction? action;
}

typedef GhToastListener = void Function(List<GhToastItem> toasts);

class GhToastStore {
  GhToastStore({this.minResumeMs = defaultMinResumeMs});

  static const defaultTtlMs = 4000;
  static const errorTtlMs = 6000;
  static const maxVisible = 4;
  static const defaultMinResumeMs = 1500;

  /// A paused toast stays up at least this long after the pointer leaves, so it is not gone the moment it is released.
  final int minResumeMs;

  int _nextId = 1;
  List<GhToastItem> _toasts = const [];
  final Set<GhToastListener> _listeners = {};
  final Map<int, Timer> _timers = {};
  final Map<int, int> _remainingMs = {};
  final Map<int, Stopwatch> _running = {};

  List<GhToastItem> get toasts => _toasts;

  void _emit() {
    for (final listener in _listeners.toList()) {
      listener(_toasts);
    }
  }

  int pushToast(GhToastType type, String message, {int ttlMs = defaultTtlMs, GhToastAction? action}) {
    final id = _nextId++;
    _toasts = [..._toasts, GhToastItem(id: id, type: type, message: message, action: action)];
    while (_toasts.length > maxVisible) {
      _forget(_toasts.first.id);
      _toasts = _toasts.sublist(1);
    }
    _emit();
    _remainingMs[id] = ttlMs;
    _arm(id);
    return id;
  }

  void _arm(int id) {
    final remaining = _remainingMs[id] ?? 0;
    _running[id] = Stopwatch()..start();
    _timers[id] = Timer(Duration(milliseconds: remaining), () {
      _forget(id);
      _toasts = _toasts.where((t) => t.id != id).toList();
      _emit();
    });
  }

  void _forget(int id) {
    _timers.remove(id)?.cancel();
    _running.remove(id);
    _remainingMs.remove(id);
  }

  /// Stops the countdown while the pointer or focus is on a toast.
  void pauseToast(int id) {
    final timer = _timers.remove(id);
    final watch = _running.remove(id);
    if (timer == null || watch == null) {
      return;
    }
    timer.cancel();
    _remainingMs[id] = (_remainingMs[id] ?? 0) - watch.elapsedMilliseconds;
  }

  void resumeToast(int id) {
    if (_timers.containsKey(id) || !_remainingMs.containsKey(id)) {
      return;
    }
    _remainingMs[id] = math.max(_remainingMs[id]!, minResumeMs);
    _arm(id);
  }

  void reportError(Object? error) {
    debugPrint('$error');
    final message = switch (error) {
      String value => value,
      Exception() || Error() => _errorMessage(error),
      _ => '',
    };
    pushToast(GhToastType.error, message.isNotEmpty ? message : ghTr('app_error_title'), ttlMs: errorTtlMs);
  }

  String _errorMessage(Object? error) {
    final text = error.toString();
    const prefix = 'Exception: ';
    return text.startsWith(prefix) ? text.substring(prefix.length) : text;
  }

  void dismissToast(int id) {
    _forget(id);
    _toasts = _toasts.where((t) => t.id != id).toList();
    _emit();
  }

  VoidCallback subscribe(GhToastListener listener) {
    _listeners.add(listener);
    listener(_toasts);
    return () => _listeners.remove(listener);
  }

  void clear() {
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
    _running.clear();
    _remainingMs.clear();
    _toasts = const [];
    _emit();
  }
}

final GhToastStore ghToasts = GhToastStore();

int pushToast(GhToastType type, String message, {int ttlMs = GhToastStore.defaultTtlMs, GhToastAction? action}) =>
    ghToasts.pushToast(type, message, ttlMs: ttlMs, action: action);

void reportError(Object? error) => ghToasts.reportError(error);

void dismissToast(int id) => ghToasts.dismissToast(id);

void pauseToast(int id) => ghToasts.pauseToast(id);

void resumeToast(int id) => ghToasts.resumeToast(id);

VoidCallback subscribeToasts(GhToastListener listener) => ghToasts.subscribe(listener);
