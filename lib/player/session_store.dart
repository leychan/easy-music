import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:audio_service/audio_service.dart' show AudioServiceRepeatMode;
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:sqlite3/sqlite3.dart';

import '../music/song.dart' show resolveCoverUrl;
import 'audio_quality.dart';
import 'track.dart';

class SavedSession {
  const SavedSession(this.tracks, this.index, this.position);

  final List<Track> tracks;
  final int index;
  final Duration position;
}

class PlayedTrack {
  const PlayedTrack(this.track, this.playedAt);

  final Track track;
  final DateTime playedAt;
}

class ListeningCount {
  const ListeningCount(this.title, this.artist, this.count);
  final String title;
  final String artist;
  final int count;
}

/// 描述播放队列已确认落盘前态基础上的单步结构增量，供持久化事务按需走局部更新。
sealed class QueueMutation {
  const QueueMutation();
}

class QueueMoveMutation extends QueueMutation {
  const QueueMoveMutation({
    required this.from,
    required this.to,
    required this.trackId,
    required this.destinationTrackId,
  });

  final int from;
  final int to;
  final String trackId;
  final String destinationTrackId;
}

class QueueRemoveMutation extends QueueMutation {
  const QueueRemoveMutation({
    required this.slot,
    required this.trackId,
  });

  final int slot;
  final String trackId;
}

class SessionStore {
  SessionStore(String path) : _path = path, _database = sqlite3.open(path) {
    try {
      // 开启 WAL 并配置短暂 busy_timeout，避免后台定期写盘与前台写队列瞬间撞锁报错。
      _database.execute(
        'PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL; PRAGMA busy_timeout = 500;',
      );
      final version = _database.select('PRAGMA user_version').single['user_version'] as int;
      if (version < 3) _migrate();
    } catch (_) {
      _database.close();
      rethrow;
    }
  }

  void _migrate() {
    _database.execute('BEGIN IMMEDIATE');
    try {
      // 另一个实例可能已在等待写锁时迁移完毕。
      final version = _database.select('PRAGMA user_version').single['user_version'] as int;
      if (version == 0) {
        _createTables();
        // 旧版没有记录结构版本，可能已拥有部分或全部新增列。
        _addMissingColumns('queue', {
          'artist': 'TEXT',
          'art_uri': 'TEXT',
          'duration_ms': 'INTEGER',
          'album_audio_id': 'INTEGER NOT NULL DEFAULT 0',
          'album_id': 'INTEGER NOT NULL DEFAULT 0',
          'audio_quality': 'TEXT',
        });
        _addMissingColumns('playback_settings', {
          'volume': 'REAL NOT NULL DEFAULT 1',
          'audio_quality': "TEXT NOT NULL DEFAULT '128'",
        });
      }
      if (version < 2) {
        _addMissingColumns('playback', {'revision': 'INTEGER NOT NULL DEFAULT 0'});
        _database.execute('PRAGMA user_version = 2');
      }
      if (version < 3) {
        _database.execute('''
          CREATE TABLE IF NOT EXISTS lyric_offsets (
            track_id TEXT PRIMARY KEY,
            offset_ms INTEGER NOT NULL
          );
        ''');
        _database.execute('PRAGMA user_version = 3');
      }
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  void _createTables() {
    _database.execute('''
      CREATE TABLE IF NOT EXISTS queue (
        slot INTEGER PRIMARY KEY,
        id TEXT NOT NULL UNIQUE,
        title TEXT NOT NULL,
        source TEXT NOT NULL,
        lyrics TEXT
      );
      CREATE TABLE IF NOT EXISTS playback (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        queue_index INTEGER NOT NULL,
        position_ms INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS playback_settings (
        singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
        repeat_mode TEXT NOT NULL,
        speed REAL NOT NULL,
        volume REAL NOT NULL DEFAULT 1,
        audio_quality TEXT NOT NULL DEFAULT '128'
      );
      CREATE TABLE IF NOT EXISTS playback_history (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        source TEXT NOT NULL,
        lyrics TEXT,
        artist TEXT,
        art_uri TEXT,
        duration_ms INTEGER,
        album_audio_id INTEGER NOT NULL,
        album_id INTEGER NOT NULL,
        played_at_us INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS playback_stats (
        id TEXT PRIMARY KEY,
        title TEXT NOT NULL,
        artist TEXT NOT NULL,
        play_count INTEGER NOT NULL,
        played_at_us INTEGER NOT NULL
      );
      CREATE TABLE IF NOT EXISTS app_preferences (
        name TEXT PRIMARY KEY,
        value TEXT NOT NULL
      );
      CREATE TABLE IF NOT EXISTS lyric_offsets (
        track_id TEXT PRIMARY KEY,
        offset_ms INTEGER NOT NULL
      );
    ''');
  }

  final Database _database;
  final String _path;
  int? _positionRevision;
  /// 最近一次本连接确认磁盘队列与内存一致时的 `playback.revision`；外部推进 revision 后立即失效。
  int? _trustedQueueRevision;
  _PeriodicPositionWriter? _periodicWriter;
  int _periodicWriterStartCount = 0;
  bool _closed = false;
  static const _historyLimit = 100;

  /// 队列槽位逐行平移超过此行数时，单事务直接退回全量写入；按真文件实测 5000 行内增量均优于整写。
  static const incrementalShiftThreshold = 5000;

  /// 真实磁盘数据库路径；内存库返回 `null`，供后台只读隔离连接判定。
  String? get databasePath => (_path == ':memory:' || _path.isEmpty) ? null : _path;

  @visibleForTesting
  int get periodicWriterStartCount => _periodicWriterStartCount;

  String? readPreference(String name) =>
      _database.select('SELECT value FROM app_preferences WHERE name = ?', [name])
          .firstOrNull?['value'] as String?;

  /// 仅当偏好值为 JSON 数组且字符数不超 [maxLength]、元素数不超 [maxItems] 时才返回正文；
  /// 超限时只返回字符长度，避免首屏同步把大块或旧缓存传到 Dart 侧解码。
  ({String? value, int? length}) readBoundedJsonArrayPreference(
    String name, {
    required int maxLength,
    required int maxItems,
  }) {
    final row = _database.select(
      "SELECT CASE WHEN LENGTH(value) <= ? AND json_valid(value) "
      "AND json_type(value) = 'array' AND json_array_length(value) <= ? "
      "THEN value ELSE NULL END AS value, LENGTH(value) AS len "
      'FROM app_preferences WHERE name = ?',
      [maxLength, maxItems, name],
    ).firstOrNull;
    if (row == null) return (value: null, length: null);
    return (value: row['value'] as String?, length: row['len'] as int?);
  }

  /// 仅查询偏好键是否存在及其字符长度，不向 Dart 侧传输大块正文。
  int? readPreferenceLength(String name) => _database
      .select('SELECT LENGTH(value) AS len FROM app_preferences WHERE name = ?', [name])
      .firstOrNull?['len'] as int?;

  void savePreference(String name, String value) => _database.execute(
    'INSERT INTO app_preferences (name, value) VALUES (?, ?) '
    'ON CONFLICT(name) DO UPDATE SET value = excluded.value',
    [name, value],
  );

  /// 一次查询指定前缀下的全部偏好键值，供分块缓存按账号隔离读取。
  Map<String, String> readPreferencesByPrefix(String prefix) {
    final rows = _database.select(
      'SELECT name, value FROM app_preferences WHERE name >= ? AND name < ?',
      [prefix, '$prefix\u{10FFFF}'],
    );
    return {
      for (final row in rows) row['name'] as String: row['value'] as String,
    };
  }

  /// 在单个 `BEGIN IMMEDIATE` 事务内原子写入与清理偏好项，避免分块缓存出现半写入或跨连接写竞争。
  void savePreferencesBatch(
    Map<String, String> values, {
    Iterable<String> delete = const [],
    String? deletePrefix,
  }) {
    _database.execute('BEGIN IMMEDIATE');
    try {
      _applyPreferencesBatch(values, delete: delete, deletePrefix: deletePrefix);
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  /// 在单个 `BEGIN IMMEDIATE` 事务内原子校验预期键值并执行写入/清理。
  ///
  /// 任一被校验键的数据库当前值与 [expected] 不符时立即回滚并返回 `false`，
  /// 保证跨连接/双实例场景下旧快照不会覆盖新数据或写出缺块元数据。
  bool savePreferencesBatchIfMatch(
    Map<String, String> values, {
    required Map<String, String?> expected,
    Iterable<String> delete = const [],
    String? deletePrefix,
  }) {
    _database.execute('BEGIN IMMEDIATE');
    try {
      for (final entry in expected.entries) {
        final actual = _database.select(
          'SELECT value FROM app_preferences WHERE name = ?',
          [entry.key],
        ).firstOrNull?['value'] as String?;
        if (actual != entry.value) {
          _database.execute('ROLLBACK');
          return false;
        }
      }
      _applyPreferencesBatch(values, delete: delete, deletePrefix: deletePrefix);
      _database.execute('COMMIT');
      return true;
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  void _applyPreferencesBatch(
    Map<String, String> values, {
    Iterable<String> delete = const [],
    String? deletePrefix,
  }) {
    for (final name in delete) {
      _database.execute('DELETE FROM app_preferences WHERE name = ?', [name]);
    }
    if (deletePrefix != null) {
      _database.execute(
        'DELETE FROM app_preferences WHERE name >= ? AND name < ?',
        [deletePrefix, '$deletePrefix\u{10FFFF}'],
      );
    }
    if (values.isNotEmpty) {
      final statement = _database.prepare(
        'INSERT INTO app_preferences (name, value) VALUES (?, ?) '
        'ON CONFLICT(name) DO UPDATE SET value = excluded.value',
      );
      try {
        for (final entry in values.entries) {
          statement.execute([entry.key, entry.value]);
        }
      } finally {
        statement.close();
      }
    }
  }

  /// 读取单首歌曲持久化的歌词时间偏移，未设置时返回零偏移。
  Duration readLyricOffset(String trackId) {
    final row = _database.select(
      'SELECT offset_ms FROM lyric_offsets WHERE track_id = ?',
      [trackId],
    ).firstOrNull;
    final ms = row?['offset_ms'] as int?;
    return ms == null ? Duration.zero : Duration(milliseconds: ms);
  }

  /// 保存单首歌曲的歌词时间偏移；归零时删除记录，避免无效数据堆积。
  void saveLyricOffset(String trackId, Duration offset) {
    if (offset == Duration.zero) {
      _database.execute('DELETE FROM lyric_offsets WHERE track_id = ?', [trackId]);
      return;
    }
    _database.execute(
      'INSERT INTO lyric_offsets (track_id, offset_ms) VALUES (?, ?) '
      'ON CONFLICT(track_id) DO UPDATE SET offset_ms = excluded.offset_ms',
      [trackId, offset.inMilliseconds],
    );
  }

  void _addMissingColumns(String table, Map<String, String> definitions) {
    final columns = {for (final row in _database.select('PRAGMA table_info($table)')) row['name']};
    for (final MapEntry(key: name, value: type) in definitions.entries) {
      if (!columns.contains(name)) {
        _database.execute('ALTER TABLE $table ADD COLUMN $name $type');
      }
    }
  }

  SavedSession read() {
    // 同一只读事务内一致读取队列、位置与 revision，确保可信队列基线与返回曲目严格对应。
    var inTransaction = false;
    try {
      _database.execute('BEGIN');
      inTransaction = true;
      // 老队列中的本地歌曲可能没有时长，优先复用上次实际播放时测出的值。
      final rows = _database.select('''
        SELECT queue.*, history.duration_ms AS played_duration_ms FROM queue
        LEFT JOIN playback_history AS history ON history.id = queue.id
        ORDER BY slot
      ''');
      final state = _database.select('SELECT * FROM playback').firstOrNull;
      _database.execute('COMMIT');
      inTransaction = false;
      final tracks = rows.map((row) {
        final track = _trackFromRow(row);
        final playedMs = row['played_duration_ms'] as int? ?? 0;
        return track.duration == Duration.zero && playedMs > 0
            ? track.copyWith(duration: Duration(milliseconds: playedMs)) : track;
      }).toList();
      final rev = state?['revision'] as int?;
      _positionRevision = rev;
      _trustedQueueRevision = rev;
      return SavedSession(
        tracks,
        (state?['queue_index'] as int?) ?? 0,
        Duration(milliseconds: (state?['position_ms'] as int?) ?? 0),
      );
    } catch (_) {
      _rollbackSafely(inTransaction);
      rethrow;
    }
  }

  static Track _trackFromRow(Row row) => Track(
    id: row['id'] as String,
    title: row['title'] as String,
    source: Uri.parse(row['source'] as String),
    lyrics: row['lyrics'] as String?,
    artist: (row['artist'] as String?) ?? '',
    duration: Duration(milliseconds: (row['duration_ms'] as int?) ?? 0),
    artUri: switch (resolveCoverUrl(row['art_uri'] as String? ?? '')) {
      final value when value.isNotEmpty => Uri.tryParse(value),
      _ => null,
    },
    albumAudioId: (row['album_audio_id'] as int?) ?? 0,
    albumId: (row['album_id'] as int?) ?? 0,
    audioQuality: row.containsKey('audio_quality')
        ? AudioQuality.fromApiName(row['audio_quality'])
        : null,
  );

  List<String>? readOriginalQueueOrder() {
    final raw = readPreference('shuffle_original');
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw);
      return decoded is List ? decoded.whereType<String>().toList() : null;
    } on FormatException {
      return null;
    }
  }

  void replaceQueue(SavedSession session, {List<String>? originalOrder}) =>
      _writeQueue(session, originalOrder: originalOrder);

  /// 分批加入歌单时只插入新曲目，前面的槽位已经按相同顺序保存。
  void appendQueue(SavedSession session, int firstNewSlot, {List<String>? originalOrder}) =>
      _writeQueue(session, originalOrder: originalOrder, firstNewSlot: firstNewSlot);

  /// 在单个 `BEGIN IMMEDIATE` 事务内增量持久化单曲移动；若位移超过阈值或版本/槽位不匹配，
  /// 则在同事务内安全退回全量快照写入，避免过期增量污染其他队列。
  ///
  /// 返回 `true` 表示本次走了增量平移路径，返回 `false` 表示已退回全量写入。
  bool moveQueueItem(
    SavedSession session, {
    required int from,
    required int to,
    required String trackId,
    required String destinationTrackId,
    List<String>? originalOrder,
    int incrementalThreshold = incrementalShiftThreshold,
  }) {
    final length = session.tracks.length;
    if (length == 0 ||
        from < 0 ||
        from >= length ||
        to < 0 ||
        to >= length ||
        from == to ||
        session.tracks[to].id != trackId) {
      replaceQueue(session, originalOrder: originalOrder);
      return false;
    }
    final distance = (from - to).abs();
    final previousPositionRevision = _positionRevision;
    final previousTrustedQueueRevision = _trustedQueueRevision;
    var inTransaction = false;
    try {
      _database.execute('BEGIN IMMEDIATE');
      inTransaction = true;
      final canIncremental =
          distance <= incrementalThreshold &&
          _canApplyIncrementalMove(
            session,
            from: from,
            to: to,
            trackId: trackId,
            destinationTrackId: destinationTrackId,
            expectedRevision: previousTrustedQueueRevision,
          );
      if (canIncremental) {
        // 先将源槽位移到空闲负槽位 -1，按空位方向逐个平移，再填回目标槽位，防止主键碰撞。
        _database.execute('UPDATE queue SET slot = -1 WHERE slot = ?', [from]);
        final shift = _database.prepare('UPDATE queue SET slot = ? WHERE slot = ?');
        try {
          if (from < to) {
            for (var slot = from + 1; slot <= to; slot++) {
              shift.execute([slot - 1, slot]);
            }
          } else {
            for (var slot = from - 1; slot >= to; slot--) {
              shift.execute([slot + 1, slot]);
            }
          }
        } finally {
          shift.close();
        }
        _database.execute('UPDATE queue SET slot = ? WHERE slot = -1', [to]);
        final nextRevision = _upsertPositionRow(session.index, session.position);
        savePreference('shuffle_original', jsonEncode(originalOrder));
        _database.execute('COMMIT');
        inTransaction = false;
        _positionRevision = nextRevision;
        _trustedQueueRevision = nextRevision;
        return true;
      }
      final nextRevision = _rewriteQueueRows(session, originalOrder: originalOrder);
      _database.execute('COMMIT');
      inTransaction = false;
      _positionRevision = nextRevision;
      _trustedQueueRevision = nextRevision;
      return false;
    } catch (_) {
      _rollbackSafely(inTransaction);
      _positionRevision = previousPositionRevision;
      _trustedQueueRevision = previousTrustedQueueRevision;
      rethrow;
    }
  }

  /// 在单个 `BEGIN IMMEDIATE` 事务内增量持久化单曲移除；尾删仅改 1 行，
  /// 中前段平移超过阈值或版本/槽位不匹配时在同事务内安全退回全量写入。
  ///
  /// 返回 `true` 表示本次走了增量删除路径，返回 `false` 表示已退回全量写入。
  bool removeQueueItem(
    SavedSession session, {
    required int slot,
    required String trackId,
    List<String>? originalOrder,
    int incrementalThreshold = incrementalShiftThreshold,
  }) {
    final previousLength = session.tracks.length + 1;
    if (slot < 0 || slot >= previousLength) {
      replaceQueue(session, originalOrder: originalOrder);
      return false;
    }
    final shiftCount = previousLength - 1 - slot;
    final previousPositionRevision = _positionRevision;
    final previousTrustedQueueRevision = _trustedQueueRevision;
    var inTransaction = false;
    try {
      _database.execute('BEGIN IMMEDIATE');
      inTransaction = true;
      final canIncremental =
          shiftCount <= incrementalThreshold &&
          _canApplyIncrementalRemove(
            session,
            slot: slot,
            trackId: trackId,
            previousLength: previousLength,
            expectedRevision: previousTrustedQueueRevision,
          );
      if (canIncremental) {
        _database.execute('DELETE FROM queue WHERE slot = ?', [slot]);
        if (shiftCount > 0) {
          final shift = _database.prepare('UPDATE queue SET slot = ? WHERE slot = ?');
          try {
            for (var current = slot + 1; current < previousLength; current++) {
              shift.execute([current - 1, current]);
            }
          } finally {
            shift.close();
          }
        }
        final nextRevision = _upsertPositionRow(session.index, session.position);
        savePreference('shuffle_original', jsonEncode(originalOrder));
        _database.execute('COMMIT');
        inTransaction = false;
        _positionRevision = nextRevision;
        _trustedQueueRevision = nextRevision;
        return true;
      }
      final nextRevision = _rewriteQueueRows(session, originalOrder: originalOrder);
      _database.execute('COMMIT');
      inTransaction = false;
      _positionRevision = nextRevision;
      _trustedQueueRevision = nextRevision;
      return false;
    } catch (_) {
      _rollbackSafely(inTransaction);
      _positionRevision = previousPositionRevision;
      _trustedQueueRevision = previousTrustedQueueRevision;
      rethrow;
    }
  }

  bool _canApplyIncrementalMove(
    SavedSession session, {
    required int from,
    required int to,
    required String trackId,
    required String destinationTrackId,
    required int? expectedRevision,
  }) {
    final length = session.tracks.length;
    final dbRevision = _database
        .select('SELECT revision FROM playback WHERE singleton = 1')
        .firstOrNull?['revision'] as int?;
    // 跨连接修改或尚未建立 revision 基线时，先重读判定并退回整写，避免过期增量套到别的队列。
    if (expectedRevision == null || dbRevision != expectedRevision) {
      return false;
    }
    final stats = _database.select(
      'SELECT COUNT(*) AS count, MIN(slot) AS min_slot, MAX(slot) AS max_slot FROM queue',
    ).single;
    if (stats['count'] != length ||
        stats['min_slot'] != 0 ||
        stats['max_slot'] != length - 1) {
      return false;
    }
    final fromId = _database
        .select('SELECT id FROM queue WHERE slot = ?', [from])
        .firstOrNull?['id'] as String?;
    if (fromId != trackId) return false;
    final toId = _database
        .select('SELECT id FROM queue WHERE slot = ?', [to])
        .firstOrNull?['id'] as String?;
    return toId == destinationTrackId;
  }

  bool _canApplyIncrementalRemove(
    SavedSession session, {
    required int slot,
    required String trackId,
    required int previousLength,
    required int? expectedRevision,
  }) {
    final dbRevision = _database
        .select('SELECT revision FROM playback WHERE singleton = 1')
        .firstOrNull?['revision'] as int?;
    if (expectedRevision == null || dbRevision != expectedRevision) {
      return false;
    }
    final stats = _database.select(
      'SELECT COUNT(*) AS count, MIN(slot) AS min_slot, MAX(slot) AS max_slot FROM queue',
    ).single;
    if (stats['count'] != previousLength ||
        stats['min_slot'] != 0 ||
        stats['max_slot'] != previousLength - 1) {
      return false;
    }
    final targetId = _database
        .select('SELECT id FROM queue WHERE slot = ?', [slot])
        .firstOrNull?['id'] as String?;
    if (targetId != trackId) return false;
    if (slot > 0) {
      final prevId = _database
          .select('SELECT id FROM queue WHERE slot = ?', [slot - 1])
          .firstOrNull?['id'] as String?;
      if (prevId != session.tracks[slot - 1].id) return false;
    }
    if (slot < session.tracks.length) {
      final nextId = _database
          .select('SELECT id FROM queue WHERE slot = ?', [slot + 1])
          .firstOrNull?['id'] as String?;
      if (nextId != session.tracks[slot].id) return false;
    }
    return true;
  }

  void _writeQueue(
    SavedSession session, {required List<String>? originalOrder, int? firstNewSlot}
  ) {
    // 队列和播放位置一起提交，避免重启时位置指向旧队列。
    final previousPositionRevision = _positionRevision;
    final previousTrustedQueueRevision = _trustedQueueRevision;
    var inTransaction = false;
    try {
      _database.execute('BEGIN IMMEDIATE');
      inTransaction = true;
      var effectiveFirstNewSlot = firstNewSlot;
      if (effectiveFirstNewSlot != null) {
        final dbRevision = _database
            .select('SELECT revision FROM playback WHERE singleton = 1')
            .firstOrNull?['revision'] as int?;
        final stats = _database.select(
          'SELECT COUNT(*) AS count, MIN(slot) AS min_slot, MAX(slot) AS max_slot FROM queue',
        ).single;
        // 仅当本连接仍持有已确认一致的队列基线、磁盘 revision 匹配且边界槽位吻合时才走尾加，
        // 否则在同事务退回全量写入，防止跨连接等长换单后混写。
        var prefixMatches =
            effectiveFirstNewSlot > 0 &&
            effectiveFirstNewSlot <= session.tracks.length &&
            previousTrustedQueueRevision != null &&
            dbRevision == previousTrustedQueueRevision &&
            stats['count'] == effectiveFirstNewSlot &&
            stats['min_slot'] == 0 &&
            stats['max_slot'] == effectiveFirstNewSlot - 1;
        if (prefixMatches) {
          final firstId = _database
              .select('SELECT id FROM queue WHERE slot = 0')
              .firstOrNull?['id'] as String?;
          final lastId = _database
              .select('SELECT id FROM queue WHERE slot = ?', [effectiveFirstNewSlot - 1])
              .firstOrNull?['id'] as String?;
          prefixMatches =
              firstId == session.tracks[0].id &&
              lastId == session.tracks[effectiveFirstNewSlot - 1].id;
        }
        if (!prefixMatches) effectiveFirstNewSlot = null;
      }
      final nextRevision = _rewriteQueueRows(
        session,
        originalOrder: originalOrder,
        firstNewSlot: effectiveFirstNewSlot,
      );
      _database.execute('COMMIT');
      inTransaction = false;
      _positionRevision = nextRevision;
      _trustedQueueRevision = nextRevision;
    } catch (_) {
      _rollbackSafely(inTransaction);
      _positionRevision = previousPositionRevision;
      _trustedQueueRevision = previousTrustedQueueRevision;
      rethrow;
    }
  }

  int _rewriteQueueRows(
    SavedSession session, {
    required List<String>? originalOrder,
    int? firstNewSlot,
  }) {
    if (firstNewSlot == null) _database.execute('DELETE FROM queue');
    final insert = _database.prepare(
      'INSERT INTO queue (slot, id, title, source, lyrics, artist, art_uri, duration_ms, album_audio_id, album_id, audio_quality) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
    );
    try {
      for (var slot = firstNewSlot ?? 0; slot < session.tracks.length; slot++) {
        final track = session.tracks[slot];
        insert.execute([
          slot,
          track.id,
          track.title,
          track.source.toString(),
          track.lyrics,
          track.artist,
          track.artUri?.toString(),
          track.duration.inMilliseconds,
          track.albumAudioId,
          track.albumId,
          track.audioQuality?.apiName,
        ]);
      }
    } finally {
      insert.close();
    }
    final nextRevision = _upsertPositionRow(session.index, session.position);
    savePreference('shuffle_original', jsonEncode(originalOrder));
    return nextRevision;
  }

  int _upsertPositionRow(int index, Duration position) {
    final rows = _database.select(
      '''
      INSERT INTO playback (singleton, queue_index, position_ms, revision) VALUES (1, ?, ?, 1)
      ON CONFLICT (singleton) DO UPDATE SET
        queue_index = excluded.queue_index,
        position_ms = excluded.position_ms,
        revision = playback.revision + 1
      RETURNING revision
    ''',
      [index, position.inMilliseconds],
    );
    return rows.single['revision'] as int;
  }

  void _rollbackSafely(bool inTransaction) {
    if (!inTransaction) return;
    try {
      _database.execute('ROLLBACK');
    } catch (_) {}
  }

  void savePosition(int index, Duration position) {
    final previousPositionRevision = _positionRevision;
    final previousTrustedQueueRevision = _trustedQueueRevision;
    var inTransaction = false;
    try {
      _database.execute('BEGIN IMMEDIATE');
      inTransaction = true;
      final beforeRevision = _database
          .select('SELECT revision FROM playback WHERE singleton = 1')
          .firstOrNull?['revision'] as int?;
      final nextRevision = _upsertPositionRow(index, position);
      _database.execute('COMMIT');
      inTransaction = false;
      _positionRevision = nextRevision;
      // 仅当写锁内证实磁盘 revision 仍等于本连接队列基线时，才同步推进队列基线；
      // 若外部连接曾写入过磁盘，立即吊销增量资格，后续队列改动走安全整写。
      _trustedQueueRevision =
          previousTrustedQueueRevision != null &&
              beforeRevision == previousTrustedQueueRevision
          ? nextRevision
          : null;
    } catch (_) {
      _rollbackSafely(inTransaction);
      _positionRevision = previousPositionRevision;
      _trustedQueueRevision = previousTrustedQueueRevision;
      rethrow;
    }
  }

  Future<void> savePeriodicPosition(int index, Duration position) async {
    if (_closed) return;
    final path = _path;
    if (path == ':memory:' || path.isEmpty) {
      savePosition(index, position);
      return;
    }
    final revision = _positionRevision ??= _database
        .select('SELECT revision FROM playback WHERE singleton = 1')
        .firstOrNull?['revision'] as int?;
    if (revision == null) return;
    final milliseconds = position.inMilliseconds;
    // 复用单个后台写入 Isolate 与数据库连接，避免每轮定时保存都新建线程并开关 SQLite。
    var writer = _periodicWriter;
    if (writer == null || writer.closed) {
      writer = _PeriodicPositionWriter(path);
      _periodicWriter = writer;
      _periodicWriterStartCount++;
    }
    try {
      await writer.write(index, milliseconds, revision);
    } catch (_) {
      if (identical(_periodicWriter, writer)) {
        _periodicWriter = null;
      }
      writer.close();
      rethrow;
    }
  }

  void updateQueueDetails(Track track) => _database.execute(
    'UPDATE queue SET lyrics = ?, art_uri = ? WHERE id = ?',
    [track.lyrics, track.artUri?.toString(), track.id],
  );

  ({
    AudioServiceRepeatMode repeatMode,
    double speed,
    double volume,
    AudioQuality preferredQuality,
  }) readSettings() {
    final row = _database.select('SELECT * FROM playback_settings').firstOrNull;
    return (
      repeatMode: switch (row?['repeat_mode']) {
        'one' => AudioServiceRepeatMode.one,
        'all' => AudioServiceRepeatMode.all,
        _ => AudioServiceRepeatMode.none,
      },
      speed: switch (row?['speed']) {
        final num value when value >= 0.5 && value <= 2 => value.toDouble(),
        _ => 1.0,
      },
      volume: switch (row?['volume']) {
        final num value when value >= 0 && value <= 1 => value.toDouble(),
        _ => 1.0,
      },
      preferredQuality:
          AudioQuality.fromApiName(row?['audio_quality']) ?? AudioQuality.standard,
    );
  }

  void saveSettings(
    AudioServiceRepeatMode repeatMode,
    double speed, {
    required double volume,
    required AudioQuality preferredQuality,
  }) {
    _database.execute(
      '''
      INSERT INTO playback_settings (singleton, repeat_mode, speed, volume, audio_quality)
      VALUES (1, ?, ?, ?, ?)
      ON CONFLICT (singleton) DO UPDATE SET
        repeat_mode = excluded.repeat_mode,
        speed = excluded.speed,
        volume = excluded.volume,
        audio_quality = excluded.audio_quality
      ''',
      [repeatMode.name, speed, volume, preferredQuality.apiName],
    );
  }

  List<PlayedTrack> readHistory() => [
    for (final row in _database.select(
      'SELECT * FROM playback_history ORDER BY played_at_us DESC, rowid DESC',
    ))
      PlayedTrack(
        _trackFromRow(row),
        DateTime.fromMicrosecondsSinceEpoch(row['played_at_us'] as int),
      ),
  ];

  /// 补写封面和歌词，保留原来的播放时间与统计次数。
  void updateHistoryDetails(Track track) => _database.execute(
    'UPDATE playback_history SET lyrics = COALESCE(?, lyrics), '
    'art_uri = COALESCE(?, art_uri) WHERE id = ?',
    [track.lyrics, track.artUri?.toString(), track.id],
  );

  void recordPlayed(Track track, DateTime playedAt) {
    // 在线歌曲历史保留曲目身份，重播时重新取地址。
    final hash = track.kugouHash;
    final source = track.isCloud
        ? Uri(scheme: 'kugou-cloud', path: track.id)
        : (hash == null ? track.source : Uri(scheme: 'kugou', path: hash));
    _database.execute('BEGIN');
    try {
      _database.execute(
        '''
        INSERT INTO playback_history
          (id, title, source, lyrics, artist, art_uri, duration_ms, album_audio_id, album_id, played_at_us)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT (id) DO UPDATE SET
          title = excluded.title,
          source = excluded.source,
          lyrics = COALESCE(excluded.lyrics, playback_history.lyrics),
          artist = excluded.artist,
          art_uri = COALESCE(excluded.art_uri, playback_history.art_uri),
          duration_ms = excluded.duration_ms,
          album_audio_id = COALESCE(NULLIF(excluded.album_audio_id, 0), playback_history.album_audio_id),
          album_id = COALESCE(NULLIF(excluded.album_id, 0), playback_history.album_id),
          played_at_us = excluded.played_at_us
        ''',
        [
          track.id, track.title, source.toString(), track.lyrics, track.artist,
          track.artUri?.toString(), track.duration.inMilliseconds,
          track.albumAudioId, track.albumId, playedAt.microsecondsSinceEpoch,
        ],
      );
      _database.execute(
        '''
        INSERT INTO playback_stats (id, title, artist, play_count, played_at_us)
        VALUES (?, ?, ?, 1, ?)
        ON CONFLICT(id) DO UPDATE SET
          title = excluded.title,
          artist = excluded.artist,
          play_count = playback_stats.play_count + 1,
          played_at_us = excluded.played_at_us
        ''',
        [track.id, track.title, track.artist, playedAt.microsecondsSinceEpoch],
      );
      _database.execute(
        '''
        DELETE FROM playback_history WHERE id IN (
          SELECT id FROM playback_history
          ORDER BY played_at_us DESC, rowid DESC LIMIT -1 OFFSET ?
        )
        ''',
        [_historyLimit],
      );
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      rethrow;
    }
  }

  void removeHistory(String id) {
    _database.execute('DELETE FROM playback_history WHERE id = ?', [id]);
  }

  ({int plays, int songs, List<ListeningCount> top}) readListeningStats() {
    final totals = _database.select(
      'SELECT COALESCE(SUM(play_count), 0) AS plays, COUNT(*) AS songs FROM playback_stats',
    ).single;
    final top = _database.select(
      'SELECT title, artist, play_count FROM playback_stats '
      'ORDER BY play_count DESC, played_at_us DESC LIMIT 10',
    );
    return (
      plays: totals['plays'] as int,
      songs: totals['songs'] as int,
      top: [
        for (final row in top)
          ListeningCount(row['title'] as String, row['artist'] as String, row['play_count'] as int),
      ],
    );
  }

  void close() {
    _closed = true;
    _periodicWriter?.close();
    _periodicWriter = null;
    _database.close();
  }
}

/// 复用单一后台 Isolate 持久连接写定期进度，减少线程创建和 SQLite 反复开关开销。
class _PeriodicPositionWriter {
  _PeriodicPositionWriter(this._path) {
    _responses.listen(_onMessage);
    _ready = _start();
  }

  final String _path;
  final _responses = ReceivePort();
  final _pending = <int, Completer<void>>{};
  late final Future<SendPort> _ready;
  SendPort? _commands;
  int _nextSeq = 0;
  bool _closed = false;

  bool get closed => _closed;

  Future<SendPort> _start() async {
    final handshake = Completer<SendPort>();
    _handshake = handshake;
    await Isolate.spawn(
      _workerEntry,
      (_path, _responses.sendPort),
      debugName: 'EasyMusicPeriodicProgressWriter',
    );
    final port = await handshake.future;
    if (_closed) {
      port.send(null);
      throw StateError('Periodic writer closed');
    }
    _commands = port;
    return port;
  }

  Completer<SendPort>? _handshake;

  void _onMessage(dynamic message) {
    if (message is SendPort) {
      final handshake = _handshake;
      _handshake = null;
      if (handshake != null && !handshake.isCompleted) {
        handshake.complete(message);
      }
      return;
    }
    if (message is (int, String?)) {
      final (seq, error) = message;
      if (seq == 0 && error != null) {
        final handshake = _handshake;
        _handshake = null;
        if (handshake != null && !handshake.isCompleted) {
          handshake.completeError(Exception(error));
        }
        return;
      }
      final completer = _pending.remove(seq);
      if (completer == null || completer.isCompleted) return;
      if (error == null) {
        completer.complete();
      } else {
        completer.completeError(Exception(error));
      }
    }
  }

  Future<void> write(int index, int milliseconds, int revision) async {
    if (_closed) return;
    final port = _commands ?? await _ready;
    if (_closed) return;
    final seq = ++_nextSeq;
    final completer = Completer<void>();
    _pending[seq] = completer;
    port.send((seq, index, milliseconds, revision));
    await completer.future;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    final handshake = _handshake;
    _handshake = null;
    if (handshake != null && !handshake.isCompleted) {
      handshake.completeError(StateError('Periodic writer closed'));
    }
    _commands?.send(null);
    _commands = null;
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.complete();
    }
    _pending.clear();
    _responses.close();
  }

  static void _workerEntry((String, SendPort) init) {
    final (path, reply) = init;
    final inbox = ReceivePort();
    Database? database;
    PreparedStatement? update;
    try {
      database = sqlite3.open(path, mode: OpenMode.readWrite);
      database.execute('PRAGMA synchronous = NORMAL; PRAGMA busy_timeout = 500;');
      // 更晚的暂停、跳转或换队列会推进版本，旧定时任务不能覆盖它。
      update = database.prepare(
        'UPDATE playback SET queue_index = ?, position_ms = ? WHERE singleton = 1 AND revision = ?',
      );
    } catch (error) {
      update?.close();
      database?.close();
      inbox.close();
      reply.send((0, error.toString()));
      return;
    }
    reply.send(inbox.sendPort);
    inbox.listen((message) {
      if (message == null) {
        update?.close();
        database?.close();
        inbox.close();
        return;
      }
      if (message is (int, int, int, int)) {
        final (seq, index, milliseconds, revision) = message;
        try {
          update!.execute([index, milliseconds, revision]);
          reply.send((seq, null));
        } catch (error) {
          reply.send((seq, error.toString()));
        }
      }
    });
  }
}
