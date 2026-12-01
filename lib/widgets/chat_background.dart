import 'package:material_ui/material_ui.dart';
import 'package:meteor/models/chat_background.dart';
import 'package:meteor/widgets/display_sized_image.dart';
import 'package:meteor/services/account_scope.dart';

/// Decoding follows the window rather than the timeline, so that opening the
/// keyboard does not decode the image again, and in steps, so that resizing a
/// window does not decode it on every frame.
const _decodeSizeStep = 256;

/// How much of a role a preset mixes into the surface: the plain container
/// roles would come too close to the bubbles.
const _presetRoleOpacity = 0.5;

/// Paints [roomId]'s background behind [child], the timeline.
class ChatBackgroundLayer extends StatelessWidget {
  const ChatBackgroundLayer({
    required this.roomId,
    required this.child,
    super.key,
  });

  final String roomId;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final store = context.account.chatBackgrounds;
    return ListenableBuilder(
      listenable: store,
      // The timeline must keep its state whichever background shows.
      child: child,
      builder: (context, timeline) {
        final background = store.backgroundOf(roomId);
        return _ChatBackgroundScope(
          isShown: background is! PlainChatBackground,
          child: Stack(
            children: [
              Positioned.fill(
                // Scrolling repaints the timeline only.
                child: RepaintBoundary(
                  child: ChatBackgroundFill(background: background),
                ),
              ),
              Positioned.fill(child: timeline!),
            ],
          ),
        );
      },
    );
  }
}

class _ChatBackgroundScope extends InheritedWidget {
  const _ChatBackgroundScope({required this.isShown, required super.child});

  final bool isShown;

  @override
  bool updateShouldNotify(_ChatBackgroundScope oldWidget) =>
      isShown != oldWidget.isShown;
}

/// Fills its box with [background]. Give [decodeSize] when the box is much
/// smaller than the window, as a preview is.
class ChatBackgroundFill extends StatelessWidget {
  const ChatBackgroundFill({
    required this.background,
    this.decodeSize,
    super.key,
  });

  final ChatBackground background;
  final Size? decodeSize;

  @override
  Widget build(BuildContext context) {
    return switch (background) {
      PlainChatBackground() => const SizedBox.expand(),
      PresetChatBackground(:final preset) => DecoratedBox(
        decoration: chatBackgroundDecoration(
          preset,
          Theme.of(context).colorScheme,
        ),
        child: const SizedBox.expand(),
      ),
      final ImageChatBackground image => _ImageFill(
        image: image,
        decodeSize: decodeSize,
      ),
    };
  }
}

class _ImageFill extends StatelessWidget {
  const _ImageFill({required this.image, required this.decodeSize});

  final ImageChatBackground image;
  final Size? decodeSize;

  static int _stepped(double pixels) =>
      (pixels / _decodeSizeStep).ceil() * _decodeSizeStep;

  @override
  Widget build(BuildContext context) {
    final path = context.account.chatBackgrounds.imagePath(image);
    if (path == null) {
      return const SizedBox.expand();
    }
    final size = decodeSize ?? MediaQuery.sizeOf(context);
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    final scrim = chatBackgroundImageScrim(context, image);
    return Stack(
      fit: StackFit.expand,
      children: [
        Image(
          image: DisplaySizedStillFile(
            path,
            width: _stepped(size.width * pixelRatio),
            height: _stepped(size.height * pixelRatio),
            fit: BoxFit.cover,
          ),
          fit: BoxFit.cover,
          gaplessPlayback: true,
          // The file is the user's to lose; the plain surface then shows.
          errorBuilder: (_, _, _) => const SizedBox.expand(),
        ),
        if (scrim != null) ColoredBox(color: scrim),
      ],
    );
  }
}

/// A preset under [colorScheme], which every brightness and accent color
/// gives its own colors.
Decoration chatBackgroundDecoration(
  ChatBackgroundPreset preset,
  ColorScheme colorScheme,
) {
  Color soft(Color role) => Color.alphaBlend(
    role.withValues(alpha: _presetRoleOpacity),
    colorScheme.surface,
  );
  final neutral = colorScheme.surfaceContainerLow;
  final primary = soft(colorScheme.primaryContainer);
  final secondary = soft(colorScheme.secondaryContainer);
  final tertiary = soft(colorScheme.tertiaryContainer);
  BoxDecoration gradient(Color from, Color to) => BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: [from, to],
    ),
  );
  return switch (preset) {
    ChatBackgroundPreset.neutral => BoxDecoration(color: neutral),
    ChatBackgroundPreset.primary => BoxDecoration(color: primary),
    ChatBackgroundPreset.secondary => BoxDecoration(color: secondary),
    ChatBackgroundPreset.tertiary => BoxDecoration(color: tertiary),
    ChatBackgroundPreset.primaryToTertiary => gradient(primary, tertiary),
    ChatBackgroundPreset.secondaryToPrimary => gradient(secondary, primary),
    ChatBackgroundPreset.tertiaryToSecondary => gradient(tertiary, secondary),
    ChatBackgroundPreset.neutralToSecondary => gradient(neutral, secondary),
  };
}

/// What covers [image] under the current theme, `null` when it shows as it
/// is. It takes the image towards the brightness of the UI, as a bright image
/// would glare in a dark one, and the text beside the bubbles is made for that
/// brightness.
Color? chatBackgroundImageScrim(
  BuildContext context,
  ImageChatBackground image,
) {
  final colorScheme = Theme.of(context).colorScheme;
  final opacity = image.scrimFor(colorScheme.brightness);
  if (opacity == 0) {
    return null;
  }
  final color = switch (colorScheme.brightness) {
    Brightness.dark => colorScheme.scrim,
    Brightness.light => colorScheme.surface,
  };
  return color.withValues(alpha: opacity);
}

/// Gives text of the timeline that has no bubble of its own a surface once a
/// background shows, which no color of the text could stay readable on. It
/// only paints, around [child], so the timeline keeps the row heights it
/// estimates for history that is not loaded yet.
class ChatBackgroundLabelBackdrop extends StatelessWidget {
  const ChatBackgroundLabelBackdrop({required this.child, super.key});

  /// How far the surface reaches beside [child], into whatever sits next to it.
  static const double horizontalReach = 8;

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<_ChatBackgroundScope>();
    if (scope == null || !scope.isShown) {
      return child;
    }
    return CustomPaint(
      painter: _LabelBackdropPainter(
        Theme.of(context).colorScheme.surfaceContainerHigh,
      ),
      child: child,
    );
  }
}

class _LabelBackdropPainter extends CustomPainter {
  const _LabelBackdropPainter(this.color);

  static const _verticalOutset = 2.0;
  static const _radius = Radius.circular(10);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final box = (Offset.zero & size).inflate(_verticalOutset);
    canvas.drawRRect(
      RRect.fromLTRBR(
        box.left -
            ChatBackgroundLabelBackdrop.horizontalReach +
            _verticalOutset,
        box.top,
        box.right +
            ChatBackgroundLabelBackdrop.horizontalReach -
            _verticalOutset,
        box.bottom,
        _radius,
      ),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(_LabelBackdropPainter oldDelegate) =>
      color != oldDelegate.color;
}
