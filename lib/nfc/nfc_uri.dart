import 'dart:convert';

import 'package:path/path.dart' as p;

import '../music/catalog.dart';
import '../music/song.dart';
import '../player/track.dart';

/// NFC 贴纸支持的歌曲来源类型。
enum NfcTrackSource { kugou, cloud, local }

/// 写入或解析自 NFC 贴纸的歌曲稳定标识。
///
/// 严禁保存会过期的在线音频直链，仅记录曲库/云盘/本地稳定定位信息与短占位文案。
class NfcSongPayload {
  const NfcSongPayload._({
    required this.source,
    this.hash = '',
    this.albumAudioId = 0,
    this.albumId = 0,
    this.userid = 0,
    this.localUri,
    this.trackId,
    this.title = '',
    this.artist = '',
  });

  /// 酷狗在线歌曲标识。
  const NfcSongPayload.kugou({
    required String hash,
    required int albumAudioId,
    int albumId = 0,
    String title = '',
    String artist = '',
  }) : this._(
         source: NfcTrackSource.kugou,
         hash: hash,
         albumAudioId: albumAudioId,
         albumId: albumId,
         title: title,
         artist: artist,
       );

  /// 酷狗音乐云盘曲目标识。
  const NfcSongPayload.cloud({
    required int userid,
    required String hash,
    String title = '',
    String artist = '',
  }) : this._(
         source: NfcTrackSource.cloud,
         userid: userid,
         hash: hash,
         title: title,
         artist: artist,
       );

  /// 本地音频曲目标识（优先存文件路径或 SAF URI，也可按曲目 ID 定位）。
  const NfcSongPayload.local({
    Uri? localUri,
    String? trackId,
    String title = '',
    String artist = '',
  }) : this._(
         source: NfcTrackSource.local,
         localUri: localUri,
         trackId: trackId,
         title: title,
         artist: artist,
       );

  final NfcTrackSource source;
  final String hash;
  final int albumAudioId;
  final int albumId;
  final int userid;
  final Uri? localUri;
  final String? trackId;
  final String title;
  final String artist;

  /// 用于界面或提示文案展示的歌曲名。
  String get displayTitle {
    final trimmed = title.trim();
    if (trimmed.isNotEmpty) return trimmed;
    final uri = localUri;
    if (uri != null && uri.pathSegments.isNotEmpty) {
      final name = p.basenameWithoutExtension(uri.pathSegments.last);
      if (name.isNotEmpty) return name;
    }
    return 'NFC 贴纸歌曲';
  }

  /// 用于界面展示的歌手名。
  String get displayArtist {
    final trimmed = artist.trim();
    if (trimmed.isNotEmpty && trimmed != '未知歌手') return trimmed;
    return switch (source) {
      NfcTrackSource.kugou => '在线歌曲',
      NfcTrackSource.cloud => '音乐云盘',
      NfcTrackSource.local => '本地音乐',
    };
  }

  String get sourceLabel => switch (source) {
    NfcTrackSource.kugou => '在线歌曲',
    NfcTrackSource.cloud => '音乐云盘',
    NfcTrackSource.local => '本地歌曲',
  };

  /// 从酷狗曲库 [Song] 构建写卡载荷；缺少有效哈希时返回 null。
  static NfcSongPayload? fromSong(Song song) {
    final normalizedHash = song.hash.trim().toUpperCase();
    if (normalizedHash.isEmpty) return null;
    return NfcSongPayload.kugou(
      hash: normalizedHash,
      albumAudioId: song.albumAudioId,
      albumId: song.albumId,
      title: song.title.trim(),
      artist: song.artist == '未知歌手' ? '' : song.artist.trim(),
    );
  }

  /// 从云盘曲目 [CloudTrack] 构建写卡载荷。
  static NfcSongPayload? fromCloudTrack(CloudTrack track) {
    final normalizedHash = track.song.hash.trim().toUpperCase();
    if (track.userid <= 0 || normalizedHash.isEmpty) return null;
    return NfcSongPayload.cloud(
      userid: track.userid,
      hash: normalizedHash,
      title: track.song.title.trim(),
      artist: track.song.artist == '未知歌手' ? '' : track.song.artist.trim(),
    );
  }

  /// 从播放队列 [Track] 构建写卡载荷；临时 HTTP/HTTPS 音频直链不予写入，返回 null。
  static NfcSongPayload? fromTrack(Track track) {
    final kugouHash = track.kugouHash?.trim().toUpperCase();
    if (kugouHash != null && kugouHash.isNotEmpty) {
      return NfcSongPayload.kugou(
        hash: kugouHash,
        albumAudioId: track.albumAudioId,
        albumId: track.albumId,
        title: track.title.trim(),
        artist: track.artist == '未知歌手' ? '' : track.artist.trim(),
      );
    }
    if (track.isCloud) {
      final parts = track.id.split(':');
      final userid = parts.length >= 3 ? int.tryParse(parts[1]) ?? 0 : 0;
      final hash = parts.length >= 3 ? parts[2].trim().toUpperCase() : '';
      if (userid <= 0 || hash.isEmpty) return null;
      return NfcSongPayload.cloud(
        userid: userid,
        hash: hash,
        title: track.title.trim(),
        artist: track.artist == '未知歌手' ? '' : track.artist.trim(),
      );
    }
    if (track.isLocal) {
      return NfcSongPayload.local(
        localUri: track.source,
        trackId: track.id.trim().isEmpty ? null : track.id.trim(),
        title: track.title.trim(),
        artist: track.artist == '未知歌手' ? '' : track.artist.trim(),
      );
    }
    // 禁止写入会过期的普通 HTTP/HTTPS 直链。
    return null;
  }

  @override
  bool operator ==(Object other) =>
      other is NfcSongPayload &&
      other.source == source &&
      other.hash == hash &&
      other.albumAudioId == albumAudioId &&
      other.albumId == albumId &&
      other.userid == userid &&
      other.localUri == localUri &&
      other.trackId == trackId &&
      other.title == title &&
      other.artist == artist;

  @override
  int get hashCode => Object.hash(
    source,
    hash,
    albumAudioId,
    albumId,
    userid,
    localUri,
    trackId,
    title,
    artist,
  );
}

/// NFC URI 编码结果，包含精确的 NDEF + AAR 字节占用估算。
class NfcEncodedUri {
  const NfcEncodedUri({
    required this.uri,
    required this.ndefByteLength,
    required this.titleTruncated,
    required this.artistTruncated,
  });

  final String uri;
  final int ndefByteLength;
  final bool titleTruncated;
  final bool artistTruncated;

  bool get fitsNtag213 => ndefByteLength <= NfcUriCodec.ntag213SafeNdefBytes;
}

/// 紧凑且永不过期的 NFC URI 编解码器（`easymusic://play?...`）。
///
/// 针对常见 NTAG213（物理用户区 144 字节，NDEF 可用容量通常为 137 字节）：
/// - 32 位十六进制 MD5 哈希压缩为 22 字符 base64url（`hb`），节省 10 字节；
/// - 标题/歌手采用 IRI 风格编码（保留原生 UTF-8，仅转义 URI 保留字符）并按 UTF-8 字节安全截断；
/// - 精确计入 URI Record 帧头与 Android Application Record (AAR) 字节占用。
class NfcUriCodec {
  // 仅在 Flutter 与原生间传递。原生将编号和哈希分别写入外部记录、通用链接。
  static const kugouPrefix = 'easymusic://kugou/';

  static NfcEncodedUri encodeKugouSong(NfcSongPayload payload) {
    final hash = payload.hash.trim().toUpperCase();
    if (payload.source != NfcTrackSource.kugou ||
        payload.albumAudioId <= 0 ||
        !_hex32Pattern.hasMatch(hash) ||
        hash == '00000000000000000000000000000000') {
      throw const FormatException('仅支持带有效歌曲编号和哈希的酷狗在线歌曲，未写入贴纸。');
    }
    return NfcEncodedUri(
      uri: '$kugouPrefix${payload.albumAudioId}/$hash',
      ndefByteLength: 134, // 外部记录 3 + 16 + 8，HTTPS 压缩后的 URI 记录 107。
      titleTruncated: false,
      artistTruncated: false,
    );
  }

  NfcUriCodec._();

  static const scheme = 'easymusic';
  static const host = 'play';
  static const baseUri = '$scheme://$host';
  static const androidPackageName = 'dev.easymusic.easy_music';

  /// NTAG213（144 字节用户区）除去 TLV 头部与结束标记后的标准可用 NDEF 字节上限。
  static const ntag213SafeNdefBytes = 137;

  static final _hex32Pattern = RegExp(r'^[0-9a-fA-F]{32}$');
  static final _hashPattern = RegExp(r'^[0-9a-fA-F]{3,64}$');
  static final _base64Url22Pattern = RegExp(r'^[A-Za-z0-9_-]{22}$');
  static final _disallowedLocalSchemes = {'http', 'https', 'javascript', 'data'};

  /// 计算「URI Record + AAR Record」组成 NDEF 消息的精确字节数。
  ///
  /// 与 Android `NdefMessage(arrayOf(NdefRecord.createUri(uri), NdefRecord.createApplicationRecord(pkg))).toByteArray().size`
  /// 保持逐字节一致。
  static int estimateNdefBytes(
    String uri, {
    String packageName = androidPackageName,
  }) {
    final uriUtf8Length = utf8.encode(uri).length;
    // easymusic:// 不在 NFC Forum 标准前缀表中，使用 0x00 前缀码（1 字节）。
    final uriPayloadLength = 1 + uriUtf8Length;
    // Short Record (payload < 256): flags(1) + typeLen(1) + payloadLen(1) + 'U'(1) + payload
    // Normal Record (payload >= 256): flags(1) + typeLen(1) + payloadLen(4) + 'U'(1) + payload
    final uriRecordBytes = (uriPayloadLength < 256 ? 4 : 7) + uriPayloadLength;

    // AAR Record: TNF_EXTERNAL_TYPE, type = "android.com:pkg" (15 字节), payload = packageName UTF-8
    final pkgBytes = utf8.encode(packageName).length;
    final aarRecordBytes = (pkgBytes < 256 ? 3 : 6) + 15 + pkgBytes;
    return uriRecordBytes + aarRecordBytes;
  }

  /// 将曲目标识编码为紧凑 URI，并在 [maxNdefBytes] 预算内安全截断标题与歌手。
  static NfcEncodedUri encode(
    NfcSongPayload payload, {
    int maxNdefBytes = ntag213SafeNdefBytes,
    String packageName = androidPackageName,
  }) {
    final coreParams = <(String, String)>[];
    switch (payload.source) {
      case NfcTrackSource.kugou:
        final normalizedHash = payload.hash.trim().toUpperCase();
        if (!_hashPattern.hasMatch(normalizedHash)) {
          throw const FormatException('酷狗歌曲缺少有效的曲目哈希。');
        }
        coreParams.add(('s', 'k'));
        coreParams.add(_encodeHashParam(normalizedHash));
        if (payload.albumAudioId > 0) {
          coreParams.add(('a', '${payload.albumAudioId}'));
        }
        if (payload.albumId > 0) {
          coreParams.add(('b', '${payload.albumId}'));
        }
      case NfcTrackSource.cloud:
        final normalizedHash = payload.hash.trim().toUpperCase();
        if (payload.userid <= 0 || !_hashPattern.hasMatch(normalizedHash)) {
          throw const FormatException('云盘歌曲缺少有效的账号或文件哈希。');
        }
        coreParams.add(('s', 'c'));
        coreParams.add(('u', '${payload.userid}'));
        coreParams.add(_encodeHashParam(normalizedHash));
      case NfcTrackSource.local:
        coreParams.add(('s', 'l'));
        final localUri = payload.localUri;
        final trackId = payload.trackId?.trim();
        if (localUri != null) {
          if (_disallowedLocalSchemes.contains(localUri.scheme.toLowerCase())) {
            throw const FormatException('不支持将在线直链写入 NFC 贴纸。');
          }
          if (localUri.scheme == 'file') {
            final filePath = localUri.toFilePath();
            if (filePath.isEmpty) {
              throw const FormatException('本地文件路径无效。');
            }
            coreParams.add(('p', _encodeIriQueryValue(filePath)));
          } else {
            coreParams.add(('u', _encodeIriQueryValue(localUri.toString())));
          }
        } else if (trackId != null && trackId.isNotEmpty) {
          coreParams.add(('i', _encodeIriQueryValue(trackId)));
        } else {
          throw const FormatException('本地歌曲缺少文件路径或曲目编号。');
        }
    }

    var uri = _buildUri(coreParams);
    final rawTitle = payload.title.trim();
    final rawArtist =
        payload.artist.trim() == '未知歌手' ? '' : payload.artist.trim();

    // 计算短标题和歌手可用的剩余字节空间（保证不超过 maxNdefBytes）。
    final coreNdefBytes = estimateNdefBytes(uri, packageName: packageName);
    var remaining = maxNdefBytes - coreNdefBytes;

    var titleTruncated = false;
    var artistTruncated = false;

    if (remaining > 0 && (rawTitle.isNotEmpty || rawArtist.isNotEmpty)) {
      final fullTitleEncoded = _encodeIriQueryValue(rawTitle);
      final fullArtistEncoded = _encodeIriQueryValue(rawArtist);
      final fullTitleBytes = rawTitle.isEmpty
          ? 0
          : 3 + utf8.encode(fullTitleEncoded).length; // "&t=" + value
      final fullArtistBytes = rawArtist.isEmpty
          ? 0
          : 3 + utf8.encode(fullArtistEncoded).length; // "&r=" + value

      // 优先完整保留；若超出预算，先尽量给标题分配 65% 左右空间，剩余留给歌手。
      int titleBudget;
      int artistBudget;
      if (fullTitleBytes + fullArtistBytes <= remaining) {
        titleBudget = fullTitleBytes;
        artistBudget = fullArtistBytes;
      } else if (rawArtist.isEmpty) {
        titleBudget = remaining;
        artistBudget = 0;
      } else if (rawTitle.isEmpty) {
        titleBudget = 0;
        artistBudget = remaining;
      } else {
        final preferredTitle = (remaining * 0.65).floor();
        if (fullTitleBytes <= preferredTitle) {
          titleBudget = fullTitleBytes;
          artistBudget = remaining - titleBudget;
        } else if (fullArtistBytes <= remaining - preferredTitle) {
          artistBudget = fullArtistBytes;
          titleBudget = remaining - artistBudget;
        } else {
          titleBudget = preferredTitle;
          artistBudget = remaining - titleBudget;
        }
      }

      if (rawTitle.isNotEmpty && titleBudget > 3) {
        final truncated = _truncateIriQueryValue(rawTitle, titleBudget - 3);
        if (truncated.encoded.isNotEmpty) {
          coreParams.add(('t', truncated.encoded));
          titleTruncated = truncated.truncated;
          final used = 3 + truncated.byteLength;
          remaining -= used;
          // 标题没用满分配的字节时，把余量让给歌手。
          if (rawArtist.isNotEmpty && artistBudget < remaining) {
            artistBudget = remaining;
          }
        }
      } else if (rawTitle.isNotEmpty) {
        titleTruncated = true;
      }

      final effectiveArtistBudget =
          artistBudget < remaining ? artistBudget : remaining;
      if (rawArtist.isNotEmpty && effectiveArtistBudget > 3) {
        final truncated = _truncateIriQueryValue(
          rawArtist,
          effectiveArtistBudget - 3,
        );
        if (truncated.encoded.isNotEmpty) {
          coreParams.add(('r', truncated.encoded));
          artistTruncated = truncated.truncated;
        } else {
          artistTruncated = true;
        }
      } else if (rawArtist.isNotEmpty) {
        artistTruncated = true;
      }

      uri = _buildUri(coreParams);
      // 二次校准：若刚好跨越 255 字节 Short Record 边界导致帧头增加 3 字节，回退可选字段。
      if (estimateNdefBytes(uri, packageName: packageName) > maxNdefBytes &&
          coreNdefBytes <= maxNdefBytes) {
        while (coreParams.length > 2 &&
            (coreParams.last.$1 == 'r' || coreParams.last.$1 == 't') &&
            estimateNdefBytes(_buildUri(coreParams), packageName: packageName) >
                maxNdefBytes) {
          final removed = coreParams.removeLast();
          if (removed.$1 == 'r') artistTruncated = rawArtist.isNotEmpty;
          if (removed.$1 == 't') titleTruncated = rawTitle.isNotEmpty;
        }
        uri = _buildUri(coreParams);
      }
    } else {
      titleTruncated = rawTitle.isNotEmpty;
      artistTruncated = rawArtist.isNotEmpty;
    }

    return NfcEncodedUri(
      uri: uri,
      ndefByteLength: estimateNdefBytes(uri, packageName: packageName),
      titleTruncated: titleTruncated,
      artistTruncated: artistTruncated,
    );
  }

  /// 严格校验并解码 `easymusic://play?...` URI；非法或损坏时抛出 [FormatException]。
  static NfcSongPayload decode(String rawUri) {
    final trimmed = rawUri.trim();
    if (trimmed.isEmpty) {
      throw const FormatException('NFC 贴纸内容为空。');
    }
    if (_hasMalformedPercentEncoding(trimmed)) {
      throw const FormatException('无法解析 NFC 贴纸链接格式。');
    }
    final Uri uri;
    final Map<String, String> params;
    try {
      final parsed = Uri.tryParse(trimmed);
      if (parsed == null) {
        throw const FormatException('无法解析 NFC 贴纸链接格式。');
      }
      uri = parsed;
      params = uri.queryParameters;
    } on FormatException {
      throw const FormatException('无法解析 NFC 贴纸链接格式。');
    }

    if (uri.scheme != scheme || uri.host != host) {
      throw const FormatException('这不是 Easy Music 的音乐贴纸。');
    }
    if (uri.userInfo.isNotEmpty || (uri.path.isNotEmpty && uri.path != '/')) {
      throw const FormatException('NFC 贴纸协议路径不受支持。');
    }

    final title = (params['t'] ?? '').trim();
    final artist = (params['r'] ?? '').trim();
    final sourceCode = (params['s'] ?? '').trim();

    switch (sourceCode) {
      case 'k':
        final hash = _decodeHashParam(params);
        if (hash == null) {
          throw const FormatException('贴纸缺少有效的歌曲哈希标识。');
        }
        final albumAudioId = _parseOptionalInt(params['a'], positiveOnly: true);
        final albumId = _parseOptionalInt(params['b'], positiveOnly: false);
        return NfcSongPayload.kugou(
          hash: hash,
          albumAudioId: albumAudioId,
          albumId: albumId,
          title: title,
          artist: artist,
        );
      case 'c':
        final userid = int.tryParse((params['u'] ?? '').trim());
        final hash = _decodeHashParam(params);
        if (userid == null || userid <= 0 || hash == null) {
          throw const FormatException('云盘歌曲贴纸缺少有效的账号或文件标识。');
        }
        return NfcSongPayload.cloud(
          userid: userid,
          hash: hash,
          title: title,
          artist: artist,
        );
      case 'l':
        final pathParam = (params['p'] ?? '').trim();
        final uriParam = (params['u'] ?? '').trim();
        final idParam = (params['i'] ?? '').trim();
        Uri? localUri;
        if (pathParam.isNotEmpty) {
          if (!pathParam.startsWith('/')) {
            throw const FormatException('贴纸中的本地文件路径无效。');
          }
          localUri = Uri.file(pathParam);
        } else if (uriParam.isNotEmpty) {
          final parsedLocal = Uri.tryParse(uriParam);
          if (parsedLocal == null ||
              parsedLocal.scheme.isEmpty ||
              _disallowedLocalSchemes.contains(
                parsedLocal.scheme.toLowerCase(),
              )) {
            throw const FormatException('贴纸中的本地文件地址不受支持。');
          }
          localUri = parsedLocal;
        }
        if (localUri == null && idParam.isEmpty) {
          throw const FormatException('本地歌曲贴纸缺少文件定位信息。');
        }
        return NfcSongPayload.local(
          localUri: localUri,
          trackId: idParam.isEmpty ? null : idParam,
          title: title,
          artist: artist,
        );
      default:
        throw const FormatException('贴纸中的歌曲来源类型不受支持。');
    }
  }

  /// 安全解码，遇到非法或损坏内容返回 null 不抛出异常。
  static NfcSongPayload? tryDecode(String rawUri) {
    try {
      return decode(rawUri);
    } on FormatException {
      return null;
    }
  }

  static (String, String) _encodeHashParam(String normalizedHash) {
    if (_hex32Pattern.hasMatch(normalizedHash)) {
      final bytes = List<int>.generate(
        16,
        (index) => int.parse(
          normalizedHash.substring(index * 2, index * 2 + 2),
          radix: 16,
        ),
      );
      final compact = base64Url.encode(bytes).replaceAll('=', '');
      return ('hb', compact);
    }
    return ('h', normalizedHash);
  }

  static String? _decodeHashParam(Map<String, String> params) {
    final compact = (params['hb'] ?? '').trim();
    if (compact.isNotEmpty) {
      if (!_base64Url22Pattern.hasMatch(compact)) return null;
      try {
        final bytes = base64Url.decode('$compact==');
        if (bytes.length != 16) return null;
        final buffer = StringBuffer();
        for (final byte in bytes) {
          buffer.write(byte.toRadixString(16).padLeft(2, '0'));
        }
        return buffer.toString().toUpperCase();
      } on FormatException {
        return null;
      }
    }
    final raw = (params['h'] ?? '').trim();
    if (raw.isEmpty || !_hashPattern.hasMatch(raw)) return null;
    return raw.toUpperCase();
  }

  static int _parseOptionalInt(String? raw, {required bool positiveOnly}) {
    if (raw == null || raw.trim().isEmpty) return 0;
    final parsed = int.tryParse(raw.trim());
    if (parsed == null || (positiveOnly ? parsed <= 0 : parsed < 0)) {
      throw const FormatException('贴纸中的曲目编号格式无效。');
    }
    return parsed;
  }

  static String _buildUri(List<(String, String)> params) {
    final query = [for (final (key, value) in params) '$key=$value'].join('&');
    return '$baseUri?$query';
  }

  static bool _hasMalformedPercentEncoding(String input) {
    for (var i = 0; i < input.length; i++) {
      if (input.codeUnitAt(i) != 0x25) continue; // '%'
      if (i + 2 >= input.length) return true;
      if (!_isHexDigit(input.codeUnitAt(i + 1)) ||
          !_isHexDigit(input.codeUnitAt(i + 2))) {
        return true;
      }
      i += 2;
    }
    return false;
  }

  static bool _isHexDigit(int codeUnit) =>
      (codeUnit >= 0x30 && codeUnit <= 0x39) ||
      (codeUnit >= 0x41 && codeUnit <= 0x46) ||
      (codeUnit >= 0x61 && codeUnit <= 0x66);

  /// IRI 风格查询值编码：仅对控制字符、空格及 URI 保留字符做百分号编码，
  /// 保留合法非 ASCII Unicode 字符（如中文）的原始 UTF-8，节省 2/3 字节空间。
  static String _encodeIriQueryValue(String input) {
    final buffer = StringBuffer();
    for (final rune in input.runes) {
      buffer.write(_encodeRune(rune));
    }
    return buffer.toString();
  }

  /// 按 UTF-8 字节预算逐个 Unicode 码点安全截断，永不切碎多字节 UTF-8 或代理对。
  static ({String encoded, int byteLength, bool truncated})
  _truncateIriQueryValue(String input, int maxBytes) {
    if (maxBytes <= 0 || input.isEmpty) {
      return (encoded: '', byteLength: 0, truncated: input.isNotEmpty);
    }
    final buffer = StringBuffer();
    var usedBytes = 0;
    var truncated = false;
    for (final rune in input.runes) {
      final piece = _encodeRune(rune);
      final pieceBytes = utf8.encode(piece).length;
      if (usedBytes + pieceBytes > maxBytes) {
        truncated = true;
        break;
      }
      buffer.write(piece);
      usedBytes += pieceBytes;
    }
    return (
      encoded: buffer.toString(),
      byteLength: usedBytes,
      truncated: truncated,
    );
  }

  static String _encodeRune(int rune) {
    if (rune <= 0x20 ||
        (rune >= 0x7F && rune <= 0x9F) ||
        rune == 0x22 || // "
        rune == 0x23 || // #
        rune == 0x25 || // %
        rune == 0x26 || // &
        rune == 0x27 || // '
        rune == 0x2B || // +
        rune == 0x3C || // <
        rune == 0x3D || // =
        rune == 0x3E || // >
        rune == 0x3F || // ?
        rune == 0x5B || // [
        rune == 0x5C || // \
        rune == 0x5D || // ]
        rune == 0x5E || // ^
        rune == 0x60 || // `
        rune == 0x7B || // {
        rune == 0x7C || // |
        rune == 0x7D) {
      final bytes = utf8.encode(String.fromCharCode(rune));
      return [
        for (final byte in bytes)
          '%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}',
      ].join();
    }
    return String.fromCharCode(rune);
  }
}
