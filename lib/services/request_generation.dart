/// Tells whether the answer to an asynchronous request is still wanted.
///
/// Requests for the same state can finish out of order. Each request takes a
/// [RequestTicket] from [begin], which makes every earlier ticket stale, and
/// applies its answer only while its ticket [RequestTicket.isCurrent]. State
/// learnt some other way, e.g. from an event or a finished change, calls
/// [invalidate] so no answer still in flight overwrites it.
class RequestGeneration {
  int _current = 0;

  RequestTicket begin() => RequestTicket._(this, ++_current);

  void invalidate() => _current++;
}

class RequestTicket {
  final RequestGeneration _owner;
  final int _generation;

  RequestTicket._(this._owner, this._generation);

  bool get isCurrent => _owner._current == _generation;
}
