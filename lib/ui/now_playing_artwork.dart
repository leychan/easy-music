import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui show Image, ImageByteFormat, PictureRecorder;
import 'dart:ui' show FragmentProgram, FragmentShader, ImageFilter, TileMode;

import 'package:material_ui/material_ui.dart';

import 'app_background.dart';
import 'appearance.dart';
import 'cover_image.dart';

/// 估算播放页 `StageBackdrop` 在封面区域实际呈现的背景色调（底色与半透明遮罩合成）。
Color estimateStageBackdropColor(
  Color? seed, {
  required Brightness brightness,
  bool blur = true,
}) {
  final light = brightness == Brightness.light;
  final base = (blur && seed != null)
      ? seed
      : (light ? const Color(0xFFF6E8DB) : const Color(0xFF352340));
  // 复刻 StageBackdrop 居中区域（约 45% 处）的半透明遮罩参数：浅色约 90% 暖米白、深色约 76% 深紫黑。
  final scrim = light ? const Color(0xE5FAF0E6) : const Color(0xC216121F);
  return Color.alphaBlend(scrim, base);
}

/// 根据播放页实际呈现的舞台背景色调，计算「与背景同色系且柔和可区分」的简约描边色。
/// 深色主题在舞台背景色调基础上轻微提亮、浅色主题轻微压暗，保留克制饱和度与磨砂卡片质感；无取色时回退主题描边色。
Color computeCoverBorderColor(
  Color? seed, {
  required Brightness brightness,
  required Color fallback,
  bool blur = true,
}) {
  if (seed == null) return fallback;
  final backdrop = estimateStageBackdropColor(
    seed,
    brightness: brightness,
    blur: blur,
  );
  final hsl = HSLColor.fromColor(backdrop);
  final saturation = hsl.saturation.clamp(0.08, 0.36);
  final lightness = brightness == Brightness.dark
      ? (hsl.lightness + 0.16).clamp(0.26, 0.44)
      : (hsl.lightness - 0.16).clamp(0.64, 0.78);
  return HSLColor.fromAHSL(0.78, hsl.hue, saturation, lightness).toColor();
}

/// 从缩小的 RGBA 像素缓冲（如 16×16）提取封面代表色，略微偏向外缘与有色彩像素。
Color? extractRepresentativeColorFromRgba(
  Uint8List rgba,
  int width,
  int height,
) {
  if (width <= 0 || height <= 0 || rgba.length < width * height * 4) {
    return null;
  }
  var weightSum = 0.0;
  var rSum = 0.0;
  var gSum = 0.0;
  var bSum = 0.0;
  for (var y = 0; y < height; y++) {
    final onEdgeY = y == 0 || y == height - 1;
    for (var x = 0; x < width; x++) {
      final offset = (y * width + x) * 4;
      final a = rgba[offset + 3];
      if (a < 128) continue;
      final r = rgba[offset];
      final g = rgba[offset + 1];
      final b = rgba[offset + 2];
      final maxChannel = r > g ? (r > b ? r : b) : (g > b ? g : b);
      final minChannel = r < g ? (r < b ? r : b) : (g < b ? g : b);
      final chroma = (maxChannel - minChannel) / 255.0;
      final onEdge = onEdgeY || x == 0 || x == width - 1;
      // 外缘像素与有一定饱和度的像素略微加权，使描边色既贴合封面边缘又不被纯灰底稀释。
      final weight = (onEdge ? 1.5 : 1.0) * (0.6 + chroma);
      weightSum += weight;
      rSum += r * weight;
      gSum += g * weight;
      bSum += b * weight;
    }
  }
  if (weightSum <= 0) return null;
  return Color.fromARGB(
    255,
    (rSum / weightSum).round().clamp(0, 255),
    (gSum / weightSum).round().clamp(0, 255),
    (bSum / weightSum).round().clamp(0, 255),
  );
}

/// 封面代表色内存 LRU 缓存（按封面 URL 缓存，避免切歌重复采样）。
class _CoverBorderColorCache {
  static const _maxEntries = 64;
  static const _sampleDimension = 16;
  static final _entries = <String, Color>{};

  static Color? peek(String url) {
    final color = _entries.remove(url);
    if (color != null) _entries[url] = color;
    return color;
  }

  static void put(String url, Color color) {
    _entries.remove(url);
    _entries[url] = color;
    while (_entries.length > _maxEntries) {
      _entries.remove(_entries.keys.first);
    }
  }

  static Future<Color?> sampleImage(ui.Image source) async {
    ui.Image? tiny;
    try {
      final recorder = ui.PictureRecorder();
      final canvas = Canvas(recorder);
      final dst = Rect.fromLTWH(
        0,
        0,
        _sampleDimension.toDouble(),
        _sampleDimension.toDouble(),
      );
      final src = Rect.fromLTWH(
        0,
        0,
        source.width.toDouble(),
        source.height.toDouble(),
      );
      canvas.drawImageRect(
        source,
        src,
        dst,
        Paint()..filterQuality = FilterQuality.low,
      );
      final picture = recorder.endRecording();
      try {
        tiny = await picture.toImage(_sampleDimension, _sampleDimension);
      } finally {
        picture.dispose();
      }
      final bytes = await tiny.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (bytes == null) return null;
      return extractRepresentativeColorFromRgba(
        bytes.buffer.asUint8List(bytes.offsetInBytes, bytes.lengthInBytes),
        _sampleDimension,
        _sampleDimension,
      );
    } catch (_) {
      return null;
    } finally {
      tiny?.dispose();
    }
  }

  static void clear() => _entries.clear();
}

/// 引用计数的离线预烘焙 [ui.Image] 句柄：仅当既被缓存淘汰又无组件引用时才 dispose。
class _StageBakedImageHandle {
  _StageBakedImageHandle(this.image);

  final ui.Image image;
  int _refs = 0;
  bool _evicted = false;
  bool _disposed = false;

  void retain() {
    assert(!_disposed);
    _refs++;
  }

  void release() {
    if (_refs > 0) _refs--;
    if (_evicted && _refs == 0 && !_disposed) {
      _disposed = true;
      image.dispose();
    }
  }

  void markEvicted() {
    _evicted = true;
    if (_refs == 0 && !_disposed) {
      _disposed = true;
      image.dispose();
    }
  }
}

/// 播放舞台背景模糊小图缓存：把原本每帧在全屏 1080×2400 上跑的 `ImageFiltered(sigma: 48)`
/// 改为封面加载后一次性离线烘焙 96×96 模糊纹理，每帧仅做单张小纹理采样（<0.1ms）。
class _StageBackdropCache {
  static const decodeWidth = 80;
  static const bakeSize = 96;
  static const bakeSigma = 6.5;
  static const _maxEntries = 6;

  static final _entries = <String, _StageBakedImageHandle>{};

  static _StageBakedImageHandle? peek(String url) {
    final handle = _entries.remove(url);
    if (handle != null) _entries[url] = handle;
    return handle;
  }

  static _StageBakedImageHandle put(String url, ui.Image image) {
    final existing = peek(url);
    if (existing != null) {
      image.dispose();
      return existing;
    }
    final handle = _StageBakedImageHandle(image);
    _entries[url] = handle;
    while (_entries.length > _maxEntries) {
      final oldestKey = _entries.keys.first;
      _entries.remove(oldestKey)?.markEvicted();
    }
    return handle;
  }

  static Future<ui.Image?> bake(ui.Image source) async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final src = Rect.fromLTWH(
      0,
      0,
      source.width.toDouble(),
      source.height.toDouble(),
    );
    const dst = Rect.fromLTWH(0, 0, 96, 96);
    // 在 96×96 小画布上以等价比例 sigma 烘焙高斯模糊，避免 Impeller 每帧对全屏 260 万像素跑模糊。
    final paint = Paint()
      ..filterQuality = FilterQuality.low
      ..imageFilter = ImageFilter.blur(
        sigmaX: bakeSigma,
        sigmaY: bakeSigma,
        tileMode: TileMode.clamp,
      );
    canvas.drawImageRect(source, src, dst, paint);
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(bakeSize, bakeSize);
    } catch (_) {
      return null;
    } finally {
      picture.dispose();
    }
  }

  static int get cachedCount => _entries.length;

  static void clear() {
    for (final handle in _entries.values) {
      handle.markEvicted();
    }
    _entries.clear();
  }
}

/// 播放页底层模糊封面背景：使用一次性离线预烘焙的小尺寸模糊纹理，彻底移除每帧 `ImageFiltered`。
class StageBackdrop extends StatefulWidget {
  const StageBackdrop({super.key, required this.artwork});

  final String artwork;

  /// 背景封面解码宽（小图即可满足大半径模糊需求）。
  static const decodeWidth = _StageBackdropCache.decodeWidth;

  @visibleForTesting
  static int get bakedCacheCount => _StageBackdropCache.cachedCount;

  @visibleForTesting
  static void clearBakedCache() => _StageBackdropCache.clear();

  @override
  State<StageBackdrop> createState() => StageBackdropState();
}

class StageBackdropState extends State<StageBackdrop> {
  ImageStream? _stream;
  ImageStreamListener? _listener;
  ImageProvider? _resolvedProvider;
  _StageBakedImageHandle? _baked;
  String _activeUrl = '';
  int _generation = 0;

  /// 仅供测试核验当前向图床/缓存请求的小尺寸背景 ImageProvider。
  @visibleForTesting
  ImageProvider? get resolvedProvider => _resolvedProvider;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncSource();
  }

  @override
  void didUpdateWidget(covariant StageBackdrop oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.artwork != widget.artwork) _syncSource();
  }

  void _syncSource() {
    final blur = BackgroundStyleScope.blurEnabled(context);
    final url = blur ? widget.artwork : '';
    if (url == _activeUrl && (_baked != null || _stream != null || url.isEmpty)) {
      return;
    }
    _activeUrl = url;
    final generation = ++_generation;
    _detachStream();
    if (url.isEmpty) {
      _resolvedProvider = null;
      _setBaked(null);
      return;
    }
    final provider = ResizeImage(
      CoverImage(url, priority: CoverLoadPriority.artwork),
      width: StageBackdrop.decodeWidth,
    );
    _resolvedProvider = provider;

    final cached = _StageBackdropCache.peek(url);
    if (cached != null) {
      _setBaked(cached);
      return;
    }
    _setBaked(null);

    final stream = provider.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (info, _) => _onSourceImage(url, generation, info),
      onError: (_, _) {
        if (!mounted || generation != _generation) return;
        _detachStream();
      },
    );
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
  }

  void _onSourceImage(String url, int generation, ImageInfo info) {
    _detachStream();
    unawaited(_bakeAndApply(url, generation, info));
  }

  Future<void> _bakeAndApply(String url, int generation, ImageInfo info) async {
    ui.Image? image;
    try {
      image = await _StageBackdropCache.bake(info.image);
    } finally {
      info.dispose();
    }
    if (image == null) return;
    final handle = _StageBackdropCache.put(url, image);
    if (!mounted || generation != _generation || _activeUrl != url) return;
    setState(() => _setBaked(handle));
  }

  void _setBaked(_StageBakedImageHandle? next) {
    if (identical(_baked, next)) return;
    _baked?.release();
    _baked = next;
    _baked?.retain();
  }

  void _detachStream() {
    final stream = _stream;
    final listener = _listener;
    _stream = null;
    _listener = null;
    if (stream != null && listener != null) {
      stream.removeListener(listener);
    }
  }

  @override
  void dispose() {
    _generation++;
    _detachStream();
    _setBaked(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final light = Theme.of(context).brightness == Brightness.light;
    final blur = BackgroundStyleScope.blurEnabled(context);
    final bakedImage = blur ? _baked?.image : null;
    return RepaintBoundary(
      child: ClipRect(
        child: Stack(
          fit: StackFit.expand,
          children: [
            // 命中不透明预烘焙封面纹理时跳过被完全遮挡的底层渐变，减少每帧全屏像素过绘。
            if (bakedImage == null)
              DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: light
                        ? const [
                            Color(0xFFF0D7C8),
                            Color(0xFFF6E8DB),
                            Appearance.daySurface,
                          ]
                        : const [
                            Color(0xFF68404F),
                            Color(0xFF352340),
                            Color(0xFF14141E),
                          ],
                  ),
                ),
              )
            else
              RawImage(
                image: bakedImage,
                fit: BoxFit.cover,
                filterQuality: FilterQuality.medium,
              ),
            // 用同色遮罩压住封面明暗变化，歌词仍然清晰可读。
            DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: light
                      ? [
                          const Color(0xD9F8EADF),
                          Appearance.daySurface.withValues(alpha: 0.95),
                        ]
                      : const [Color(0xA0181020), Color(0xE614141E)],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

typedef _ArtworkBakeKey = (String, int, bool);

/// 播放页边缘渐隐封面离线预烘焙缓存：避免 Impeller 在滚歌词或滚动队列弹层时
/// 每帧为 `ShaderMask(BlendMode.dstIn)` 分配离屏 saveLayer 并执行自定义片元着色器。
class _ArtworkBakedCache {
  static const _maxEntries = 4;
  static const _maxBakeDimension = 1024;
  static final _entries = <_ArtworkBakeKey, _StageBakedImageHandle>{};
  static FragmentProgram? _program;
  static Future<FragmentProgram?>? _programLoad;

  static int clampBakeSize(int targetPixels) =>
      targetPixels.clamp(64, _maxBakeDimension);

  static _StageBakedImageHandle? peek(_ArtworkBakeKey key) {
    final handle = _entries.remove(key);
    if (handle != null) _entries[key] = handle;
    return handle;
  }

  static _StageBakedImageHandle put(_ArtworkBakeKey key, ui.Image image) {
    final existing = peek(key);
    if (existing != null) {
      image.dispose();
      return existing;
    }
    final handle = _StageBakedImageHandle(image);
    _entries[key] = handle;
    while (_entries.length > _maxEntries) {
      final oldestKey = _entries.keys.first;
      _entries.remove(oldestKey)?.markEvicted();
    }
    return handle;
  }

  static Future<FragmentProgram?> loadProgram() async {
    if (_program != null) return _program;
    return _programLoad ??= FragmentProgram.fromAsset('shaders/artwork_edges.frag')
        .then<FragmentProgram?>((program) => _program = program)
        .catchError((Object error) {
          debugPrint('Cannot load artwork edge shader: $error');
          _programLoad = null;
          return null;
        });
  }

  static Future<ui.Image?> bakeImage(ui.Image source, int pixelSize) async {
    final program = await loadProgram();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final side = pixelSize.toDouble();
    final rect = Rect.fromLTWH(0, 0, side, side);
    canvas.saveLayer(rect, Paint());
    paintImage(
      canvas: canvas,
      rect: rect,
      image: source,
      fit: BoxFit.cover,
      filterQuality: FilterQuality.medium,
    );
    _applyEdgeFadeMask(canvas, rect, program);
    canvas.restore();
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(pixelSize, pixelSize);
    } catch (_) {
      return null;
    } finally {
      picture.dispose();
    }
  }

  static Future<ui.Image?> bakePlaceholder(int pixelSize) async {
    final program = await loadProgram();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final side = pixelSize.toDouble();
    final rect = Rect.fromLTWH(0, 0, side, side);
    canvas.saveLayer(rect, Paint());
    const gradient = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [Color(0xFFAF5573), Color(0xFF452742)],
    );
    canvas.drawRect(rect, Paint()..shader = gradient.createShader(rect));
    final painter = TextPainter(
      text: TextSpan(
        text: String.fromCharCode(Icons.music_note_rounded.codePoint),
        style: TextStyle(
          fontSize: side * 0.31,
          fontFamily: Icons.music_note_rounded.fontFamily,
          package: Icons.music_note_rounded.fontPackage,
          color: Colors.white70,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    painter.paint(
      canvas,
      Offset((side - painter.width) / 2, (side - painter.height) / 2),
    );
    _applyEdgeFadeMask(canvas, rect, program);
    canvas.restore();
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(pixelSize, pixelSize);
    } catch (_) {
      return null;
    } finally {
      picture.dispose();
    }
  }

  static void _applyEdgeFadeMask(
    Canvas canvas,
    Rect rect,
    FragmentProgram? program,
  ) {
    if (program != null) {
      final shader = program.fragmentShader()
        ..setFloat(0, rect.width)
        ..setFloat(1, rect.height);
      try {
        canvas.drawRect(
          rect,
          Paint()
            ..blendMode = BlendMode.dstIn
            ..shader = shader,
        );
      } finally {
        shader.dispose();
      }
      return;
    }
    const colors = [Colors.transparent, Colors.white, Colors.white, Colors.transparent];
    const stops = [0.0, 0.13, 0.87, 1.0];
    canvas.drawRect(
      rect,
      Paint()
        ..blendMode = BlendMode.dstIn
        ..shader = const LinearGradient(
          begin: Alignment.centerLeft,
          end: Alignment.centerRight,
          colors: colors,
          stops: stops,
        ).createShader(rect),
    );
    canvas.drawRect(
      rect,
      Paint()
        ..blendMode = BlendMode.dstIn
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: colors,
          stops: stops,
        ).createShader(rect),
    );
  }

  static int get cachedCount => _entries.length;

  static void clear() {
    for (final handle in _entries.values) {
      handle.markEvicted();
    }
    _entries.clear();
  }
}

class NowPlayingArtwork extends StatefulWidget {
  const NowPlayingArtwork({
    super.key,
    required this.url,
    required this.size,
    required this.onTap,
    this.framed = false,
  });

  final String url;
  final double size;
  final VoidCallback? onTap;
  /// 是否使用参考「我的」页账号卡片风格的简约圆角描边，false 时保持原有模糊羽化边缘。
  final bool framed;

  @visibleForTesting
  static int get bakedCacheCount => _ArtworkBakedCache.cachedCount;

  @visibleForTesting
  static void clearBakedCache() {
    _ArtworkBakedCache.clear();
    _CoverBorderColorCache.clear();
  }

  @override
  State<NowPlayingArtwork> createState() => NowPlayingArtworkState();
}

class NowPlayingArtworkState extends State<NowPlayingArtwork> {
  static const _frameRadius = BorderRadius.all(Radius.circular(14));
  static const _frameBorderWidth = 1.5;

  ImageStream? _stream;
  ImageStreamListener? _listener;
  ImageProvider? _resolvedProvider;
  _StageBakedImageHandle? _bakedCover;
  _StageBakedImageHandle? _bakedPlaceholder;
  Color? _sampledSeedColor;
  String _activeUrl = '';
  int _activePixels = 0;
  bool _activeFramed = false;
  int _generation = 0;

  /// 仅供测试核验当前向图床/缓存请求的前景封面 ImageProvider（按物理像素宽解码）。
  @visibleForTesting
  ImageProvider? get resolvedProvider => _resolvedProvider;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncArtwork();
  }

  @override
  void didUpdateWidget(covariant NowPlayingArtwork oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url ||
        oldWidget.size != widget.size ||
        oldWidget.framed != widget.framed) {
      _syncArtwork();
    }
  }

  void _syncArtwork() {
    if (widget.size <= 0) {
      _detachStream();
      _resolvedProvider = null;
      _activeUrl = '';
      _activePixels = 0;
      _activeFramed = widget.framed;
      _sampledSeedColor = null;
      _setBakedCover(null);
      _setBakedPlaceholder(null);
      return;
    }
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final targetPixels = (widget.size * dpr).ceil();
    final bakeSize = _ArtworkBakedCache.clampBakeSize(targetPixels);
    final url = widget.url;
    final framed = widget.framed;

    if (!framed) {
      _ensurePlaceholder(bakeSize);
    } else {
      _setBakedPlaceholder(null);
    }

    if (url == _activeUrl &&
        targetPixels == _activePixels &&
        framed == _activeFramed) {
      return;
    }
    _activeUrl = url;
    _activePixels = targetPixels;
    _activeFramed = framed;
    final generation = ++_generation;
    _detachStream();

    if (url.isEmpty) {
      _resolvedProvider = null;
      _sampledSeedColor = null;
      _setBakedCover(null);
      return;
    }

    final provider = ResizeImage(
      CoverImage(url, priority: CoverLoadPriority.artwork),
      width: targetPixels,
    );
    _resolvedProvider = provider;

    if (framed) {
      _setBakedCover(null);
      final cachedColor = _CoverBorderColorCache.peek(url);
      _sampledSeedColor = cachedColor;
      if (cachedColor != null) return;
      final stream = provider.resolve(ImageConfiguration.empty);
      final listener = ImageStreamListener(
        (info, _) => _onFramedCoverImage(url, generation, info),
        onError: (_, _) {
          if (!mounted || generation != _generation) return;
          _detachStream();
        },
      );
      _stream = stream;
      _listener = listener;
      stream.addListener(listener);
      return;
    }

    final key = (url, bakeSize, false);
    final cached = _ArtworkBakedCache.peek(key);
    if (cached != null) {
      _setBakedCover(cached);
      return;
    }
    _setBakedCover(null);

    final stream = provider.resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener(
      (info, _) => _onCoverImage(key, generation, info),
      onError: (_, _) {
        if (!mounted || generation != _generation) return;
        _detachStream();
      },
    );
    _stream = stream;
    _listener = listener;
    stream.addListener(listener);
  }

  void _onFramedCoverImage(String url, int generation, ImageInfo info) {
    _detachStream();
    unawaited(_sampleAndApplyColor(url, generation, info));
  }

  Future<void> _sampleAndApplyColor(
    String url,
    int generation,
    ImageInfo info,
  ) async {
    Color? sampled;
    try {
      sampled = await _CoverBorderColorCache.sampleImage(info.image);
    } finally {
      info.dispose();
    }
    if (sampled == null) return;
    _CoverBorderColorCache.put(url, sampled);
    if (!mounted || generation != _generation || url != _activeUrl) return;
    setState(() => _sampledSeedColor = sampled);
  }

  void _ensurePlaceholder(int bakeSize) {
    final key = ('', bakeSize, true);
    final cached = _ArtworkBakedCache.peek(key);
    if (cached != null) {
      _setBakedPlaceholder(cached);
      return;
    }
    unawaited(_ArtworkBakedCache.bakePlaceholder(bakeSize).then((image) {
      if (image == null) return;
      final handle = _ArtworkBakedCache.put(key, image);
      if (!mounted) return;
      final currentBakeSize = _ArtworkBakedCache.clampBakeSize(_activePixels);
      if (currentBakeSize != bakeSize) return;
      setState(() => _setBakedPlaceholder(handle));
    }));
  }

  void _onCoverImage(_ArtworkBakeKey key, int generation, ImageInfo info) {
    _detachStream();
    unawaited(_bakeAndApplyCover(key, generation, info));
  }

  Future<void> _bakeAndApplyCover(
    _ArtworkBakeKey key,
    int generation,
    ImageInfo info,
  ) async {
    ui.Image? image;
    try {
      image = await _ArtworkBakedCache.bakeImage(info.image, key.$2);
    } finally {
      info.dispose();
    }
    if (image == null) return;
    final handle = _ArtworkBakedCache.put(key, image);
    if (!mounted || generation != _generation) return;
    setState(() => _setBakedCover(handle));
  }

  void _setBakedCover(_StageBakedImageHandle? next) {
    if (identical(_bakedCover, next)) return;
    _bakedCover?.release();
    _bakedCover = next;
    _bakedCover?.retain();
  }

  void _setBakedPlaceholder(_StageBakedImageHandle? next) {
    if (identical(_bakedPlaceholder, next)) return;
    _bakedPlaceholder?.release();
    _bakedPlaceholder = next;
    _bakedPlaceholder?.retain();
  }

  void _detachStream() {
    final stream = _stream;
    final listener = _listener;
    _stream = null;
    _listener = null;
    if (stream != null && listener != null) {
      stream.removeListener(listener);
    }
  }

  @override
  void dispose() {
    _generation++;
    _detachStream();
    _setBakedCover(null);
    _setBakedPlaceholder(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = widget.size;
    // 极窄窗口可能把封面挤到零宽，此时无需加载图片或创建遮罩。
    if (size <= 0) return const SizedBox.shrink(key: ValueKey('now-playing-artwork'));
    final placeholder = DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [Color(0xFFAF5573), Color(0xFF452742)],
        ),
      ),
      child: Center(
        child: Icon(
          Icons.music_note_rounded,
          color: Colors.white70,
          size: size * 0.31,
        ),
      ),
    );
    if (widget.framed) {
      final theme = Theme.of(context);
      final colors = theme.colorScheme;
      final dark = theme.brightness == Brightness.dark;
      final fallbackBorder = colors.onSurfaceVariant.withValues(
        alpha: dark ? 0.42 : 0.34,
      );
      final borderColor = computeCoverBorderColor(
        _sampledSeedColor,
        brightness: theme.brightness,
        fallback: fallbackBorder,
        blur: BackgroundStyleScope.blurEnabled(context),
      );
      final provider = _resolvedProvider;
      final image = provider == null
          ? placeholder
          : Image(
              image: provider,
              width: size,
              height: size,
              fit: BoxFit.cover,
              filterQuality: FilterQuality.medium,
              frameBuilder: (context, child, frame, wasSynchronouslyLoaded) =>
                  wasSynchronouslyLoaded || frame != null ? child : placeholder,
              errorBuilder: (context, error, stackTrace) => placeholder,
            );
      // 参照「我的」页账号卡片（Card 圆角与微阴影），配合封面同色系但可区分的 1.5dp 前景描边。
      final framedCover = RepaintBoundary(
        child: Container(
          key: const ValueKey('now-playing-artwork-frame'),
          width: size,
          height: size,
          decoration: BoxDecoration(
            borderRadius: _frameRadius,
            boxShadow: [
              BoxShadow(
                color: colors.shadow.withValues(alpha: dark ? 0.34 : 0.16),
                blurRadius: 14,
                offset: const Offset(0, 4),
              ),
            ],
          ),
          foregroundDecoration: BoxDecoration(
            borderRadius: _frameRadius,
            border: Border.all(color: borderColor, width: _frameBorderWidth),
          ),
          child: ClipRRect(borderRadius: _frameRadius, child: image),
        ),
      );
      return SizedBox(
        key: const ValueKey('now-playing-artwork'),
        width: size,
        height: size,
        child: widget.onTap == null
            ? framedCover
            : Tooltip(
                message: '点击封面展开歌词',
                child: InkWell(
                  borderRadius: _frameRadius,
                  onTap: widget.onTap,
                  child: framedCover,
                ),
              ),
      );
    }
    final baked = _bakedCover?.image ?? _bakedPlaceholder?.image;
    final Widget content;
    if (baked != null) {
      // 命中离线预烘焙的透明边缘封面图后，每帧直接做单次 RawImage 采样，零 ShaderMask / saveLayer。
      content = RawImage(
        image: baked,
        width: size,
        height: size,
        fit: BoxFit.cover,
        filterQuality: FilterQuality.medium,
      );
    } else {
      content = _ArtworkEdgeFade(child: placeholder);
    }
    final cover = RepaintBoundary(child: content);
    return SizedBox(
      key: const ValueKey('now-playing-artwork'),
      width: size,
      height: size,
      child: widget.onTap == null
          ? cover
          : Tooltip(
              message: '点击封面展开歌词',
              child: InkWell(onTap: widget.onTap, child: cover),
            ),
    );
  }
}

class _ArtworkEdgeFade extends StatefulWidget {
  const _ArtworkEdgeFade({required this.child});

  final Widget child;

  @override
  State<_ArtworkEdgeFade> createState() => _ArtworkEdgeFadeState();
}

class _ArtworkEdgeFadeState extends State<_ArtworkEdgeFade> {
  FragmentShader? _shader;

  @override
  void initState() {
    super.initState();
    if (_ArtworkBakedCache._program case final program?) {
      _shader = program.fragmentShader();
    } else {
      unawaited(_loadShader());
    }
  }

  Future<void> _loadShader() async {
    final program = await _ArtworkBakedCache.loadProgram();
    if (mounted && program != null) {
      setState(() => _shader = program.fragmentShader());
    }
  }

  @override
  void dispose() {
    _shader?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final shader = _shader;
    if (shader != null) {
      return ShaderMask(
        blendMode: BlendMode.dstIn,
        shaderCallback: (bounds) => shader
          ..setFloat(0, bounds.width)
          ..setFloat(1, bounds.height),
        child: widget.child,
      );
    }
    return _linearFade(
      Alignment.topCenter,
      Alignment.bottomCenter,
      _linearFade(Alignment.centerLeft, Alignment.centerRight, widget.child),
    );
  }

  Widget _linearFade(Alignment begin, Alignment end, Widget child) => ShaderMask(
    blendMode: BlendMode.dstIn,
    shaderCallback: (bounds) => LinearGradient(
      begin: begin,
      end: end,
      colors: const [Colors.transparent, Colors.white, Colors.white, Colors.transparent],
      stops: const [0, 0.13, 0.87, 1],
    ).createShader(bounds),
    child: child,
  );
}
