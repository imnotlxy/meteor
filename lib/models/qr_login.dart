import 'package:meteor/models/generated/auth.g.dart';

export 'package:meteor/models/generated/auth.g.dart'
    show QrLoginProgress, QrLoginSupport;

export 'package:meteor/models/generated/auth.g.dart'
    show QrLoginFailure, QrLoginStep;

/// What the user interface asks of a [QrLoginProgress].
extension QrLoginProgressReading on QrLoginProgress {
  bool get isOver => step == QrLoginStep.done || step == QrLoginStep.failed;
}
