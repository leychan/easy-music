import 'dart:async';
import 'dart:collection';

import '../account/account.dart';
import '../account/kugou/kugou_auth.dart';

/// 提取账号会话的身份作用域，用于在异步请求返回后判断账号是否已切换。
(int, String)? accountScope(KugouSession? session) =>
    session == null ? null : (session.userid, session.token);

/// 判断当前账号与请求客户端是否仍与发起异步任务时一致。
///
/// 若发起时已有绑定客户端，则客户端实例被替换或清空也会视作上下文已变化。
bool sameAccountContext(
  Account account,
  (int, String)? owner,
  Object? client,
) =>
    accountScope(account.session) == owner &&
    (client == null || identical(account.client, client));

/// 固定数量的请求同时执行，消费结果时仍按原始顺序产出。
///
/// 歌单导入匹配、批量点播解析与私人 FM 续批共用此有序并发流。
Stream<R> orderedRequests<T, R>(
  Iterable<T> items,
  int concurrency,
  Future<R> Function(T) request,
  bool Function() isCurrent,
) async* {
  final inputs = items.iterator;
  final pending = Queue<Future<R Function()>>();
  void enqueue() {
    if (!isCurrent() || !inputs.moveNext()) return;
    final input = inputs.current;
    // 后面的请求可能先失败，立即接住错误，轮到这条结果时再向调用方报告。
    pending.add(Future.sync(() => request(input)).then(
      (value) => () => value,
      onError: (Object error, StackTrace stack) =>
          () => Error.throwWithStackTrace(error, stack),
    ));
  }

  for (var slot = 0; slot < concurrency; slot++) {
    enqueue();
  }
  while (pending.isNotEmpty && isCurrent()) {
    final result = await pending.removeFirst();
    if (!isCurrent()) return;
    enqueue();
    yield result();
  }
}
