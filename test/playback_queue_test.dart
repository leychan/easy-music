import 'dart:async';
import 'dart:io';

import 'package:audio_service/audio_service.dart';
import 'package:easy_music/player/audio_quality.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/track.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_playback_engine.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Track track(String id) => Track.online(id, 'https://example.org/$id.mp3');

  test('冷启动续播时保持已选曲目和进度，加载完成后跟随引擎切歌', () async {
    final native = _NativePlayer(reportFirstTrackWhileLoading: true);
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    const savedPosition = Duration(milliseconds: 410);
    store.replaceQueue(SavedSession([track('first'), track('saved'), track('next')], 1, savedPosition));
    final player = Playback(store);
    addTearDown(player.clearQueue);
    await player.restore();

    final items = <MediaItem?>[];
    final states = <PlaybackState>[];
    final media = player.mediaItem.listen(items.add);
    final playback = player.playbackState.listen(states.add);
    addTearDown(media.cancel);
    addTearDown(playback.cancel);
    final ready = player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    );
    await player.play();
    await ready.timeout(const Duration(seconds: 2));
    await Future<void>.delayed(Duration.zero);

    expect(items.map((item) => item?.id), ['saved', 'saved']);
    expect(items.map((item) => item?.duration), [null, const Duration(seconds: 1)]);
    expect(states.any((state) => state.processingState == AudioProcessingState.loading), isTrue);
    expect(states.map((state) => state.queueIndex), everyElement(1));
    expect(states.map((state) => state.updatePosition), everyElement(greaterThanOrEqualTo(savedPosition)));

    await native.emit(index: 2);
    await Future<void>.delayed(Duration.zero);
    expect(items.last?.id, 'next');
    expect(player.index, 2);
  });

  test('冷启动无需播放即可恢复历史时长、进度及拖动位置', () async {
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final song = track('saved');
    const total = Duration(minutes: 3);
    const elapsed = Duration(seconds: 40);
    store.replaceQueue(SavedSession([track('first'), song], 1, elapsed));
    store.recordPlayed(song.copyWith(duration: total), DateTime.now());
    final player = Playback(store);
    addTearDown(player.clearQueue);
    await player.restore();
    expect(player.mediaItem.value?.duration, total);
    expect(player.position, elapsed);
    await player.seek(const Duration(minutes: 1));
    expect(player.position, const Duration(minutes: 1));
    expect(store.read().position, player.position);
    expect(player.playbackState.value.playing, isFalse);
  });

  test('进度和缓冲变化不刷新界面状态，追加队列会更新下一首按钮', () async {
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    await player.addTracks([track('first')]);
    final updates = <PlaybackUiState>[];
    final subscription = player.uiStateStream.listen(updates.add);
    addTearDown(subscription.cancel);
    await Future<void>.delayed(Duration.zero);
    expect(updates.single.queueIndex, 0);
    expect(updates.single.hasNext, isFalse);

    player.playbackState.add(player.playbackState.value.copyWith(
      updatePosition: const Duration(seconds: 1),
      bufferedPosition: const Duration(seconds: 10),
    ));
    await Future<void>.delayed(Duration.zero);
    expect(updates, hasLength(1));

    await player.addTracks([track('second')]);
    await Future<void>.delayed(Duration.zero);
    expect(updates, hasLength(2));
    expect(updates.last.hasNext, isTrue);
  });

  test('播放进度只在界面可见且订阅中定时刷新，定期写盘按前后台切换间隔', () async {
    const refreshPeriod = Duration(milliseconds: 200);
    const foregroundSavePeriod = Duration(seconds: 20);
    const backgroundSavePeriod = Duration(seconds: 45);
    final timers = <Duration, Timer>{};
    await runZoned(() async {
      final native = _NativePlayer();
      final store = SessionStore(':memory:');
      addTearDown(store.close);
      final player = Playback(store);
      addTearDown(player.clearQueue);
      await player.restore();
      expect(timers, isEmpty);
      final ready = player.playbackState.firstWhere(
        (state) => state.playing && state.processingState == AudioProcessingState.ready,
      );
      await player.replaceTracks([track('current')]);
      await ready;
      expect(timers.containsKey(refreshPeriod), isFalse);
      expect(timers[foregroundSavePeriod]?.isActive, isTrue);
      expect(player.progressSaveInterval, foregroundSavePeriod);

      final positions = <Duration>[];
      final subscription = player.positionStream.listen(positions.add);
      await Future<void>.delayed(Duration.zero);
      expect(timers[refreshPeriod]?.isActive, isTrue);

      player.setPlaybackUiVisible(false);
      expect(timers[refreshPeriod]?.isActive, isFalse);
      expect(timers[foregroundSavePeriod]?.isActive, isFalse);
      expect(timers[backgroundSavePeriod]?.isActive, isTrue);
      expect(player.progressSaveInterval, backgroundSavePeriod);
      final lastVisible = positions.last;
      await native.emit(index: 0, position: const Duration(milliseconds: 800));
      await Future<void>.delayed(Duration.zero);
      expect(positions.last, lastVisible);

      player.setPlaybackUiVisible(true);
      await Future<void>.delayed(Duration.zero);
      expect(timers[refreshPeriod]?.isActive, isTrue);
      expect(timers[backgroundSavePeriod]?.isActive, isFalse);
      expect(timers[foregroundSavePeriod]?.isActive, isTrue);
      expect(positions.last, greaterThanOrEqualTo(const Duration(milliseconds: 800)));

      await subscription.cancel();
      expect(timers[refreshPeriod]?.isActive, isFalse);
      final paused = player.positionStream.listen(positions.add);
      await player.pause();
      expect(timers[refreshPeriod]?.isActive, isFalse);
      expect(timers[foregroundSavePeriod]?.isActive, isFalse);
      expect(timers[backgroundSavePeriod]?.isActive, isFalse);
      expect(store.read().position, greaterThanOrEqualTo(const Duration(milliseconds: 800)));
      await paused.cancel();
    }, zoneSpecification: ZoneSpecification(
      createPeriodicTimer: (self, parent, zone, period, callback) {
        return timers[period] = parent.createPeriodicTimer(zone, period, callback);
      },
    ));
  });

  test('仅 bufferedPosition 增长时跳过重复 playbackState 广播，位置跳变或暂停仍正常发布', () async {
    final native = _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    addTearDown(player.clearQueue);
    await player.restore();
    final ready = player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    );
    await player.replaceTracks([track('streamed')]);
    await ready;

    final emitted = <PlaybackState>[];
    final subscription = player.playbackState.skip(1).listen(emitted.add);
    addTearDown(subscription.cancel);

    await native.emit(
      index: 0,
      buffered: const Duration(seconds: 2),
      duration: const Duration(seconds: 30),
    );
    await native.emit(
      index: 0,
      buffered: const Duration(seconds: 5),
      duration: const Duration(seconds: 30),
    );
    await native.emit(
      index: 0,
      buffered: const Duration(seconds: 9),
      duration: const Duration(seconds: 30),
    );
    await Future<void>.delayed(Duration.zero);
    expect(emitted, isEmpty);

    await native.emit(
      index: 0,
      position: const Duration(seconds: 3),
      buffered: const Duration(seconds: 12),
      duration: const Duration(seconds: 30),
    );
    await Future<void>.delayed(Duration.zero);
    expect(emitted, hasLength(1));
    expect(emitted.single.updatePosition, greaterThanOrEqualTo(const Duration(seconds: 3)));

    await player.pause();
    await Future<void>.delayed(Duration.zero);
    expect(emitted.last.playing, isFalse);
  });

  test('清空队列同时清掉播放状态和持久化数据，较早的整单请求不会恢复队列', () async {
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    await player.addTracks([track('old')]);
    final pending = Completer<List<Track>>();
    const preview = MediaItem(id: 'late', title: '新歌单首曲');
    final replacing = player.replaceTracks(pending.future, preview: preview);
    expect(player.queuePreparation.value?.preview, same(preview));
    await player.clearQueue();
    expect(player.queuePreparation.value, isNull);
    pending.complete([track('late')]);
    expect(await replacing, isFalse);
    expect(player.tracks.value, isEmpty);
    expect(player.queue.value, isEmpty);
    expect(player.mediaItem.value, isNull);
    expect(player.position, Duration.zero);
    expect(player.playbackState.value.playing, isFalse);
    expect(store.read().tracks, isEmpty);
  });

  test('通知栏退出先保存并停止播放，在途的换队列请求不会重新播放', () async {
    final native = _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    final ready = player.playbackState.firstWhere(
      (state) => state.processingState == AudioProcessingState.ready && state.playing,
    );
    await player.replaceTracks([track('current')]);
    await ready.timeout(const Duration(seconds: 2));
    await native.emit(index: 0, position: const Duration(milliseconds: 500));
    player.startSleepTimer(const Duration(minutes: 1));
    final pending = Completer<List<Track>>();
    final replacing = player.replaceTracks(pending.future);

    var exited = false;
    player.onExit = () async {
      expect(player.playbackState.value.processingState, AudioProcessingState.idle);
      expect(player.playbackState.value.playing, isFalse);
      expect(player.sleepDeadline.value, isNull);
      expect(store.read().position, greaterThanOrEqualTo(const Duration(milliseconds: 500)));
      exited = true;
    };
    await player.customAction('dev.easymusic.easy_music.EXIT');
    expect(exited, isTrue);

    pending.complete([track('late')]);
    expect(await replacing, isFalse);
    expect(store.read().tracks.map((item) => item.id), ['current']);
  });

  test('播放全部清除旧队列的随机模式，按列表顺序开始并保存', () async {
    _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    await player.addTracks([track('old')]);
    await player.setShuffleMode(AudioServiceShuffleMode.all);
    expect(player.playbackState.value.shuffleMode, AudioServiceShuffleMode.all);

    final ids = ['c', 'a', 'd', 'b'];
    final ready = player.playbackState.firstWhere(
      (state) => state.processingState == AudioProcessingState.ready,
    );
    expect(await player.replaceTracks(ids.map(track).toList()), isTrue);
    await ready.timeout(const Duration(seconds: 2));

    expect(player.tracks.value.map((item) => item.id), ids);
    expect(player.queue.value.map((item) => item.id), ids);
    expect(player.index, 0);
    expect(player.playbackState.value.shuffleMode, AudioServiceShuffleMode.none);
    expect(store.read().tracks.map((item) => item.id), ids);
    expect(store.readOriginalQueueOrder(), isNull);
    await player.clearQueue();
  });

  test('重复点播会更新已有酷狗歌曲的专辑曲目编号', () async {
    _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    final old = track('kg:abc').copyWith(albumAudioId: 17);
    await player.addTracks([old]);

    await player.playTracks([old.copyWith(albumAudioId: 42)]);

    expect(player.tracks.value.single.albumAudioId, 42);
    expect(store.read().tracks.single.albumAudioId, 42);
    await player.clearQueue();
  });

  test('点播新歌后插到当前曲目下一位，已有歌曲沿用原位置', () async {
    _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    addTearDown(player.clearQueue);
    await player.addTracks(['a', 'b', 'c', 'd'].map(track).toList());
    await player.skipToQueueItem(1);

    await player.playTracks([track('new')]);

    final order = ['a', 'b', 'new', 'c', 'd'];
    expect(player.queue.value.map((item) => item.id), order);
    expect(player.mediaItem.value?.id, 'new');
    expect(store.read().tracks.map((item) => item.id), order);
    expect(store.read().index, 2);
    await player.skipToNext();
    expect(player.mediaItem.value?.id, 'c');
    await player.playTracks([track('a')]);
    expect(player.mediaItem.value?.id, 'a');
    expect(player.queue.value.map((item) => item.id), order);

    final playback = player.trackPlayback;
    expect(await player.addTracks([track('tail')]), isTrue);
    expect(await player.addTracks([track('tail')]), isFalse);
    expect(player.trackPlayback, playback);
    expect(store.read().tracks.map((item) => item.id), [...order, 'tail']);
  });

  test('随机播放时点播新歌，关闭随机后仍排在当时的曲目后面', () async {
    _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    addTearDown(player.clearQueue);
    await player.addTracks(['a', 'b', 'c'].map(track).toList());
    await player.skipToQueueItem(1);
    await player.setShuffleMode(AudioServiceShuffleMode.all);
    final order = player.queue.value.map((item) => item.id).toList()..insert(1, 'new');

    await player.playTracks([track('new')]);

    expect(player.queue.value.map((item) => item.id), order);
    expect(player.mediaItem.value?.id, 'new');
    await player.setShuffleMode(AudioServiceShuffleMode.none);
    expect(player.queue.value.map((item) => item.id), ['a', 'b', 'new', 'c']);
    expect(player.mediaItem.value?.id, 'new');
  });

  test('播放顺序依次切换顺序播放、列表循环、单曲循环、随机播放并恢复原顺序，且不中断播放', () async {
    final native = _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    addTearDown(player.clearQueue);
    await player.addTracks(['a', 'b', 'c', 'd'].map(track).toList());
    await player.skipToQueueItem(1);
    await player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    final loadsBeforeCycle = native.loadedIndices.length;
    final stopsBeforeCycle = native.stops;
    expect(player.playbackState.value.playing, isTrue);
    expect(player.playbackState.value.repeatMode, AudioServiceRepeatMode.none);
    expect(player.playbackState.value.shuffleMode, AudioServiceShuffleMode.none);

    await player.cycleRepeatMode();
    expect(player.playbackState.value.repeatMode, AudioServiceRepeatMode.all);
    expect(player.playbackState.value.shuffleMode, AudioServiceShuffleMode.none);

    await player.cycleRepeatMode();
    expect(player.playbackState.value.repeatMode, AudioServiceRepeatMode.one);
    expect(player.playbackState.value.shuffleMode, AudioServiceShuffleMode.none);

    await player.cycleRepeatMode();
    expect(player.playbackState.value.shuffleMode, AudioServiceShuffleMode.all);
    expect(player.playbackState.value.repeatMode, AudioServiceRepeatMode.all);
    expect(player.tracks.value[player.index].id, 'b');

    await player.cycleRepeatMode();
    expect(player.playbackState.value.shuffleMode, AudioServiceShuffleMode.none);
    expect(player.playbackState.value.repeatMode, AudioServiceRepeatMode.none);
    expect(player.tracks.value.map((item) => item.id), ['a', 'b', 'c', 'd']);
    expect(player.tracks.value[player.index].id, 'b');
    expect(player.playbackState.value.playing, isTrue);
    expect(native.loadedIndices.length, loadsBeforeCycle);
    expect(native.stops, stopsBeforeCycle);
  });

  test('整单播放先开播，追加时保持选曲，清空会取消剩余批次', () async {
    _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    final batches = StreamController<List<Track>>();
    addTearDown(batches.close);
    final ready = player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    );
    expect(await player.replaceTracks([track('first')], remaining: StreamIterator(batches.stream)), isTrue);
    await ready.timeout(const Duration(seconds: 2));
    expect(player.tracks.value.map((item) => item.id), ['first']);

    final appended = player.queue.firstWhere((queue) => queue.length == 2);
    batches.add([track('second')]);
    await appended.timeout(const Duration(seconds: 2));
    expect(player.trackPlayback, (trackId: 'first', playing: true));
    expect(store.read().tracks.map((item) => item.id), ['first', 'second']);

    await player.clearQueue();
    expect(batches.hasListener, isFalse);
    batches.add([track('late')]);
    expect(store.read().tracks, isEmpty);
  });

  test('FM 播完前一批后接上下一首，清空后丢弃在途推荐', () async {
    final native = _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    final requested = Completer<void>();
    final requestedAgain = Completer<void>();
    final firstBatch = Completer<List<Track>>();
    final secondBatch = Completer<List<Track>>();
    var requests = 0;

    await player.addTracks([track('old')]);
    await player.setRepeatMode(AudioServiceRepeatMode.all);
    expect(
      await player.replaceTracks(
        [track('fm1')],
        loadMore: () {
          if (requests++ == 0) {
            requested.complete();
            return firstBatch.future;
          }
          requestedAgain.complete();
          return secondBatch.future;
        },
      ),
      isTrue,
    );
    await requested.future.timeout(const Duration(seconds: 2));
    expect(player.tracks.value.map((item) => item.id), ['fm1']);
    expect(player.playbackState.value.repeatMode, AudioServiceRepeatMode.none);
    expect(store.readSettings().repeatMode, AudioServiceRepeatMode.all);

    final completed = player.playbackState.firstWhere(
      (state) => state.processingState == AudioProcessingState.completed,
    );
    await native.emit(index: 0, completed: true);
    await completed.timeout(const Duration(seconds: 2));
    firstBatch.complete([track('fm2')]);
    await requestedAgain.future.timeout(const Duration(seconds: 2));
    expect(player.tracks.value.map((item) => item.id), ['fm1', 'fm2']);
    expect(player.index, 1);
    expect(player.playbackState.value.playing, isTrue);

    await player.clearQueue();
    secondBatch.complete([track('fm3')]);
    await Future<void>.delayed(Duration.zero);
    expect(player.tracks.value, isEmpty);
    expect(player.playbackState.value.repeatMode, AudioServiceRepeatMode.all);
    expect(requests, 2);
  });

  test('FM 等待下一批时手动追加歌曲，下一首优先播队尾新歌', () async {
    _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    addTearDown(player.clearQueue);
    final requested = Completer<void>();
    final recommendations = Completer<List<Track>>();
    await player.replaceTracks([track('fm1')], loadMore: () {
      requested.complete();
      return recommendations.future;
    });
    await requested.future.timeout(const Duration(seconds: 2));
    await player.skipToNext();
    await player.addTracks([track('manual')]);
    final advanced = player.mediaItem.firstWhere((item) => item?.id == 'manual');
    recommendations.complete([track('fm2')]);
    await advanced.timeout(const Duration(seconds: 2));
    expect(player.tracks.value.map((item) => item.id), ['fm1', 'manual', 'fm2']);
  });

  for (final (name, slot, target, mode, wasPlaying, resumes) in [
    ('顺序播放删除队尾后暂停，可手动播放前一首', 4, 3, AudioServiceRepeatMode.none, true, false),
    ('单曲循环删除队尾后暂停，可手动播放前一首', 4, 3, AudioServiceRepeatMode.one, true, false),
    ('列表循环删除队尾，从队首接着播', 4, 0, AudioServiceRepeatMode.all, true, true),
    ('播放中删除中间曲目，接着播后一首', 2, 2, AudioServiceRepeatMode.none, true, true),
    ('暂停时删除队尾，保留暂停状态并可接着播', 4, 0, AudioServiceRepeatMode.all, false, false),
  ]) {
    test(name, () async {
      final native = _NativePlayer();
      final store = SessionStore(':memory:');
      final queue = [for (var i = 0; i < 5; i++) track('song-$i')];
      final remaining = [...queue]..removeAt(slot);
      store.replaceQueue(SavedSession(queue, slot, Duration.zero));
      final player = Playback(store);
      addTearDown(store.close);
      addTearDown(player.clearQueue);
      await player.restore();
      await player.setRepeatMode(mode);
      final ready = player.playbackState.firstWhere(
        (state) => state.queueIndex == slot &&
            state.processingState == AudioProcessingState.ready && state.playing,
      );
      await player.play();
      await ready.timeout(const Duration(seconds: 2));
      if (!wasPlaying) await player.pause();

      expect(await player.remove(queue[slot]), isTrue);
      expect(native.removals, 0);
      final selected = remaining[target].id;
      expect(player.tracks.value.map((item) => item.id), remaining.map((item) => item.id));
      expect(player.mediaItem.value?.id, selected);
      expect(store.read().index, target);
      expect(store.read().position, Duration.zero);
      if (!resumes) {
        expect(player.trackPlayback, (trackId: selected, playing: false));
        expect(native.loadedIndices, [slot]);
        await player.play();
      }
      await player.playbackState.firstWhere(
        (state) => state.queueIndex == target &&
            state.processingState == AudioProcessingState.ready && state.playing,
      ).timeout(const Duration(seconds: 2));
      expect(player.trackPlayback, (trackId: selected, playing: true));
      expect(native.loadedIndices, [slot, target]);
    });
  }

  for (final (name, freshFails, pauseDuringRefresh) in [
    ('删除队尾后队首音源失败，更新酷狗地址后继续播放', false, false),
    ('更新后的队首音源仍失败，停在队首且只重试一次', true, false),
    ('等待队首更新地址时暂停，迟到的结果不会自动播放', false, true),
  ]) {
    test(name, () async {
      final expired = Uri.parse('https://example.org/expired.mp3');
      final fresh = Uri.parse('https://example.org/fresh.mp3');
      final native = _NativePlayer(
        failLoad: (source) => source == expired || (freshFails && source == fresh),
      );
      final first = Track(id: 'kg:FIRST', title: '队首', source: expired, lyrics: '已有歌词');
      final last = track('last');
      final store = SessionStore(':memory:');
      store.replaceQueue(SavedSession([first, last], 1, Duration.zero));
      final player = Playback(store);
      addTearDown(store.close);
      addTearDown(player.clearQueue);
      final requested = Completer<Track>();
      final refreshed = Completer<Track?>();
      var requests = 0;
      player.refreshTrackSource = (track, _) {
        if (++requests == 1) requested.complete(track);
        return refreshed.future;
      };
      final failed = Completer<void>();
      player.message.addListener(() {
        if (player.message.value?.startsWith('播放失败') == true && !failed.isCompleted) {
          failed.complete();
        }
      });
      const timeout = Duration(seconds: 2);
      Future<void> waitForPlayback(int slot) => player.playbackState.firstWhere(
        (state) => state.queueIndex == slot &&
            state.processingState == AudioProcessingState.ready && state.playing,
      ).timeout(timeout);
      await player.restore();
      await player.setRepeatMode(AudioServiceRepeatMode.all);
      await player.play();
      await waitForPlayback(1);

      expect(await player.remove(last), isTrue);
      final requestedTrack = await requested.future.timeout(timeout);
      expect((requestedTrack.id, requestedTrack.source), (first.id, expired));
      expect(player.trackPlayback, (trackId: first.id, playing: false));
      if (pauseDuringRefresh) await player.pause();
      refreshed.complete(first.copyWith(source: fresh));

      if (pauseDuringRefresh) {
        await Future<void>.delayed(Duration.zero);
        expect(player.trackPlayback, (trackId: first.id, playing: false));
        expect(store.read().tracks.single.source, expired);
        expect(native.loadedIndices, [1, 0]);
      } else {
        if (freshFails) {
          await failed.future.timeout(timeout);
          expect(player.trackPlayback, (trackId: first.id, playing: false));
        } else {
          await waitForPlayback(0);
          expect(player.trackPlayback, (trackId: first.id, playing: true));
          expect(player.message.value, isNull);
        }
        expect(store.read().tracks.single.source, fresh);
        expect(store.read().tracks.single.lyrics, first.lyrics);
        expect(native.loadedIndices, [1, 0, 0]);
      }
      expect(requests, 1);
    });
  }

  for (final (name, manual, paused) in [
    ('自动下一首加载失败后，按引擎报告的曲目重新取址', false, false),
    ('播放中手动切歌卡在 seek 时，按所选曲目重新取址', true, false),
    ('暂停后手动点歌，音源失败时也会重新取址并播放', true, true),
  ]) {
    test(name, () async {
      final native = _NativePlayer(failSeekAt: manual ? 1 : null);
      final first = track('first');
      final failed = Track(
        id: 'kg:FAILED',
        title: '下一首',
        source: Uri.parse('https://example.org/old.mp3'),
      );
      final fresh = failed.copyWith(source: Uri.parse('https://example.org/fresh.mp3'));
      final store = SessionStore(':memory:');
      final player = Playback(store);
      addTearDown(store.close);
      addTearDown(player.clearQueue);
      final requested = <String>[];
      player.refreshTrackSource = (track, _) async {
        requested.add(track.id);
        return fresh;
      };
      const timeout = Duration(seconds: 2);
      Future<void> ready(int slot) => player.playbackState.firstWhere(
        (state) => state.queueIndex == slot &&
            state.processingState == AudioProcessingState.ready && state.playing,
      ).timeout(timeout);

      await player.replaceTracks([first, failed]);
      await ready(0);
      if (paused) await player.pause();

      if (manual) {
        await player.skipToQueueItem(1).timeout(timeout);
      } else {
        await native.emit(index: 1, loading: true);
        await native.emit(index: 1, errorCode: 0);
      }
      await ready(1);
      expect(requested, [failed.id]);
      expect(native.loadedIndices, [0, 1]);
      expect(player.trackPlayback, (trackId: failed.id, playing: true));
      expect(store.read().tracks.map((track) => track.source), [first.source, fresh.source]);
      expect(store.read().index, 1);
    });
  }

  test('从队列中间切到队尾后自动切歌或非酷狗曲目失败时，不会跳回旧索引且停止在出错曲目', () async {
    var shouldFailFirst = true;
    final native = _NativePlayer(
      failLoad: (source) => shouldFailFirst && source == Uri.parse('https://example.org/song-0.mp3'),
    );
    final queue = [for (var i = 0; i < 5; i++) track('song-$i')];
    final store = SessionStore(':memory:');
    // 模拟上次冷启动停在队列中间（索引 2）。
    store.replaceQueue(SavedSession(queue, 2, Duration.zero));
    final player = Playback(store);
    addTearDown(store.close);
    addTearDown(player.clearQueue);
    const timeout = Duration(seconds: 2);
    Future<void> ready(int slot) => player.playbackState.firstWhere(
      (state) => state.queueIndex == slot &&
          state.processingState == AudioProcessingState.ready && state.playing,
    ).timeout(timeout);
    await player.restore();
    await player.setRepeatMode(AudioServiceRepeatMode.all);
    await player.play();
    await ready(2);

    // 切到最后一首（索引 4）后，列表循环回到队首（索引 0）并触发播放报错。
    await player.skipToQueueItem(4);
    await ready(4);
    final failed = Completer<void>();
    player.message.addListener(() {
      if (player.message.value?.startsWith('播放失败') == true && !failed.isCompleted) {
        failed.complete();
      }
    });
    await native.emit(index: 0, loading: true);
    await native.emit(index: 0, errorCode: 0);
    await failed.future.timeout(timeout);

    // 必须停在出错的队首，不能跳回中间的 song-2，也不能卡在 playing=true。
    expect(player.index, 0);
    expect(player.mediaItem.value?.id, 'song-0');
    expect(player.trackPlayback, (trackId: 'song-0', playing: false));

    // 音源恢复后手动点击播放，加载的仍然是 song-0。
    shouldFailFirst = false;
    await player.play();
    await ready(0);
    expect(native.loadedIndices, [2, 0]);
    expect(player.trackPlayback, (trackId: 'song-0', playing: true));
  });

  test('列表循环删除队尾后，队首云盘歌曲地址失效时自动刷新并续播', () async {
    final expired = Uri.parse('https://example.org/cloud-expired.mp3');
    final fresh = Uri.parse('https://example.org/cloud-fresh.mp3');
    _NativePlayer(failLoad: (source) => source == expired);
    final cloudFirst = Track(id: 'cloud:100:HASH', title: '云盘队首', source: expired);
    final last = track('last');
    final store = SessionStore(':memory:');
    store.replaceQueue(SavedSession([cloudFirst, last], 1, Duration.zero));
    final player = Playback(store);
    addTearDown(store.close);
    addTearDown(player.clearQueue);
    final requested = <String>[];
    player.refreshTrackSource = (track, _) async {
      requested.add(track.id);
      return track.copyWith(source: fresh);
    };
    const timeout = Duration(seconds: 2);
    Future<void> ready(int slot) => player.playbackState.firstWhere(
      (state) => state.queueIndex == slot &&
          state.processingState == AudioProcessingState.ready && state.playing,
    ).timeout(timeout);
    await player.restore();
    await player.setRepeatMode(AudioServiceRepeatMode.all);
    await player.play();
    await ready(1);

    expect(await player.remove(last), isTrue);
    await ready(0);
    expect(requested, [cloudFirst.id]);
    expect(player.trackPlayback, (trackId: cloudFirst.id, playing: true));
    expect(store.read().tracks.single.source, fresh);
  });

  test('切歌命令先执行时，旧歌曲的列表暂停不会暂停当前歌曲', () async {
    _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    addTearDown(player.clearQueue);
    await player.replaceTracks([track('first'), track('second')]);
    await Future.wait([player.skipToNext(), player.pauseTrack('first')]);
    expect(player.trackPlayback, (trackId: 'second', playing: true));
    await player.pauseTrack('second');
    expect(player.trackPlayback.playing, isFalse);
  });

  test('播放从零淡入，暂停淡出后恢复设定音量', () async {
    final native = _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    await player.setVolume(0.6);
    await player.setFadeMilliseconds(100);
    final levels = <double>[];
    final subscription = player.volumeStream.listen(levels.add);
    addTearDown(subscription.cancel);

    final fadeIn = native.volumes.stream.firstWhere((level) => level == 0.6);
    await player.replaceTracks([track('fade')]);
    await fadeIn.timeout(const Duration(seconds: 2));
    expect(native.volumeWrites.first, 0);
    expect(native.volumeWrites, contains(inExclusiveRange(0, 0.6)));
    final afterStart = native.volumeWrites.length;
    await player.pause();
    final pauseVolumes = native.volumeWrites.skip(afterStart).toList();
    expect(pauseVolumes.first, inExclusiveRange(0, 0.6));
    expect(pauseVolumes, contains(0));
    expect(pauseVolumes.last, 0.6);
    expect(levels, everyElement(0.6));
    expect(store.readSettings().volume, 0.6);
    expect(player.playbackState.value.playing, isFalse);
    await player.clearQueue();
  });

  test('播放队列原生修改失败时回滚内存队列、引擎索引、随机顺序与播放状态', () async {
    var failMove = false;
    var failRemove = false;
    var failInsert = false;
    final native = _NativePlayer(
      failMethod: (call) =>
          (failMove && call.method == 'concatenatingMove') ||
          (failRemove && call.method == 'concatenatingRemoveRange') ||
          (failInsert && call.method == 'concatenatingInsertAll'),
    );
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    addTearDown(player.clearQueue);

    final initial = ['a', 'b', 'c'].map(track).toList();
    await player.replaceTracks(initial);
    await player.skipToQueueItem(1);
    await player.playbackState.firstWhere(
      (state) => state.queueIndex == 1 && state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    await native.emit(index: 1, position: const Duration(milliseconds: 350));

    // moveTrack 原生失败回滚
    final loadsBeforeMove = native.loadedIndices.length;
    failMove = true;
    await expectLater(player.moveTrack('a', 'c'), throwsA(isA<PlatformException>()));
    failMove = false;
    await player.playbackState.firstWhere(
      (state) =>
          native.loadedIndices.length > loadsBeforeMove &&
          state.queueIndex == 1 &&
          state.playing &&
          state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    expect(player.tracks.value.map((item) => item.id), ['a', 'b', 'c']);
    expect(player.queue.value.map((item) => item.id), ['a', 'b', 'c']);
    expect(store.read().tracks.map((item) => item.id), ['a', 'b', 'c']);
    expect(player.index, 1);

    // remove 非当前曲目原生失败回滚
    final loadsBeforeRemove = native.loadedIndices.length;
    failRemove = true;
    await expectLater(player.remove(initial.last), throwsA(isA<PlatformException>()));
    failRemove = false;
    await player.playbackState.firstWhere(
      (state) =>
          native.loadedIndices.length > loadsBeforeRemove &&
          state.queueIndex == 1 &&
          state.playing &&
          state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    expect(player.tracks.value.map((item) => item.id), ['a', 'b', 'c']);
    expect(player.index, 1);

    // 随机模式开启后 addTracks 原生失败回滚，保留原随机顺序记录
    await player.setShuffleMode(AudioServiceShuffleMode.all);
    final shuffledIds = player.tracks.value.map((item) => item.id).toList();
    final savedOriginalOrder = store.readOriginalQueueOrder();
    final loadsBeforeInsert = native.loadedIndices.length;
    failInsert = true;
    await expectLater(player.addTracks([track('d')]), throwsA(isA<PlatformException>()));
    failInsert = false;
    await player.playbackState.firstWhere(
      (state) =>
          native.loadedIndices.length > loadsBeforeInsert &&
          state.playing &&
          state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    expect(player.tracks.value.map((item) => item.id), shuffledIds);
    expect(store.readOriginalQueueOrder(), savedOriginalOrder);
    expect(player.playbackState.value.shuffleMode, AudioServiceShuffleMode.all);

    // 关闭随机模式时原生失败回滚，保持随机模式和顺序记录
    final loadsBeforeUnshuffle = native.loadedIndices.length;
    failRemove = true;
    await expectLater(
      player.setShuffleMode(AudioServiceShuffleMode.none),
      throwsA(isA<PlatformException>()),
    );
    failRemove = false;
    await player.playbackState.firstWhere(
      (state) =>
          native.loadedIndices.length > loadsBeforeUnshuffle &&
          state.playing &&
          state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    expect(player.tracks.value.map((item) => item.id), shuffledIds);
    expect(player.playbackState.value.shuffleMode, AudioServiceShuffleMode.all);
  });

  test('replaceTracks 与 replaceCurrentSource 原生更新失败时回滚旧队列、旧音源与循环模式', () async {
    var failVolumeOnce = false;
    var failNewSource = false;
    final brokenUri = Uri.parse('https://example.org/broken.mp3');
    final native = _NativePlayer(
      failMethod: (call) {
        if (failVolumeOnce && call.method == 'setVolume') {
          failVolumeOnce = false;
          return true;
        }
        return false;
      },
      failLoad: (uri) => failNewSource && uri == brokenUri,
    );
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    addTearDown(player.clearQueue);

    final keep = track('keep');
    await player.replaceTracks([keep]);
    await player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    await player.setFadeMilliseconds(20);
    await player.setRepeatMode(AudioServiceRepeatMode.all);
    expect(player.playbackState.value.repeatMode, AudioServiceRepeatMode.all);

    // replaceTracks 内部原生调用失败后，回滚旧队列与循环模式并恢复播放。
    final loadsBeforeReplace = native.loadedIndices.length;
    failVolumeOnce = true;
    await expectLater(
      player.replaceTracks(
        [track('broken')],
        loadMore: () async => const [],
      ),
      throwsA(isA<PlatformException>()),
    );
    await player.playbackState.firstWhere(
      (state) =>
          native.loadedIndices.length > loadsBeforeReplace &&
          state.playing &&
          state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    expect(player.tracks.value.map((item) => item.id), ['keep']);
    expect(player.playbackState.value.repeatMode, AudioServiceRepeatMode.all);
    expect(store.read().tracks.map((item) => item.id), ['keep']);

    // replaceCurrentSource 预加载新音源失败时，回滚回旧音源。
    await player.setFadeMilliseconds(0);
    failNewSource = true;
    await expectLater(
      player.replaceCurrentSource(keep, brokenUri, AudioQuality.high),
      throwsA(isA<Exception>()),
    );
    failNewSource = false;
    expect(player.tracks.value.single.source, keep.source);
    expect(store.read().tracks.single.source, keep.source);
  });

  test('状态发布严格按 tracks -> queue -> 位置 -> mediaItem -> playbackState 顺序，且队列更新期间屏蔽中间事件', () async {
    late _NativePlayer native;
    var injectMidEvent = false;
    native = _NativePlayer(
      beforeMethod: (call) async {
        if (injectMidEvent && call.method == 'concatenatingMove') {
          injectMidEvent = false;
          // 模拟 _updatingQueue 期间引擎发出的中间错误索引与进度（随后再恢复真实索引供 move 计算）。
          await native.emit(index: 0, position: const Duration(milliseconds: 999));
          await native.emit(index: 1, position: const Duration(milliseconds: 300));
        }
      },
    );
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    addTearDown(player.clearQueue);

    await player.replaceTracks(['a', 'b', 'c'].map(track).toList());
    await player.skipToQueueItem(1);
    await player.playbackState.firstWhere(
      (state) => state.queueIndex == 1 && state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    await native.emit(index: 1, position: const Duration(milliseconds: 300));

    final order = <String>[];
    final seenMediaIds = <String?>[];
    final positions = <Duration>[];
    var positionWhenMediaFired = const Duration(seconds: 99);
    var positionWhenStateFired = const Duration(seconds: 99);
    var mediaIdWhenStateFired = '';
    void onTracks() => order.add('tracks');
    player.tracks.addListener(onTracks);
    final queueSub = player.queue.skip(1).listen((items) {
      expect(player.tracks.value.map((t) => t.id), items.map((m) => m.id));
      order.add('queue');
    });
    final posSub = player.positionStream.skip(1).listen((pos) {
      positions.add(pos);
      if (pos == const Duration(milliseconds: 999)) {
        order.add('leaked-position');
      } else {
        order.add('position');
      }
    });
    final mediaSub = player.mediaItem.skip(1).listen((item) {
      seenMediaIds.add(item?.id);
      positionWhenMediaFired = player.position;
      order.add('mediaItem');
    });
    final stateSub = player.playbackState.skip(1).listen((_) {
      positionWhenStateFired = player.position;
      mediaIdWhenStateFired = player.mediaItem.value?.id ?? '';
      order.add('playbackState');
    });
    addTearDown(() {
      player.tracks.removeListener(onTracks);
      queueSub.cancel();
      posSub.cancel();
      mediaSub.cancel();
      stateSub.cancel();
    });

    // 在 moveTrack 期间注入中间原生事件，验证更新屏蔽不泄露，并触发完整队列发布。
    injectMidEvent = true;
    await player.moveTrack('c', 'a');
    await Future<void>.delayed(Duration.zero);
    expect(order, isNot(contains('leaked-position')));
    expect(seenMediaIds, isNot(contains('a')));

    // 验证 replaceTracks 触发完整五段回调相对顺序：tracks -> queue -> position -> mediaItem -> playbackState。
    order.clear();
    positions.clear();
    await player.replaceTracks([track('fresh-1'), track('fresh-2')]);
    await Future<void>.delayed(Duration.zero);
    final iTracks = order.indexOf('tracks');
    final iQueue = order.indexOf('queue');
    final iPosition = order.indexOf('position');
    final iMedia = order.indexOf('mediaItem');
    final iState = order.indexOf('playbackState');
    expect(iTracks, greaterThanOrEqualTo(0));
    expect(iQueue, greaterThan(iTracks));
    expect(iPosition, greaterThan(iQueue));
    expect(iMedia, greaterThan(iPosition));
    expect(iState, greaterThan(iMedia));
    expect(positionWhenMediaFired, lessThan(const Duration(milliseconds: 50)));
    expect(positionWhenStateFired, lessThan(const Duration(milliseconds: 50)));
    expect(mediaIdWhenStateFired, 'fresh-1');
    expect(positions, contains(Duration.zero));
  });

  test('后台分轨快照跨切歌与同曲 seek 同步保存竞争均不覆盖新进度，且 revision 保护持久层', () async {
    final directory = Directory.systemTemp.createTempSync('easy-music-race-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final store = SessionStore('${directory.path}/player.sqlite3');
    addTearDown(store.close);

    Completer<void>? snapshotStarted;
    Completer<Map<Object?, Object?>>? snapshotResult;
    var defaultSnapshotPositionMs = 15000;
    final stemChannel = FakeStemChannel(
      onSnapshot: () {
        final started = snapshotStarted;
        final result = snapshotResult;
        if (started != null && result != null && !started.isCompleted) {
          started.complete();
          return result.future;
        }
        return Future.value({
          'id': 1,
          'state': 3,
          'playing': true,
          'position': defaultSnapshotPositionMs,
          'duration': 60000,
          'buffered': 60000,
          'outputLatencyMs': 80,
          'karaoke': false,
        });
      },
    );

    final callbacks = <Duration, void Function(Timer)>{};
    await runZoned(() async {
      final native = _NativePlayer();
      final player = Playback(store, isAndroid: true);
      addTearDown(player.clearQueue);
      await player.restore();

      final local1 = Track(id: 'local-1', title: '一', source: Uri.file('/tmp/one.mp3'));
      final local2 = Track(id: 'local-2', title: '二', source: Uri.file('/tmp/two.mp3'));
      await player.replaceTracks([local1, local2]);
      await player.playbackState.firstWhere(
        (state) => state.queueIndex == 0 && state.playing && state.processingState == AudioProcessingState.ready,
      ).timeout(const Duration(seconds: 2));

      await player.enableStemMix(local1);
      expect(player.stemMixer?.active, isTrue);

      // 场景 1：同曲后台快照挂起 -> 同曲 seek 同步保存 -> 释放旧快照，验证 Playback 与持久化不被旧值覆盖。
      player.setPlaybackUiVisible(false);
      const backgroundInterval = Duration(seconds: 45);
      expect(player.progressSaveInterval, backgroundInterval);
      snapshotStarted = Completer<void>();
      snapshotResult = Completer<Map<Object?, Object?>>();
      callbacks[backgroundInterval]!(Timer(Duration.zero, () {}));
      await snapshotStarted!.future.timeout(const Duration(seconds: 2));

      await player.seek(const Duration(seconds: 5));
      expect(store.read().index, 0);
      expect(store.read().position, const Duration(seconds: 5));

      snapshotResult!.complete({
        'id': 1,
        'state': 3,
        'playing': true,
        'position': 42000,
        'duration': 60000,
        'buffered': 60000,
        'outputLatencyMs': 80,
        'karaoke': false,
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(player.index, 0);
      expect(player.position, lessThan(const Duration(seconds: 10)));
      expect(store.read().index, 0);
      expect(store.read().position, const Duration(seconds: 5));

      // 后续正常定期保存（12s 与同步保存的 5s 相差 >= 5s）仍可成功写盘，证明内存 _lastSavedPosition 未被 42s 污染。
      snapshotStarted = null;
      snapshotResult = null;
      defaultSnapshotPositionMs = 12000;
      callbacks[backgroundInterval]!(Timer(Duration.zero, () {}));
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(store.read().index, 0);
      expect(store.read().position, const Duration(seconds: 12));

      // 场景 2：快照在途期间跨切歌到第二首并同步保存，迟到旧曲快照不得覆盖新曲进度。
      snapshotStarted = Completer<void>();
      snapshotResult = Completer<Map<Object?, Object?>>();
      callbacks[backgroundInterval]!(Timer(Duration.zero, () {}));
      await snapshotStarted!.future.timeout(const Duration(seconds: 2));

      await player.skipToQueueItem(1);
      await player.playbackState.firstWhere(
        (state) => state.queueIndex == 1 && state.playing && state.processingState == AudioProcessingState.ready,
      ).timeout(const Duration(seconds: 2));
      expect(store.read().index, 1);

      snapshotResult!.complete({
        'id': 1,
        'state': 3,
        'playing': true,
        'position': 42000,
        'duration': 60000,
        'buffered': 60000,
        'outputLatencyMs': 80,
        'karaoke': false,
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(store.read().index, 1);
      expect(store.read().position, lessThan(const Duration(seconds: 5)));

      // 场景 3：同步保存与后台 Isolate 定期保存直接竞争，SessionStore revision 阻止旧写入覆盖。
      await native.emit(index: 1, position: const Duration(seconds: 20));
      final periodic = store.savePeriodicPosition(1, const Duration(seconds: 20));
      store.savePosition(1, const Duration(seconds: 5));
      await periodic;
      expect(store.read().position, const Duration(seconds: 5));
      expect(stemChannel.calls.any((call) => call.method == 'snapshot'), isTrue);
    }, zoneSpecification: ZoneSpecification(
      createPeriodicTimer: (self, parent, zone, period, callback) {
        callbacks[period] = callback;
        return parent.createPeriodicTimer(zone, period, (_) {});
      },
    ));
  });

  test('分轨交接失败回滚原声、准备期切歌丢弃、迟到完成只切一次及混音开关清缓存语义', () async {
    var failHandoff = true;
    var clearCalls = 0;
    Completer<String>? pendingPrepare;
    final stemChannel = FakeStemChannel(
      onPrepare: (_) => pendingPrepare?.future ?? Future.value('/cache/stems.wav'),
      onPrepareHandoff: (_) async {
        if (failHandoff) {
          throw PlatformException(code: 'handoff_failed', message: '分轨交接失败');
        }
        return {
          'id': 2,
          'state': 3,
          'playing': false,
          'position': 2100,
          'duration': 60000,
          'buffered': 60000,
          'outputLatencyMs': 120,
          'karaoke': false,
        };
      },
      onClear: () async => clearCalls++,
    );
    final native = _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store, isAndroid: true);
    addTearDown(player.clearQueue);
    await player.restore();

    final local1 = Track(id: 'local-1', title: '一', source: Uri.file('/tmp/1.mp3'));
    final local2 = Track(id: 'local-2', title: '二', source: Uri.file('/tmp/2.mp3'));
    final local3 = Track(id: 'local-3', title: '三', source: Uri.file('/tmp/3.mp3'));
    await player.replaceTracks([local1, local2, local3]);
    await player.playbackState.firstWhere(
      (state) => state.queueIndex == 0 && state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    await native.emit(
      index: 0,
      position: const Duration(seconds: 2),
      duration: const Duration(seconds: 60),
    );

    // 1. 交接阶段 prepareHandoff 失败：关闭分轨并自动恢复原声继续播放。
    await player.enableStemMix(local1);
    expect(player.stemMixer?.active, isFalse);
    expect(player.stemMixer?.preparation, isNull);
    expect(player.message.value, '分轨交接失败');
    await player.playbackState.firstWhere(
      (state) => state.queueIndex == 0 && state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));

    // 2. 锁外 prepare 期间切到第二首：迟到返回的分轨准备必须丢弃，不打断第二首。
    failHandoff = false;
    pendingPrepare = Completer<String>();
    final staleEnable = player.enableStemMix(local1);
    await Future<void>.delayed(Duration.zero);
    await player.skipToQueueItem(1);
    await player.playbackState.firstWhere(
      (state) => state.queueIndex == 1 && state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    pendingPrepare.complete('/cache/stale.wav');
    await staleEnable;
    expect(player.stemMixer?.active, isFalse);
    expect(player.index, 1);

    // 3. 在第一首正常开启分轨，验证混音开关与清缓存语义：
    //    disableStemMix 保留 active，mixEnabled 开启时 clearStemCache 不生效；关闭后再清缓存会先切回原声。
    pendingPrepare = null;
    await player.skipToQueueItem(0);
    await player.playbackState.firstWhere(
      (state) => state.queueIndex == 0 && state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    await player.enableStemMix(local1);
    expect(player.stemMixer?.active, isTrue);
    expect(player.stemMixer?.mixEnabled, isTrue);

    await player.clearStemCache();
    expect(clearCalls, 0);
    expect(player.stemMixer?.active, isTrue);

    await player.disableStemMix();
    expect(player.stemMixer?.active, isTrue);
    expect(player.stemMixer?.mixEnabled, isFalse);

    await player.clearStemCache();
    expect(clearCalls, 1);
    expect(player.stemMixer?.active, isFalse);
    expect(player.index, 0);

    // 4. 运行时分轨报错切回原声并给出提示。
    await player.enableStemMix(local1);
    final errorStemId = player.stemMixer!.playbackId!;
    await stemChannel.emit({'event': 'error', 'id': errorStemId});
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(player.stemMixer?.active, isFalse);
    expect(player.message.value, '分轨播放中断，已切回原声。');

    // 5. 分轨完成事件重复/迟到到达，只能切到下一首一次（0 -> 1，不能连跳到 2）。
    await player.enableStemMix(local1);
    final completedStemId = player.stemMixer!.playbackId!;
    final completedPayload = {
      'event': 'state',
      'id': completedStemId,
      'state': 4,
      'playing': true,
      'position': 60000,
      'duration': 60000,
      'buffered': 60000,
      'outputLatencyMs': 120,
      'karaoke': false,
    };
    await stemChannel.emit(completedPayload);
    await stemChannel.emit(completedPayload);
    await player.playbackState.firstWhere(
      (state) => state.queueIndex == 1 && state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    // 切换完成后再到达迟到的旧分轨完成事件，依然忽略。
    await stemChannel.emit(completedPayload);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(player.index, 1);
    expect(player.tracks.value[player.index].id, 'local-2');
  });

  test('退出前分轨 close 抛错时不置 _exitPrepared，后续普通 stop 仍生效且重试退出不死锁', () async {
    var failCloseOnce = true;
    FakeStemChannel(
      onClose: () async {
        if (failCloseOnce) {
          failCloseOnce = false;
          throw PlatformException(code: 'close_failed', message: '分轨关闭失败');
        }
        return {
          'id': 1,
          'state': 1,
          'playing': false,
          'position': 0,
          'duration': 60000,
          'buffered': 60000,
          'outputLatencyMs': 120,
          'karaoke': false,
        };
      },
    );
    _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store, isAndroid: true);
    await player.restore();

    final local1 = Track(id: 'local-1', title: '一', source: Uri.file('/tmp/exit1.mp3'));
    await player.replaceTracks([local1]);
    await player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    await player.enableStemMix(local1);
    expect(player.stemMixer?.active, isTrue);

    var exitCalls = 0;
    player.onExit = () async {
      exitCalls++;
      // 验证 onExit 在命令锁外运行，重入 stop() 与 shutdown() 不会死锁。
      await player.stop();
      await player.shutdown();
    };

    // 首次退出时分轨 close 抛错：onExit 不得调用，且 _exitPrepared 保持未置位。
    await expectLater(
      player.customAction('dev.easymusic.easy_music.EXIT'),
      throwsA(isA<PlatformException>()),
    );
    expect(exitCalls, 0);
    expect(player.isDisposed, isFalse);

    // 后续普通 stop() 不得被永久跳过，应正常停播。
    await player.stop();
    expect(player.playbackState.value.playing, isFalse);

    // 恢复播放后再次重试退出：成功停播并在无锁状态下执行 onExit。
    await player.play();
    await player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    await player
        .customAction('dev.easymusic.easy_music.EXIT')
        .timeout(const Duration(seconds: 2));
    expect(exitCalls, 1);
    expect(player.isDisposed, isTrue);
  });

  for (final (name, completeWithError) in [
    ('锁外分轨 prepare 挂起时执行 shutdown，迟到成功返回安全释放且不再通知', false),
    ('锁外分轨 prepare 挂起时执行 shutdown，迟到异常返回安全释放且不再通知', true),
  ]) {
    test(name, () async {
      final prepareStarted = Completer<void>();
      final pendingPrepare = Completer<String>();
      final stemChannel = FakeStemChannel(
        onPrepare: (_) {
          if (!prepareStarted.isCompleted) prepareStarted.complete();
          return pendingPrepare.future;
        },
      );
      _NativePlayer();
      final store = SessionStore(':memory:');
      addTearDown(store.close);
      final player = Playback(store, isAndroid: true);
      await player.restore();

      final local1 = Track(id: 'local-1', title: '一', source: Uri.file('/tmp/prep.mp3'));
      await player.replaceTracks([local1]);
      await player.playbackState.firstWhere(
        (state) => state.playing && state.processingState == AudioProcessingState.ready,
      ).timeout(const Duration(seconds: 2));

      final mixer = player.stemMixer!;
      var notificationsAfterDispose = 0;
      mixer.addListener(() {
        if (mixer.isDisposed) notificationsAfterDispose++;
      });

      final enabling = player.enableStemMix(local1);
      await prepareStarted.future.timeout(const Duration(seconds: 2));
      expect(mixer.preparation, isNotNull);

      // prepare 尚在锁外挂起时真正退出：应先取消原生准备并清空 preparation，再销毁 mixer。
      await player.shutdown();
      expect(stemChannel.calls.any((call) => call.method == 'cancel'), isTrue);
      expect(mixer.isDisposed, isTrue);
      expect(mixer.preparation, isNull);

      // 释放迟到的 prepare 结果或错误：finally 不得对已销毁的 mixer 触发 notifyListeners。
      if (completeWithError) {
        pendingPrepare.completeError(PlatformException(code: 'cancelled', message: '已取消'));
      } else {
        pendingPrepare.complete('/cache/late-stems.wav');
      }
      await enabling;
      expect(notificationsAfterDispose, 0);
      expect(mixer.active, isFalse);
    });
  }

  test('onExit 成功停播后未 shutdown，经 replaceTracks 或 skipToNext 恢复后再调 stop 仍生效且不破坏真正退出', () async {
    _NativePlayer();
    final store = SessionStore(':memory:');
    addTearDown(store.close);
    final player = Playback(store);
    await player.restore();
    await player.replaceTracks([track('t1'), track('t2')]);
    await player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));

    var exitCalls = 0;
    player.onExit = () async {
      exitCalls++;
    };

    // 入口 1：EXIT 成功停播后未 shutdown，经 replaceTracks 恢复播放后普通 stop() 必须生效。
    await player.customAction('dev.easymusic.easy_music.EXIT');
    expect(exitCalls, 1);
    expect(player.playbackState.value.playing, isFalse);

    await player.replaceTracks([track('t3'), track('t4')]);
    await player.playbackState.firstWhere(
      (state) => state.queueIndex == 0 && state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    await player.stop();
    expect(player.playbackState.value.playing, isFalse);
    expect(player.playbackState.value.processingState, AudioProcessingState.idle);

    // 入口 2：再次 EXIT 成功停播后未 shutdown，经 skipToNext 恢复播放后普通 stop() 必须生效。
    await player.play();
    await player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    await player.customAction('dev.easymusic.easy_music.EXIT');
    expect(exitCalls, 2);
    expect(player.playbackState.value.playing, isFalse);

    await player.skipToNext();
    await player.playbackState.firstWhere(
      (state) => state.queueIndex == 1 && state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    await player.stop();
    expect(player.playbackState.value.playing, isFalse);
    expect(player.playbackState.value.processingState, AudioProcessingState.idle);

    // 最终真正退出：onExit 内调用 stop() 与 shutdown() 仍正常完成，不被破坏。
    await player.play();
    await player.playbackState.firstWhere(
      (state) => state.playing && state.processingState == AudioProcessingState.ready,
    ).timeout(const Duration(seconds: 2));
    player.onExit = () async {
      exitCalls++;
      await player.stop();
      await player.shutdown();
    };
    await player
        .customAction('dev.easymusic.easy_music.EXIT')
        .timeout(const Duration(seconds: 2));
    expect(exitCalls, 3);
    expect(player.isDisposed, isTrue);
  });
}

typedef _NativePlayer = FakeNativePlayer;
