/// Window widths from which the Material 3 window size classes start:
/// compact below [kMediumWidthBreakpoint], medium up to [kTwoPaneBreakpoint],
/// expanded from there on.
///
/// Medium windows navigate with a rail instead of a bottom bar; expanded ones
/// also show the list and its detail side by side.
const double kMediumWidthBreakpoint = 600;
const double kTwoPaneBreakpoint = 840;

/// The widest a secondary page's content grows, so that forms and lists stay
/// readable in a wide window.
const double kMaxContentWidth = 720;
