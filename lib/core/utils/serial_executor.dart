import 'dart:async';

class SerialExecutor {
  Future<void> _tail = Future.value();

  Future<void> run(Future<void> Function() job) {
    final run = _tail.then((_) => job());
    _tail = run.catchError((_) {});
    return run;
  }
}
