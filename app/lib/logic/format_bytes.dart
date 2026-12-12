import 'tr_fallback.dart';

String _unit(String key) => trOr('dashboard:unit_$key', key.toUpperCase());

String formatBytes(num bytes) {
  if (!bytes.isFinite || bytes <= 0) return '0 ${_unit('mb')}';
  const mb = 1024 * 1024;
  const gb = 1024 * mb;
  // Promote when the rounded value would read as 1024.0 of the smaller unit.
  if (bytes < mb && (bytes / 1024).toStringAsFixed(1) != '1024.0') return '${(bytes / 1024).toStringAsFixed(1)} ${_unit('kb')}';
  if (bytes < gb && (bytes / mb).toStringAsFixed(1) != '1024.0') return '${(bytes / mb).toStringAsFixed(1)} ${_unit('mb')}';
  if (bytes < mb) return '1.0 ${_unit('mb')}';
  if (bytes < gb) return '1.00 ${_unit('gb')}';
  return '${(bytes / gb).toStringAsFixed(2)} ${_unit('gb')}';
}

String formatBigBytes(BigInt bytes) => formatBytes(bytes.toDouble());
