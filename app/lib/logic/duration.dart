import 'tr_fallback.dart';

String formatDuration(int ms) {
  final totalSeconds = ms < 0 ? 0 : ms ~/ 1000;
  final hours = totalSeconds ~/ 3600;
  final minutes = (totalSeconds % 3600) ~/ 60;
  final seconds = totalSeconds % 60;
  final h = trOr('dashboard:unit_h', 'h');
  final m = trOr('dashboard:unit_m', 'm');
  final s = trOr('dashboard:unit_s', 's');
  if (hours > 0) return '$hours$h $minutes$m';
  if (minutes > 0) return '$minutes$m $seconds$s';
  return '$seconds$s';
}
