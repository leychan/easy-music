import 'dart:async';

import 'package:audio_service/audio_service.dart';
import 'package:easy_music/player/playback.dart';
import 'package:easy_music/player/session_store.dart';
import 'package:easy_music/player/track.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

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
}

/// 发送原生播放器的就绪和结束事件，测试实际的续播和队列逻辑。
class _NativePlayer {
  _NativePlayer({
    bool reportFirstTrackWhileLoading = false,
    bool Function(Uri)? failLoad,
    int? failSeekAt,
  }) {
    Completer<Map<String, Object>>? failedSeek;
    _messenger.setMockMethodCallHandler(_main, (call) async {
      if (call.method == 'disposePlayer') {
        failedSeek?.complete({});
        failedSeek = null;
      }
      if (call.method == 'init') {
        _id = (call.arguments as Map)['id'] as String;
        final methods = MethodChannel('${_main.name}.$_id');
        final events = MethodChannel('$_eventPrefix.$_id');
        final data = MethodChannel('com.ryanheise.just_audio.data.$_id');
        _messenger.setMockMethodCallHandler(events, (_) async => null);
        _messenger.setMockMethodCallHandler(data, (_) async => null);
        _messenger.setMockMethodCallHandler(methods, (call) async {
          if (call.method == 'setVolume') {
            final level = (call.arguments as Map)['volume'] as double;
            volumeWrites.add(level);
            volumes.add(level);
          }
          if (call.method == 'load') {
            final args = call.arguments as Map;
            final index = args['initialIndex'] as int? ?? 0;
            loadedIndices.add(index);
            if (failLoad != null) {
              final source = ((args['audioSource'] as Map)['children'] as List)[index] as Map;
              if (failLoad(Uri.parse(source['uri'] as String))) {
                await emit(index: index, loading: true);
                await emit(index: index, errorCode: 0);
                throw PlatformException(code: '0', message: 'Source error');
              }
            }
            if (reportFirstTrackWhileLoading) await emit(index: 0, loading: true);
            await emit(
              index: index,
              position: reportFirstTrackWhileLoading
                  ? Duration(microseconds: args['initialPosition'] as int? ?? 0)
                  : Duration.zero,
            );
            return {'duration': 1000000};
          }
          if (call.method == 'seek') {
            final index = (call.arguments as Map)['index'] as int? ?? 0;
            if (index == failSeekAt) {
              final pending = failedSeek = Completer<Map<String, Object>>();
              await emit(index: index, loading: true);
              await emit(index: index, errorCode: 0);
              return pending.future;
            }
            await emit(index: index);
          }
          if (call.method == 'concatenatingRemoveRange') {
            removals++;
            final args = call.arguments as Map;
            final start = args['startIndex'] as int;
            final end = args['endIndex'] as int;
            if (end <= _currentIndex) {
              await emit(index: _currentIndex - (end - start), position: _currentPosition);
            }
          }
          if (call.method == 'concatenatingInsertAll') {
            final args = call.arguments as Map;
            final at = args['index'] as int;
            final count = (args['children'] as List).length;
            if (at <= _currentIndex && count > 0) {
              await emit(index: _currentIndex + count, position: _currentPosition);
            }
          }
          if (call.method == 'concatenatingMove') {
            final args = call.arguments as Map;
            final from = args['currentIndex'] as int;
            final to = args['newIndex'] as int;
            var next = _currentIndex;
            if (_currentIndex == from) {
              next = to;
            } else if (from < _currentIndex && to >= _currentIndex) {
              next = _currentIndex - 1;
            } else if (from > _currentIndex && to <= _currentIndex) {
              next = _currentIndex + 1;
            }
            if (next != _currentIndex) {
              await emit(index: next, position: _currentPosition);
            }
          }
          if (call.method == 'stop') stops++;
          return <String, Object>{};
        });
        return null;
      }
      return <String, Object>{};
    });
    addTearDown(() => _messenger.setMockMethodCallHandler(_main, null));
    addTearDown(volumes.close);
  }

  static const _main = MethodChannel('com.ryanheise.just_audio.methods');
  static const _eventPrefix = 'com.ryanheise.just_audio.events';
  final volumes = StreamController<double>.broadcast();
  final volumeWrites = <double>[];
  final loadedIndices = <int>[];
  int removals = 0;
  int stops = 0;
  int _currentIndex = 0;
  Duration _currentPosition = Duration.zero;
  final _messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late String _id;

  Future<void> emit({
    required int index,
    bool completed = false,
    bool loading = false,
    int? errorCode,
    Duration position = Duration.zero,
    Duration buffered = const Duration(seconds: 1),
    Duration duration = const Duration(seconds: 1),
  }) async {
    _currentIndex = index;
    _currentPosition = completed ? duration : position;
    await _messenger.handlePlatformMessage(
      '$_eventPrefix.$_id',
      const StandardMethodCodec().encodeSuccessEnvelope({
        'processingState': completed ? 4 : (loading ? 1 : (errorCode == null ? 3 : 0)),
        'currentIndex': index,
        'updateTime': DateTime.now().millisecondsSinceEpoch,
        'updatePosition': completed ? duration.inMicroseconds : position.inMicroseconds,
        'bufferedPosition': buffered.inMicroseconds,
        'duration': duration.inMicroseconds,
        if (errorCode != null) ...{'errorCode': errorCode, 'errorMessage': 'Source error'},
      }),
      null,
    );
  }
}
