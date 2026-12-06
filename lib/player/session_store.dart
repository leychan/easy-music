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
  _PeriodicPositionWriter? _periodicWriter;
  int _periodicWriterStartCount = 0;
  bool _closed = false;
  static const _historyLimit = 100;

  @visibleForTesting
  int get periodicWriterStartCount => _periodicWriterStartCount;

  String? readPreference(String name) =>
      _database.select('SELECT value FROM app_preferences WHERE name = ?', [name])
          .firstOrNull?['value'] as String?;

  void savePreference(String name, String value) => _database.execute(
    'INSERT INTO app_preferences (name, value) VALUES (?, ?) '
    'ON CONFLICT(name) DO UPDATE SET value = excluded.value',
    [name, value],
  );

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
    // 老队列中的本地歌曲可能没有时长，优先复用上次实际播放时测出的值。
    final rows = _database.select('''
      SELECT queue.*, history.duration_ms AS played_duration_ms FROM queue
      LEFT JOIN playback_history AS history ON history.id = queue.id
      ORDER BY slot
    ''');
    final tracks = rows.map((row) {
      final track = _trackFromRow(row);
      final playedMs = row['played_duration_ms'] as int? ?? 0;
      return track.duration == Duration.zero && playedMs > 0
          ? track.copyWith(duration: Duration(milliseconds: playedMs)) : track;
    }).toList();
    final state = _database.select('SELECT * FROM playback').firstOrNull;
    return SavedSession(
      tracks,
      (state?['queue_index'] as int?) ?? 0,
      Duration(milliseconds: (state?['position_ms'] as int?) ?? 0),
    );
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

  void _writeQueue(
    SavedSession session, {required List<String>? originalOrder, int? firstNewSlot}
  ) {
    // 队列和播放位置一起提交，避免重启时位置指向旧队列。
    final previousRevision = _positionRevision;
    _database.execute('BEGIN');
    try {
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
      savePosition(session.index, session.position);
      savePreference('shuffle_original', jsonEncode(originalOrder));
      _database.execute('COMMIT');
    } catch (_) {
      _database.execute('ROLLBACK');
      _positionRevision = previousRevision;
      rethrow;
    }
  }

  void savePosition(int index, Duration position) {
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
    _positionRevision = rows.single['revision'] as int;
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
