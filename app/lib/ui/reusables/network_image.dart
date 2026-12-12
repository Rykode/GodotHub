import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../motion/presence.dart' show ghFadeInFrameBuilder;

const _bucket = 256;
const _maxDecodeWidth = 1920;

/// Decode width in device pixels for a box [logicalWidth] wide. Rounded up to a bucket so resizing the
/// window does not re-fetch the image for every pixel of change.
int? ghDecodeWidth(double logicalWidth, double devicePixelRatio) {
  if (!logicalWidth.isFinite || logicalWidth <= 0) return null;
  final pixels = (logicalWidth * devicePixelRatio).ceil();
  final bucketed = ((pixels + _bucket - 1) ~/ _bucket) * _bucket;
  return math.min(bucketed, _maxDecodeWidth);
}

/// `Image.network` that decodes at the size it is shown instead of the size of the source file. The
/// decode width only ever grows, so a shrinking window never re-downloads the image.
class GhNetworkImage extends StatefulWidget {
  const GhNetworkImage(
    this.url, {
    super.key,
    this.fit,
    this.width,
    this.height,
    this.filterQuality = FilterQuality.low,
    this.semanticLabel,
    this.excludeFromSemantics = false,
    this.errorBuilder,
  });

  final String url;
  final BoxFit? fit;
  final double? width;
  final double? height;
  final FilterQuality filterQuality;
  final String? semanticLabel;
  final bool excludeFromSemantics;
  final ImageErrorWidgetBuilder? errorBuilder;

  @override
  State<GhNetworkImage> createState() => _GhNetworkImageState();
}

class _GhNetworkImageState extends State<GhNetworkImage> {
  int? _decodeWidth;
  String? _decodeUrl;

  @override
  Widget build(BuildContext context) {
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1;
    return LayoutBuilder(
      builder: (context, constraints) {
        final fixed = widget.width;
        final boxWidth = fixed != null && fixed.isFinite ? fixed : constraints.maxWidth;
        final fixedHeight = widget.height;
        final boxHeight = fixedHeight != null && fixedHeight.isFinite ? fixedHeight : constraints.maxHeight;
        // A cover image in a box taller than the picture is scaled by its height, so the decode
        // has to be as wide as the larger side or the result is soft.
        final cover = widget.fit == BoxFit.cover && boxHeight.isFinite;
        final wanted = ghDecodeWidth(cover ? math.max(boxWidth, boxHeight) : boxWidth, dpr);
        if (_decodeUrl != widget.url) {
          _decodeUrl = widget.url;
          _decodeWidth = wanted;
        } else if (wanted != null && (_decodeWidth == null || wanted > _decodeWidth!)) {
          _decodeWidth = wanted;
        }
        return Image.network(
          widget.url,
          key: ValueKey(widget.url),
          fit: widget.fit,
          width: widget.width,
          height: widget.height,
          cacheWidth: _decodeWidth,
          gaplessPlayback: true,
          filterQuality: widget.filterQuality,
          semanticLabel: widget.semanticLabel,
          excludeFromSemantics: widget.excludeFromSemantics,
          frameBuilder: ghFadeInFrameBuilder,
          errorBuilder: widget.errorBuilder,
        );
      },
    );
  }
}
