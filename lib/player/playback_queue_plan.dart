import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:just_audio/just_audio.dart' as audio;

import 'track.dart';

class QueueAddPlan {
  const QueueAddPlan({
    required this.added,
    required this.slot,
    required this.updated,
    required this.nextOriginalOrder,
    required this.appendFrom,
  });

  final List<Track> added;
  final int slot;
  final List<Track> updated;
  final List<String>? nextOriginalOrder;
  final int? appendFrom;
}

class QueueRemovePlan {
  const QueueRemovePlan({
    required this.slot,
    required this.remaining,
    required this.removingCurrent,
    required this.removingTail,
    required this.wrapToStart,
    required this.resumeAfterRemove,
    required this.nextSelectedIndex,
  });

  final int slot;
  final List<Track> remaining;
  final bool removingCurrent;
  final bool removingTail;
  final bool wrapToStart;
  final bool resumeAfterRemove;
  final int nextSelectedIndex;
}

class QueueMovePlan {
  const QueueMovePlan({
    required this.from,
    required this.to,
    required this.updated,
    required this.nextSelectedIndex,
  });

  final int from;
  final int to;
  final List<Track> updated;
  final int nextSelectedIndex;
}

class QueueShufflePlan {
  const QueueShufflePlan({
    required this.updated,
    required this.nextOriginalOrder,
    required this.nextSelectedIndex,
    required this.orderChanged,
  });

  final List<Track> updated;
  final List<String>? nextOriginalOrder;
  final int nextSelectedIndex;
  final bool orderChanged;
}

/// 播放队列纯算法：去重、插队、删除、拖拽重排、随机/恢复顺序及相邻索引计算，
/// 不直接操作音频引擎或持久化，便于回滚和单测验证。
abstract final class PlaybackQueuePlan {
  static List<Track> deduplicate(List<Track> items) {
    final ids = <String>{};
    return items.where((track) => ids.add(track.id)).toList();
  }

  /// 计算追加/插队方案；若所有传入曲目均已在队列中，返回 `null`。
  static QueueAddPlan? planAdd({
    required List<Track> current,
    required List<Track> incoming,
    required Track? after,
    required List<String>? originalOrder,
    math.Random? random,
  }) {
    final ids = current.map((track) => track.id).toSet();
    final added = incoming.where((track) => ids.add(track.id)).toList();
    if (added.isEmpty) return null;

    // 只有本次点播的第一首是新歌时，才将它排到当前曲目后面。
    final anchor = added.first.id == incoming.first.id ? after : null;
    final slot = anchor == null ? current.length : current.indexOf(anchor) + 1;
    List<String>? nextOriginalOrder = originalOrder;
    if (originalOrder != null) {
      final restoredOrder = [...originalOrder, ...added.map((track) => track.id)];
      final anchorSlot = anchor == null ? -1 : originalOrder.indexOf(anchor.id);
      if (anchorSlot >= 0) {
        restoredOrder.insert(
          anchorSlot + 1,
          restoredOrder.removeAt(originalOrder.length),
        );
      }
      nextOriginalOrder = restoredOrder;
      final rest = added.sublist(1)..shuffle(random);
      added.replaceRange(1, added.length, rest);
    }
    final updated = [...current, ...added];
    if (slot < current.length) updated.insert(slot, updated.removeAt(current.length));
    return QueueAddPlan(
      added: added,
      slot: slot,
      updated: updated,
      nextOriginalOrder: nextOriginalOrder,
      appendFrom: slot == current.length ? slot : null,
    );
  }

  /// 计算删除曲目后的队列、目标选中索引与是否自动续播。
  static QueueRemovePlan? planRemove({
    required List<Track> current,
    required String trackId,
    required int currentIndex,
    required bool isPlaying,
    required audio.LoopMode loopMode,
  }) {
    final slot = current.indexWhere((item) => item.id == trackId);
    if (slot == -1) return null;
    final remaining = [...current]..removeAt(slot);
    if (remaining.isEmpty) {
      return QueueRemovePlan(
        slot: slot,
        remaining: remaining,
        removingCurrent: slot == currentIndex,
        removingTail: true,
        wrapToStart: false,
        resumeAfterRemove: false,
        nextSelectedIndex: 0,
      );
    }
    final removingCurrent = slot == currentIndex;
    final removingTail = slot == remaining.length;
    final wrapToStart = removingTail && loopMode == audio.LoopMode.all;
    // 只有还有下一首或列表循环回到队首时，删除当前歌曲才自动续播。
    final resumeAfterRemove =
        removingCurrent && isPlaying && (!removingTail || wrapToStart);
    final nextSelectedIndex = removingCurrent
        ? (wrapToStart ? 0 : slot.clamp(0, remaining.length - 1))
        : (slot < currentIndex ? currentIndex - 1 : currentIndex)
            .clamp(0, remaining.length - 1);
    return QueueRemovePlan(
      slot: slot,
      remaining: remaining,
      removingCurrent: removingCurrent,
      removingTail: removingTail,
      wrapToStart: wrapToStart,
      resumeAfterRemove: resumeAfterRemove,
      nextSelectedIndex: nextSelectedIndex,
    );
  }

  /// 按曲目 ID 计算拖拽移动后的列表与当前曲目新索引。
  static QueueMovePlan? planMove({
    required List<Track> current,
    required String id,
    required String destinationId,
    required int currentIndex,
  }) {
    final from = current.indexWhere((track) => track.id == id);
    final to = current.indexWhere((track) => track.id == destinationId);
    if (from < 0 || to < 0 || from == to) return null;
    final updated = [...current];
    final moved = updated.removeAt(from);
    updated.insert(to, moved);
    final selectedId = current.elementAtOrNull(currentIndex)?.id;
    final selectedIndex = updated.indexWhere((track) => track.id == selectedId);
    return QueueMovePlan(
      from: from,
      to: to,
      updated: updated,
      nextSelectedIndex: selectedIndex < 0 ? 0 : selectedIndex,
    );
  }

  /// 计算开启/关闭随机播放后的队列顺序与当前曲目索引。
  static QueueShufflePlan planShuffle({
    required List<Track> current,
    required int currentIndex,
    required List<String>? previousOriginalOrder,
    required bool enable,
    math.Random? random,
  }) {
    final selected = current.elementAtOrNull(currentIndex);
    final List<Track> updated;
    final List<String>? nextOriginalOrder;
    if (enable) {
      nextOriginalOrder = current.map((track) => track.id).toList();
      final shuffled = current.where((track) => track.id != selected?.id).toList()
        ..shuffle(random);
      updated = [?selected, ...shuffled];
    } else {
      nextOriginalOrder = null;
      final byId = {for (final track in current) track.id: track};
      updated = [
        for (final id in previousOriginalOrder!) ?byId.remove(id),
        ...byId.values,
      ];
    }
    final slot = updated.indexWhere((track) => track.id == selected?.id);
    return QueueShufflePlan(
      updated: updated,
      nextOriginalOrder: nextOriginalOrder,
      nextSelectedIndex: slot < 0 ? 0 : slot,
      orderChanged: !listEquals(updated, current),
    );
  }

  /// 按当前队列裁剪随机原顺序记录，移除已被删掉的曲目 ID。
  static List<String>? pruneOriginalOrder(
    List<String>? originalOrder,
    List<Track> updated,
  ) {
    if (originalOrder == null) return null;
    final ids = updated.map((track) => track.id).toSet();
    return originalOrder.where(ids.contains).toList();
  }

  /// 计算上一首/下一首索引；单曲循环只影响自然播完，手动切歌仍选相邻曲目。
  static int? neighborIndex({
    required int length,
    required int currentIndex,
    required int step,
    required audio.LoopMode loopMode,
  }) {
    if (length == 0) return null;
    final next = currentIndex + step;
    if (next >= 0 && next < length) return next;
    return loopMode == audio.LoopMode.all ? next % length : null;
  }
}
