import 'dart:typed_data';

import 'tr_fallback.dart';

/// What the asset preview needs to know about a file, read from its header bytes (no decoding, no dependency).

enum AssetKind { image, svg, audio, model, other }

const _imageExts = {'png', 'jpg', 'jpeg', 'webp', 'bmp', 'gif'};
const _audioExts = {'wav', 'ogg', 'mp3'};
const _modelExts = {'glb', 'fbx', 'blend', 'dae'};

/// Binary types of a Godot project that git cannot show as text.
const _otherBinaryExts = {
  'ttf',
  'otf',
  'woff',
  'woff2',
  'zip',
  'pck',
  'res',
  'scn',
  'ctex',
  'exe',
  'dll',
  'so',
  'dylib',
  'mp4',
  'webm',
  'ogv',
  'psd',
  'kra',
  'aseprite',
  'ico',
  'icns',
  'tga',
  'exr',
  'hdr',
  'dds',
  'ktx',
};

String _ext(String path) {
  final name = path.split(RegExp(r'[\\/]')).last;
  final dot = name.lastIndexOf('.');
  return dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
}

/// The preview kind of [path], or null when the file is not a known binary asset (it keeps the text diff).
AssetKind? assetKindOf(String path) {
  final ext = _ext(path);
  if (_imageExts.contains(ext)) return AssetKind.image;
  if (ext == 'svg') return AssetKind.svg;
  if (_audioExts.contains(ext)) return AssetKind.audio;
  if (_modelExts.contains(ext)) return AssetKind.model;
  if (_otherBinaryExts.contains(ext)) return AssetKind.other;
  return null;
}

bool isAssetFile(String path) => assetKindOf(path) != null;

/// Pixel size of a png, jpg, gif, bmp or webp, or null when the header is not one of those (or is cut short).
({int width, int height})? readImageSize(Uint8List b) {
  final d = ByteData.sublistView(b);
  bool at(int o, String s) {
    if (o + s.length > b.length) return false;
    for (var i = 0; i < s.length; i++) {
      if (b[o + i] != s.codeUnitAt(i)) return false;
    }
    return true;
  }

  ({int width, int height})? size(int w, int h) => w > 0 && h > 0 ? (width: w, height: h) : null;

  if (b.length >= 24 && b[0] == 0x89 && at(1, 'PNG')) {
    return size(d.getUint32(16), d.getUint32(20));
  }
  if (b.length >= 10 && (at(0, 'GIF87a') || at(0, 'GIF89a'))) {
    return size(d.getUint16(6, Endian.little), d.getUint16(8, Endian.little));
  }
  if (b.length >= 26 && at(0, 'BM')) {
    return size(d.getInt32(18, Endian.little).abs(), d.getInt32(22, Endian.little).abs());
  }
  if (b.length >= 4 && b[0] == 0xFF && b[1] == 0xD8) {
    var o = 2;
    while (o + 4 <= b.length) {
      if (b[o] != 0xFF) {
        o++;
        continue;
      }
      final marker = b[o + 1];
      if (marker == 0xFF) {
        o++;
        continue;
      }
      if (marker == 0xD8 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
        o += 2;
        continue;
      }
      final isSof = marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC;
      if (isSof) {
        if (o + 9 > b.length) return null;
        return size(d.getUint16(o + 7), d.getUint16(o + 5));
      }
      o += 2 + d.getUint16(o + 2);
    }
    return null;
  }
  if (b.length >= 30 && at(0, 'RIFF') && at(8, 'WEBP')) {
    if (at(12, 'VP8X')) {
      final w = 1 + (b[24] | b[25] << 8 | b[26] << 16);
      final h = 1 + (b[27] | b[28] << 8 | b[29] << 16);
      return size(w, h);
    }
    if (at(12, 'VP8L') && b[20] == 0x2F) {
      final bits = b[21] | b[22] << 8 | b[23] << 16 | b[24] << 24;
      return size(1 + (bits & 0x3FFF), 1 + ((bits >> 14) & 0x3FFF));
    }
    if (at(12, 'VP8 ')) {
      return size(d.getUint16(26, Endian.little) & 0x3FFF, d.getUint16(28, Endian.little) & 0x3FFF);
    }
  }
  return null;
}

class AudioInfo {
  const AudioInfo({this.duration, this.sampleRate, this.channels});

  final Duration? duration;
  final int? sampleRate;
  final int? channels;
}

/// Duration (and rate, channels) of a wav or ogg (Vorbis or Opus) from its headers, or null when it cannot be read.
/// mp3 has no reliable header duration, so it gives null.
AudioInfo? readAudioInfo(Uint8List b) {
  final d = ByteData.sublistView(b);
  bool at(int o, String s) {
    if (o + s.length > b.length) return false;
    for (var i = 0; i < s.length; i++) {
      if (b[o + i] != s.codeUnitAt(i)) return false;
    }
    return true;
  }

  if (b.length >= 12 && at(0, 'RIFF') && at(8, 'WAVE')) {
    int? rate;
    int? channels;
    int? byteRate;
    var o = 12;
    while (o + 8 <= b.length) {
      final len = d.getUint32(o + 4, Endian.little);
      final body = o + 8;
      if (at(o, 'fmt ') && body + 16 <= b.length) {
        channels = d.getUint16(body + 2, Endian.little);
        rate = d.getUint32(body + 4, Endian.little);
        byteRate = d.getUint32(body + 8, Endian.little);
      } else if (at(o, 'data')) {
        if (byteRate == null || byteRate == 0) return null;
        // A streamed file can carry 0 or 0xFFFFFFFF as the length: take what is there.
        final remaining = b.length - body;
        final bytes = (len == 0 || len == 0xFFFFFFFF || len > remaining) ? remaining : len;
        return AudioInfo(
          duration: Duration(microseconds: bytes * 1000000 ~/ byteRate),
          sampleRate: rate,
          channels: channels,
        );
      }
      o = body + len + (len.isOdd ? 1 : 0);
    }
    return null;
  }

  if (b.length >= 27 && at(0, 'OggS')) {
    final segments = b[26];
    final payload = 27 + segments;
    int? rate;
    int? channels;
    var preSkip = 0;
    if (at(payload, '\x01vorbis') && payload + 16 <= b.length) {
      channels = b[payload + 11];
      rate = d.getUint32(payload + 12, Endian.little);
    } else if (at(payload, 'OpusHead') && payload + 12 <= b.length) {
      channels = b[payload + 9];
      preSkip = d.getUint16(payload + 10, Endian.little);
      rate = 48000;
    } else {
      return null;
    }
    if (rate == 0) return null;
    // The granule position of the last page is the sample count.
    for (var o = b.length - 14; o >= 0; o--) {
      if (b[o] == 0x4F && at(o, 'OggS')) {
        final hi = d.getUint32(o + 10, Endian.little);
        final lo = d.getUint32(o + 6, Endian.little);
        if (hi == 0xFFFFFFFF && lo == 0xFFFFFFFF) return AudioInfo(sampleRate: rate, channels: channels);
        final samples = hi * 4294967296 + lo - preSkip;
        if (samples < 0) return AudioInfo(sampleRate: rate, channels: channels);
        return AudioInfo(
          duration: Duration(microseconds: samples * 1000000 ~/ rate),
          sampleRate: rate,
          channels: channels,
        );
      }
    }
    return AudioInfo(sampleRate: rate, channels: channels);
  }
  return null;
}

/// `m:ss` or `h:mm:ss`; below 10 seconds the seconds with two decimals, so a short sound effect does not read as `0:00`.
String formatDuration(Duration d) {
  final totalMs = d.inMilliseconds;
  if (totalMs < 9995) return '${(totalMs / 1000).toStringAsFixed(2)} ${trOr('dashboard:unit_s', 's')}';
  final s = d.inSeconds;
  final h = s ~/ 3600;
  final m = (s % 3600) ~/ 60;
  final sec = (s % 60).toString().padLeft(2, '0');
  return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:$sec' : '$m:$sec';
}

/// Size change as `+1.2 KB (+8%)`; null when the size did not change or there is no earlier size.
String? formatSizeDelta(int before, int after, String Function(num) fmt) {
  if (before == after) return null;
  final diff = after - before;
  final sign = diff > 0 ? '+' : '−';
  final percent = before > 0 ? ' ($sign${(diff.abs() * 100 / before).round()}%)' : '';
  return '$sign${fmt(diff.abs())}$percent';
}
