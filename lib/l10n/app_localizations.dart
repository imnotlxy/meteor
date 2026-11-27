import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:intl/intl.dart' as intl;

import 'app_localizations_en.dart';
import 'app_localizations_zh.dart';

// ignore_for_file: type=lint

/// Callers can lookup localized strings with an instance of AppLocalizations
/// returned by `AppLocalizations.of(context)`.
///
/// Applications need to include `AppLocalizations.delegate()` in their app's
/// `localizationDelegates` list, and the locales they support in the app's
/// `supportedLocales` list. For example:
///
/// ```dart
/// import 'l10n/app_localizations.dart';
///
/// return MaterialApp(
///   localizationsDelegates: AppLocalizations.localizationsDelegates,
///   supportedLocales: AppLocalizations.supportedLocales,
///   home: MyApplicationHome(),
/// );
/// ```
///
/// ## Update pubspec.yaml
///
/// Please make sure to update your pubspec.yaml to include the following
/// packages:
///
/// ```yaml
/// dependencies:
///   # Internationalization support.
///   flutter_localizations:
///     sdk: flutter
///   intl: any # Use the pinned version from flutter_localizations
///
///   # Rest of dependencies
/// ```
///
/// ## iOS Applications
///
/// iOS applications define key application metadata, including supported
/// locales, in an Info.plist file that is built into the application bundle.
/// To configure the locales supported by your app, you’ll need to edit this
/// file.
///
/// First, open your project’s ios/Runner.xcworkspace Xcode workspace file.
/// Then, in the Project Navigator, open the Info.plist file under the Runner
/// project’s Runner folder.
///
/// Next, select the Information Property List item, select Add Item from the
/// Editor menu, then select Localizations from the pop-up menu.
///
/// Select and expand the newly-created Localizations item then, for each
/// locale your application supports, add a new item and select the locale
/// you wish to add from the pop-up menu in the Value field. This list should
/// be consistent with the languages listed in the AppLocalizations.supportedLocales
/// property.
abstract class AppLocalizations {
  AppLocalizations(String locale)
    : localeName = intl.Intl.canonicalizedLocale(locale.toString());

  final String localeName;

  static AppLocalizations of(BuildContext context) {
    return Localizations.of<AppLocalizations>(context, AppLocalizations)!;
  }

  static const LocalizationsDelegate<AppLocalizations> delegate =
      _AppLocalizationsDelegate();

  /// A list of this localizations delegate along with the default localizations
  /// delegates.
  ///
  /// Returns a list of localizations delegates containing this delegate along with
  /// GlobalMaterialLocalizations.delegate, GlobalCupertinoLocalizations.delegate,
  /// and GlobalWidgetsLocalizations.delegate.
  ///
  /// Additional delegates can be added by appending to this list in
  /// MaterialApp. This list does not have to be used at all if a custom list
  /// of delegates is preferred or required.
  static const List<LocalizationsDelegate<dynamic>> localizationsDelegates =
      <LocalizationsDelegate<dynamic>>[
        delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
      ];

  /// A list of this localizations delegate's supported locales.
  static const List<Locale> supportedLocales = <Locale>[
    Locale('en'),
    Locale('zh'),
    Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
  ];

  /// No description provided for @ok.
  ///
  /// In en, this message translates to:
  /// **'OK'**
  String get ok;

  /// No description provided for @cancel.
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get cancel;

  /// No description provided for @close.
  ///
  /// In en, this message translates to:
  /// **'Close'**
  String get close;

  /// No description provided for @errorNetwork.
  ///
  /// In en, this message translates to:
  /// **'No network connection'**
  String get errorNetwork;

  /// No description provided for @errorTimeout.
  ///
  /// In en, this message translates to:
  /// **'The request timed out'**
  String get errorTimeout;

  /// No description provided for @errorRateLimited.
  ///
  /// In en, this message translates to:
  /// **'Too many requests, try again later'**
  String get errorRateLimited;

  /// No description provided for @errorForbidden.
  ///
  /// In en, this message translates to:
  /// **'Not allowed'**
  String get errorForbidden;

  /// No description provided for @errorUserDeactivated.
  ///
  /// In en, this message translates to:
  /// **'This account has been deactivated'**
  String get errorUserDeactivated;

  /// No description provided for @errorUserLocked.
  ///
  /// In en, this message translates to:
  /// **'This account has been locked by the server'**
  String get errorUserLocked;

  /// No description provided for @errorLoginCancelled.
  ///
  /// In en, this message translates to:
  /// **'The sign-in was cancelled in the browser'**
  String get errorLoginCancelled;

  /// No description provided for @errorNotFound.
  ///
  /// In en, this message translates to:
  /// **'Not found'**
  String get errorNotFound;

  /// No description provided for @errorSessionEnded.
  ///
  /// In en, this message translates to:
  /// **'You were signed out'**
  String get errorSessionEnded;

  /// No description provided for @errorTooLarge.
  ///
  /// In en, this message translates to:
  /// **'The file is too large'**
  String get errorTooLarge;

  /// No description provided for @errorUnsupported.
  ///
  /// In en, this message translates to:
  /// **'The server doesn\'t support this'**
  String get errorUnsupported;

  /// No description provided for @errorServer.
  ///
  /// In en, this message translates to:
  /// **'Server error'**
  String get errorServer;

  /// No description provided for @errorInvalid.
  ///
  /// In en, this message translates to:
  /// **'The request was not accepted'**
  String get errorInvalid;

  /// No description provided for @errorAddressInUse.
  ///
  /// In en, this message translates to:
  /// **'This address is already taken'**
  String get errorAddressInUse;

  /// No description provided for @errorInvalidServerAddress.
  ///
  /// In en, this message translates to:
  /// **'This doesn\'t look like a server address. Enter a name like example.org or a URL like https://matrix.example.org'**
  String get errorInvalidServerAddress;

  /// No description provided for @errorServerNotFound.
  ///
  /// In en, this message translates to:
  /// **'Could not find this server. Check the address and your network connection'**
  String get errorServerNotFound;

  /// No description provided for @errorNotMatrixServer.
  ///
  /// In en, this message translates to:
  /// **'There is a server at this address, but it isn\'t a Matrix homeserver'**
  String get errorNotMatrixServer;

  /// No description provided for @errorInsecureDiscovery.
  ///
  /// In en, this message translates to:
  /// **'The server was looked up over HTTPS, but names a homeserver that doesn\'t use it'**
  String get errorInsecureDiscovery;

  /// No description provided for @errorSyncKeepsFailing.
  ///
  /// In en, this message translates to:
  /// **'The homeserver can be reached, but syncing with it keeps failing'**
  String get errorSyncKeepsFailing;

  /// No description provided for @errorIncorrectPassword.
  ///
  /// In en, this message translates to:
  /// **'Incorrect password'**
  String get errorIncorrectPassword;

  /// No description provided for @errorAccountExists.
  ///
  /// In en, this message translates to:
  /// **'This account is already signed in'**
  String get errorAccountExists;

  /// No description provided for @errorAccountInUse.
  ///
  /// In en, this message translates to:
  /// **'This account is open in another Meteor window'**
  String get errorAccountInUse;

  /// No description provided for @errorWrongAccount.
  ///
  /// In en, this message translates to:
  /// **'This is a different account.'**
  String get errorWrongAccount;

  /// No description provided for @errorRefreshTokensRequired.
  ///
  /// In en, this message translates to:
  /// **'This server requires refresh tokens, which Meteor doesn\'t support for password login yet.'**
  String get errorRefreshTokensRequired;

  /// No description provided for @errorUnknown.
  ///
  /// In en, this message translates to:
  /// **'Something went wrong'**
  String get errorUnknown;

  /// A failed action followed by why it failed, e.g. 'Could not pin message: No network connection'.
  ///
  /// In en, this message translates to:
  /// **'{action}: {reason}'**
  String errorWithReason(String action, String reason);

  /// No description provided for @save.
  ///
  /// In en, this message translates to:
  /// **'Save'**
  String get save;

  /// No description provided for @delete.
  ///
  /// In en, this message translates to:
  /// **'Delete'**
  String get delete;

  /// No description provided for @remove.
  ///
  /// In en, this message translates to:
  /// **'Remove'**
  String get remove;

  /// No description provided for @retry.
  ///
  /// In en, this message translates to:
  /// **'Retry'**
  String get retry;

  /// No description provided for @copy.
  ///
  /// In en, this message translates to:
  /// **'Copy'**
  String get copy;

  /// No description provided for @edit.
  ///
  /// In en, this message translates to:
  /// **'Edit'**
  String get edit;

  /// No description provided for @done.
  ///
  /// In en, this message translates to:
  /// **'Done'**
  String get done;

  /// No description provided for @settingsLanguage.
  ///
  /// In en, this message translates to:
  /// **'Language'**
  String get settingsLanguage;

  /// Language option that uses the operating system language.
  ///
  /// In en, this message translates to:
  /// **'Follow system'**
  String get settingsLanguageFollowSystem;

  /// No description provided for @yesterday.
  ///
  /// In en, this message translates to:
  /// **'Yesterday'**
  String get yesterday;

  /// No description provided for @presenceOnline.
  ///
  /// In en, this message translates to:
  /// **'Online'**
  String get presenceOnline;

  /// No description provided for @presenceIdle.
  ///
  /// In en, this message translates to:
  /// **'Idle'**
  String get presenceIdle;

  /// No description provided for @presenceOffline.
  ///
  /// In en, this message translates to:
  /// **'Offline'**
  String get presenceOffline;

  /// Presence followed by the user's custom status message.
  ///
  /// In en, this message translates to:
  /// **'{presence} · {statusMessage}'**
  String presenceWithStatusMessage(String presence, String statusMessage);

  /// No description provided for @presenceLastSeenJustNow.
  ///
  /// In en, this message translates to:
  /// **'Last seen just now'**
  String get presenceLastSeenJustNow;

  /// No description provided for @presenceLastSeenMinutesAgo.
  ///
  /// In en, this message translates to:
  /// **'{minutes, plural, =1{Last seen 1 min ago} other{Last seen {minutes} min ago}}'**
  String presenceLastSeenMinutesAgo(int minutes);

  /// No description provided for @presenceLastSeenHoursAgo.
  ///
  /// In en, this message translates to:
  /// **'{hours, plural, =1{Last seen 1 h ago} other{Last seen {hours} h ago}}'**
  String presenceLastSeenHoursAgo(int hours);

  /// No description provided for @presenceLastSeenYesterday.
  ///
  /// In en, this message translates to:
  /// **'Last seen yesterday'**
  String get presenceLastSeenYesterday;

  /// No description provided for @presenceLastSeenDaysAgo.
  ///
  /// In en, this message translates to:
  /// **'{days, plural, =1{Last seen 1 day ago} other{Last seen {days} days ago}}'**
  String presenceLastSeenDaysAgo(int days);

  /// No description provided for @presenceLastSeenOverAMonthAgo.
  ///
  /// In en, this message translates to:
  /// **'Last seen over a month ago'**
  String get presenceLastSeenOverAMonthAgo;

  /// No description provided for @formattingBold.
  ///
  /// In en, this message translates to:
  /// **'Bold'**
  String get formattingBold;

  /// No description provided for @formattingItalic.
  ///
  /// In en, this message translates to:
  /// **'Italic'**
  String get formattingItalic;

  /// No description provided for @formattingUnderline.
  ///
  /// In en, this message translates to:
  /// **'Underline'**
  String get formattingUnderline;

  /// No description provided for @formattingStrikethrough.
  ///
  /// In en, this message translates to:
  /// **'Strikethrough'**
  String get formattingStrikethrough;

  /// No description provided for @formattingMonospace.
  ///
  /// In en, this message translates to:
  /// **'Monospace'**
  String get formattingMonospace;

  /// No description provided for @formattingSpoiler.
  ///
  /// In en, this message translates to:
  /// **'Spoiler'**
  String get formattingSpoiler;

  /// No description provided for @formattingLink.
  ///
  /// In en, this message translates to:
  /// **'Link'**
  String get formattingLink;

  /// No description provided for @formattingQuote.
  ///
  /// In en, this message translates to:
  /// **'Quote'**
  String get formattingQuote;

  /// No description provided for @formattingClear.
  ///
  /// In en, this message translates to:
  /// **'Clear formatting'**
  String get formattingClear;

  /// Tooltip of a formatting toolbar button: action name and its keyboard shortcut.
  ///
  /// In en, this message translates to:
  /// **'{action} ({shortcut})'**
  String formattingActionTooltip(String action, String shortcut);

  /// Text selection menu entry that reveals the formatting actions.
  ///
  /// In en, this message translates to:
  /// **'Format'**
  String get formattingFormatMenuItem;

  /// No description provided for @formattingInvalidUrl.
  ///
  /// In en, this message translates to:
  /// **'Enter a valid URL'**
  String get formattingInvalidUrl;

  /// No description provided for @formattingEditLink.
  ///
  /// In en, this message translates to:
  /// **'Edit link'**
  String get formattingEditLink;

  /// No description provided for @formattingAddLink.
  ///
  /// In en, this message translates to:
  /// **'Add link'**
  String get formattingAddLink;

  /// No description provided for @formattingUrlLabel.
  ///
  /// In en, this message translates to:
  /// **'URL'**
  String get formattingUrlLabel;

  /// No description provided for @formattingApplyLink.
  ///
  /// In en, this message translates to:
  /// **'Apply'**
  String get formattingApplyLink;

  /// No description provided for @clearSearch.
  ///
  /// In en, this message translates to:
  /// **'Clear search'**
  String get clearSearch;

  /// No description provided for @forwardTitle.
  ///
  /// In en, this message translates to:
  /// **'Forward'**
  String get forwardTitle;

  /// No description provided for @forwardSearchHint.
  ///
  /// In en, this message translates to:
  /// **'Search chats'**
  String get forwardSearchHint;

  /// No description provided for @forwardRecentChats.
  ///
  /// In en, this message translates to:
  /// **'Recent chats'**
  String get forwardRecentChats;

  /// No description provided for @forwardSearchResults.
  ///
  /// In en, this message translates to:
  /// **'Results'**
  String get forwardSearchResults;

  /// Appended to a forward result when some selected messages could not be forwarded.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 message could not be forwarded.} other{{count} messages could not be forwarded.}}'**
  String forwardSkippedMessages(int count);

  /// Joins a forward result with the note about messages that could not be forwarded.
  ///
  /// In en, this message translates to:
  /// **'{summary} {skippedNote}'**
  String forwardResultWithSkipped(String summary, String skippedNote);

  /// No description provided for @forwardedToChat.
  ///
  /// In en, this message translates to:
  /// **'Forwarded to {chat}.'**
  String forwardedToChat(String chat);

  /// No description provided for @forwardedToChats.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{Forwarded to 1 chat.} other{Forwarded to {count} chats.}}'**
  String forwardedToChats(int count);

  /// No description provided for @forwardFailed.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t forward to {chats}'**
  String forwardFailed(String chats);

  /// No description provided for @forwardFailedWithReason.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t forward to {chats}: {error}'**
  String forwardFailedWithReason(String chats, String error);

  /// No description provided for @forwardFailedGeneric.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t forward'**
  String get forwardFailedGeneric;

  /// No description provided for @forwardPartiallyFailed.
  ///
  /// In en, this message translates to:
  /// **'{total, plural, =1{Forwarded to {forwarded} of 1 chat. Couldn\'t forward to {failedChats}.} other{Forwarded to {forwarded} of {total} chats. Couldn\'t forward to {failedChats}.}}'**
  String forwardPartiallyFailed(int total, int forwarded, String failedChats);

  /// Separator between chat names in a list of chats that could not be forwarded to.
  ///
  /// In en, this message translates to:
  /// **', '**
  String get forwardChatListSeparator;

  /// No description provided for @forwardMessageCount.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 message} other{{count} messages}}'**
  String forwardMessageCount(int count);

  /// No description provided for @forwardYourMessage.
  ///
  /// In en, this message translates to:
  /// **'Your message'**
  String get forwardYourMessage;

  /// No description provided for @forwardMessageFrom.
  ///
  /// In en, this message translates to:
  /// **'Message from {sender}'**
  String forwardMessageFrom(String sender);

  /// Preview of the first of several forwarded messages, prefixed with its sender.
  ///
  /// In en, this message translates to:
  /// **'{sender}: {preview}'**
  String forwardPreviewWithSender(String sender, String preview);

  /// No description provided for @forwardRemoveChat.
  ///
  /// In en, this message translates to:
  /// **'Remove {chat}'**
  String forwardRemoveChat(String chat);

  /// No description provided for @forwardDirectChat.
  ///
  /// In en, this message translates to:
  /// **'Direct chat'**
  String get forwardDirectChat;

  /// No description provided for @forwardMemberCount.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 member} other{{count} members}}'**
  String forwardMemberCount(int count);

  /// No description provided for @forwardToChats.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{Forward to 1 chat} other{Forward to {count} chats}}'**
  String forwardToChats(int count);

  /// No description provided for @forwardInProgress.
  ///
  /// In en, this message translates to:
  /// **'Forwarding…'**
  String get forwardInProgress;

  /// No description provided for @forwardNoMatchingChats.
  ///
  /// In en, this message translates to:
  /// **'No matching chats'**
  String get forwardNoMatchingChats;

  /// No description provided for @forwardNoChats.
  ///
  /// In en, this message translates to:
  /// **'No chats available'**
  String get forwardNoChats;

  /// No description provided for @roomDetailsTitle.
  ///
  /// In en, this message translates to:
  /// **'Room details'**
  String get roomDetailsTitle;

  /// No description provided for @roomDetailsLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load room details'**
  String get roomDetailsLoadFailed;

  /// No description provided for @roomDetailsNicknameSaveFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not save nickname'**
  String get roomDetailsNicknameSaveFailed;

  /// No description provided for @roomDetailsYouInThisRoom.
  ///
  /// In en, this message translates to:
  /// **'You in this room'**
  String get roomDetailsYouInThisRoom;

  /// Section title for room-wide entries such as members and invites.
  ///
  /// In en, this message translates to:
  /// **'Room'**
  String get roomDetailsRoomSection;

  /// Title above the other member of a direct chat on the room details page; the row under it opens their profile.
  ///
  /// In en, this message translates to:
  /// **'Chatting with'**
  String get roomDetailsDirectUserSection;

  /// No description provided for @roomDetailsMembers.
  ///
  /// In en, this message translates to:
  /// **'Members'**
  String get roomDetailsMembers;

  /// No description provided for @roomDetailsMemberCount.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 member} other{{count} members}}'**
  String roomDetailsMemberCount(int count);

  /// No description provided for @roomDetailsInviteUsers.
  ///
  /// In en, this message translates to:
  /// **'Invite users'**
  String get roomDetailsInviteUsers;

  /// No description provided for @roomDetailsCopyLink.
  ///
  /// In en, this message translates to:
  /// **'Copy room link'**
  String get roomDetailsCopyLink;

  /// Room details entry that opens the grid of the room's images and videos.
  ///
  /// In en, this message translates to:
  /// **'Media'**
  String get roomDetailsMedia;

  /// No description provided for @roomMediaTitle.
  ///
  /// In en, this message translates to:
  /// **'Media'**
  String get roomMediaTitle;

  /// No description provided for @roomMediaEmpty.
  ///
  /// In en, this message translates to:
  /// **'No images or videos in this room yet'**
  String get roomMediaEmpty;

  /// No description provided for @roomMediaLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load media'**
  String get roomMediaLoadFailed;

  /// Accessibility label of an image tile in the room media grid.
  ///
  /// In en, this message translates to:
  /// **'Image {name}'**
  String roomMediaImageLabel(String name);

  /// Accessibility label of a video tile in the room media grid; tapping it downloads the video.
  ///
  /// In en, this message translates to:
  /// **'Video {name}'**
  String roomMediaVideoLabel(String name);

  /// No description provided for @roomDetailsEncrypted.
  ///
  /// In en, this message translates to:
  /// **'Encrypted'**
  String get roomDetailsEncrypted;

  /// No description provided for @roomDetailsDirectChat.
  ///
  /// In en, this message translates to:
  /// **'Direct chat'**
  String get roomDetailsDirectChat;

  /// No description provided for @roomDetailsMyNickname.
  ///
  /// In en, this message translates to:
  /// **'My nickname in this room'**
  String get roomDetailsMyNickname;

  /// Hint of the per-room nickname field when the global display name is unknown.
  ///
  /// In en, this message translates to:
  /// **'Your account name'**
  String get roomDetailsNicknameHint;

  /// No description provided for @roomDetailsNicknameHelp.
  ///
  /// In en, this message translates to:
  /// **'Only visible in this room. Leave empty to use your account name.'**
  String get roomDetailsNicknameHelp;

  /// No description provided for @roomDetailsClearNickname.
  ///
  /// In en, this message translates to:
  /// **'Clear nickname'**
  String get roomDetailsClearNickname;

  /// No description provided for @roomProfileEdit.
  ///
  /// In en, this message translates to:
  /// **'Edit room profile'**
  String get roomProfileEdit;

  /// No description provided for @roomProfileEditTitle.
  ///
  /// In en, this message translates to:
  /// **'Edit room profile'**
  String get roomProfileEditTitle;

  /// No description provided for @roomProfileName.
  ///
  /// In en, this message translates to:
  /// **'Room name'**
  String get roomProfileName;

  /// No description provided for @roomProfileNameHelp.
  ///
  /// In en, this message translates to:
  /// **'Leave empty to name the room after its members'**
  String get roomProfileNameHelp;

  /// No description provided for @roomProfileNameNotAllowed.
  ///
  /// In en, this message translates to:
  /// **'Your role in this room can\'t change its name'**
  String get roomProfileNameNotAllowed;

  /// No description provided for @roomProfileTopic.
  ///
  /// In en, this message translates to:
  /// **'Topic'**
  String get roomProfileTopic;

  /// No description provided for @roomProfileTopicHelp.
  ///
  /// In en, this message translates to:
  /// **'Leave empty to remove the topic'**
  String get roomProfileTopicHelp;

  /// No description provided for @roomProfileTopicNotAllowed.
  ///
  /// In en, this message translates to:
  /// **'Your role in this room can\'t change its topic'**
  String get roomProfileTopicNotAllowed;

  /// No description provided for @roomProfileAvatarNotAllowed.
  ///
  /// In en, this message translates to:
  /// **'Your role in this room can\'t change its avatar'**
  String get roomProfileAvatarNotAllowed;

  /// No description provided for @roomProfileChangeAvatar.
  ///
  /// In en, this message translates to:
  /// **'Choose avatar'**
  String get roomProfileChangeAvatar;

  /// No description provided for @avatarChooseImage.
  ///
  /// In en, this message translates to:
  /// **'Choose image'**
  String get avatarChooseImage;

  /// No description provided for @avatarRemove.
  ///
  /// In en, this message translates to:
  /// **'Remove avatar'**
  String get avatarRemove;

  /// No description provided for @roomProfileDirectChatAvatarHint.
  ///
  /// In en, this message translates to:
  /// **'This is the room\'s avatar. The chat keeps showing the other person\'s avatar while they have one.'**
  String get roomProfileDirectChatAvatarHint;

  /// No description provided for @roomProfileSaving.
  ///
  /// In en, this message translates to:
  /// **'Saving…'**
  String get roomProfileSaving;

  /// No description provided for @roomProfileNameSaveFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not change the room name'**
  String get roomProfileNameSaveFailed;

  /// No description provided for @roomProfileTopicSaveFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not change the topic'**
  String get roomProfileTopicSaveFailed;

  /// No description provided for @roomProfileAvatarSaveFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not change the avatar'**
  String get roomProfileAvatarSaveFailed;

  /// No description provided for @roomProfileAvatarRemoveFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not remove the avatar'**
  String get roomProfileAvatarRemoveFailed;

  /// Shown when the user's power level was lowered while they were editing the room profile.
  ///
  /// In en, this message translates to:
  /// **'{action}: your role in this room no longer allows it. Your edits are kept.'**
  String roomProfileSaveForbidden(String action);

  /// No description provided for @membersUnbanFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not unban {name}'**
  String membersUnbanFailed(String name);

  /// No description provided for @membersTitle.
  ///
  /// In en, this message translates to:
  /// **'Members'**
  String get membersTitle;

  /// No description provided for @membersLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load members'**
  String get membersLoadFailed;

  /// No description provided for @membersInviteUsers.
  ///
  /// In en, this message translates to:
  /// **'Invite users'**
  String get membersInviteUsers;

  /// No description provided for @membersRefresh.
  ///
  /// In en, this message translates to:
  /// **'Refresh members'**
  String get membersRefresh;

  /// No description provided for @membersSearchResults.
  ///
  /// In en, this message translates to:
  /// **'Search results'**
  String get membersSearchResults;

  /// No description provided for @membersRoomMembers.
  ///
  /// In en, this message translates to:
  /// **'Room members'**
  String get membersRoomMembers;

  /// No description provided for @membersBanned.
  ///
  /// In en, this message translates to:
  /// **'Banned'**
  String get membersBanned;

  /// No description provided for @membersLeft.
  ///
  /// In en, this message translates to:
  /// **'Left'**
  String get membersLeft;

  /// No description provided for @membersMemberCount.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 member} other{{count} members}}'**
  String membersMemberCount(int count);

  /// No description provided for @membersUserCount.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 user} other{{count} users}}'**
  String membersUserCount(int count);

  /// No description provided for @membersPeopleInRoom.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 person in this room} other{{count} people in this room}}'**
  String membersPeopleInRoom(int count);

  /// No description provided for @membersJoined.
  ///
  /// In en, this message translates to:
  /// **'Joined'**
  String get membersJoined;

  /// No description provided for @membersInvited.
  ///
  /// In en, this message translates to:
  /// **'Invited'**
  String get membersInvited;

  /// Counts members with a moderator or higher role.
  ///
  /// In en, this message translates to:
  /// **'Staff'**
  String get membersStaff;

  /// No description provided for @membersSearchHint.
  ///
  /// In en, this message translates to:
  /// **'Search member'**
  String get membersSearchHint;

  /// No description provided for @membersUnban.
  ///
  /// In en, this message translates to:
  /// **'Unban'**
  String get membersUnban;

  /// Badge next to the current user in the member list.
  ///
  /// In en, this message translates to:
  /// **'You'**
  String get memberBadgeYou;

  /// No description provided for @memberRoleCreator.
  ///
  /// In en, this message translates to:
  /// **'Creator'**
  String get memberRoleCreator;

  /// No description provided for @memberRoleAdmin.
  ///
  /// In en, this message translates to:
  /// **'Admin'**
  String get memberRoleAdmin;

  /// No description provided for @memberRoleModerator.
  ///
  /// In en, this message translates to:
  /// **'Moderator'**
  String get memberRoleModerator;

  /// No description provided for @memberRoleMember.
  ///
  /// In en, this message translates to:
  /// **'Member'**
  String get memberRoleMember;

  /// No description provided for @membersLoading.
  ///
  /// In en, this message translates to:
  /// **'Loading members…'**
  String get membersLoading;

  /// No description provided for @membersEmptyTitle.
  ///
  /// In en, this message translates to:
  /// **'No members found.'**
  String get membersEmptyTitle;

  /// No description provided for @membersEmptyDescription.
  ///
  /// In en, this message translates to:
  /// **'This room has no active members to display yet.'**
  String get membersEmptyDescription;

  /// No description provided for @membersNoMatches.
  ///
  /// In en, this message translates to:
  /// **'No matches for \"{query}\"'**
  String membersNoMatches(String query);

  /// No description provided for @membersNoMatchesHint.
  ///
  /// In en, this message translates to:
  /// **'Try searching by display name or Matrix ID.'**
  String get membersNoMatchesHint;

  /// No description provided for @membersUnbanTitle.
  ///
  /// In en, this message translates to:
  /// **'Unban {name}?'**
  String membersUnbanTitle(String name);

  /// No description provided for @membersUnbanDescription.
  ///
  /// In en, this message translates to:
  /// **'They will be able to join this room again if invited or if the room is public.'**
  String get membersUnbanDescription;

  /// No description provided for @membersActions.
  ///
  /// In en, this message translates to:
  /// **'Member actions'**
  String get membersActions;

  /// No description provided for @membersKick.
  ///
  /// In en, this message translates to:
  /// **'Remove from room'**
  String get membersKick;

  /// No description provided for @membersRevokeInvite.
  ///
  /// In en, this message translates to:
  /// **'Revoke invitation'**
  String get membersRevokeInvite;

  /// No description provided for @membersBan.
  ///
  /// In en, this message translates to:
  /// **'Ban'**
  String get membersBan;

  /// No description provided for @membersChangeRole.
  ///
  /// In en, this message translates to:
  /// **'Change role'**
  String get membersChangeRole;

  /// No description provided for @membersKickTitle.
  ///
  /// In en, this message translates to:
  /// **'Remove {name} from this room?'**
  String membersKickTitle(String name);

  /// No description provided for @membersKickDescription.
  ///
  /// In en, this message translates to:
  /// **'They can join again if invited or if the room is public. Their messages stay in the room.'**
  String get membersKickDescription;

  /// No description provided for @membersKickConfirm.
  ///
  /// In en, this message translates to:
  /// **'Remove'**
  String get membersKickConfirm;

  /// No description provided for @membersKickFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not remove {name}'**
  String membersKickFailed(String name);

  /// No description provided for @membersRevokeInviteTitle.
  ///
  /// In en, this message translates to:
  /// **'Revoke the invitation for {name}?'**
  String membersRevokeInviteTitle(String name);

  /// No description provided for @membersRevokeInviteDescription.
  ///
  /// In en, this message translates to:
  /// **'They will no longer be able to join with this invitation.'**
  String get membersRevokeInviteDescription;

  /// No description provided for @membersRevokeInviteConfirm.
  ///
  /// In en, this message translates to:
  /// **'Revoke'**
  String get membersRevokeInviteConfirm;

  /// No description provided for @membersRevokeInviteFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not revoke the invitation for {name}'**
  String membersRevokeInviteFailed(String name);

  /// No description provided for @membersBanTitle.
  ///
  /// In en, this message translates to:
  /// **'Ban {name}?'**
  String membersBanTitle(String name);

  /// No description provided for @membersBanDescription.
  ///
  /// In en, this message translates to:
  /// **'They will be removed from the room and cannot join again until someone lifts the ban.'**
  String get membersBanDescription;

  /// No description provided for @membersBanFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not ban {name}'**
  String membersBanFailed(String name);

  /// No description provided for @membersReason.
  ///
  /// In en, this message translates to:
  /// **'Reason (optional)'**
  String get membersReason;

  /// No description provided for @membersReasonHelp.
  ///
  /// In en, this message translates to:
  /// **'Everyone in the room can see it'**
  String get membersReasonHelp;

  /// No description provided for @membersApplying.
  ///
  /// In en, this message translates to:
  /// **'Applying…'**
  String get membersApplying;

  /// Shown in a moderation dialog when the user's power level is too low, e.g. because it was lowered while the dialog was open.
  ///
  /// In en, this message translates to:
  /// **'{action}: your role in this room does not allow it any more.'**
  String membersActionForbidden(String action);

  /// No description provided for @membersChangeRoleTitle.
  ///
  /// In en, this message translates to:
  /// **'Change the role of {name}'**
  String membersChangeRoleTitle(String name);

  /// No description provided for @membersChangeOwnRoleTitle.
  ///
  /// In en, this message translates to:
  /// **'Change your role'**
  String get membersChangeOwnRoleTitle;

  /// No description provided for @membersRoleChangeFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not change the role of {name}'**
  String membersRoleChangeFailed(String name);

  /// No description provided for @memberRoleCustom.
  ///
  /// In en, this message translates to:
  /// **'Custom level'**
  String get memberRoleCustom;

  /// No description provided for @memberRoleWithLevel.
  ///
  /// In en, this message translates to:
  /// **'{role} ({level})'**
  String memberRoleWithLevel(String role, int level);

  /// No description provided for @membersPowerLevel.
  ///
  /// In en, this message translates to:
  /// **'Power level {level}'**
  String membersPowerLevel(int level);

  /// No description provided for @membersCustomLevel.
  ///
  /// In en, this message translates to:
  /// **'Power level'**
  String get membersCustomLevel;

  /// No description provided for @membersCustomLevelHelp.
  ///
  /// In en, this message translates to:
  /// **'At most {max}'**
  String membersCustomLevelHelp(int max);

  /// No description provided for @membersCustomLevelInvalid.
  ///
  /// In en, this message translates to:
  /// **'Enter a whole number no higher than {max}'**
  String membersCustomLevelInvalid(int max);

  /// No description provided for @membersCustomLevelNotANumber.
  ///
  /// In en, this message translates to:
  /// **'Enter a whole number'**
  String get membersCustomLevelNotANumber;

  /// Summarizes a role change before it is applied.
  ///
  /// In en, this message translates to:
  /// **'{from} → {to}'**
  String membersRoleChange(String from, String to);

  /// No description provided for @membersDemoteSelfWarning.
  ///
  /// In en, this message translates to:
  /// **'You are lowering your own role. You cannot undo this yourself: only someone with a higher role can raise it again.'**
  String get membersDemoteSelfWarning;

  /// No description provided for @membersPromoteToOwnLevelWarning.
  ///
  /// In en, this message translates to:
  /// **'{name} will have the same level as you. You will no longer be able to change their role, remove or ban them.'**
  String membersPromoteToOwnLevelWarning(String name);

  /// No description provided for @userProfileVerificationRequestSent.
  ///
  /// In en, this message translates to:
  /// **'Verification request sent'**
  String get userProfileVerificationRequestSent;

  /// No description provided for @userProfileBlockTitle.
  ///
  /// In en, this message translates to:
  /// **'Block user?'**
  String get userProfileBlockTitle;

  /// No description provided for @userProfileBlockDescription.
  ///
  /// In en, this message translates to:
  /// **'Messages and invitations from {name} will be ignored. This does not remove them from shared rooms.'**
  String userProfileBlockDescription(String name);

  /// No description provided for @userProfileBlock.
  ///
  /// In en, this message translates to:
  /// **'Block'**
  String get userProfileBlock;

  /// No description provided for @userProfileUserBlocked.
  ///
  /// In en, this message translates to:
  /// **'User blocked'**
  String get userProfileUserBlocked;

  /// No description provided for @userProfileUserUnblocked.
  ///
  /// In en, this message translates to:
  /// **'User unblocked'**
  String get userProfileUserUnblocked;

  /// No description provided for @userProfileBlockFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not block user'**
  String get userProfileBlockFailed;

  /// No description provided for @userProfileUnblockFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not unblock user'**
  String get userProfileUnblockFailed;

  /// No description provided for @userProfileVerificationRequestFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not send verification request'**
  String get userProfileVerificationRequestFailed;

  /// No description provided for @userProfileLoadBlockStateFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load block status'**
  String get userProfileLoadBlockStateFailed;

  /// No description provided for @userProfileMatrixIdCopied.
  ///
  /// In en, this message translates to:
  /// **'Matrix ID copied'**
  String get userProfileMatrixIdCopied;

  /// No description provided for @userProfileTitle.
  ///
  /// In en, this message translates to:
  /// **'Profile'**
  String get userProfileTitle;

  /// No description provided for @userProfileCopyLink.
  ///
  /// In en, this message translates to:
  /// **'Copy link to profile'**
  String get userProfileCopyLink;

  /// No description provided for @userProfileUnblockUser.
  ///
  /// In en, this message translates to:
  /// **'Unblock user'**
  String get userProfileUnblockUser;

  /// No description provided for @userProfileBlockUser.
  ///
  /// In en, this message translates to:
  /// **'Block user'**
  String get userProfileBlockUser;

  /// No description provided for @userProfileOpening.
  ///
  /// In en, this message translates to:
  /// **'Opening…'**
  String get userProfileOpening;

  /// Button that opens a direct chat with the user.
  ///
  /// In en, this message translates to:
  /// **'Message'**
  String get userProfileMessage;

  /// No description provided for @userProfileStartingVerification.
  ///
  /// In en, this message translates to:
  /// **'Starting…'**
  String get userProfileStartingVerification;

  /// No description provided for @userProfileVerified.
  ///
  /// In en, this message translates to:
  /// **'Verified'**
  String get userProfileVerified;

  /// No description provided for @userProfileVerify.
  ///
  /// In en, this message translates to:
  /// **'Verify'**
  String get userProfileVerify;

  /// No description provided for @inviteSentTo.
  ///
  /// In en, this message translates to:
  /// **'Invite sent to {userId}'**
  String inviteSentTo(String userId);

  /// No description provided for @inviteFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not invite {userId}'**
  String inviteFailed(String userId);

  /// No description provided for @inviteToRoomTitle.
  ///
  /// In en, this message translates to:
  /// **'Invite to {roomName}'**
  String inviteToRoomTitle(String roomName);

  /// Hint of the user search field; keep the example Matrix ID as is.
  ///
  /// In en, this message translates to:
  /// **'@user:example.com or display name'**
  String get inviteSearchHint;

  /// No description provided for @inviteSearchEmpty.
  ///
  /// In en, this message translates to:
  /// **'Search for a Matrix user to invite.'**
  String get inviteSearchEmpty;

  /// Title above the compose field while editing the caption of an image or file.
  ///
  /// In en, this message translates to:
  /// **'Editing caption'**
  String get composeEditingCaption;

  /// Title above the compose field while editing a text message.
  ///
  /// In en, this message translates to:
  /// **'Editing message'**
  String get composeEditingMessage;

  /// No description provided for @composeReplyingTo.
  ///
  /// In en, this message translates to:
  /// **'Replying to {name}'**
  String composeReplyingTo(String name);

  /// No description provided for @composeCancelEdit.
  ///
  /// In en, this message translates to:
  /// **'Cancel edit'**
  String get composeCancelEdit;

  /// No description provided for @composeCancelReply.
  ///
  /// In en, this message translates to:
  /// **'Cancel reply'**
  String get composeCancelReply;

  /// Attachment menu item that opens the system picker for photos and videos, and the name of the file dialog filter it uses on desktop.
  ///
  /// In en, this message translates to:
  /// **'Media'**
  String get composeAttachMedia;

  /// Attachment menu item on iPhone and iPad that opens the system camera, where the user can take a photo or switch to recording a video.
  ///
  /// In en, this message translates to:
  /// **'Camera'**
  String get composeAttachCamera;

  /// Attachment menu item on Android that opens the camera app to take a photo.
  ///
  /// In en, this message translates to:
  /// **'Take photo'**
  String get composeAttachTakePhoto;

  /// Attachment menu item on Android that opens the camera app to record a video.
  ///
  /// In en, this message translates to:
  /// **'Record video'**
  String get composeAttachRecordVideo;

  /// Shown above the composer when taking a photo or recording a video finds no camera app on the device.
  ///
  /// In en, this message translates to:
  /// **'No camera app is available'**
  String get composeNoCameraApp;

  /// Attachment menu item that picks a file.
  ///
  /// In en, this message translates to:
  /// **'File'**
  String get composeAttachFile;

  /// Attachment menu item that creates a poll.
  ///
  /// In en, this message translates to:
  /// **'Poll'**
  String get composeAttachPoll;

  /// No description provided for @composeAttach.
  ///
  /// In en, this message translates to:
  /// **'Attach'**
  String get composeAttach;

  /// Announced by screen readers when the suggestion list above the composer (@mentions, :shortcode: emoji, slash commands) opens or changes.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 suggestion} other{{count} suggestions}}'**
  String composeSuggestionCount(int count);

  /// Description of the /me slash command in the composer's command list; sends the rest of the message as an action (m.emote).
  ///
  /// In en, this message translates to:
  /// **'Send an action, like “/me waves”'**
  String get composeCommandMe;

  /// Description of the /shrug slash command.
  ///
  /// In en, this message translates to:
  /// **'Put ¯\\_(ツ)_/¯ in front of the message'**
  String get composeCommandShrug;

  /// Description of the /spoiler slash command.
  ///
  /// In en, this message translates to:
  /// **'Send the message as a spoiler'**
  String get composeCommandSpoiler;

  /// Description of the /md slash command, which formats this one message as Markdown whatever the setting says.
  ///
  /// In en, this message translates to:
  /// **'Send this message with Markdown'**
  String get composeCommandMarkdown;

  /// Description of the /plain slash command, which sends this one message without Markdown formatting whatever the setting says.
  ///
  /// In en, this message translates to:
  /// **'Send this message without Markdown'**
  String get composeCommandPlain;

  /// Screen reader label of an entry in the slash command list above the composer.
  ///
  /// In en, this message translates to:
  /// **'Command {command}: {description}'**
  String composeCommandSemanticLabel(String command, String description);

  /// No description provided for @composeStickersAndEmoji.
  ///
  /// In en, this message translates to:
  /// **'Stickers and emoji'**
  String get composeStickersAndEmoji;

  /// Hint text of the compose field while editing a message.
  ///
  /// In en, this message translates to:
  /// **'Edit message'**
  String get composeEditMessageHint;

  /// Hint text of the compose field in a room.
  ///
  /// In en, this message translates to:
  /// **'Write a message'**
  String get composeMessageHint;

  /// Hint text of the compose field inside a thread.
  ///
  /// In en, this message translates to:
  /// **'Reply in thread'**
  String get composeThreadReplyHint;

  /// No description provided for @composeRecording.
  ///
  /// In en, this message translates to:
  /// **'Recording…'**
  String get composeRecording;

  /// No description provided for @composeClearRecording.
  ///
  /// In en, this message translates to:
  /// **'Clear recording'**
  String get composeClearRecording;

  /// Shown instead of the playback time when a pending voice recording cannot be played.
  ///
  /// In en, this message translates to:
  /// **'Unable to play'**
  String get composeUnableToPlay;

  /// No description provided for @composeSaveEdit.
  ///
  /// In en, this message translates to:
  /// **'Save edit'**
  String get composeSaveEdit;

  /// No description provided for @composeSendMessage.
  ///
  /// In en, this message translates to:
  /// **'Send message'**
  String get composeSendMessage;

  /// Accessibility label of the voice record button.
  ///
  /// In en, this message translates to:
  /// **'Voice message'**
  String get voiceRecordLabel;

  /// Accessibility value of the voice record button while recording.
  ///
  /// In en, this message translates to:
  /// **'Recording'**
  String get voiceRecordValueRecording;

  /// Accessibility value of the voice record button while idle.
  ///
  /// In en, this message translates to:
  /// **'Not recording'**
  String get voiceRecordValueNotRecording;

  /// Accessibility hint of the voice record button while idle.
  ///
  /// In en, this message translates to:
  /// **'Press and hold to record, or activate to start recording.'**
  String get voiceRecordHintStart;

  /// No description provided for @voiceRecordTooltipStart.
  ///
  /// In en, this message translates to:
  /// **'Record a voice message'**
  String get voiceRecordTooltipStart;

  /// No description provided for @voiceRecordSlideToCancel.
  ///
  /// In en, this message translates to:
  /// **'Slide to cancel'**
  String get voiceRecordSlideToCancel;

  /// No description provided for @voiceRecordReleaseToCancel.
  ///
  /// In en, this message translates to:
  /// **'Release to cancel'**
  String get voiceRecordReleaseToCancel;

  /// No description provided for @voiceRecordSlideUpToLock.
  ///
  /// In en, this message translates to:
  /// **'Slide up to lock'**
  String get voiceRecordSlideUpToLock;

  /// No description provided for @voiceRecordCancel.
  ///
  /// In en, this message translates to:
  /// **'Cancel recording'**
  String get voiceRecordCancel;

  /// No description provided for @voiceRecordPause.
  ///
  /// In en, this message translates to:
  /// **'Pause recording'**
  String get voiceRecordPause;

  /// No description provided for @voiceRecordResume.
  ///
  /// In en, this message translates to:
  /// **'Continue recording'**
  String get voiceRecordResume;

  /// Switch in the attachment preview that sends images as they are instead of compressing them
  ///
  /// In en, this message translates to:
  /// **'Send original'**
  String get attachmentSendOriginal;

  /// Shown on an image in the attachment preview that cannot be sent without its metadata; the user can only send it as the original
  ///
  /// In en, this message translates to:
  /// **'Location and other details cannot be removed from this image, so it cannot be sent yet. To send it as is, details included, turn on {toggle}; otherwise remove it with ×.'**
  String attachmentMetadataNotRemovable(String toggle);

  /// Explains the send original switch: the image is not scaled down and keeps its metadata
  ///
  /// In en, this message translates to:
  /// **'Full size, with location and other photo data'**
  String get attachmentSendOriginalDescription;

  /// The send original switch in an attachment preview of videos and no images: videos go out with their metadata
  ///
  /// In en, this message translates to:
  /// **'Send original'**
  String get attachmentSendOriginalVideo;

  /// Explains the send original switch for videos: they keep their metadata, such as where they were recorded
  ///
  /// In en, this message translates to:
  /// **'With location and other recording details'**
  String get attachmentSendOriginalVideoDescription;

  /// The send original switch in an attachment preview of both images and videos
  ///
  /// In en, this message translates to:
  /// **'Send original'**
  String get attachmentSendOriginalMedia;

  /// Explains the send original switch for images and videos: images are not scaled down, and both keep their metadata
  ///
  /// In en, this message translates to:
  /// **'Full-size images; images and videos keep location and other details'**
  String get attachmentSendOriginalMediaDescription;

  /// Shown on a video in the attachment preview that cannot be sent without its metadata, such as one that is no MP4 or QuickTime file
  ///
  /// In en, this message translates to:
  /// **'Location and other details cannot be removed from this video, so it cannot be sent yet. To send it as is, details included, turn on {toggle}; otherwise remove it with ×.'**
  String attachmentVideoMetadataNotRemovable(String toggle);

  /// No description provided for @chatRoomMarkAsSpoiler.
  ///
  /// In en, this message translates to:
  /// **'Mark as spoiler'**
  String get chatRoomMarkAsSpoiler;

  /// Subtitle of the spoiler switch when sending an image.
  ///
  /// In en, this message translates to:
  /// **'Blurred until tapped'**
  String get chatRoomSpoilerDescription;

  /// No description provided for @chatRoomSend.
  ///
  /// In en, this message translates to:
  /// **'Send'**
  String get chatRoomSend;

  /// File type filter name in the save dialog.
  ///
  /// In en, this message translates to:
  /// **'PNG image'**
  String get chatRoomPngImageFileType;

  /// Shown when jumping to a message (reply quote, pinned message, search result) fails, e.g. offline, no access or deleted.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load this message'**
  String get chatRoomJumpTargetUnavailable;

  /// Tooltip of the button that leaves an older part of the history, opened by jumping to a message, for the latest messages.
  ///
  /// In en, this message translates to:
  /// **'Jump to latest messages'**
  String get chatRoomJumpToLatest;

  /// No description provided for @chatRoomScrollToBottom.
  ///
  /// In en, this message translates to:
  /// **'Scroll to bottom'**
  String get chatRoomScrollToBottom;

  /// Read out for the count on the scroll to bottom button: messages from others that arrived below what the user has read.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 new message} other{{count} new messages}}'**
  String chatRoomNewMessageCount(int count);

  /// Tooltip of the button shown above the scroll to bottom button after jumping to a message (reply quote, link, pinned message, search result, date): it leads back to where the user was before the jump.
  ///
  /// In en, this message translates to:
  /// **'Back to where you were'**
  String get chatRoomJumpBack;

  /// Subtitle of the @room entry at the top of the mention suggestions above the composer: picking it notifies every member of the room.
  ///
  /// In en, this message translates to:
  /// **'Notify everyone in this room'**
  String get chatRoomMentionRoomDescription;

  /// Tooltip of the button above the scroll to bottom button that jumps to the oldest unread message mentioning the user.
  ///
  /// In en, this message translates to:
  /// **'Next unread mention'**
  String get chatRoomNextUnreadMention;

  /// Read out for the count on the next unread mention button.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 unread mention} other{{count} unread mentions}}'**
  String chatRoomUnreadMentionCount(int count);

  /// Room menu entry that opens a date picker and shows the room's messages from that day on.
  ///
  /// In en, this message translates to:
  /// **'Jump to date'**
  String get chatRoomJumpToDate;

  /// Confirm button of the jump to date picker.
  ///
  /// In en, this message translates to:
  /// **'Jump'**
  String get chatRoomJumpToDateConfirm;

  /// Shown once, when the user first tries to jump to a date and the homeserver turns out not to support it; the room menu then drops the entry.
  ///
  /// In en, this message translates to:
  /// **'Your server can\'t jump to a date'**
  String get chatRoomJumpToDateUnsupported;

  /// Shown when finding the messages of the picked date fails, e.g. offline or the server cannot look messages up by date.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t jump to that date'**
  String get chatRoomJumpToDateFailed;

  /// Read out for the scroll to bottom button when its count shows 99+.
  ///
  /// In en, this message translates to:
  /// **'More than 99 new messages'**
  String get chatRoomManyNewMessages;

  /// No description provided for @chatRoomLoadPreviousFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to load previous messages'**
  String get chatRoomLoadPreviousFailed;

  /// No description provided for @chatRoomLoadNewerFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to load newer messages'**
  String get chatRoomLoadNewerFailed;

  /// No description provided for @chatRoomOpenTimelineFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to open chat'**
  String get chatRoomOpenTimelineFailed;

  /// No description provided for @chatRoomMessagesUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load messages'**
  String get chatRoomMessagesUnavailable;

  /// No description provided for @chatRoomReactionFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to update reaction'**
  String get chatRoomReactionFailed;

  /// No description provided for @chatRoomVoteFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to vote'**
  String get chatRoomVoteFailed;

  /// No description provided for @chatRoomEndPollTitle.
  ///
  /// In en, this message translates to:
  /// **'End poll?'**
  String get chatRoomEndPollTitle;

  /// No description provided for @chatRoomEndPollMessage.
  ///
  /// In en, this message translates to:
  /// **'This closes the poll and prevents more votes. For hidden-result polls, results become visible after ending.'**
  String get chatRoomEndPollMessage;

  /// No description provided for @chatRoomEndPoll.
  ///
  /// In en, this message translates to:
  /// **'End poll'**
  String get chatRoomEndPoll;

  /// No description provided for @chatRoomEndPollFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to end poll'**
  String get chatRoomEndPollFailed;

  /// No description provided for @chatRoomCreatePollTitle.
  ///
  /// In en, this message translates to:
  /// **'Create poll'**
  String get chatRoomCreatePollTitle;

  /// Label of the question field when creating a poll.
  ///
  /// In en, this message translates to:
  /// **'Question'**
  String get chatRoomPollQuestion;

  /// Label of an answer field when creating a poll.
  ///
  /// In en, this message translates to:
  /// **'Option {number}'**
  String chatRoomPollOption(int number);

  /// No description provided for @chatRoomPollRemoveOption.
  ///
  /// In en, this message translates to:
  /// **'Remove option'**
  String get chatRoomPollRemoveOption;

  /// No description provided for @chatRoomPollAddOption.
  ///
  /// In en, this message translates to:
  /// **'Add option'**
  String get chatRoomPollAddOption;

  /// No description provided for @chatRoomPollHideResults.
  ///
  /// In en, this message translates to:
  /// **'Show results after poll ends'**
  String get chatRoomPollHideResults;

  /// No description provided for @chatRoomPollHideResultsDescription.
  ///
  /// In en, this message translates to:
  /// **'Votes are hidden while the poll is open'**
  String get chatRoomPollHideResultsDescription;

  /// Confirms creating a poll.
  ///
  /// In en, this message translates to:
  /// **'Create'**
  String get chatRoomPollCreate;

  /// No description provided for @chatRoomCreatePollFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to create poll'**
  String get chatRoomCreatePollFailed;

  /// No description provided for @chatRoomMicrophonePermissionRequired.
  ///
  /// In en, this message translates to:
  /// **'Microphone permission is required to record audio.'**
  String get chatRoomMicrophonePermissionRequired;

  /// No description provided for @chatRoomStartRecordingFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to start recording'**
  String get chatRoomStartRecordingFailed;

  /// No description provided for @chatRoomRecordingTooShort.
  ///
  /// In en, this message translates to:
  /// **'Recording was too short.'**
  String get chatRoomRecordingTooShort;

  /// No description provided for @chatRoomContinueRecordingFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not add to the recording'**
  String get chatRoomContinueRecordingFailed;

  /// No description provided for @chatRoomSendRecordingFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to send recording'**
  String get chatRoomSendRecordingFailed;

  /// No description provided for @chatRoomSendMessageFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to send message'**
  String get chatRoomSendMessageFailed;

  /// No description provided for @chatRoomEditMessageFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to edit message'**
  String get chatRoomEditMessageFailed;

  /// Announced to screen readers when Ctrl+Up or Ctrl+Down makes the composer reply to another message.
  ///
  /// In en, this message translates to:
  /// **'Replying to {sender}: {preview}'**
  String chatRoomReplyTargetAnnouncement(String sender, String preview);

  /// No description provided for @chatRoomMessagesCopied.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{Message copied} other{Messages copied}}'**
  String chatRoomMessagesCopied(int count);

  /// No description provided for @chatRoomMessagesDeleted.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{Message deleted} other{{count} messages deleted}}'**
  String chatRoomMessagesDeleted(int count);

  /// No description provided for @chatRoomMessagesDeleteFailed.
  ///
  /// In en, this message translates to:
  /// **'{total, plural, =1{Couldn\'t delete the message} other{Couldn\'t delete {failures} of {total} messages}}'**
  String chatRoomMessagesDeleteFailed(int total, int failures);

  /// No description provided for @chatRoomSendStickerFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to send sticker'**
  String get chatRoomSendStickerFailed;

  /// No description provided for @chatRoomSendImageFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to send image'**
  String get chatRoomSendImageFailed;

  /// No description provided for @chatRoomSelectFileFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not select file'**
  String get chatRoomSelectFileFailed;

  /// No description provided for @chatRoomSavedToGallery.
  ///
  /// In en, this message translates to:
  /// **'Saved to gallery'**
  String get chatRoomSavedToGallery;

  /// No description provided for @chatRoomSaveImageFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not save image'**
  String get chatRoomSaveImageFailed;

  /// No description provided for @chatRoomSavedToPath.
  ///
  /// In en, this message translates to:
  /// **'Saved to {path}'**
  String chatRoomSavedToPath(String path);

  /// No description provided for @chatRoomMarkAsReadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not mark chat as read'**
  String get chatRoomMarkAsReadFailed;

  /// No description provided for @chatRoomUndecryptableTitle.
  ///
  /// In en, this message translates to:
  /// **'Some messages cannot be decrypted'**
  String get chatRoomUndecryptableTitle;

  /// No description provided for @chatRoomKeyBackupUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Key backup isn\'t available on this device. Verify it with another session or enter your recovery key.'**
  String get chatRoomKeyBackupUnavailable;

  /// No description provided for @chatRoomKeysNotInBackup.
  ///
  /// In en, this message translates to:
  /// **'The keys for some messages aren\'t in your key backup.'**
  String get chatRoomKeysNotInBackup;

  /// No description provided for @chatRoomKeyDownloadFailed.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t download keys from key backup'**
  String get chatRoomKeyDownloadFailed;

  /// No description provided for @chatRoomDismiss.
  ///
  /// In en, this message translates to:
  /// **'Dismiss'**
  String get chatRoomDismiss;

  /// A message preview prefixed with its sender's name.
  ///
  /// In en, this message translates to:
  /// **'{sender}: {preview}'**
  String chatRoomSenderPreview(String sender, String preview);

  /// No description provided for @chatHeaderRoomDetails.
  ///
  /// In en, this message translates to:
  /// **'Room details'**
  String get chatHeaderRoomDetails;

  /// Menu item of a direct chat's header that opens the other member's profile.
  ///
  /// In en, this message translates to:
  /// **'View profile'**
  String get chatHeaderViewProfile;

  /// No description provided for @chatHeaderLeavingRoom.
  ///
  /// In en, this message translates to:
  /// **'Leaving room…'**
  String get chatHeaderLeavingRoom;

  /// No description provided for @chatHeaderLeaveRoom.
  ///
  /// In en, this message translates to:
  /// **'Leave room'**
  String get chatHeaderLeaveRoom;

  /// No description provided for @chatHeaderCloseThread.
  ///
  /// In en, this message translates to:
  /// **'Close thread'**
  String get chatHeaderCloseThread;

  /// Title of the header of an open thread.
  ///
  /// In en, this message translates to:
  /// **'Thread'**
  String get chatHeaderThreadTitle;

  /// Divider above the oldest unread message of a chat room.
  ///
  /// In en, this message translates to:
  /// **'New messages'**
  String get messageListNewMessages;

  /// Day separator label for messages sent today.
  ///
  /// In en, this message translates to:
  /// **'Today'**
  String get messageListToday;

  /// No description provided for @messageListTypingOne.
  ///
  /// In en, this message translates to:
  /// **'{name} is typing'**
  String messageListTypingOne(String name);

  /// No description provided for @messageListTypingTwo.
  ///
  /// In en, this message translates to:
  /// **'{first} and {second} are typing'**
  String messageListTypingTwo(String first, String second);

  /// Typing indicator for more than two people; count is the number of people not named.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{{first}, {second}, and 1 more are typing} other{{first}, {second}, and {count} more are typing}}'**
  String messageListTypingMany(int count, String first, String second);

  /// No description provided for @messageListBeginningOfRoom.
  ///
  /// In en, this message translates to:
  /// **'Beginning of room'**
  String get messageListBeginningOfRoom;

  /// No description provided for @messageListBeginningOfThread.
  ///
  /// In en, this message translates to:
  /// **'Beginning of thread'**
  String get messageListBeginningOfThread;

  /// No description provided for @messageListLoadEarlierFailed.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load earlier messages'**
  String get messageListLoadEarlierFailed;

  /// No description provided for @messageSearchTitle.
  ///
  /// In en, this message translates to:
  /// **'Search messages'**
  String get messageSearchTitle;

  /// No description provided for @messageSearchFailed.
  ///
  /// In en, this message translates to:
  /// **'Message search failed'**
  String get messageSearchFailed;

  /// No description provided for @messageSearchClear.
  ///
  /// In en, this message translates to:
  /// **'Clear search'**
  String get messageSearchClear;

  /// No description provided for @messageSearchRange.
  ///
  /// In en, this message translates to:
  /// **'Search range'**
  String get messageSearchRange;

  /// Selected search range, e.g. "Look back: 1K messages".
  ///
  /// In en, this message translates to:
  /// **'Look back: {range}'**
  String messageSearchLookBack(String range);

  /// A search range option; count is an already formatted compact number like 1K.
  ///
  /// In en, this message translates to:
  /// **'{count} messages'**
  String messageSearchMessageCount(String count);

  /// No description provided for @messageSearchNoResults.
  ///
  /// In en, this message translates to:
  /// **'No messages found'**
  String get messageSearchNoResults;

  /// No description provided for @messageSearchServerNoResultsHint.
  ///
  /// In en, this message translates to:
  /// **'The server found no messages. Some servers cannot search Chinese, Japanese or Korean text.'**
  String get messageSearchServerNoResultsHint;

  /// No description provided for @messageSearchOnDevice.
  ///
  /// In en, this message translates to:
  /// **'Search on this device'**
  String get messageSearchOnDevice;

  /// No description provided for @messageSearchIndexScope.
  ///
  /// In en, this message translates to:
  /// **'Only messages decrypted on this device are searched'**
  String get messageSearchIndexScope;

  /// Under the search bar of an encrypted room while older messages are being fetched for the local index; date is an already formatted date.
  ///
  /// In en, this message translates to:
  /// **'Indexed back to {date}, fetching older messages'**
  String messageSearchIndexBackfilling(String date);

  /// Under the search bar of an encrypted room whose older messages are not all in the local index yet and are not being fetched right now, e.g. offline; date is an already formatted date.
  ///
  /// In en, this message translates to:
  /// **'Indexed back to {date}'**
  String messageSearchIndexedBackTo(String date);

  /// No description provided for @messageSearchOlderHistory.
  ///
  /// In en, this message translates to:
  /// **'Search older history'**
  String get messageSearchOlderHistory;

  /// No description provided for @globalSearchTitle.
  ///
  /// In en, this message translates to:
  /// **'Search all messages'**
  String get globalSearchTitle;

  /// No description provided for @globalSearchHint.
  ///
  /// In en, this message translates to:
  /// **'Type a keyword to search the messages of all your rooms'**
  String get globalSearchHint;

  /// No description provided for @globalSearchIndexScope.
  ///
  /// In en, this message translates to:
  /// **'Encrypted rooms: only messages decrypted on this device are searched'**
  String get globalSearchIndexScope;

  /// No description provided for @globalSearchEncryptedSkipped.
  ///
  /// In en, this message translates to:
  /// **'Encrypted rooms were not searched: their index cannot look for this'**
  String get globalSearchEncryptedSkipped;

  /// No description provided for @globalSearchStoredScope.
  ///
  /// In en, this message translates to:
  /// **'Other rooms: only messages loaded on this device are searched'**
  String get globalSearchStoredScope;

  /// No description provided for @messageSearchContinue.
  ///
  /// In en, this message translates to:
  /// **'Continue searching'**
  String get messageSearchContinue;

  /// No description provided for @messageSearchNothingYet.
  ///
  /// In en, this message translates to:
  /// **'Nothing found yet. The server has older messages left to search.'**
  String get messageSearchNothingYet;

  /// No description provided for @messageSearchFilterSender.
  ///
  /// In en, this message translates to:
  /// **'Sender'**
  String get messageSearchFilterSender;

  /// No description provided for @messageSearchFilterDate.
  ///
  /// In en, this message translates to:
  /// **'Date'**
  String get messageSearchFilterDate;

  /// No description provided for @messageSearchFilterType.
  ///
  /// In en, this message translates to:
  /// **'Type'**
  String get messageSearchFilterType;

  /// No description provided for @messageSearchFilterRemove.
  ///
  /// In en, this message translates to:
  /// **'Remove filter'**
  String get messageSearchFilterRemove;

  /// No description provided for @messageSearchClearFilters.
  ///
  /// In en, this message translates to:
  /// **'Clear filters'**
  String get messageSearchClearFilters;

  /// A filter showing several values: the first one and how many more there are, e.g. "Alice +2".
  ///
  /// In en, this message translates to:
  /// **'{first} +{more}'**
  String messageSearchFilterSummary(String first, int more);

  /// No description provided for @messageSearchKindText.
  ///
  /// In en, this message translates to:
  /// **'Text'**
  String get messageSearchKindText;

  /// No description provided for @messageSearchKindImage.
  ///
  /// In en, this message translates to:
  /// **'Images'**
  String get messageSearchKindImage;

  /// No description provided for @messageSearchKindVideo.
  ///
  /// In en, this message translates to:
  /// **'Videos'**
  String get messageSearchKindVideo;

  /// No description provided for @messageSearchKindFile.
  ///
  /// In en, this message translates to:
  /// **'Files'**
  String get messageSearchKindFile;

  /// No description provided for @messageSearchKindVoice.
  ///
  /// In en, this message translates to:
  /// **'Voice messages'**
  String get messageSearchKindVoice;

  /// No description provided for @messageSearchSenderPickerTitle.
  ///
  /// In en, this message translates to:
  /// **'Filter by sender'**
  String get messageSearchSenderPickerTitle;

  /// No description provided for @messageSearchSenderPickerSearch.
  ///
  /// In en, this message translates to:
  /// **'Search members'**
  String get messageSearchSenderPickerSearch;

  /// No description provided for @messageSearchSenderPickerEmpty.
  ///
  /// In en, this message translates to:
  /// **'No members found'**
  String get messageSearchSenderPickerEmpty;

  /// No description provided for @messageSearchSenderPickerFailed.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load the members'**
  String get messageSearchSenderPickerFailed;

  /// No description provided for @messageSearchSenderPickerApply.
  ///
  /// In en, this message translates to:
  /// **'Apply'**
  String get messageSearchSenderPickerApply;

  /// No description provided for @messageSearchSenderPickerSearchPeople.
  ///
  /// In en, this message translates to:
  /// **'Search by name or user ID'**
  String get messageSearchSenderPickerSearchPeople;

  /// No description provided for @messageSearchSenderPickerNoPeople.
  ///
  /// In en, this message translates to:
  /// **'No one found'**
  String get messageSearchSenderPickerNoPeople;

  /// No description provided for @messageSearchOnlyThisSender.
  ///
  /// In en, this message translates to:
  /// **'Only messages from this person'**
  String get messageSearchOnlyThisSender;

  /// No description provided for @messageSearchHint.
  ///
  /// In en, this message translates to:
  /// **'Type a keyword, or filter by sender, date or type'**
  String get messageSearchHint;

  /// No description provided for @messageSearchResultUnavailable.
  ///
  /// In en, this message translates to:
  /// **'This message is no longer available'**
  String get messageSearchResultUnavailable;

  /// Search result line of a video without a caption, shown next to its still frame.
  ///
  /// In en, this message translates to:
  /// **'Video · {duration}'**
  String messageSearchVideoWithDuration(String duration);

  /// Search result line of a video without a caption or still frame.
  ///
  /// In en, this message translates to:
  /// **'Video: {fileName}'**
  String messageSearchVideoWithName(String fileName);

  /// No description provided for @selectionExit.
  ///
  /// In en, this message translates to:
  /// **'Exit selection'**
  String get selectionExit;

  /// No description provided for @selectionCount.
  ///
  /// In en, this message translates to:
  /// **'{count} selected'**
  String selectionCount(int count);

  /// No description provided for @selectionCopyText.
  ///
  /// In en, this message translates to:
  /// **'Copy text'**
  String get selectionCopyText;

  /// No description provided for @selectionForward.
  ///
  /// In en, this message translates to:
  /// **'Forward'**
  String get selectionForward;

  /// No description provided for @selectionCannotForward.
  ///
  /// In en, this message translates to:
  /// **'Some selected messages can\'t be forwarded'**
  String get selectionCannotForward;

  /// No description provided for @selectionCannotDelete.
  ///
  /// In en, this message translates to:
  /// **'You can\'t delete some selected messages'**
  String get selectionCannotDelete;

  /// No description provided for @pinnedMessagesTitle.
  ///
  /// In en, this message translates to:
  /// **'Pinned messages'**
  String get pinnedMessagesTitle;

  /// No description provided for @pinnedMessagesCount.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 pinned message} other{{count} pinned messages}}'**
  String pinnedMessagesCount(int count);

  /// No description provided for @pinnedMessagesEmptyTitle.
  ///
  /// In en, this message translates to:
  /// **'No pinned messages'**
  String get pinnedMessagesEmptyTitle;

  /// No description provided for @pinnedMessagesEmptyDetail.
  ///
  /// In en, this message translates to:
  /// **'Pin important messages from their menu so everyone in the room can find them here.'**
  String get pinnedMessagesEmptyDetail;

  /// Title of a pinned message whose sender is not known yet.
  ///
  /// In en, this message translates to:
  /// **'Pinned message'**
  String get pinnedMessageFallbackTitle;

  /// When a pinned message was sent: a day label and a clock time.
  ///
  /// In en, this message translates to:
  /// **'{date} {time}'**
  String pinnedMessageDateTime(String date, String time);

  /// No description provided for @pinnedUnpin.
  ///
  /// In en, this message translates to:
  /// **'Unpin'**
  String get pinnedUnpin;

  /// No description provided for @pinnedBannerTitle.
  ///
  /// In en, this message translates to:
  /// **'Pinned message {position} of {total}'**
  String pinnedBannerTitle(int position, int total);

  /// No description provided for @pinnedViewAll.
  ///
  /// In en, this message translates to:
  /// **'View all'**
  String get pinnedViewAll;

  /// No description provided for @pinnedMessageDeleted.
  ///
  /// In en, this message translates to:
  /// **'Message deleted'**
  String get pinnedMessageDeleted;

  /// No description provided for @pinnedMessageLoading.
  ///
  /// In en, this message translates to:
  /// **'Loading message…'**
  String get pinnedMessageLoading;

  /// No description provided for @pinnedMessageUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Message unavailable'**
  String get pinnedMessageUnavailable;

  /// No description provided for @threadReplyCount.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 reply} other{{count} replies}}'**
  String threadReplyCount(int count);

  /// Accessibility label of a thread summary; replies is the reply count text.
  ///
  /// In en, this message translates to:
  /// **'Open thread, {replies}'**
  String threadOpenSemantics(String replies);

  /// No description provided for @threadListTitle.
  ///
  /// In en, this message translates to:
  /// **'Threads'**
  String get threadListTitle;

  /// No description provided for @threadListRefresh.
  ///
  /// In en, this message translates to:
  /// **'Refresh'**
  String get threadListRefresh;

  /// No description provided for @threadListLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load threads'**
  String get threadListLoadFailed;

  /// No description provided for @threadListEmptyTitle.
  ///
  /// In en, this message translates to:
  /// **'No threads yet'**
  String get threadListEmptyTitle;

  /// No description provided for @threadListEmptyDetail.
  ///
  /// In en, this message translates to:
  /// **'Start one with \"Reply in thread\" from the menu of any message.'**
  String get threadListEmptyDetail;

  /// No description provided for @verificationFailedTitle.
  ///
  /// In en, this message translates to:
  /// **'Verification failed'**
  String get verificationFailedTitle;

  /// No description provided for @verificationCancelledTitle.
  ///
  /// In en, this message translates to:
  /// **'Verification cancelled'**
  String get verificationCancelledTitle;

  /// No description provided for @verificationCancelledByYou.
  ///
  /// In en, this message translates to:
  /// **'You cancelled the verification.'**
  String get verificationCancelledByYou;

  /// No description provided for @verificationCancelledByOther.
  ///
  /// In en, this message translates to:
  /// **'{party, select, self{Your other device} other{{userId}}} cancelled the verification.'**
  String verificationCancelledByOther(String party, String userId);

  /// No description provided for @verificationEmojiMismatchByYou.
  ///
  /// In en, this message translates to:
  /// **'You reported that the emoji didn\'t match. The session was not verified.'**
  String get verificationEmojiMismatchByYou;

  /// No description provided for @verificationEmojiMismatchByOther.
  ///
  /// In en, this message translates to:
  /// **'{party, select, self{Your other device} other{{userId}}} reported that the emoji didn\'t match. The session was not verified.'**
  String verificationEmojiMismatchByOther(String party, String userId);

  /// No description provided for @verificationTimedOut.
  ///
  /// In en, this message translates to:
  /// **'The verification timed out.'**
  String get verificationTimedOut;

  /// No description provided for @verificationAnsweredElsewhere.
  ///
  /// In en, this message translates to:
  /// **'The request was answered on another device.'**
  String get verificationAnsweredElsewhere;

  /// No description provided for @verificationKeyMismatch.
  ///
  /// In en, this message translates to:
  /// **'The keys didn\'t match. Someone may be interfering with the verification.'**
  String get verificationKeyMismatch;

  /// No description provided for @verificationUserMismatch.
  ///
  /// In en, this message translates to:
  /// **'The verified user did not match the expected user.'**
  String get verificationUserMismatch;

  /// No description provided for @verificationUnsupportedMethodOffered.
  ///
  /// In en, this message translates to:
  /// **'{party, select, self{Your other device} other{{userId}}} offered a verification method this app does not support.'**
  String verificationUnsupportedMethodOffered(String party, String userId);

  /// No description provided for @verificationEmojiUnsupported.
  ///
  /// In en, this message translates to:
  /// **'{party, select, self{The app on your other device} other{{userId}\'s app}} does not support emoji verification.'**
  String verificationEmojiUnsupported(String party, String userId);

  /// No description provided for @verificationUnexpectedMessageReceived.
  ///
  /// In en, this message translates to:
  /// **'This app received an unexpected message from {party, select, self{your other device} other{{userId}}}. ({reason})'**
  String verificationUnexpectedMessageReceived(
    String party,
    String userId,
    String reason,
  );

  /// No description provided for @verificationOtherAppUnexpectedMessage.
  ///
  /// In en, this message translates to:
  /// **'{party, select, self{The app on your other device} other{{userId}\'s app}} received an unexpected message. ({reason})'**
  String verificationOtherAppUnexpectedMessage(
    String party,
    String userId,
    String reason,
  );

  /// No description provided for @verificationCancelledWithReason.
  ///
  /// In en, this message translates to:
  /// **'{party, select, self{Your other device} other{{userId}}} cancelled: {reason}'**
  String verificationCancelledWithReason(
    String party,
    String userId,
    String reason,
  );

  /// No description provided for @accentColorRed.
  ///
  /// In en, this message translates to:
  /// **'Red'**
  String get accentColorRed;

  /// No description provided for @accentColorRose.
  ///
  /// In en, this message translates to:
  /// **'Rose'**
  String get accentColorRose;

  /// No description provided for @accentColorPink.
  ///
  /// In en, this message translates to:
  /// **'Pink'**
  String get accentColorPink;

  /// No description provided for @accentColorPurple.
  ///
  /// In en, this message translates to:
  /// **'Purple'**
  String get accentColorPurple;

  /// No description provided for @accentColorViolet.
  ///
  /// In en, this message translates to:
  /// **'Violet'**
  String get accentColorViolet;

  /// No description provided for @accentColorIndigo.
  ///
  /// In en, this message translates to:
  /// **'Indigo'**
  String get accentColorIndigo;

  /// No description provided for @accentColorBlue.
  ///
  /// In en, this message translates to:
  /// **'Blue'**
  String get accentColorBlue;

  /// No description provided for @accentColorSky.
  ///
  /// In en, this message translates to:
  /// **'Sky'**
  String get accentColorSky;

  /// No description provided for @accentColorCyan.
  ///
  /// In en, this message translates to:
  /// **'Cyan'**
  String get accentColorCyan;

  /// No description provided for @accentColorTeal.
  ///
  /// In en, this message translates to:
  /// **'Teal'**
  String get accentColorTeal;

  /// No description provided for @accentColorGreen.
  ///
  /// In en, this message translates to:
  /// **'Green'**
  String get accentColorGreen;

  /// No description provided for @accentColorLime.
  ///
  /// In en, this message translates to:
  /// **'Lime'**
  String get accentColorLime;

  /// No description provided for @accentColorAmber.
  ///
  /// In en, this message translates to:
  /// **'Amber'**
  String get accentColorAmber;

  /// No description provided for @accentColorOrange.
  ///
  /// In en, this message translates to:
  /// **'Orange'**
  String get accentColorOrange;

  /// No description provided for @accentColorDeepOrange.
  ///
  /// In en, this message translates to:
  /// **'Deep orange'**
  String get accentColorDeepOrange;

  /// No description provided for @accentColorSlate.
  ///
  /// In en, this message translates to:
  /// **'Slate'**
  String get accentColorSlate;

  /// No description provided for @accentColorSemanticLabel.
  ///
  /// In en, this message translates to:
  /// **'{color} accent color'**
  String accentColorSemanticLabel(String color);

  /// Push service option that turns off push delivery.
  ///
  /// In en, this message translates to:
  /// **'Disabled'**
  String get settingsPushProviderDisabled;

  /// No description provided for @settingsTitle.
  ///
  /// In en, this message translates to:
  /// **'Settings'**
  String get settingsTitle;

  /// Heading of the account-related group on the settings page.
  ///
  /// In en, this message translates to:
  /// **'Account'**
  String get settingsAccountGroup;

  /// No description provided for @settingsProfile.
  ///
  /// In en, this message translates to:
  /// **'Profile'**
  String get settingsProfile;

  /// No description provided for @settingsChangesNotSaved.
  ///
  /// In en, this message translates to:
  /// **'Changes not saved yet'**
  String get settingsChangesNotSaved;

  /// No description provided for @settingsAccount.
  ///
  /// In en, this message translates to:
  /// **'Account'**
  String get settingsAccount;

  /// No description provided for @settingsManageAccount.
  ///
  /// In en, this message translates to:
  /// **'Manage account'**
  String get settingsManageAccount;

  /// No description provided for @settingsDevices.
  ///
  /// In en, this message translates to:
  /// **'Devices'**
  String get settingsDevices;

  /// No description provided for @settingsEncryption.
  ///
  /// In en, this message translates to:
  /// **'Encryption'**
  String get settingsEncryption;

  /// No description provided for @settingsIgnoredUsers.
  ///
  /// In en, this message translates to:
  /// **'Blocked users'**
  String get settingsIgnoredUsers;

  /// Heading of the app preferences group on the settings page.
  ///
  /// In en, this message translates to:
  /// **'App'**
  String get settingsAppGroup;

  /// Heading of the settings group of features that are not ready yet and off by default.
  ///
  /// In en, this message translates to:
  /// **'Experimental features'**
  String get settingsExperimentalGroup;

  /// Switch in the experimental features group that turns calls on.
  ///
  /// In en, this message translates to:
  /// **'Voice and video calls'**
  String get settingsCalls;

  /// Subtitle of the calls switch.
  ///
  /// In en, this message translates to:
  /// **'Experimental, may not work reliably. While off, calls don\'t ring and there are no call buttons'**
  String get settingsCallsDescription;

  /// No description provided for @settingsGeneral.
  ///
  /// In en, this message translates to:
  /// **'General'**
  String get settingsGeneral;

  /// No description provided for @settingsNotifications.
  ///
  /// In en, this message translates to:
  /// **'Notifications'**
  String get settingsNotifications;

  /// No description provided for @settingsAbout.
  ///
  /// In en, this message translates to:
  /// **'About'**
  String get settingsAbout;

  /// Row on the About page that shows the app version. Tapping it several times turns on the developer options.
  ///
  /// In en, this message translates to:
  /// **'Version'**
  String get aboutVersion;

  /// Row on the About page that opens the licenses of the software and sounds the app is made of.
  ///
  /// In en, this message translates to:
  /// **'Open source licenses'**
  String get aboutLicenses;

  /// Row on the About page that opens the app's privacy policy, and the title of the page that shows it.
  ///
  /// In en, this message translates to:
  /// **'Privacy policy'**
  String get aboutPrivacyPolicy;

  /// No description provided for @licensesSounds.
  ///
  /// In en, this message translates to:
  /// **'Sounds'**
  String get licensesSounds;

  /// No description provided for @licensesDartPackages.
  ///
  /// In en, this message translates to:
  /// **'Flutter and Dart packages'**
  String get licensesDartPackages;

  /// No description provided for @licensesRustCrates.
  ///
  /// In en, this message translates to:
  /// **'Rust crates'**
  String get licensesRustCrates;

  /// Under a package in the license list: how many license texts it has.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 license} other{{count} licenses}}'**
  String licensesCount(int count);

  /// No description provided for @settingsLogout.
  ///
  /// In en, this message translates to:
  /// **'Logout'**
  String get settingsLogout;

  /// No description provided for @settingsLogoutConfirmation.
  ///
  /// In en, this message translates to:
  /// **'Are you sure you want to logout? Your local chat history will be cleared.'**
  String get settingsLogoutConfirmation;

  /// No description provided for @settingsLogoutFailed.
  ///
  /// In en, this message translates to:
  /// **'Logout failed'**
  String get settingsLogoutFailed;

  /// Title of the account switcher, which lists the accounts signed in on this device.
  ///
  /// In en, this message translates to:
  /// **'Accounts'**
  String get accountsTitle;

  /// No description provided for @accountsSwitch.
  ///
  /// In en, this message translates to:
  /// **'Switch account'**
  String get accountsSwitch;

  /// No description provided for @accountsSwitchOthersUnread.
  ///
  /// In en, this message translates to:
  /// **'Switch account, other accounts have unread messages'**
  String get accountsSwitchOthersUnread;

  /// No description provided for @accountsOtherAccounts.
  ///
  /// In en, this message translates to:
  /// **'Other accounts'**
  String get accountsOtherAccounts;

  /// Heading on the login page above the accounts still signed in on this device when none of them could start.
  ///
  /// In en, this message translates to:
  /// **'Signed-in accounts'**
  String get accountsSignedIn;

  /// No description provided for @accountsAddAccount.
  ///
  /// In en, this message translates to:
  /// **'Add account'**
  String get accountsAddAccount;

  /// Subtitle of the login page when it adds an account next to the ones signed in.
  ///
  /// In en, this message translates to:
  /// **'Sign in to another Matrix account'**
  String get accountsAddAccountSubtitle;

  /// No description provided for @accountsManage.
  ///
  /// In en, this message translates to:
  /// **'Account settings'**
  String get accountsManage;

  /// No description provided for @accountsSwitching.
  ///
  /// In en, this message translates to:
  /// **'Switching account'**
  String get accountsSwitching;

  /// No description provided for @startupFailed.
  ///
  /// In en, this message translates to:
  /// **'Meteor could not start'**
  String get startupFailed;

  /// No description provided for @accountsSwitchFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not switch account'**
  String get accountsSwitchFailed;

  /// Status of an account in the account switcher whose local data can no longer start its session.
  ///
  /// In en, this message translates to:
  /// **'Needs to sign in again'**
  String get accountsNeedsSignIn;

  /// No description provided for @accountsSignInAgain.
  ///
  /// In en, this message translates to:
  /// **'Sign in again'**
  String get accountsSignInAgain;

  /// Shown on the login page when signing in again to an account ended up in a different account.
  ///
  /// In en, this message translates to:
  /// **'This is a different account. Sign in as {userId}.'**
  String loginWrongAccount(String userId);

  /// Subtitle of the login page when it signs in again to an account that lost its session.
  ///
  /// In en, this message translates to:
  /// **'Sign in again as {userId}'**
  String accountsSignInAgainSubtitle(String userId);

  /// No description provided for @accountsRemove.
  ///
  /// In en, this message translates to:
  /// **'Remove account'**
  String get accountsRemove;

  /// Confirmation of removing an account that needs to sign in again.
  ///
  /// In en, this message translates to:
  /// **'Remove {userId} from this device? Its local chat history and encryption keys on this device will be deleted. Encrypted messages stay readable only if their keys are in your key backup.'**
  String accountsRemoveConfirmation(String userId);

  /// No description provided for @accountsRemoveFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not remove account'**
  String get accountsRemoveFailed;

  /// Confirmation of a logout while other accounts stay signed in on this device.
  ///
  /// In en, this message translates to:
  /// **'Sign out of {userId}? Its local chat history will be cleared, and Meteor switches to {nextUserId}.'**
  String settingsLogoutConfirmationSwitch(String userId, String nextUserId);

  /// No description provided for @settingsEnableNotifications.
  ///
  /// In en, this message translates to:
  /// **'Enable notifications'**
  String get settingsEnableNotifications;

  /// No description provided for @settingsEnableNotificationsDescription.
  ///
  /// In en, this message translates to:
  /// **'Show system notifications for new messages'**
  String get settingsEnableNotificationsDescription;

  /// No description provided for @settingsWhenToNotify.
  ///
  /// In en, this message translates to:
  /// **'When to notify'**
  String get settingsWhenToNotify;

  /// No description provided for @settingsNotifyInForeground.
  ///
  /// In en, this message translates to:
  /// **'Notify while using the app'**
  String get settingsNotifyInForeground;

  /// No description provided for @settingsNotifyInForegroundDescription.
  ///
  /// In en, this message translates to:
  /// **'Also notify for rooms you are not currently viewing'**
  String get settingsNotifyInForegroundDescription;

  /// No description provided for @settingsMentionsOnly.
  ///
  /// In en, this message translates to:
  /// **'Mentions only on this device'**
  String get settingsMentionsOnly;

  /// No description provided for @settingsMentionsOnlyDescription.
  ///
  /// In en, this message translates to:
  /// **'This device notifies only for messages that mention you, whatever the rules above say'**
  String get settingsMentionsOnlyDescription;

  /// No description provided for @settingsChatSounds.
  ///
  /// In en, this message translates to:
  /// **'Chat sounds'**
  String get settingsChatSounds;

  /// No description provided for @settingsChatSoundsDescription.
  ///
  /// In en, this message translates to:
  /// **'Play a short sound in the open chat when a message you sent is delivered or someone else\'s arrives'**
  String get settingsChatSoundsDescription;

  /// No description provided for @settingsFullScreenCalls.
  ///
  /// In en, this message translates to:
  /// **'Show calls on the full screen'**
  String get settingsFullScreenCalls;

  /// No description provided for @settingsFullScreenCallsDescription.
  ///
  /// In en, this message translates to:
  /// **'Android shows incoming calls only as a notification for now. Allow Meteor to use full screen notifications to see calls over the lock screen.'**
  String get settingsFullScreenCallsDescription;

  /// No description provided for @settingsPushProviderDisabledDescription.
  ///
  /// In en, this message translates to:
  /// **'Notifications only while Meteor is running'**
  String get settingsPushProviderDisabledDescription;

  /// No description provided for @settingsPushProviderFcmDescription.
  ///
  /// In en, this message translates to:
  /// **'Deliver notifications through Google/Apple push services while Meteor is closed'**
  String get settingsPushProviderFcmDescription;

  /// No description provided for @settingsPushService.
  ///
  /// In en, this message translates to:
  /// **'Push service'**
  String get settingsPushService;

  /// No description provided for @settingsPushUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Push delivery is not available in this build of Meteor.'**
  String get settingsPushUnavailable;

  /// No description provided for @settingsPushProviderUnifiedPushDescription.
  ///
  /// In en, this message translates to:
  /// **'Deliver notifications through a UnifiedPush distributor app while Meteor is closed'**
  String get settingsPushProviderUnifiedPushDescription;

  /// No description provided for @settingsPushProviderUnifiedPushLinuxDescription.
  ///
  /// In en, this message translates to:
  /// **'While Meteor is closed, a UnifiedPush distributor delivers notifications; while it runs, Meteor gets them itself'**
  String get settingsPushProviderUnifiedPushLinuxDescription;

  /// No description provided for @settingsUnifiedPushNoDistributor.
  ///
  /// In en, this message translates to:
  /// **'Install a UnifiedPush distributor, such as ntfy, to receive notifications this way.'**
  String get settingsUnifiedPushNoDistributor;

  /// No description provided for @settingsUnifiedPushLookAgain.
  ///
  /// In en, this message translates to:
  /// **'Look again'**
  String get settingsUnifiedPushLookAgain;

  /// No description provided for @settingsUnifiedPushChoose.
  ///
  /// In en, this message translates to:
  /// **'Choose the app that delivers notifications.'**
  String get settingsUnifiedPushChoose;

  /// No description provided for @settingsUnifiedPushDistributor.
  ///
  /// In en, this message translates to:
  /// **'Distributor'**
  String get settingsUnifiedPushDistributor;

  /// While the chosen UnifiedPush distributor has not answered yet.
  ///
  /// In en, this message translates to:
  /// **'Waiting for {distributor}…'**
  String settingsUnifiedPushRegistering(String distributor);

  /// No description provided for @settingsUnifiedPushRegistered.
  ///
  /// In en, this message translates to:
  /// **'Notifications come through {distributor}.'**
  String settingsUnifiedPushRegistered(String distributor);

  /// No description provided for @settingsUnifiedPushFailed.
  ///
  /// In en, this message translates to:
  /// **'{distributor} could not set up notifications for Meteor.'**
  String settingsUnifiedPushFailed(String distributor);

  /// No description provided for @settingsUnifiedPushFailedNetwork.
  ///
  /// In en, this message translates to:
  /// **'{distributor} could not reach its server.'**
  String settingsUnifiedPushFailedNetwork(String distributor);

  /// No description provided for @settingsUnifiedPushFailedActionRequired.
  ///
  /// In en, this message translates to:
  /// **'Open {distributor} to finish setting it up.'**
  String settingsUnifiedPushFailedActionRequired(String distributor);

  /// No description provided for @settingsUnifiedPushUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Meteor can\'t reach the distributors on this device right now.'**
  String get settingsUnifiedPushUnavailable;

  /// No description provided for @settingsUnifiedPushEnded.
  ///
  /// In en, this message translates to:
  /// **'The distributor ended Meteor\'s registration. Choose a distributor to receive notifications again.'**
  String get settingsUnifiedPushEnded;

  /// No description provided for @settingsUnifiedPushFailedUnreachable.
  ///
  /// In en, this message translates to:
  /// **'{distributor} isn\'t running. Meteor registers as soon as it starts.'**
  String settingsUnifiedPushFailedUnreachable(String distributor);

  /// No description provided for @settingsUnifiedPushFailedNameTaken.
  ///
  /// In en, this message translates to:
  /// **'Another program holds Meteor\'s name on the session bus, so distributors can\'t reach Meteor.'**
  String get settingsUnifiedPushFailedNameTaken;

  /// No description provided for @settingsTheme.
  ///
  /// In en, this message translates to:
  /// **'Theme'**
  String get settingsTheme;

  /// Theme option that follows the system light/dark mode.
  ///
  /// In en, this message translates to:
  /// **'System'**
  String get settingsThemeSystem;

  /// No description provided for @settingsThemeLight.
  ///
  /// In en, this message translates to:
  /// **'Light'**
  String get settingsThemeLight;

  /// No description provided for @settingsThemeDark.
  ///
  /// In en, this message translates to:
  /// **'Dark'**
  String get settingsThemeDark;

  /// No description provided for @settingsPureBackground.
  ///
  /// In en, this message translates to:
  /// **'Pure background'**
  String get settingsPureBackground;

  /// No description provided for @settingsPureBackgroundDescription.
  ///
  /// In en, this message translates to:
  /// **'Use white or black instead of a tinted background'**
  String get settingsPureBackgroundDescription;

  /// No description provided for @settingsAccentColor.
  ///
  /// In en, this message translates to:
  /// **'Accent color'**
  String get settingsAccentColor;

  /// No description provided for @settingsFollowSystemAccentColor.
  ///
  /// In en, this message translates to:
  /// **'Follow system colors'**
  String get settingsFollowSystemAccentColor;

  /// No description provided for @settingsFollowSystemAccentColorDescription.
  ///
  /// In en, this message translates to:
  /// **'Use the accent color from your wallpaper or system settings'**
  String get settingsFollowSystemAccentColorDescription;

  /// No description provided for @settingsChat.
  ///
  /// In en, this message translates to:
  /// **'Chat'**
  String get settingsChat;

  /// No description provided for @settingsTreatMessagesAsMarkdown.
  ///
  /// In en, this message translates to:
  /// **'Treat messages as Markdown'**
  String get settingsTreatMessagesAsMarkdown;

  /// No description provided for @settingsTreatMessagesAsMarkdownDescription.
  ///
  /// In en, this message translates to:
  /// **'Format **bold**, _italic_, `code` and more when sending'**
  String get settingsTreatMessagesAsMarkdownDescription;

  /// No description provided for @settingsShowDeletedMessages.
  ///
  /// In en, this message translates to:
  /// **'Show deleted messages'**
  String get settingsShowDeletedMessages;

  /// No description provided for @settingsShowDeletedMessagesDescription.
  ///
  /// In en, this message translates to:
  /// **'Leave a note in the chat where a message was deleted'**
  String get settingsShowDeletedMessagesDescription;

  /// No description provided for @settingsAnimateMessageDeletion.
  ///
  /// In en, this message translates to:
  /// **'Animate deleted messages'**
  String get settingsAnimateMessageDeletion;

  /// No description provided for @settingsAnimateMessageDeletionDescription.
  ///
  /// In en, this message translates to:
  /// **'Deleted messages crumble away instead of vanishing at once'**
  String get settingsAnimateMessageDeletionDescription;

  /// No description provided for @settingsUseServerMessageSearch.
  ///
  /// In en, this message translates to:
  /// **'Search messages on the server'**
  String get settingsUseServerMessageSearch;

  /// No description provided for @settingsUseServerMessageSearchDescription.
  ///
  /// In en, this message translates to:
  /// **'Search all history of unencrypted rooms on the homeserver. Some servers cannot search Chinese, Japanese or Korean text; turn this off to search the history loaded on this device instead'**
  String get settingsUseServerMessageSearchDescription;

  /// No description provided for @settingsAutoplayAnimations.
  ///
  /// In en, this message translates to:
  /// **'Autoplay animations'**
  String get settingsAutoplayAnimations;

  /// No description provided for @settingsAutoplayAnimationsDescription.
  ///
  /// In en, this message translates to:
  /// **'GIFs, animated images and short videos loop muted in the timeline'**
  String get settingsAutoplayAnimationsDescription;

  /// No description provided for @messageAnimationPlay.
  ///
  /// In en, this message translates to:
  /// **'Play animation'**
  String get messageAnimationPlay;

  /// No description provided for @settingsHideUnknownEvents.
  ///
  /// In en, this message translates to:
  /// **'Hide unknown events'**
  String get settingsHideUnknownEvents;

  /// No description provided for @settingsHideUnknownEventsDescription.
  ///
  /// In en, this message translates to:
  /// **'Leave out messages of types Meteor does not know instead of showing their text'**
  String get settingsHideUnknownEventsDescription;

  /// No description provided for @settingsVoiceMessages.
  ///
  /// In en, this message translates to:
  /// **'Voice messages'**
  String get settingsVoiceMessages;

  /// No description provided for @settingsPlayVoiceMessagesInSequence.
  ///
  /// In en, this message translates to:
  /// **'Play voice messages in a row'**
  String get settingsPlayVoiceMessagesInSequence;

  /// No description provided for @settingsPlayVoiceMessagesInSequenceDescription.
  ///
  /// In en, this message translates to:
  /// **'When one ends, play the next voice message in the chat you have not heard yet'**
  String get settingsPlayVoiceMessagesInSequenceDescription;

  /// No description provided for @settingsKeepVoicePlaying.
  ///
  /// In en, this message translates to:
  /// **'Keep playing after leaving the chat'**
  String get settingsKeepVoicePlaying;

  /// No description provided for @settingsKeepVoicePlayingDescription.
  ///
  /// In en, this message translates to:
  /// **'A player bar on top pauses, closes or leads back to the message'**
  String get settingsKeepVoicePlayingDescription;

  /// No description provided for @settingsVoicePlaybackSpeed.
  ///
  /// In en, this message translates to:
  /// **'Playback speed'**
  String get settingsVoicePlaybackSpeed;

  /// No description provided for @settingsVoicePlaybackSpeedDescription.
  ///
  /// In en, this message translates to:
  /// **'For voice and audio messages'**
  String get settingsVoicePlaybackSpeedDescription;

  /// No description provided for @voicePlayerPlay.
  ///
  /// In en, this message translates to:
  /// **'Play'**
  String get voicePlayerPlay;

  /// No description provided for @voicePlayerPause.
  ///
  /// In en, this message translates to:
  /// **'Pause'**
  String get voicePlayerPause;

  /// No description provided for @voicePlayerClose.
  ///
  /// In en, this message translates to:
  /// **'Close player'**
  String get voicePlayerClose;

  /// No description provided for @voicePlayerSpeed.
  ///
  /// In en, this message translates to:
  /// **'Change playback speed'**
  String get voicePlayerSpeed;

  /// No description provided for @voicePlayerShowMessage.
  ///
  /// In en, this message translates to:
  /// **'Show message'**
  String get voicePlayerShowMessage;

  /// No description provided for @settingsPrivacy.
  ///
  /// In en, this message translates to:
  /// **'Privacy'**
  String get settingsPrivacy;

  /// No description provided for @settingsShareOnlineStatus.
  ///
  /// In en, this message translates to:
  /// **'Share online status'**
  String get settingsShareOnlineStatus;

  /// No description provided for @settingsShareOnlineStatusDescription.
  ///
  /// In en, this message translates to:
  /// **'Let people see when you are online or idle. When off, you appear offline'**
  String get settingsShareOnlineStatusDescription;

  /// No description provided for @settingsSendReadReceipts.
  ///
  /// In en, this message translates to:
  /// **'Send read receipts'**
  String get settingsSendReadReceipts;

  /// No description provided for @settingsSendReadReceiptsDescription.
  ///
  /// In en, this message translates to:
  /// **'Let people see which messages you have read. When off, only your own devices learn where you stopped reading'**
  String get settingsSendReadReceiptsDescription;

  /// No description provided for @settingsSendTypingNotifications.
  ///
  /// In en, this message translates to:
  /// **'Send typing notifications'**
  String get settingsSendTypingNotifications;

  /// No description provided for @settingsSendTypingNotificationsDescription.
  ///
  /// In en, this message translates to:
  /// **'Let people see when you are typing a message'**
  String get settingsSendTypingNotificationsDescription;

  /// No description provided for @settingsLinkPreviewsInUnencryptedRooms.
  ///
  /// In en, this message translates to:
  /// **'Link previews in unencrypted rooms'**
  String get settingsLinkPreviewsInUnencryptedRooms;

  /// No description provided for @settingsLinkPreviewsInUnencryptedRoomsDescription.
  ///
  /// In en, this message translates to:
  /// **'Your homeserver loads the linked pages to show a card under messages'**
  String get settingsLinkPreviewsInUnencryptedRoomsDescription;

  /// No description provided for @settingsLinkPreviewsInEncryptedRooms.
  ///
  /// In en, this message translates to:
  /// **'Link previews in encrypted rooms'**
  String get settingsLinkPreviewsInEncryptedRooms;

  /// No description provided for @settingsLinkPreviewsInEncryptedRoomsDescription.
  ///
  /// In en, this message translates to:
  /// **'Your homeserver learns the links people send you in encrypted rooms'**
  String get settingsLinkPreviewsInEncryptedRoomsDescription;

  /// No description provided for @linkPreviewOpen.
  ///
  /// In en, this message translates to:
  /// **'Open link: {title}'**
  String linkPreviewOpen(String title);

  /// No description provided for @settingsShowMoreErrorMessages.
  ///
  /// In en, this message translates to:
  /// **'Show more error messages'**
  String get settingsShowMoreErrorMessages;

  /// No description provided for @settingsShowMoreErrorMessagesDescription.
  ///
  /// In en, this message translates to:
  /// **'Also report background failures, with technical details'**
  String get settingsShowMoreErrorMessagesDescription;

  /// No description provided for @settingsWindow.
  ///
  /// In en, this message translates to:
  /// **'Window'**
  String get settingsWindow;

  /// No description provided for @settingsUseSystemTitleBar.
  ///
  /// In en, this message translates to:
  /// **'Use system title bar'**
  String get settingsUseSystemTitleBar;

  /// No description provided for @settingsRestartToApply.
  ///
  /// In en, this message translates to:
  /// **'Restart Meteor to apply this change'**
  String get settingsRestartToApply;

  /// No description provided for @settingsUseSystemTitleBarDescription.
  ///
  /// In en, this message translates to:
  /// **'Let the desktop draw the title bar instead of matching the app colors. Applies after restart'**
  String get settingsUseSystemTitleBarDescription;

  /// No description provided for @settingsChatFontSize.
  ///
  /// In en, this message translates to:
  /// **'Chat font size'**
  String get settingsChatFontSize;

  /// No description provided for @settingsChatFontSizeDescription.
  ///
  /// In en, this message translates to:
  /// **'Multiplies the system text size in chat rooms'**
  String get settingsChatFontSizeDescription;

  /// No description provided for @settingsFontPreviewTitle.
  ///
  /// In en, this message translates to:
  /// **'Message preview'**
  String get settingsFontPreviewTitle;

  /// Sample message used to preview the chat font size; any short sentence works.
  ///
  /// In en, this message translates to:
  /// **'The quick brown fox jumps over the lazy dog.'**
  String get settingsFontPreviewText;

  /// No description provided for @settingsFontSizeSmall.
  ///
  /// In en, this message translates to:
  /// **'Small'**
  String get settingsFontSizeSmall;

  /// No description provided for @settingsFontSizeDefault.
  ///
  /// In en, this message translates to:
  /// **'Default'**
  String get settingsFontSizeDefault;

  /// No description provided for @settingsFontSizeLarge.
  ///
  /// In en, this message translates to:
  /// **'Large'**
  String get settingsFontSizeLarge;

  /// No description provided for @settingsFontSizeReset.
  ///
  /// In en, this message translates to:
  /// **'Reset'**
  String get settingsFontSizeReset;

  /// No description provided for @settingsIdCopied.
  ///
  /// In en, this message translates to:
  /// **'ID copied to clipboard'**
  String get settingsIdCopied;

  /// No description provided for @settingsLoading.
  ///
  /// In en, this message translates to:
  /// **'Loading...'**
  String get settingsLoading;

  /// No description provided for @settingsUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Unavailable'**
  String get settingsUnavailable;

  /// No description provided for @settingsAccountUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Account unavailable'**
  String get settingsAccountUnavailable;

  /// No description provided for @settingsCopyId.
  ///
  /// In en, this message translates to:
  /// **'Copy ID'**
  String get settingsCopyId;

  /// No description provided for @sasCompareEmojis.
  ///
  /// In en, this message translates to:
  /// **'Compare emojis'**
  String get sasCompareEmojis;

  /// No description provided for @sasTheyDontMatch.
  ///
  /// In en, this message translates to:
  /// **'They Don\'t Match'**
  String get sasTheyDontMatch;

  /// No description provided for @sasTheyMatch.
  ///
  /// In en, this message translates to:
  /// **'They Match'**
  String get sasTheyMatch;

  /// No description provided for @sasAcceptOnOtherDevice.
  ///
  /// In en, this message translates to:
  /// **'Accept the verification request on your other device.'**
  String get sasAcceptOnOtherDevice;

  /// No description provided for @sasDevice.
  ///
  /// In en, this message translates to:
  /// **'Device: {deviceId}'**
  String sasDevice(String deviceId);

  /// No description provided for @sasUser.
  ///
  /// In en, this message translates to:
  /// **'User: {userId}'**
  String sasUser(String userId);

  /// No description provided for @sasWaitingForOtherDevice.
  ///
  /// In en, this message translates to:
  /// **'Waiting for the other device to confirm.'**
  String get sasWaitingForOtherDevice;

  /// No description provided for @verificationWaitingToStart.
  ///
  /// In en, this message translates to:
  /// **'Waiting for the other side to start the emoji comparison.'**
  String get verificationWaitingToStart;

  /// No description provided for @verificationStartSas.
  ///
  /// In en, this message translates to:
  /// **'Compare emoji'**
  String get verificationStartSas;

  /// No description provided for @verificationQrTitle.
  ///
  /// In en, this message translates to:
  /// **'Scan the QR code'**
  String get verificationQrTitle;

  /// No description provided for @verificationQrScanPrompt.
  ///
  /// In en, this message translates to:
  /// **'{party, select, self{Scan this code with your other device.} other{Ask {userId} to scan this code.}}'**
  String verificationQrScanPrompt(String party, String userId);

  /// No description provided for @verificationScanTheirCode.
  ///
  /// In en, this message translates to:
  /// **'Scan their code'**
  String get verificationScanTheirCode;

  /// No description provided for @verificationScanBack.
  ///
  /// In en, this message translates to:
  /// **'Back'**
  String get verificationScanBack;

  /// No description provided for @verificationChooseMethod.
  ///
  /// In en, this message translates to:
  /// **'{party, select, self{Scan the QR code your other device shows, or compare emoji.} other{Scan the QR code {userId} shows, or compare emoji.}}'**
  String verificationChooseMethod(String party, String userId);

  /// Shown when the other side does not compare emoji, so scanning its QR code is the only way.
  ///
  /// In en, this message translates to:
  /// **'{party, select, self{Scan the QR code your other device shows.} other{Scan the QR code {userId} shows.}}'**
  String verificationScanOnly(String party, String userId);

  /// No description provided for @verificationScanPrompt.
  ///
  /// In en, this message translates to:
  /// **'{party, select, self{Point the camera at the QR code your other device shows.} other{Point the camera at the QR code {userId} shows.}}'**
  String verificationScanPrompt(String party, String userId);

  /// No description provided for @verificationScanNotACode.
  ///
  /// In en, this message translates to:
  /// **'This is not a verification code. Scan the code the other device shows.'**
  String get verificationScanNotACode;

  /// No description provided for @verificationScanOtherVerification.
  ///
  /// In en, this message translates to:
  /// **'This code belongs to another verification. Scan the code shown now.'**
  String get verificationScanOtherVerification;

  /// No description provided for @verificationQrCodeLabel.
  ///
  /// In en, this message translates to:
  /// **'Verification QR code'**
  String get verificationQrCodeLabel;

  /// No description provided for @verificationUseEmojiInstead.
  ///
  /// In en, this message translates to:
  /// **'Compare emoji instead'**
  String get verificationUseEmojiInstead;

  /// No description provided for @verificationQrScannedTitle.
  ///
  /// In en, this message translates to:
  /// **'Confirm the scan'**
  String get verificationQrScannedTitle;

  /// No description provided for @verificationQrScannedPrompt.
  ///
  /// In en, this message translates to:
  /// **'{party, select, self{Your other device scanned the code. Does it show that the verification succeeded?} other{{userId} scanned the code. Does their device show that the verification succeeded?}}'**
  String verificationQrScannedPrompt(String party, String userId);

  /// No description provided for @verificationQrScanConfirm.
  ///
  /// In en, this message translates to:
  /// **'Yes'**
  String get verificationQrScanConfirm;

  /// No description provided for @verificationQrScanDeny.
  ///
  /// In en, this message translates to:
  /// **'No'**
  String get verificationQrScanDeny;

  /// No description provided for @verificationScanNotConfirmed.
  ///
  /// In en, this message translates to:
  /// **'{party, select, self{You said your other device did not show success.} other{You said the device of {userId} did not show success.}} The verification was cancelled.'**
  String verificationScanNotConfirmed(String party, String userId);

  /// No description provided for @verificationDoneTitle.
  ///
  /// In en, this message translates to:
  /// **'Verification complete'**
  String get verificationDoneTitle;

  /// No description provided for @verificationDone.
  ///
  /// In en, this message translates to:
  /// **'{party, select, self{Your other device is now verified.} other{{userId} is now verified.}}'**
  String verificationDone(String party, String userId);

  /// No description provided for @verificationWaitingTitle.
  ///
  /// In en, this message translates to:
  /// **'Waiting for verification'**
  String get verificationWaitingTitle;

  /// No description provided for @verificationRequestsTitle.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{Verification request} other{Verification requests}}'**
  String verificationRequestsTitle(int count);

  /// No description provided for @verificationWaitingForUser.
  ///
  /// In en, this message translates to:
  /// **'Waiting for {userId} to accept the emoji verification request.'**
  String verificationWaitingForUser(String userId);

  /// No description provided for @verificationIncomingRequest.
  ///
  /// In en, this message translates to:
  /// **'{userId} wants to verify from device {deviceId}.'**
  String verificationIncomingRequest(String userId, String deviceId);

  /// No description provided for @verificationDecline.
  ///
  /// In en, this message translates to:
  /// **'Decline'**
  String get verificationDecline;

  /// No description provided for @verificationAccept.
  ///
  /// In en, this message translates to:
  /// **'Accept'**
  String get verificationAccept;

  /// No description provided for @devicesTitle.
  ///
  /// In en, this message translates to:
  /// **'Devices'**
  String get devicesTitle;

  /// No description provided for @devicesSort.
  ///
  /// In en, this message translates to:
  /// **'Sort'**
  String get devicesSort;

  /// No description provided for @devicesSortByName.
  ///
  /// In en, this message translates to:
  /// **'Sort by name'**
  String get devicesSortByName;

  /// No description provided for @devicesSortByLastActive.
  ///
  /// In en, this message translates to:
  /// **'Sort by last active'**
  String get devicesSortByLastActive;

  /// No description provided for @devicesRefresh.
  ///
  /// In en, this message translates to:
  /// **'Refresh'**
  String get devicesRefresh;

  /// No description provided for @devicesThisDevice.
  ///
  /// In en, this message translates to:
  /// **'This device'**
  String get devicesThisDevice;

  /// No description provided for @devicesNoOtherDevices.
  ///
  /// In en, this message translates to:
  /// **'No other devices'**
  String get devicesNoOtherDevices;

  /// No description provided for @devicesOtherDevices.
  ///
  /// In en, this message translates to:
  /// **'Other devices'**
  String get devicesOtherDevices;

  /// No description provided for @devicesRenameTitle.
  ///
  /// In en, this message translates to:
  /// **'Rename device'**
  String get devicesRenameTitle;

  /// No description provided for @devicesNameLabel.
  ///
  /// In en, this message translates to:
  /// **'Device name'**
  String get devicesNameLabel;

  /// No description provided for @devicesRenamed.
  ///
  /// In en, this message translates to:
  /// **'Device renamed'**
  String get devicesRenamed;

  /// No description provided for @devicesRenameFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not rename device'**
  String get devicesRenameFailed;

  /// No description provided for @devicesLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load devices'**
  String get devicesLoadFailed;

  /// No description provided for @devicesLogOutFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not log out device'**
  String get devicesLogOutFailed;

  /// No description provided for @devicesStartVerificationFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not start verification'**
  String get devicesStartVerificationFailed;

  /// No description provided for @devicesLogOutDeviceTitle.
  ///
  /// In en, this message translates to:
  /// **'Log out device'**
  String get devicesLogOutDeviceTitle;

  /// No description provided for @devicesLogOutDeviceMessage.
  ///
  /// In en, this message translates to:
  /// **'Log out \"{device}\"? It will need to sign in again and will lose access to encrypted messages it has not backed up.'**
  String devicesLogOutDeviceMessage(String device);

  /// No description provided for @devicesLoggedOut.
  ///
  /// In en, this message translates to:
  /// **'Device logged out'**
  String get devicesLoggedOut;

  /// No description provided for @devicesConfirmPasswordTitle.
  ///
  /// In en, this message translates to:
  /// **'Confirm your password'**
  String get devicesConfirmPasswordTitle;

  /// No description provided for @devicesPasswordLabel.
  ///
  /// In en, this message translates to:
  /// **'Password'**
  String get devicesPasswordLabel;

  /// No description provided for @devicesContinue.
  ///
  /// In en, this message translates to:
  /// **'Continue'**
  String get devicesContinue;

  /// No description provided for @devicesManageOnlineTitle.
  ///
  /// In en, this message translates to:
  /// **'Manage sessions online'**
  String get devicesManageOnlineTitle;

  /// No description provided for @devicesManageOnlineNoLinkMessage.
  ///
  /// In en, this message translates to:
  /// **'Your homeserver requires logging out devices from its account management page, but did not provide a link.'**
  String get devicesManageOnlineNoLinkMessage;

  /// No description provided for @devicesManageOnlineMessage.
  ///
  /// In en, this message translates to:
  /// **'Your homeserver requires logging out devices from its account management page.'**
  String get devicesManageOnlineMessage;

  /// No description provided for @devicesOpen.
  ///
  /// In en, this message translates to:
  /// **'Open'**
  String get devicesOpen;

  /// No description provided for @devicesOpenAccountManagementFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not open the account management page'**
  String get devicesOpenAccountManagementFailed;

  /// No description provided for @devicesLogOut.
  ///
  /// In en, this message translates to:
  /// **'Log out'**
  String get devicesLogOut;

  /// No description provided for @devicesLogOutCurrentMessage.
  ///
  /// In en, this message translates to:
  /// **'Log out of this device? Your local chat history will be cleared.'**
  String get devicesLogOutCurrentMessage;

  /// No description provided for @devicesActiveNow.
  ///
  /// In en, this message translates to:
  /// **'Active now'**
  String get devicesActiveNow;

  /// No description provided for @devicesSeenFromIp.
  ///
  /// In en, this message translates to:
  /// **'IP {ip}'**
  String devicesSeenFromIp(String ip);

  /// No description provided for @devicesActivityFromIp.
  ///
  /// In en, this message translates to:
  /// **'{activity} · IP {ip}'**
  String devicesActivityFromIp(String activity, String ip);

  /// No description provided for @devicesVerify.
  ///
  /// In en, this message translates to:
  /// **'Verify'**
  String get devicesVerify;

  /// No description provided for @devicesOptions.
  ///
  /// In en, this message translates to:
  /// **'Device options'**
  String get devicesOptions;

  /// No description provided for @devicesRename.
  ///
  /// In en, this message translates to:
  /// **'Rename'**
  String get devicesRename;

  /// No description provided for @devicesNoEncryption.
  ///
  /// In en, this message translates to:
  /// **'No encryption'**
  String get devicesNoEncryption;

  /// No description provided for @devicesVerified.
  ///
  /// In en, this message translates to:
  /// **'Verified'**
  String get devicesVerified;

  /// No description provided for @devicesUnverified.
  ///
  /// In en, this message translates to:
  /// **'Unverified'**
  String get devicesUnverified;

  /// No description provided for @devicesActiveJustNow.
  ///
  /// In en, this message translates to:
  /// **'Active just now'**
  String get devicesActiveJustNow;

  /// No description provided for @devicesActiveMinutesAgo.
  ///
  /// In en, this message translates to:
  /// **'{minutes, plural, =1{Active 1 min ago} other{Active {minutes} min ago}}'**
  String devicesActiveMinutesAgo(int minutes);

  /// No description provided for @devicesActiveHoursAgo.
  ///
  /// In en, this message translates to:
  /// **'{hours, plural, =1{Active 1 h ago} other{Active {hours} h ago}}'**
  String devicesActiveHoursAgo(int hours);

  /// No description provided for @devicesActiveYesterday.
  ///
  /// In en, this message translates to:
  /// **'Active yesterday'**
  String get devicesActiveYesterday;

  /// No description provided for @devicesActiveDaysAgo.
  ///
  /// In en, this message translates to:
  /// **'{days, plural, =1{Active 1 day ago} other{Active {days} days ago}}'**
  String devicesActiveDaysAgo(int days);

  /// No description provided for @devicesActiveOnDate.
  ///
  /// In en, this message translates to:
  /// **'Active {date}'**
  String devicesActiveOnDate(DateTime date);

  /// No description provided for @accountTitle.
  ///
  /// In en, this message translates to:
  /// **'Account'**
  String get accountTitle;

  /// No description provided for @accountPasswordChanged.
  ///
  /// In en, this message translates to:
  /// **'Password changed'**
  String get accountPasswordChanged;

  /// No description provided for @accountChangePassword.
  ///
  /// In en, this message translates to:
  /// **'Change password'**
  String get accountChangePassword;

  /// No description provided for @accountChangePasswordDescription.
  ///
  /// In en, this message translates to:
  /// **'Your homeserver may sign out your other sessions after the password changes.'**
  String get accountChangePasswordDescription;

  /// No description provided for @accountCurrentPassword.
  ///
  /// In en, this message translates to:
  /// **'Current password'**
  String get accountCurrentPassword;

  /// No description provided for @accountEnterCurrentPassword.
  ///
  /// In en, this message translates to:
  /// **'Enter your current password'**
  String get accountEnterCurrentPassword;

  /// No description provided for @accountNewPassword.
  ///
  /// In en, this message translates to:
  /// **'New password'**
  String get accountNewPassword;

  /// No description provided for @accountEnterNewPassword.
  ///
  /// In en, this message translates to:
  /// **'Enter a new password'**
  String get accountEnterNewPassword;

  /// No description provided for @accountPasswordMustDiffer.
  ///
  /// In en, this message translates to:
  /// **'Choose a password different from the current one'**
  String get accountPasswordMustDiffer;

  /// No description provided for @accountConfirmNewPassword.
  ///
  /// In en, this message translates to:
  /// **'Confirm new password'**
  String get accountConfirmNewPassword;

  /// No description provided for @accountPasswordsDoNotMatch.
  ///
  /// In en, this message translates to:
  /// **'Passwords do not match'**
  String get accountPasswordsDoNotMatch;

  /// No description provided for @accountPasswordTooWeak.
  ///
  /// In en, this message translates to:
  /// **'The new password is too weak'**
  String get accountPasswordTooWeak;

  /// No description provided for @accountChangePasswordFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not change password'**
  String get accountChangePasswordFailed;

  /// No description provided for @accountDeactivateFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not deactivate account'**
  String get accountDeactivateFailed;

  /// No description provided for @accountChangingPassword.
  ///
  /// In en, this message translates to:
  /// **'Changing...'**
  String get accountChangingPassword;

  /// No description provided for @accountDeactivate.
  ///
  /// In en, this message translates to:
  /// **'Deactivate account'**
  String get accountDeactivate;

  /// No description provided for @accountDeactivateDescription.
  ///
  /// In en, this message translates to:
  /// **'Permanently disables your account. You will be signed out everywhere, leave all rooms, and nobody will be able to log in with this account again. This cannot be undone.'**
  String get accountDeactivateDescription;

  /// No description provided for @accountDeactivateDialogTitle.
  ///
  /// In en, this message translates to:
  /// **'Deactivate account?'**
  String get accountDeactivateDialogTitle;

  /// No description provided for @accountDeactivateDialogMessage.
  ///
  /// In en, this message translates to:
  /// **'This permanently deactivates your account. You cannot reactivate it, and your user ID cannot be registered again.'**
  String get accountDeactivateDialogMessage;

  /// The Matrix ID is shown in bold.
  ///
  /// In en, this message translates to:
  /// **'Type {matrixId} to confirm.'**
  String accountDeactivateTypeToConfirm(String matrixId);

  /// No description provided for @accountMatrixIdLabel.
  ///
  /// In en, this message translates to:
  /// **'Matrix ID'**
  String get accountMatrixIdLabel;

  /// No description provided for @accountPasswordLabel.
  ///
  /// In en, this message translates to:
  /// **'Password'**
  String get accountPasswordLabel;

  /// No description provided for @accountDeactivateConfirm.
  ///
  /// In en, this message translates to:
  /// **'Deactivate'**
  String get accountDeactivateConfirm;

  /// No description provided for @profileTitle.
  ///
  /// In en, this message translates to:
  /// **'Profile'**
  String get profileTitle;

  /// No description provided for @profileDisplayName.
  ///
  /// In en, this message translates to:
  /// **'Display name'**
  String get profileDisplayName;

  /// No description provided for @profileDisplayNameHint.
  ///
  /// In en, this message translates to:
  /// **'How others see you'**
  String get profileDisplayNameHint;

  /// No description provided for @profileTipTitle.
  ///
  /// In en, this message translates to:
  /// **'Make it recognisable'**
  String get profileTipTitle;

  /// No description provided for @profileTipBody.
  ///
  /// In en, this message translates to:
  /// **'Your profile is synced to Matrix, so friends and rooms can show your latest avatar and display name.'**
  String get profileTipBody;

  /// No description provided for @profileSaving.
  ///
  /// In en, this message translates to:
  /// **'Saving...'**
  String get profileSaving;

  /// No description provided for @profileSaveChanges.
  ///
  /// In en, this message translates to:
  /// **'Save changes'**
  String get profileSaveChanges;

  /// No description provided for @profileImageTooLarge.
  ///
  /// In en, this message translates to:
  /// **'Choose an image smaller than 10 MB'**
  String get profileImageTooLarge;

  /// No description provided for @profileImageUnreadable.
  ///
  /// In en, this message translates to:
  /// **'Could not read the selected image'**
  String get profileImageUnreadable;

  /// No description provided for @profileImageUnsupported.
  ///
  /// In en, this message translates to:
  /// **'Choose a JPG, PNG, GIF, or WebP image'**
  String get profileImageUnsupported;

  /// No description provided for @profileImagePickerFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not open image picker'**
  String get profileImagePickerFailed;

  /// No description provided for @profileUpdateFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not update profile'**
  String get profileUpdateFailed;

  /// No description provided for @profileLoading.
  ///
  /// In en, this message translates to:
  /// **'Loading...'**
  String get profileLoading;

  /// No description provided for @profileUnknownUser.
  ///
  /// In en, this message translates to:
  /// **'Unknown user'**
  String get profileUnknownUser;

  /// No description provided for @profileMatrixProfile.
  ///
  /// In en, this message translates to:
  /// **'Matrix profile'**
  String get profileMatrixProfile;

  /// No description provided for @profileChangeAvatarSemanticLabel.
  ///
  /// In en, this message translates to:
  /// **'Change profile avatar'**
  String get profileChangeAvatarSemanticLabel;

  /// No description provided for @encryptionTitle.
  ///
  /// In en, this message translates to:
  /// **'Encryption'**
  String get encryptionTitle;

  /// No description provided for @encryptionRefresh.
  ///
  /// In en, this message translates to:
  /// **'Refresh'**
  String get encryptionRefresh;

  /// No description provided for @encryptionEnterRecoveryKey.
  ///
  /// In en, this message translates to:
  /// **'Enter your recovery key'**
  String get encryptionEnterRecoveryKey;

  /// No description provided for @encryptionRecoveryKeyAccepted.
  ///
  /// In en, this message translates to:
  /// **'Recovery key accepted'**
  String get encryptionRecoveryKeyAccepted;

  /// No description provided for @encryptionRecoveryKeyRejected.
  ///
  /// In en, this message translates to:
  /// **'Recovery key was not accepted'**
  String get encryptionRecoveryKeyRejected;

  /// No description provided for @encryptionRecoveryFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not recover with the recovery key'**
  String get encryptionRecoveryFailed;

  /// No description provided for @encryptionStatusFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load encryption status'**
  String get encryptionStatusFailed;

  /// No description provided for @encryptionEnableBackupFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not enable backup'**
  String get encryptionEnableBackupFailed;

  /// No description provided for @encryptionResetBackupFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not reset backup'**
  String get encryptionResetBackupFailed;

  /// No description provided for @encryptionEnableBackup.
  ///
  /// In en, this message translates to:
  /// **'Enable backup'**
  String get encryptionEnableBackup;

  /// No description provided for @encryptionEnableBackupMessage.
  ///
  /// In en, this message translates to:
  /// **'Create a recovery key for this account.'**
  String get encryptionEnableBackupMessage;

  /// No description provided for @encryptionEnablingBackup.
  ///
  /// In en, this message translates to:
  /// **'Generating encrypted backup...'**
  String get encryptionEnablingBackup;

  /// No description provided for @encryptionSaveRecoveryKey.
  ///
  /// In en, this message translates to:
  /// **'Save this recovery key now. It will not be shown again.'**
  String get encryptionSaveRecoveryKey;

  /// No description provided for @encryptionResetBackup.
  ///
  /// In en, this message translates to:
  /// **'Reset backup'**
  String get encryptionResetBackup;

  /// No description provided for @encryptionResetBackupMessage.
  ///
  /// In en, this message translates to:
  /// **'Replace your current backup and create a new recovery key.'**
  String get encryptionResetBackupMessage;

  /// No description provided for @encryptionResettingBackup.
  ///
  /// In en, this message translates to:
  /// **'Resetting encrypted backup...'**
  String get encryptionResettingBackup;

  /// No description provided for @encryptionSaveNewRecoveryKey.
  ///
  /// In en, this message translates to:
  /// **'Save this new recovery key now. It will not be shown again.'**
  String get encryptionSaveNewRecoveryKey;

  /// No description provided for @encryptionCopyKey.
  ///
  /// In en, this message translates to:
  /// **'Copy key'**
  String get encryptionCopyKey;

  /// No description provided for @encryptionRecoveryKeySaved.
  ///
  /// In en, this message translates to:
  /// **'I\'ve saved it'**
  String get encryptionRecoveryKeySaved;

  /// No description provided for @encryptionShowRecoveryKey.
  ///
  /// In en, this message translates to:
  /// **'Show recovery key'**
  String get encryptionShowRecoveryKey;

  /// No description provided for @encryptionHideRecoveryKey.
  ///
  /// In en, this message translates to:
  /// **'Hide recovery key'**
  String get encryptionHideRecoveryKey;

  /// No description provided for @encryptionBackup.
  ///
  /// In en, this message translates to:
  /// **'Backup'**
  String get encryptionBackup;

  /// No description provided for @encryptionBackupEnabledDescription.
  ///
  /// In en, this message translates to:
  /// **'Backup is enabled for this account.'**
  String get encryptionBackupEnabledDescription;

  /// No description provided for @encryptionBackupDisabledDescription.
  ///
  /// In en, this message translates to:
  /// **'Create a recovery key for new devices.'**
  String get encryptionBackupDisabledDescription;

  /// No description provided for @encryptionBackupEnabled.
  ///
  /// In en, this message translates to:
  /// **'Backup enabled'**
  String get encryptionBackupEnabled;

  /// No description provided for @encryptionBackupMissingKey.
  ///
  /// In en, this message translates to:
  /// **'This device doesn\'t have the backup key yet'**
  String get encryptionBackupMissingKey;

  /// No description provided for @encryptionBackupMissingKeyDescription.
  ///
  /// In en, this message translates to:
  /// **'Your account already has a key backup. A verified device that is online shares the key automatically, or you can enter your recovery key below.'**
  String get encryptionBackupMissingKeyDescription;

  /// No description provided for @encryptionBackupMissingKeyUnverifiedDescription.
  ///
  /// In en, this message translates to:
  /// **'Your account already has a key backup. Verify this device with another device, or enter your recovery key below.'**
  String get encryptionBackupMissingKeyUnverifiedDescription;

  /// No description provided for @encryptionBackupStateUnknown.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t check your key backup. Refresh to try again.'**
  String get encryptionBackupStateUnknown;

  /// No description provided for @encryptionRestoreBackup.
  ///
  /// In en, this message translates to:
  /// **'Restore'**
  String get encryptionRestoreBackup;

  /// No description provided for @encryptionRestoreBackupWithRecoveryKey.
  ///
  /// In en, this message translates to:
  /// **'Restore with recovery key'**
  String get encryptionRestoreBackupWithRecoveryKey;

  /// No description provided for @encryptionRestoreBackupWithRecoveryKeyDescription.
  ///
  /// In en, this message translates to:
  /// **'Enter the recovery key of your backup. If it\'s lost, you can start over under Danger zone.'**
  String get encryptionRestoreBackupWithRecoveryKeyDescription;

  /// No description provided for @encryptionRestoreSecretsWithRecoveryKeyDescription.
  ///
  /// In en, this message translates to:
  /// **'This device is missing some of your account\'s encryption keys. Enter your recovery key to restore them.'**
  String get encryptionRestoreSecretsWithRecoveryKeyDescription;

  /// No description provided for @encryptionDeviceVerified.
  ///
  /// In en, this message translates to:
  /// **'This device is verified'**
  String get encryptionDeviceVerified;

  /// No description provided for @encryptionDeviceUnverified.
  ///
  /// In en, this message translates to:
  /// **'This device is unverified'**
  String get encryptionDeviceUnverified;

  /// No description provided for @encryptionRecoveryState.
  ///
  /// In en, this message translates to:
  /// **'Recovery: {state, select, enabled{enabled} disabled{disabled} incomplete{incomplete} other{unknown}}'**
  String encryptionRecoveryState(String state);

  /// No description provided for @encryptionVerifyWithRecoveryKey.
  ///
  /// In en, this message translates to:
  /// **'Verify with recovery key'**
  String get encryptionVerifyWithRecoveryKey;

  /// No description provided for @encryptionVerifyWithRecoveryKeyDescription.
  ///
  /// In en, this message translates to:
  /// **'Enter your recovery key to verify this device.'**
  String get encryptionVerifyWithRecoveryKeyDescription;

  /// No description provided for @encryptionRecoveryKey.
  ///
  /// In en, this message translates to:
  /// **'Recovery key'**
  String get encryptionRecoveryKey;

  /// No description provided for @encryptionVerify.
  ///
  /// In en, this message translates to:
  /// **'Verify'**
  String get encryptionVerify;

  /// No description provided for @encryptionVerifyWithAnotherDevice.
  ///
  /// In en, this message translates to:
  /// **'Verify with another device'**
  String get encryptionVerifyWithAnotherDevice;

  /// No description provided for @encryptionVerifyWithAnotherDeviceDescription.
  ///
  /// In en, this message translates to:
  /// **'Compare emojis with one of your other sessions to verify this device, and manage all your sessions from the Devices page.'**
  String get encryptionVerifyWithAnotherDeviceDescription;

  /// No description provided for @encryptionDevices.
  ///
  /// In en, this message translates to:
  /// **'Devices'**
  String get encryptionDevices;

  /// No description provided for @encryptionUnverifiedDevices.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 unverified device} other{{count} unverified devices}}'**
  String encryptionUnverifiedDevices(int count);

  /// No description provided for @encryptionAllDevicesVerified.
  ///
  /// In en, this message translates to:
  /// **'All other devices are verified'**
  String get encryptionAllDevicesVerified;

  /// No description provided for @encryptionDangerZone.
  ///
  /// In en, this message translates to:
  /// **'Danger zone'**
  String get encryptionDangerZone;

  /// No description provided for @encryptionResetIdentity.
  ///
  /// In en, this message translates to:
  /// **'Reset encryption identity'**
  String get encryptionResetIdentity;

  /// No description provided for @encryptionResetIdentityDescription.
  ///
  /// In en, this message translates to:
  /// **'Start over with new encryption keys when messages can no longer be decrypted or your recovery key is lost.'**
  String get encryptionResetIdentityDescription;

  /// No description provided for @encryptionResetIdentityTitle.
  ///
  /// In en, this message translates to:
  /// **'Reset encryption identity?'**
  String get encryptionResetIdentityTitle;

  /// No description provided for @encryptionResetIdentityMessage.
  ///
  /// In en, this message translates to:
  /// **'Only do this if you can no longer use your other verified devices or recovery key, or new messages cannot be decrypted.'**
  String get encryptionResetIdentityMessage;

  /// No description provided for @encryptionResetIdentityConsequenceContacts.
  ///
  /// In en, this message translates to:
  /// **'Your contacts will see that your identity changed and will need to verify you again.'**
  String get encryptionResetIdentityConsequenceContacts;

  /// No description provided for @encryptionResetIdentityConsequenceDevices.
  ///
  /// In en, this message translates to:
  /// **'Your other devices will need to be verified again.'**
  String get encryptionResetIdentityConsequenceDevices;

  /// No description provided for @encryptionResetIdentityConsequenceBackup.
  ///
  /// In en, this message translates to:
  /// **'Your key backup will be deleted. Past messages whose keys are only in the backup, not on this device, can no longer be decrypted.'**
  String get encryptionResetIdentityConsequenceBackup;

  /// No description provided for @encryptionResetIdentityConsequenceLocalKeys.
  ///
  /// In en, this message translates to:
  /// **'Keys already on this device are kept.'**
  String get encryptionResetIdentityConsequenceLocalKeys;

  /// No description provided for @encryptionResetIdentityUnderstand.
  ///
  /// In en, this message translates to:
  /// **'I understand the consequences'**
  String get encryptionResetIdentityUnderstand;

  /// No description provided for @encryptionResetIdentityConfirm.
  ///
  /// In en, this message translates to:
  /// **'Reset'**
  String get encryptionResetIdentityConfirm;

  /// No description provided for @encryptionResettingIdentity.
  ///
  /// In en, this message translates to:
  /// **'Resetting encryption identity...'**
  String get encryptionResettingIdentity;

  /// No description provided for @encryptionResetIdentityPasswordTitle.
  ///
  /// In en, this message translates to:
  /// **'Confirm your password'**
  String get encryptionResetIdentityPasswordTitle;

  /// No description provided for @encryptionResetIdentityPasswordMessage.
  ///
  /// In en, this message translates to:
  /// **'Enter your account password to upload your new encryption identity.'**
  String get encryptionResetIdentityPasswordMessage;

  /// No description provided for @encryptionResetIdentityPasswordLabel.
  ///
  /// In en, this message translates to:
  /// **'Password'**
  String get encryptionResetIdentityPasswordLabel;

  /// No description provided for @encryptionResetIdentityWrongPassword.
  ///
  /// In en, this message translates to:
  /// **'Incorrect password. Try again.'**
  String get encryptionResetIdentityWrongPassword;

  /// No description provided for @encryptionResetIdentityApprovalTitle.
  ///
  /// In en, this message translates to:
  /// **'Approve in your browser'**
  String get encryptionResetIdentityApprovalTitle;

  /// No description provided for @encryptionResetIdentityApprovalMessage.
  ///
  /// In en, this message translates to:
  /// **'Open your account page in the browser and approve the reset there. This continues by itself once you have approved it.'**
  String get encryptionResetIdentityApprovalMessage;

  /// No description provided for @encryptionResetIdentityApprovalSite.
  ///
  /// In en, this message translates to:
  /// **'Account page site'**
  String get encryptionResetIdentityApprovalSite;

  /// No description provided for @encryptionResetIdentityOpenBrowser.
  ///
  /// In en, this message translates to:
  /// **'Open in browser'**
  String get encryptionResetIdentityOpenBrowser;

  /// No description provided for @encryptionResetIdentityOpenBrowserFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not open the browser.'**
  String get encryptionResetIdentityOpenBrowserFailed;

  /// No description provided for @encryptionResetIdentityApprovalLinkInvalid.
  ///
  /// In en, this message translates to:
  /// **'The homeserver sent an approval link that is not a secure HTTPS address, so it was not opened.'**
  String get encryptionResetIdentityApprovalLinkInvalid;

  /// No description provided for @encryptionResetIdentityApproved.
  ///
  /// In en, this message translates to:
  /// **'I\'ve approved'**
  String get encryptionResetIdentityApproved;

  /// No description provided for @encryptionResetIdentityDoneTitle.
  ///
  /// In en, this message translates to:
  /// **'Encryption identity reset'**
  String get encryptionResetIdentityDoneTitle;

  /// No description provided for @encryptionResetIdentityDoneMessage.
  ///
  /// In en, this message translates to:
  /// **'Set up a new recovery key so you can verify new devices and restore your messages. Your old recovery key no longer works.'**
  String get encryptionResetIdentityDoneMessage;

  /// No description provided for @encryptionResetIdentitySetUpRecovery.
  ///
  /// In en, this message translates to:
  /// **'Set up recovery key'**
  String get encryptionResetIdentitySetUpRecovery;

  /// No description provided for @encryptionResetIdentityLater.
  ///
  /// In en, this message translates to:
  /// **'Later'**
  String get encryptionResetIdentityLater;

  /// No description provided for @encryptionResetIdentityFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not reset the encryption identity'**
  String get encryptionResetIdentityFailed;

  /// No description provided for @encryptionResetIdentityRetryHint.
  ///
  /// In en, this message translates to:
  /// **'It is safe to try again: starting over repairs a reset that stopped halfway.'**
  String get encryptionResetIdentityRetryHint;

  /// No description provided for @encryptionRecoveryKeyCopiedLabel.
  ///
  /// In en, this message translates to:
  /// **'Copied'**
  String get encryptionRecoveryKeyCopiedLabel;

  /// No description provided for @ignoredUsersUnblocked.
  ///
  /// In en, this message translates to:
  /// **'User unblocked'**
  String get ignoredUsersUnblocked;

  /// No description provided for @ignoredUsersUnblockFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not unblock user'**
  String get ignoredUsersUnblockFailed;

  /// No description provided for @ignoredUsersTitle.
  ///
  /// In en, this message translates to:
  /// **'Blocked users'**
  String get ignoredUsersTitle;

  /// No description provided for @ignoredUsersLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load blocked users'**
  String get ignoredUsersLoadFailed;

  /// No description provided for @ignoredUsersRefresh.
  ///
  /// In en, this message translates to:
  /// **'Refresh'**
  String get ignoredUsersRefresh;

  /// No description provided for @ignoredUsersEmpty.
  ///
  /// In en, this message translates to:
  /// **'No blocked users'**
  String get ignoredUsersEmpty;

  /// No description provided for @ignoredUsersEmptyDescription.
  ///
  /// In en, this message translates to:
  /// **'Users you block from their profile will appear here.'**
  String get ignoredUsersEmptyDescription;

  /// No description provided for @ignoredUsersUnblock.
  ///
  /// In en, this message translates to:
  /// **'Unblock'**
  String get ignoredUsersUnblock;

  /// No description provided for @roomListNewChat.
  ///
  /// In en, this message translates to:
  /// **'New Chat'**
  String get roomListNewChat;

  /// Tooltip of the new chat button on desktop: its name and keyboard shortcut.
  ///
  /// In en, this message translates to:
  /// **'New Chat ({shortcut})'**
  String roomListNewChatTooltip(String shortcut);

  /// Navigation destination listing the user's chats.
  ///
  /// In en, this message translates to:
  /// **'Chats'**
  String get roomListChats;

  /// Navigation destination listing the user's spaces.
  ///
  /// In en, this message translates to:
  /// **'Spaces'**
  String get roomListSpaces;

  /// No description provided for @roomListAcceptInviteFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to accept invite'**
  String get roomListAcceptInviteFailed;

  /// No description provided for @roomListRejectInviteFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to reject invite'**
  String get roomListRejectInviteFailed;

  /// No description provided for @roomListLeaveRoomTitle.
  ///
  /// In en, this message translates to:
  /// **'Leave room?'**
  String get roomListLeaveRoomTitle;

  /// No description provided for @roomListLeaveRoomMessage.
  ///
  /// In en, this message translates to:
  /// **'You will stop receiving messages from {roomName}.'**
  String roomListLeaveRoomMessage(String roomName);

  /// Confirms leaving a room.
  ///
  /// In en, this message translates to:
  /// **'Leave'**
  String get roomListLeave;

  /// No description provided for @roomListLeaveRoomFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to leave room'**
  String get roomListLeaveRoomFailed;

  /// No description provided for @roomListPinFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to update pinned room'**
  String get roomListPinFailed;

  /// No description provided for @roomListReorderFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to reorder pinned rooms'**
  String get roomListReorderFailed;

  /// No description provided for @roomListDirectFlagFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to update direct message flag'**
  String get roomListDirectFlagFailed;

  /// No description provided for @roomListDiscover.
  ///
  /// In en, this message translates to:
  /// **'Discover'**
  String get roomListDiscover;

  /// No description provided for @roomListDiscoverSubtitle.
  ///
  /// In en, this message translates to:
  /// **'Find and join public rooms'**
  String get roomListDiscoverSubtitle;

  /// No description provided for @roomListDirectChat.
  ///
  /// In en, this message translates to:
  /// **'Direct Chat'**
  String get roomListDirectChat;

  /// No description provided for @roomListDirectChatSubtitle.
  ///
  /// In en, this message translates to:
  /// **'Start a private conversation'**
  String get roomListDirectChatSubtitle;

  /// No description provided for @roomListNewRoom.
  ///
  /// In en, this message translates to:
  /// **'New Room'**
  String get roomListNewRoom;

  /// No description provided for @roomListNewRoomSubtitle.
  ///
  /// In en, this message translates to:
  /// **'Create a new group space'**
  String get roomListNewRoomSubtitle;

  /// No description provided for @roomListSelectRoomTitle.
  ///
  /// In en, this message translates to:
  /// **'Select a room'**
  String get roomListSelectRoomTitle;

  /// No description provided for @roomListSelectRoomMessage.
  ///
  /// In en, this message translates to:
  /// **'Choose a conversation from the room list to preview the chat here.'**
  String get roomListSelectRoomMessage;

  /// No description provided for @roomListEmptyTitle.
  ///
  /// In en, this message translates to:
  /// **'No chats yet'**
  String get roomListEmptyTitle;

  /// No description provided for @roomListEmptyMessage.
  ///
  /// In en, this message translates to:
  /// **'Join a room to start chatting'**
  String get roomListEmptyMessage;

  /// No description provided for @roomListNoResults.
  ///
  /// In en, this message translates to:
  /// **'No rooms found'**
  String get roomListNoResults;

  /// No description provided for @roomListNoResultsForQuery.
  ///
  /// In en, this message translates to:
  /// **'No rooms match “{query}”'**
  String roomListNoResultsForQuery(String query);

  /// No description provided for @roomListSearchMessages.
  ///
  /// In en, this message translates to:
  /// **'Search messages for “{query}”'**
  String roomListSearchMessages(String query);

  /// No description provided for @roomListNoResultsHint.
  ///
  /// In en, this message translates to:
  /// **'Try a different room name.'**
  String get roomListNoResultsHint;

  /// No description provided for @roomSearchHint.
  ///
  /// In en, this message translates to:
  /// **'Search rooms'**
  String get roomSearchHint;

  /// No description provided for @roomSearchClear.
  ///
  /// In en, this message translates to:
  /// **'Clear search'**
  String get roomSearchClear;

  /// No description provided for @roomTileInvitedYou.
  ///
  /// In en, this message translates to:
  /// **'Invited you to this room'**
  String get roomTileInvitedYou;

  /// No description provided for @roomTileAcceptInvite.
  ///
  /// In en, this message translates to:
  /// **'Accept'**
  String get roomTileAcceptInvite;

  /// No description provided for @roomTileRejectInvite.
  ///
  /// In en, this message translates to:
  /// **'Reject'**
  String get roomTileRejectInvite;

  /// No description provided for @roomTileDeclineAndBlock.
  ///
  /// In en, this message translates to:
  /// **'Decline and block'**
  String get roomTileDeclineAndBlock;

  /// No description provided for @declineInviteTitle.
  ///
  /// In en, this message translates to:
  /// **'Decline the invite to {roomName}?'**
  String declineInviteTitle(String roomName);

  /// No description provided for @declineInviteBlock.
  ///
  /// In en, this message translates to:
  /// **'Block {name}'**
  String declineInviteBlock(String name);

  /// No description provided for @roomTilePin.
  ///
  /// In en, this message translates to:
  /// **'Pin'**
  String get roomTilePin;

  /// No description provided for @roomTileUnpin.
  ///
  /// In en, this message translates to:
  /// **'Unpin'**
  String get roomTileUnpin;

  /// No description provided for @roomTilePinning.
  ///
  /// In en, this message translates to:
  /// **'Pinning…'**
  String get roomTilePinning;

  /// No description provided for @roomTileUnpinning.
  ///
  /// In en, this message translates to:
  /// **'Unpinning…'**
  String get roomTileUnpinning;

  /// No description provided for @roomTileMarkDirect.
  ///
  /// In en, this message translates to:
  /// **'Mark as DM'**
  String get roomTileMarkDirect;

  /// No description provided for @roomTileUnmarkDirect.
  ///
  /// In en, this message translates to:
  /// **'Unmark as DM'**
  String get roomTileUnmarkDirect;

  /// No description provided for @roomTileMarkingDirect.
  ///
  /// In en, this message translates to:
  /// **'Marking as DM…'**
  String get roomTileMarkingDirect;

  /// No description provided for @roomTileUnmarkingDirect.
  ///
  /// In en, this message translates to:
  /// **'Unmarking as DM…'**
  String get roomTileUnmarkingDirect;

  /// No description provided for @roomTileLeaveRoom.
  ///
  /// In en, this message translates to:
  /// **'Leave room'**
  String get roomTileLeaveRoom;

  /// No description provided for @roomTileLeavingRoom.
  ///
  /// In en, this message translates to:
  /// **'Leaving room…'**
  String get roomTileLeavingRoom;

  /// Prefix naming the sender before the last message preview in the room list.
  ///
  /// In en, this message translates to:
  /// **'{sender}: '**
  String roomTileSenderPrefix(String sender);

  /// Sender label of the user's own last message in the room list.
  ///
  /// In en, this message translates to:
  /// **'You'**
  String get roomTileSenderYou;

  /// Room list header while sync is connecting.
  ///
  /// In en, this message translates to:
  /// **'Connecting…'**
  String get syncConnectingTitle;

  /// Room list header while sync is catching up.
  ///
  /// In en, this message translates to:
  /// **'Updating…'**
  String get syncUpdatingTitle;

  /// No description provided for @syncNotSyncing.
  ///
  /// In en, this message translates to:
  /// **'Not syncing'**
  String get syncNotSyncing;

  /// No description provided for @syncShowDetails.
  ///
  /// In en, this message translates to:
  /// **'Show sync details'**
  String get syncShowDetails;

  /// No description provided for @syncNextAttemptIn.
  ///
  /// In en, this message translates to:
  /// **'Next attempt in {seconds}s'**
  String syncNextAttemptIn(int seconds);

  /// No description provided for @syncRetrying.
  ///
  /// In en, this message translates to:
  /// **'Retrying…'**
  String get syncRetrying;

  /// No description provided for @syncNotSyncingSummary.
  ///
  /// In en, this message translates to:
  /// **'Meteor cannot sync with this homeserver.'**
  String get syncNotSyncingSummary;

  /// No description provided for @syncUpdatingDetailsTitle.
  ///
  /// In en, this message translates to:
  /// **'Updating'**
  String get syncUpdatingDetailsTitle;

  /// No description provided for @syncUpdatingSummary.
  ///
  /// In en, this message translates to:
  /// **'Fetching the latest changes from your homeserver.'**
  String get syncUpdatingSummary;

  /// No description provided for @syncConnectingDetailsTitle.
  ///
  /// In en, this message translates to:
  /// **'Connecting'**
  String get syncConnectingDetailsTitle;

  /// No description provided for @syncConnectingSummary.
  ///
  /// In en, this message translates to:
  /// **'Your chats may be out of date until Meteor reconnects. It keeps trying automatically.'**
  String get syncConnectingSummary;

  /// No description provided for @syncCheckAgain.
  ///
  /// In en, this message translates to:
  /// **'Check again'**
  String get syncCheckAgain;

  /// No description provided for @syncRetryNow.
  ///
  /// In en, this message translates to:
  /// **'Retry now'**
  String get syncRetryNow;

  /// No description provided for @spaceMemberCount.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 member} other{{count} members}}'**
  String spaceMemberCount(int count);

  /// No description provided for @spaceRoomCount.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 room} other{{count} rooms}}'**
  String spaceRoomCount(int count);

  /// Separator between short facts about a space, e.g. its room and member counts.
  ///
  /// In en, this message translates to:
  /// **' · '**
  String get spaceFactSeparator;

  /// Marks an entry of a space's hierarchy as a subspace.
  ///
  /// In en, this message translates to:
  /// **'Space'**
  String get spaceRoomFactSpace;

  /// Marks a room the space admins suggest joining.
  ///
  /// In en, this message translates to:
  /// **'Suggested'**
  String get spaceRoomFactSuggested;

  /// No description provided for @spaceRoomAcceptInvite.
  ///
  /// In en, this message translates to:
  /// **'Accept'**
  String get spaceRoomAcceptInvite;

  /// The user has asked to join this room and awaits approval.
  ///
  /// In en, this message translates to:
  /// **'Requested'**
  String get spaceRoomRequested;

  /// No description provided for @spaceRoomBanned.
  ///
  /// In en, this message translates to:
  /// **'Banned'**
  String get spaceRoomBanned;

  /// No description provided for @spaceRoomJoin.
  ///
  /// In en, this message translates to:
  /// **'Join'**
  String get spaceRoomJoin;

  /// No description provided for @spaceRoomAskToJoin.
  ///
  /// In en, this message translates to:
  /// **'Ask to join'**
  String get spaceRoomAskToJoin;

  /// No description provided for @spaceRoomInviteOnly.
  ///
  /// In en, this message translates to:
  /// **'Invite only'**
  String get spaceRoomInviteOnly;

  /// No description provided for @spaceJoinSpace.
  ///
  /// In en, this message translates to:
  /// **'Join space'**
  String get spaceJoinSpace;

  /// No description provided for @spaceAskToJoinSpace.
  ///
  /// In en, this message translates to:
  /// **'Ask to join space'**
  String get spaceAskToJoinSpace;

  /// No description provided for @spaceDeclineInvite.
  ///
  /// In en, this message translates to:
  /// **'Decline'**
  String get spaceDeclineInvite;

  /// No description provided for @spaceMembers.
  ///
  /// In en, this message translates to:
  /// **'Members'**
  String get spaceMembers;

  /// No description provided for @spaceLeave.
  ///
  /// In en, this message translates to:
  /// **'Leave space'**
  String get spaceLeave;

  /// No description provided for @spaceJoinRulePublic.
  ///
  /// In en, this message translates to:
  /// **'Public'**
  String get spaceJoinRulePublic;

  /// No description provided for @spaceJoinRuleInvite.
  ///
  /// In en, this message translates to:
  /// **'Invite only'**
  String get spaceJoinRuleInvite;

  /// No description provided for @spaceJoinRuleKnock.
  ///
  /// In en, this message translates to:
  /// **'Ask to join'**
  String get spaceJoinRuleKnock;

  /// No description provided for @spaceJoinRuleRestricted.
  ///
  /// In en, this message translates to:
  /// **'Space members'**
  String get spaceJoinRuleRestricted;

  /// No description provided for @spaceJoinRuleKnockRestricted.
  ///
  /// In en, this message translates to:
  /// **'Space members or ask'**
  String get spaceJoinRuleKnockRestricted;

  /// No description provided for @spaceJoinRuleUnknown.
  ///
  /// In en, this message translates to:
  /// **'Unknown access'**
  String get spaceJoinRuleUnknown;

  /// No description provided for @spaceKindPublic.
  ///
  /// In en, this message translates to:
  /// **'Public space'**
  String get spaceKindPublic;

  /// No description provided for @spaceKindInvite.
  ///
  /// In en, this message translates to:
  /// **'Invite-only space'**
  String get spaceKindInvite;

  /// No description provided for @spaceKindKnock.
  ///
  /// In en, this message translates to:
  /// **'Ask-to-join space'**
  String get spaceKindKnock;

  /// No description provided for @spaceKindRestricted.
  ///
  /// In en, this message translates to:
  /// **'Space for space members'**
  String get spaceKindRestricted;

  /// No description provided for @spaceKindKnockRestricted.
  ///
  /// In en, this message translates to:
  /// **'Space for space members or by request'**
  String get spaceKindKnockRestricted;

  /// No description provided for @spaceKindUnknown.
  ///
  /// In en, this message translates to:
  /// **'Space with unknown access'**
  String get spaceKindUnknown;

  /// No description provided for @spaceLeaveTitle.
  ///
  /// In en, this message translates to:
  /// **'Leave {spaceName}?'**
  String spaceLeaveTitle(String spaceName);

  /// No description provided for @spaceLeaveLastAdminWarning.
  ///
  /// In en, this message translates to:
  /// **'You\'re the only admin of this space. Nobody will be able to manage it after you leave.'**
  String get spaceLeaveLastAdminWarning;

  /// No description provided for @spaceLeaveNoRoomsMessage.
  ///
  /// In en, this message translates to:
  /// **'You\'ll stop seeing this space and its rooms you haven\'t joined.'**
  String get spaceLeaveNoRoomsMessage;

  /// No description provided for @spaceLeaveWithRooms.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =0{Leave space} =1{Leave space and 1 room} other{Leave space and {count} rooms}}'**
  String spaceLeaveWithRooms(int count);

  /// No description provided for @spaceLeaveAlsoLeaveRooms.
  ///
  /// In en, this message translates to:
  /// **'Also leave these rooms:'**
  String get spaceLeaveAlsoLeaveRooms;

  /// No description provided for @spaceLeavePreviewFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load the rooms of this space'**
  String get spaceLeavePreviewFailed;

  /// No description provided for @spaceLeaveFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not leave the space'**
  String get spaceLeaveFailed;

  /// No description provided for @spaceSelectAll.
  ///
  /// In en, this message translates to:
  /// **'Select all'**
  String get spaceSelectAll;

  /// No description provided for @spaceDeselectAll.
  ///
  /// In en, this message translates to:
  /// **'Deselect all'**
  String get spaceDeselectAll;

  /// No description provided for @spaceLastAdmin.
  ///
  /// In en, this message translates to:
  /// **'You\'re the only admin'**
  String get spaceLastAdmin;

  /// No description provided for @spaceAskedToJoin.
  ///
  /// In en, this message translates to:
  /// **'Asked to join {roomName}'**
  String spaceAskedToJoin(String roomName);

  /// No description provided for @spaceJoinRoomFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not join {roomName}'**
  String spaceJoinRoomFailed(String roomName);

  /// No description provided for @spaceLeft.
  ///
  /// In en, this message translates to:
  /// **'Left {spaceName}'**
  String spaceLeft(String spaceName);

  /// No description provided for @spaceInfo.
  ///
  /// In en, this message translates to:
  /// **'Space info'**
  String get spaceInfo;

  /// No description provided for @spaceNoRooms.
  ///
  /// In en, this message translates to:
  /// **'This space has no rooms yet'**
  String get spaceNoRooms;

  /// No description provided for @spacesSettingsTooltip.
  ///
  /// In en, this message translates to:
  /// **'Settings'**
  String get spacesSettingsTooltip;

  /// No description provided for @spacesInvites.
  ///
  /// In en, this message translates to:
  /// **'Invites'**
  String get spacesInvites;

  /// No description provided for @spacesYourSpaces.
  ///
  /// In en, this message translates to:
  /// **'Your spaces'**
  String get spacesYourSpaces;

  /// No description provided for @spacesInvitedYou.
  ///
  /// In en, this message translates to:
  /// **'Invited you to join this space'**
  String get spacesInvitedYou;

  /// No description provided for @spacesEmptyTitle.
  ///
  /// In en, this message translates to:
  /// **'No spaces yet'**
  String get spacesEmptyTitle;

  /// No description provided for @spacesEmptyMessage.
  ///
  /// In en, this message translates to:
  /// **'Spaces group rooms and people. Spaces you join or are invited to appear here.'**
  String get spacesEmptyMessage;

  /// No description provided for @discoverTitle.
  ///
  /// In en, this message translates to:
  /// **'Discover'**
  String get discoverTitle;

  /// Hint of the field choosing which server's room directory to browse.
  ///
  /// In en, this message translates to:
  /// **'e.g. matrix.org'**
  String get discoverServerHint;

  /// No description provided for @discoverCurrentServer.
  ///
  /// In en, this message translates to:
  /// **'Current server'**
  String get discoverCurrentServer;

  /// No description provided for @discoverJoin.
  ///
  /// In en, this message translates to:
  /// **'Join'**
  String get discoverJoin;

  /// No description provided for @directChatTitle.
  ///
  /// In en, this message translates to:
  /// **'New Direct Chat'**
  String get directChatTitle;

  /// No description provided for @directChatSearchHint.
  ///
  /// In en, this message translates to:
  /// **'@user:example.com or display name'**
  String get directChatSearchHint;

  /// No description provided for @directChatSearchPrompt.
  ///
  /// In en, this message translates to:
  /// **'Search by Matrix ID or display name to start a DM.'**
  String get directChatSearchPrompt;

  /// No description provided for @directChatNoUsersFound.
  ///
  /// In en, this message translates to:
  /// **'No users found.'**
  String get directChatNoUsersFound;

  /// No description provided for @newRoomNameRequired.
  ///
  /// In en, this message translates to:
  /// **'Room name is required'**
  String get newRoomNameRequired;

  /// No description provided for @newRoomCreateFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not create room'**
  String get newRoomCreateFailed;

  /// No description provided for @newDirectChatCreateFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not start chat'**
  String get newDirectChatCreateFailed;

  /// No description provided for @discoverJoinFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not join room'**
  String get discoverJoinFailed;

  /// No description provided for @newRoomTitle.
  ///
  /// In en, this message translates to:
  /// **'New Room'**
  String get newRoomTitle;

  /// No description provided for @newRoomName.
  ///
  /// In en, this message translates to:
  /// **'Room Name'**
  String get newRoomName;

  /// No description provided for @newRoomAddress.
  ///
  /// In en, this message translates to:
  /// **'Room Address'**
  String get newRoomAddress;

  /// No description provided for @newRoomAddressHint.
  ///
  /// In en, this message translates to:
  /// **'local-part or #local-part:server'**
  String get newRoomAddressHint;

  /// No description provided for @newRoomDescription.
  ///
  /// In en, this message translates to:
  /// **'Room Description'**
  String get newRoomDescription;

  /// No description provided for @newRoomPublish.
  ///
  /// In en, this message translates to:
  /// **'Publish in room directory'**
  String get newRoomPublish;

  /// No description provided for @newRoomPublishSubtitle.
  ///
  /// In en, this message translates to:
  /// **'Lets people find the room in the directory'**
  String get newRoomPublishSubtitle;

  /// No description provided for @newRoomEncrypt.
  ///
  /// In en, this message translates to:
  /// **'Encrypt messages'**
  String get newRoomEncrypt;

  /// No description provided for @newRoomEncryptSubtitle.
  ///
  /// In en, this message translates to:
  /// **'Encryption cannot usually be disabled after room creation.'**
  String get newRoomEncryptSubtitle;

  /// No description provided for @newRoomCreating.
  ///
  /// In en, this message translates to:
  /// **'Creating…'**
  String get newRoomCreating;

  /// No description provided for @newRoomCreate.
  ///
  /// In en, this message translates to:
  /// **'Create Room'**
  String get newRoomCreate;

  /// No description provided for @newRoomInviteUsers.
  ///
  /// In en, this message translates to:
  /// **'Invite users'**
  String get newRoomInviteUsers;

  /// No description provided for @newRoomSearchInvitee.
  ///
  /// In en, this message translates to:
  /// **'Search user to invite'**
  String get newRoomSearchInvitee;

  /// No description provided for @loginSubtitle.
  ///
  /// In en, this message translates to:
  /// **'Sign in to your Matrix account'**
  String get loginSubtitle;

  /// Separates the password form from the single sign-on option.
  ///
  /// In en, this message translates to:
  /// **'or'**
  String get loginOr;

  /// No description provided for @loginServerLabel.
  ///
  /// In en, this message translates to:
  /// **'Server Name or URL'**
  String get loginServerLabel;

  /// No description provided for @loginServerRequired.
  ///
  /// In en, this message translates to:
  /// **'Please enter a server name or URL'**
  String get loginServerRequired;

  /// No description provided for @loginContinue.
  ///
  /// In en, this message translates to:
  /// **'Continue'**
  String get loginContinue;

  /// No description provided for @loginSignIn.
  ///
  /// In en, this message translates to:
  /// **'Sign In'**
  String get loginSignIn;

  /// No description provided for @loginServer.
  ///
  /// In en, this message translates to:
  /// **'Server'**
  String get loginServer;

  /// No description provided for @loginNoMethodsTitle.
  ///
  /// In en, this message translates to:
  /// **'No supported login methods found'**
  String get loginNoMethodsTitle;

  /// No description provided for @loginNoMethodsMessage.
  ///
  /// In en, this message translates to:
  /// **'This server does not support password or single sign-on login.'**
  String get loginNoMethodsMessage;

  /// Heading of the password login form.
  ///
  /// In en, this message translates to:
  /// **'Password'**
  String get loginPasswordSection;

  /// No description provided for @loginUsername.
  ///
  /// In en, this message translates to:
  /// **'Username'**
  String get loginUsername;

  /// No description provided for @loginUsernameRequired.
  ///
  /// In en, this message translates to:
  /// **'Please enter your username'**
  String get loginUsernameRequired;

  /// No description provided for @loginPassword.
  ///
  /// In en, this message translates to:
  /// **'Password'**
  String get loginPassword;

  /// No description provided for @loginPasswordRequired.
  ///
  /// In en, this message translates to:
  /// **'Please enter your password'**
  String get loginPasswordRequired;

  /// No description provided for @loginShowPassword.
  ///
  /// In en, this message translates to:
  /// **'Show password'**
  String get loginShowPassword;

  /// No description provided for @loginHidePassword.
  ///
  /// In en, this message translates to:
  /// **'Hide password'**
  String get loginHidePassword;

  /// No description provided for @loginFailed.
  ///
  /// In en, this message translates to:
  /// **'Login failed'**
  String get loginFailed;

  /// No description provided for @loginServerUnreachable.
  ///
  /// In en, this message translates to:
  /// **'Could not connect to this server'**
  String get loginServerUnreachable;

  /// No description provided for @loginInsecureTitle.
  ///
  /// In en, this message translates to:
  /// **'Connection without encryption'**
  String get loginInsecureTitle;

  /// Asked before signing in to a homeserver at a plain HTTP address that is not on this device.
  ///
  /// In en, this message translates to:
  /// **'{homeserver} doesn\'t use HTTPS. Your password and everything else this app sends to the server travel unencrypted, and others on the network could read or change them.\n\nOnly continue if you trust this network and the server.'**
  String loginInsecurePlaintext(String homeserver);

  /// Asked before signing in when a server name found over HTTPS points to a homeserver at a plain HTTP address.
  ///
  /// In en, this message translates to:
  /// **'{server} was looked up over HTTPS, but it names {homeserver} as its homeserver, which doesn\'t use HTTPS. Your password and everything else this app sends to the server would travel unencrypted, and others on the network could read or change them.\n\nOnly continue if you trust this network and the server.'**
  String loginInsecureDowngraded(String server, String homeserver);

  /// No description provided for @loginInsecureContinue.
  ///
  /// In en, this message translates to:
  /// **'Continue without encryption'**
  String get loginInsecureContinue;

  /// No description provided for @loginIncorrectCredentials.
  ///
  /// In en, this message translates to:
  /// **'Incorrect username or password'**
  String get loginIncorrectCredentials;

  /// No description provided for @loginBrowserSuccessTitle.
  ///
  /// In en, this message translates to:
  /// **'Signed in'**
  String get loginBrowserSuccessTitle;

  /// No description provided for @loginBrowserSuccessMessage.
  ///
  /// In en, this message translates to:
  /// **'You can close this tab and return to Meteor.'**
  String get loginBrowserSuccessMessage;

  /// No description provided for @loginBrowserFailureTitle.
  ///
  /// In en, this message translates to:
  /// **'Sign-in failed'**
  String get loginBrowserFailureTitle;

  /// No description provided for @loginBrowserFailureMessage.
  ///
  /// In en, this message translates to:
  /// **'You can close this tab and try again in Meteor.'**
  String get loginBrowserFailureMessage;

  /// No description provided for @loginServerRefused.
  ///
  /// In en, this message translates to:
  /// **'The server refused this sign-in. Contact its administrator if this keeps happening.'**
  String get loginServerRefused;

  /// No description provided for @loginSlidingSyncUnsupported.
  ///
  /// In en, this message translates to:
  /// **'This server doesn\'t support sliding sync, which Meteor requires. Ask the server admin to enable it, or use another server.'**
  String get loginSlidingSyncUnsupported;

  /// No description provided for @loginBrowserLaunchFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not open browser for OAuth login'**
  String get loginBrowserLaunchFailed;

  /// No description provided for @loginSsoSection.
  ///
  /// In en, this message translates to:
  /// **'Single Sign-On'**
  String get loginSsoSection;

  /// Separator between the names of the identity providers.
  ///
  /// In en, this message translates to:
  /// **', '**
  String get loginListSeparator;

  /// No description provided for @loginWaitingForBrowser.
  ///
  /// In en, this message translates to:
  /// **'Waiting for browser…'**
  String get loginWaitingForBrowser;

  /// Name of the Android notification channel of the notice shown while the app waits for a sign-in page in the browser.
  ///
  /// In en, this message translates to:
  /// **'Sign-in'**
  String get loginNotificationChannel;

  /// No description provided for @loginFinishing.
  ///
  /// In en, this message translates to:
  /// **'Finishing sign-in…'**
  String get loginFinishing;

  /// No description provided for @loginContinueWithSso.
  ///
  /// In en, this message translates to:
  /// **'Continue with Single Sign-On'**
  String get loginContinueWithSso;

  /// Button on the login page that opens the server's registration in the browser, and the title of that page on mobile.
  ///
  /// In en, this message translates to:
  /// **'Create account'**
  String get loginCreateAccount;

  /// No description provided for @loginContinueWithProvider.
  ///
  /// In en, this message translates to:
  /// **'Continue with {provider}'**
  String loginContinueWithProvider(String provider);

  /// No description provided for @loginCompleteInBrowser.
  ///
  /// In en, this message translates to:
  /// **'Complete the login in your browser, then return to Meteor.'**
  String get loginCompleteInBrowser;

  /// Notification text when a message has no previewable content.
  ///
  /// In en, this message translates to:
  /// **'New message'**
  String get notificationNewMessage;

  /// Notification text of a message that mentions the user.
  ///
  /// In en, this message translates to:
  /// **'@ {body}'**
  String notificationMentionBody(String body);

  /// Notification text naming the sender in a group room.
  ///
  /// In en, this message translates to:
  /// **'{sender}: {message}'**
  String notificationSenderBody(String sender, String message);

  /// Notification text when the pushed message could not be loaded.
  ///
  /// In en, this message translates to:
  /// **'You have a new message'**
  String get notificationGenericBody;

  /// Name of the Android notification channel for chat messages.
  ///
  /// In en, this message translates to:
  /// **'Messages'**
  String get notificationChannelName;

  /// Description of the Android notification channel for chat messages.
  ///
  /// In en, this message translates to:
  /// **'New chat messages'**
  String get notificationChannelDescription;

  /// No description provided for @notificationReplyAction.
  ///
  /// In en, this message translates to:
  /// **'Reply'**
  String get notificationReplyAction;

  /// No description provided for @notificationReplyHint.
  ///
  /// In en, this message translates to:
  /// **'Write a reply'**
  String get notificationReplyHint;

  /// No description provided for @notificationMarkReadAction.
  ///
  /// In en, this message translates to:
  /// **'Mark as read'**
  String get notificationMarkReadAction;

  /// No description provided for @notificationYou.
  ///
  /// In en, this message translates to:
  /// **'You'**
  String get notificationYou;

  /// No description provided for @notificationReplyNotSent.
  ///
  /// In en, this message translates to:
  /// **'Not sent yet, open the chat to check: {text}'**
  String notificationReplyNotSent(String text);

  /// Default action of a desktop notification, opening its room.
  ///
  /// In en, this message translates to:
  /// **'Open'**
  String get notificationOpenAction;

  /// What the number on the app's taskbar icon means, read out by screen readers.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 unread message} other{{count} unread messages}}'**
  String appBadgeDescription(int count);

  /// Title of the sheet listing who has read a message.
  ///
  /// In en, this message translates to:
  /// **'Read by {count}'**
  String messageReadBy(int count);

  /// No description provided for @messageAddedToStickers.
  ///
  /// In en, this message translates to:
  /// **'Added to your stickers'**
  String get messageAddedToStickers;

  /// No description provided for @messageAddToStickersFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not add to your stickers'**
  String get messageAddToStickersFailed;

  /// No description provided for @messageCopied.
  ///
  /// In en, this message translates to:
  /// **'Message copied'**
  String get messageCopied;

  /// No description provided for @messageActionCopyLink.
  ///
  /// In en, this message translates to:
  /// **'Copy link'**
  String get messageActionCopyLink;

  /// No description provided for @permalinkCopied.
  ///
  /// In en, this message translates to:
  /// **'Link copied'**
  String get permalinkCopied;

  /// No description provided for @permalinkCopyFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not copy the link'**
  String get permalinkCopyFailed;

  /// No description provided for @messageActionReply.
  ///
  /// In en, this message translates to:
  /// **'Reply'**
  String get messageActionReply;

  /// No description provided for @messageActionReplyInThread.
  ///
  /// In en, this message translates to:
  /// **'Reply in thread'**
  String get messageActionReplyInThread;

  /// Context menu action in a group chat that opens the direct chat with the sender and quotes the message there.
  ///
  /// In en, this message translates to:
  /// **'Reply privately'**
  String get messageActionReplyPrivately;

  /// First line of the quote a private reply starts with; links to the quoted message.
  ///
  /// In en, this message translates to:
  /// **'{sender} wrote in {room}:'**
  String messagePrivateReplyQuoteHeader(String sender, String room);

  /// Context menu action that saves an image message's picture.
  ///
  /// In en, this message translates to:
  /// **'Save'**
  String get messageActionSaveImage;

  /// No description provided for @messageActionCopyImage.
  ///
  /// In en, this message translates to:
  /// **'Copy image'**
  String get messageActionCopyImage;

  /// No description provided for @messageImageCopyFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not copy the image'**
  String get messageImageCopyFailed;

  /// No description provided for @messageActionCopy.
  ///
  /// In en, this message translates to:
  /// **'Copy'**
  String get messageActionCopy;

  /// No description provided for @messageActionSelectText.
  ///
  /// In en, this message translates to:
  /// **'Select text'**
  String get messageActionSelectText;

  /// No description provided for @messageActionForward.
  ///
  /// In en, this message translates to:
  /// **'Forward'**
  String get messageActionForward;

  /// Context menu action that enters multi-message selection mode.
  ///
  /// In en, this message translates to:
  /// **'Select'**
  String get messageActionSelect;

  /// No description provided for @messageActionPin.
  ///
  /// In en, this message translates to:
  /// **'Pin'**
  String get messageActionPin;

  /// No description provided for @messageActionUnpin.
  ///
  /// In en, this message translates to:
  /// **'Unpin'**
  String get messageActionUnpin;

  /// No description provided for @messageActionAddToStickers.
  ///
  /// In en, this message translates to:
  /// **'Add to my stickers'**
  String get messageActionAddToStickers;

  /// No description provided for @messageActionTranscribe.
  ///
  /// In en, this message translates to:
  /// **'Transcribe audio'**
  String get messageActionTranscribe;

  /// Message context menu row that reveals the less frequent actions.
  ///
  /// In en, this message translates to:
  /// **'More'**
  String get messageActionMore;

  /// No description provided for @messageActionReport.
  ///
  /// In en, this message translates to:
  /// **'Report'**
  String get messageActionReport;

  /// No description provided for @messageActionDelete.
  ///
  /// In en, this message translates to:
  /// **'Delete'**
  String get messageActionDelete;

  /// No description provided for @messageReportTitle.
  ///
  /// In en, this message translates to:
  /// **'Report message?'**
  String get messageReportTitle;

  /// No description provided for @messageReportExplanation.
  ///
  /// In en, this message translates to:
  /// **'This sends the message and your reason to your homeserver administrators.'**
  String get messageReportExplanation;

  /// No description provided for @messageReportReasonLabel.
  ///
  /// In en, this message translates to:
  /// **'Reason (optional)'**
  String get messageReportReasonLabel;

  /// No description provided for @messageReportReasonHint.
  ///
  /// In en, this message translates to:
  /// **'Describe why this message is inappropriate'**
  String get messageReportReasonHint;

  /// No description provided for @messageReportConfirm.
  ///
  /// In en, this message translates to:
  /// **'Report'**
  String get messageReportConfirm;

  /// No description provided for @messageReported.
  ///
  /// In en, this message translates to:
  /// **'Message reported'**
  String get messageReported;

  /// No description provided for @messageReportFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not report message'**
  String get messageReportFailed;

  /// No description provided for @roomReportTitle.
  ///
  /// In en, this message translates to:
  /// **'Report {roomName}?'**
  String roomReportTitle(String roomName);

  /// No description provided for @roomReportExplanation.
  ///
  /// In en, this message translates to:
  /// **'This sends the room and your reason to your homeserver administrators.'**
  String get roomReportExplanation;

  /// No description provided for @roomReportReasonHint.
  ///
  /// In en, this message translates to:
  /// **'Describe why this room is inappropriate'**
  String get roomReportReasonHint;

  /// No description provided for @roomReportAlsoLeave.
  ///
  /// In en, this message translates to:
  /// **'Also leave the room'**
  String get roomReportAlsoLeave;

  /// No description provided for @roomReport.
  ///
  /// In en, this message translates to:
  /// **'Report room'**
  String get roomReport;

  /// No description provided for @roomReported.
  ///
  /// In en, this message translates to:
  /// **'Room reported'**
  String get roomReported;

  /// No description provided for @roomReportFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not report the room'**
  String get roomReportFailed;

  /// No description provided for @messageResendFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not resend message'**
  String get messageResendFailed;

  /// No description provided for @messageDiscardFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not discard message'**
  String get messageDiscardFailed;

  /// No description provided for @messageDeleteFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not delete message'**
  String get messageDeleteFailed;

  /// No description provided for @messagePinFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not pin message'**
  String get messagePinFailed;

  /// No description provided for @messageUnpinFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not unpin message'**
  String get messageUnpinFailed;

  /// No description provided for @messageCopyEntire.
  ///
  /// In en, this message translates to:
  /// **'Copy entire message'**
  String get messageCopyEntire;

  /// No description provided for @messageSelectTextHint.
  ///
  /// In en, this message translates to:
  /// **'Long press a word, then drag the handles.'**
  String get messageSelectTextHint;

  /// No description provided for @messagePollEnd.
  ///
  /// In en, this message translates to:
  /// **'End poll'**
  String get messagePollEnd;

  /// No description provided for @messagePollVotes.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 vote} other{{count} votes}}'**
  String messagePollVotes(int count);

  /// Status of a closed poll; votes is the localized vote count.
  ///
  /// In en, this message translates to:
  /// **'Poll ended · {votes}'**
  String messagePollEnded(String votes);

  /// No description provided for @messagePollResultsHidden.
  ///
  /// In en, this message translates to:
  /// **'Results hidden until poll ends'**
  String get messagePollResultsHidden;

  /// No description provided for @messageMoreEmojis.
  ///
  /// In en, this message translates to:
  /// **'More emojis'**
  String get messageMoreEmojis;

  /// No description provided for @messageReactWithEmoji.
  ///
  /// In en, this message translates to:
  /// **'React with emoji'**
  String get messageReactWithEmoji;

  /// Tab of custom emoji from image packs in the reaction picker.
  ///
  /// In en, this message translates to:
  /// **'Custom'**
  String get messageCustomEmojiTab;

  /// No description provided for @messageSending.
  ///
  /// In en, this message translates to:
  /// **'Sending'**
  String get messageSending;

  /// No description provided for @messageNotDeliveredShowOptions.
  ///
  /// In en, this message translates to:
  /// **'Not delivered. Show options.'**
  String get messageNotDeliveredShowOptions;

  /// No description provided for @messageWaitingToSendShowOptions.
  ///
  /// In en, this message translates to:
  /// **'Waiting to send. Show options.'**
  String get messageWaitingToSendShowOptions;

  /// No description provided for @messageNotDeliveredTapToRetry.
  ///
  /// In en, this message translates to:
  /// **'Not delivered · Tap to retry'**
  String get messageNotDeliveredTapToRetry;

  /// No description provided for @messageHeldBackIdentityChanged.
  ///
  /// In en, this message translates to:
  /// **'Not sent: {name}\'s identity has changed'**
  String messageHeldBackIdentityChanged(String name);

  /// No description provided for @messageHeldBackIdentitiesChanged.
  ///
  /// In en, this message translates to:
  /// **'Not sent: {count} members\' identities have changed'**
  String messageHeldBackIdentitiesChanged(int count);

  /// No description provided for @messageHeldBackIdentityChangedHint.
  ///
  /// In en, this message translates to:
  /// **'You had verified them, and their new identity gets no keys from you. Once you verify them again or withdraw your verification on their profile, you can send it again.'**
  String get messageHeldBackIdentityChangedHint;

  /// Drops an edit or other change of a message that failed to send; the message stays as it was.
  ///
  /// In en, this message translates to:
  /// **'Discard change'**
  String get unsentChangeDiscard;

  /// No description provided for @messageHeldBackReview.
  ///
  /// In en, this message translates to:
  /// **'Review {name}'**
  String messageHeldBackReview(String name);

  /// No description provided for @messageDeleteTitle.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{Delete message?} other{Delete {count} messages?}}'**
  String messageDeleteTitle(int count);

  /// No description provided for @messageDeleteExplanation.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{The message will be removed for everyone in this room. This cannot be undone.} other{These messages will be removed for everyone in this room. This cannot be undone.}}'**
  String messageDeleteExplanation(int count);

  /// Accessibility label of the read receipt avatars under a message.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{Read. Show readers.} other{{count} read. Show readers.}}'**
  String messageReadIndicator(int count);

  /// When the other member of a direct chat read the user's message; time is a clock time, preceded by a date unless it is today.
  ///
  /// In en, this message translates to:
  /// **'Read at {time}'**
  String messageReadAt(String time);

  /// The other member of a direct chat read the user's message, but their receipt carries no time.
  ///
  /// In en, this message translates to:
  /// **'Read'**
  String get messageReadNoTime;

  /// Accessibility label of the read receipt avatar under a message in a direct chat; status is messageReadAt or messageReadNoTime.
  ///
  /// In en, this message translates to:
  /// **'{status}. Show reader.'**
  String messageReadDirectIndicator(String status);

  /// No description provided for @messagePinned.
  ///
  /// In en, this message translates to:
  /// **'Pinned'**
  String get messagePinned;

  /// No description provided for @messageEdited.
  ///
  /// In en, this message translates to:
  /// **'Edited'**
  String get messageEdited;

  /// No description provided for @messageEditedShowHistory.
  ///
  /// In en, this message translates to:
  /// **'Edited. Show edit history'**
  String get messageEditedShowHistory;

  /// No description provided for @messageEditHistory.
  ///
  /// In en, this message translates to:
  /// **'Edit history'**
  String get messageEditHistory;

  /// No description provided for @messageEditHistoryLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load the edit history'**
  String get messageEditHistoryLoadFailed;

  /// No description provided for @messageVersionOriginal.
  ///
  /// In en, this message translates to:
  /// **'Original'**
  String get messageVersionOriginal;

  /// Stands in for a version of a media message that had no caption.
  ///
  /// In en, this message translates to:
  /// **'No text'**
  String get messageVersionNoText;

  /// Marks the newest version of a message in its edit history, the one the chat shows.
  ///
  /// In en, this message translates to:
  /// **'Current'**
  String get messageVersionCurrent;

  /// Shown in a reply preview when the replied-to sender is unknown.
  ///
  /// In en, this message translates to:
  /// **'Original message'**
  String get messageOriginal;

  /// No description provided for @messageNotLoaded.
  ///
  /// In en, this message translates to:
  /// **'Message not loaded'**
  String get messageNotLoaded;

  /// Shown in a reply preview while the replied-to message is being fetched.
  ///
  /// In en, this message translates to:
  /// **'Loading message…'**
  String get messageReplyLoading;

  /// Shown in a reply preview when the replied-to message cannot be fetched, e.g. it was deleted or is not visible to the user.
  ///
  /// In en, this message translates to:
  /// **'Message unavailable'**
  String get messageReplyUnavailable;

  /// No description provided for @messageJumpToReplied.
  ///
  /// In en, this message translates to:
  /// **'Jump to replied message'**
  String get messageJumpToReplied;

  /// No description provided for @transcriptionUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Transcription unavailable'**
  String get transcriptionUnavailable;

  /// No description provided for @transcriptionTitle.
  ///
  /// In en, this message translates to:
  /// **'Transcript'**
  String get transcriptionTitle;

  /// No description provided for @audioUnableToLoad.
  ///
  /// In en, this message translates to:
  /// **'Unable to load'**
  String get audioUnableToLoad;

  /// No description provided for @audioLoading.
  ///
  /// In en, this message translates to:
  /// **'Loading audio…'**
  String get audioLoading;

  /// Accessibility label of a sender avatar.
  ///
  /// In en, this message translates to:
  /// **'Open {name} profile'**
  String messageOpenProfileOf(String name);

  /// No description provided for @messageAvatarProfile.
  ///
  /// In en, this message translates to:
  /// **'Profile'**
  String get messageAvatarProfile;

  /// No description provided for @messageAvatarMention.
  ///
  /// In en, this message translates to:
  /// **'Mention'**
  String get messageAvatarMention;

  /// No description provided for @messageFileSendFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not send file'**
  String get messageFileSendFailed;

  /// No description provided for @messageFileEmpty.
  ///
  /// In en, this message translates to:
  /// **'Empty files cannot be sent'**
  String get messageFileEmpty;

  /// No description provided for @messageFileReplyingTo.
  ///
  /// In en, this message translates to:
  /// **'Replying to {name}'**
  String messageFileReplyingTo(String name);

  /// No description provided for @messageFileSend.
  ///
  /// In en, this message translates to:
  /// **'Send'**
  String get messageFileSend;

  /// No description provided for @messageFileSaveFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not save file'**
  String get messageFileSaveFailed;

  /// No description provided for @messageFileChooseLocationFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not choose a save location'**
  String get messageFileChooseLocationFailed;

  /// No description provided for @messageFileChoosingLocation.
  ///
  /// In en, this message translates to:
  /// **'Choosing save location…'**
  String get messageFileChoosingLocation;

  /// Accessibility label of a file attachment.
  ///
  /// In en, this message translates to:
  /// **'Download {fileName}'**
  String messageFileDownload(String fileName);

  /// File type label built from the uppercase file extension, e.g. "PDF file".
  ///
  /// In en, this message translates to:
  /// **'{extension} file'**
  String messageFileTypeByExtension(String extension);

  /// No description provided for @messageFileTypeText.
  ///
  /// In en, this message translates to:
  /// **'Text file'**
  String get messageFileTypeText;

  /// No description provided for @messageFileTypeAudio.
  ///
  /// In en, this message translates to:
  /// **'Audio file'**
  String get messageFileTypeAudio;

  /// No description provided for @messageFileTypeVideo.
  ///
  /// In en, this message translates to:
  /// **'Video file'**
  String get messageFileTypeVideo;

  /// No description provided for @messageFileTypeImage.
  ///
  /// In en, this message translates to:
  /// **'Image file'**
  String get messageFileTypeImage;

  /// No description provided for @messageFileTypeGeneric.
  ///
  /// In en, this message translates to:
  /// **'File'**
  String get messageFileTypeGeneric;

  /// No description provided for @imageEditorDiscardTitle.
  ///
  /// In en, this message translates to:
  /// **'Discard edits?'**
  String get imageEditorDiscardTitle;

  /// No description provided for @imageEditorDiscardMessage.
  ///
  /// In en, this message translates to:
  /// **'Your changes will be lost if you leave.'**
  String get imageEditorDiscardMessage;

  /// No description provided for @imageEditorStay.
  ///
  /// In en, this message translates to:
  /// **'Stay'**
  String get imageEditorStay;

  /// No description provided for @imageEditorExit.
  ///
  /// In en, this message translates to:
  /// **'Exit'**
  String get imageEditorExit;

  /// No description provided for @imageEditorExportFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not export image'**
  String get imageEditorExportFailed;

  /// No description provided for @imageEditorRestoreFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not restore edit history'**
  String get imageEditorRestoreFailed;

  /// No description provided for @imageEditorEditFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not edit image'**
  String get imageEditorEditFailed;

  /// No description provided for @imageEditorCropFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not crop image'**
  String get imageEditorCropFailed;

  /// No description provided for @imageEditorBack.
  ///
  /// In en, this message translates to:
  /// **'Back'**
  String get imageEditorBack;

  /// No description provided for @imageEditorMoveCanvas.
  ///
  /// In en, this message translates to:
  /// **'Move canvas'**
  String get imageEditorMoveCanvas;

  /// No description provided for @imageEditorDoodle.
  ///
  /// In en, this message translates to:
  /// **'Doodle'**
  String get imageEditorDoodle;

  /// No description provided for @imageEditorCrop.
  ///
  /// In en, this message translates to:
  /// **'Crop'**
  String get imageEditorCrop;

  /// No description provided for @imageEditorApplyCrop.
  ///
  /// In en, this message translates to:
  /// **'Apply crop'**
  String get imageEditorApplyCrop;

  /// No description provided for @imageEditorUndo.
  ///
  /// In en, this message translates to:
  /// **'Undo'**
  String get imageEditorUndo;

  /// No description provided for @imageEditorRedo.
  ///
  /// In en, this message translates to:
  /// **'Redo'**
  String get imageEditorRedo;

  /// No description provided for @imageEditorRotateRight.
  ///
  /// In en, this message translates to:
  /// **'Rotate right'**
  String get imageEditorRotateRight;

  /// No description provided for @imageEditorFlipHorizontal.
  ///
  /// In en, this message translates to:
  /// **'Flip horizontal'**
  String get imageEditorFlipHorizontal;

  /// No description provided for @imageEditorFlipVertical.
  ///
  /// In en, this message translates to:
  /// **'Flip vertical'**
  String get imageEditorFlipVertical;

  /// No description provided for @imageEditorZoomOut.
  ///
  /// In en, this message translates to:
  /// **'Zoom out'**
  String get imageEditorZoomOut;

  /// No description provided for @imageEditorFitToViewport.
  ///
  /// In en, this message translates to:
  /// **'Fit to viewport'**
  String get imageEditorFitToViewport;

  /// No description provided for @imageEditorZoomIn.
  ///
  /// In en, this message translates to:
  /// **'Zoom in'**
  String get imageEditorZoomIn;

  /// No description provided for @imageEditorDoodleColor.
  ///
  /// In en, this message translates to:
  /// **'Doodle color'**
  String get imageEditorDoodleColor;

  /// No description provided for @imageEditorMosaic.
  ///
  /// In en, this message translates to:
  /// **'Mosaic'**
  String get imageEditorMosaic;

  /// No description provided for @imageEditorMosaicBrushSize.
  ///
  /// In en, this message translates to:
  /// **'Brush size'**
  String get imageEditorMosaicBrushSize;

  /// No description provided for @imagePackUnsupportedFormat.
  ///
  /// In en, this message translates to:
  /// **'This image format is not supported'**
  String get imagePackUnsupportedFormat;

  /// No description provided for @imagePackLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load stickers and emoji'**
  String get imagePackLoadFailed;

  /// No description provided for @imagePackUpdateFailed.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t update your pack'**
  String get imagePackUpdateFailed;

  /// Title of the dialog removing an image from the personal pack.
  ///
  /// In en, this message translates to:
  /// **'Remove :{shortcode}:?'**
  String imagePackRemoveTitle(String shortcode);

  /// No description provided for @imagePackRemoveMessage.
  ///
  /// In en, this message translates to:
  /// **'It will no longer appear in your stickers and emoji. Messages that already use it are not affected.'**
  String get imagePackRemoveMessage;

  /// No description provided for @imagePackStickers.
  ///
  /// In en, this message translates to:
  /// **'Stickers'**
  String get imagePackStickers;

  /// No description provided for @imagePackEmoji.
  ///
  /// In en, this message translates to:
  /// **'Emoji'**
  String get imagePackEmoji;

  /// No description provided for @imagePackSticker.
  ///
  /// In en, this message translates to:
  /// **'Sticker'**
  String get imagePackSticker;

  /// No description provided for @imagePackDismiss.
  ///
  /// In en, this message translates to:
  /// **'Dismiss'**
  String get imagePackDismiss;

  /// No description provided for @imagePackSourceUser.
  ///
  /// In en, this message translates to:
  /// **'Your personal pack · long-press to remove'**
  String get imagePackSourceUser;

  /// No description provided for @imagePackSourceRoom.
  ///
  /// In en, this message translates to:
  /// **'Room pack'**
  String get imagePackSourceRoom;

  /// No description provided for @imagePackSourceGlobal.
  ///
  /// In en, this message translates to:
  /// **'Room pack enabled in all rooms'**
  String get imagePackSourceGlobal;

  /// Label of the switch enabling a room image pack in every room.
  ///
  /// In en, this message translates to:
  /// **'All rooms'**
  String get imagePackAllRooms;

  /// No description provided for @imagePackAddToMyPack.
  ///
  /// In en, this message translates to:
  /// **'Add to my pack'**
  String get imagePackAddToMyPack;

  /// No description provided for @imagePackEmptyTitle.
  ///
  /// In en, this message translates to:
  /// **'{kind, select, stickers{No stickers yet} other{No custom emoji yet}}'**
  String imagePackEmptyTitle(String kind);

  /// No description provided for @imagePackEmptyEditable.
  ///
  /// In en, this message translates to:
  /// **'Add images from your device, or long-press a sticker someone sent and choose \"Add to my stickers\". Room packs show up here too.'**
  String get imagePackEmptyEditable;

  /// No description provided for @imagePackEmptyReadOnly.
  ///
  /// In en, this message translates to:
  /// **'{kind, select, stickers{This pack has no stickers.} other{This pack has no custom emoji.}}'**
  String imagePackEmptyReadOnly(String kind);

  /// No description provided for @imagePackAddSticker.
  ///
  /// In en, this message translates to:
  /// **'Add sticker'**
  String get imagePackAddSticker;

  /// No description provided for @imagePackAddEmoji.
  ///
  /// In en, this message translates to:
  /// **'Add emoji'**
  String get imagePackAddEmoji;

  /// No description provided for @imagePackShortcode.
  ///
  /// In en, this message translates to:
  /// **'Shortcode'**
  String get imagePackShortcode;

  /// No description provided for @imagePackShortcodeHelper.
  ///
  /// In en, this message translates to:
  /// **'Type it between colons to use it as emoji'**
  String get imagePackShortcodeHelper;

  /// No description provided for @imagePackAdd.
  ///
  /// In en, this message translates to:
  /// **'Add'**
  String get imagePackAdd;

  /// No description provided for @imagePackSearchCustomEmoji.
  ///
  /// In en, this message translates to:
  /// **'Search custom emoji'**
  String get imagePackSearchCustomEmoji;

  /// Hint of the custom emoji search field; keep the ASCII colons.
  ///
  /// In en, this message translates to:
  /// **':shortcode:'**
  String get imagePackSearchHint;

  /// No description provided for @imagePackNoCustomEmoji.
  ///
  /// In en, this message translates to:
  /// **'No custom emoji yet. Image packs of this room, your own pack, and packs you enabled everywhere show up here.'**
  String get imagePackNoCustomEmoji;

  /// No description provided for @imagePackNoCustomEmojiMatch.
  ///
  /// In en, this message translates to:
  /// **'No custom emoji match \"{query}\".'**
  String imagePackNoCustomEmojiMatch(String query);

  /// No description provided for @transcriptionPreparing.
  ///
  /// In en, this message translates to:
  /// **'Preparing audio…'**
  String get transcriptionPreparing;

  /// No description provided for @transcriptionInProgress.
  ///
  /// In en, this message translates to:
  /// **'Transcribing with Apple Speech…'**
  String get transcriptionInProgress;

  /// No description provided for @transcriptionNoSpeech.
  ///
  /// In en, this message translates to:
  /// **'No speech was detected.'**
  String get transcriptionNoSpeech;

  /// No description provided for @transcriptionFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not transcribe this audio.'**
  String get transcriptionFailed;

  /// No description provided for @transcriptionAudioUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Audio could not be loaded.'**
  String get transcriptionAudioUnavailable;

  /// No description provided for @transcriptionAudioTimeout.
  ///
  /// In en, this message translates to:
  /// **'Audio took too long to load.'**
  String get transcriptionAudioTimeout;

  /// No description provided for @transcriptionPermissionDenied.
  ///
  /// In en, this message translates to:
  /// **'Speech recognition permission was denied.'**
  String get transcriptionPermissionDenied;

  /// No description provided for @transcriptionSpeechUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Speech recognition is not available right now.'**
  String get transcriptionSpeechUnavailable;

  /// No description provided for @transcriptionOnDeviceUnsupported.
  ///
  /// In en, this message translates to:
  /// **'This device doesn\'t support on-device transcription for this language.'**
  String get transcriptionOnDeviceUnsupported;

  /// No description provided for @transcriptionDictationDisabled.
  ///
  /// In en, this message translates to:
  /// **'Transcribing on this device needs Dictation, which is off in system settings. You can turn it on there.'**
  String get transcriptionDictationDisabled;

  /// No description provided for @transcriptionLanguageUnsupported.
  ///
  /// In en, this message translates to:
  /// **'Speech recognition doesn\'t support this language.'**
  String get transcriptionLanguageUnsupported;

  /// No description provided for @galleryImageStillLoading.
  ///
  /// In en, this message translates to:
  /// **'Image is still loading'**
  String get galleryImageStillLoading;

  /// No description provided for @galleryBack.
  ///
  /// In en, this message translates to:
  /// **'Back'**
  String get galleryBack;

  /// No description provided for @galleryShare.
  ///
  /// In en, this message translates to:
  /// **'Share'**
  String get galleryShare;

  /// Shown in the image gallery over an image whose original is too large to load, beside the button that saves it.
  ///
  /// In en, this message translates to:
  /// **'This image is too large to show here. Save it to open it in another app.'**
  String get galleryImageTooLarge;

  /// Accessibility label of hidden spoiler text.
  ///
  /// In en, this message translates to:
  /// **'Spoiler, tap to reveal'**
  String get spoilerTapToReveal;

  /// Accessibility label of hidden spoiler text.
  ///
  /// In en, this message translates to:
  /// **'Spoiler: {reason}, tap to reveal'**
  String spoilerWithReasonTapToReveal(String reason);

  /// No description provided for @spoilerImageTapToReveal.
  ///
  /// In en, this message translates to:
  /// **'Spoiler image, tap to reveal'**
  String get spoilerImageTapToReveal;

  /// No description provided for @spoilerImageWithReasonTapToReveal.
  ///
  /// In en, this message translates to:
  /// **'Spoiler image: {reason}, tap to reveal'**
  String spoilerImageWithReasonTapToReveal(String reason);

  /// Chip over a hidden spoiler image.
  ///
  /// In en, this message translates to:
  /// **'Spoiler'**
  String get spoilerLabel;

  /// No description provided for @spoilerLabelWithReason.
  ///
  /// In en, this message translates to:
  /// **'Spoiler: {reason}'**
  String spoilerLabelWithReason(String reason);

  /// Accessibility label of a table in a message.
  ///
  /// In en, this message translates to:
  /// **'Table with {rows, plural, =1{1 row} other{{rows} rows}} and {columns, plural, =1{1 column} other{{columns} columns}}'**
  String messageTableSemantics(int rows, int columns);

  /// Toggle label of a collapsible section in a message whose sender gave it no summary.
  ///
  /// In en, this message translates to:
  /// **'Details'**
  String get messageDetailsFallbackSummary;

  /// Names a custom image reaction that has no shortcode.
  ///
  /// In en, this message translates to:
  /// **'Custom emoji'**
  String get messageCustomEmoji;

  /// One-line preview of a sticker message.
  ///
  /// In en, this message translates to:
  /// **'Sticker'**
  String get messagePreviewSticker;

  /// One-line preview of an image message.
  ///
  /// In en, this message translates to:
  /// **'Image'**
  String get messagePreviewImage;

  /// One-line preview of a video message without a caption.
  ///
  /// In en, this message translates to:
  /// **'Video'**
  String get messagePreviewVideo;

  /// One-line preview of a sticker that has a description, usually an emoji.
  ///
  /// In en, this message translates to:
  /// **'{description} Sticker'**
  String messagePreviewStickerWithDescription(String description);

  /// No description provided for @messagePreviewVoiceMessage.
  ///
  /// In en, this message translates to:
  /// **'Voice message'**
  String get messagePreviewVoiceMessage;

  /// No description provided for @messagePreviewAudio.
  ///
  /// In en, this message translates to:
  /// **'Audio'**
  String get messagePreviewAudio;

  /// No description provided for @messagePreviewFile.
  ///
  /// In en, this message translates to:
  /// **'File: {fileName}'**
  String messagePreviewFile(String fileName);

  /// Stands in for the name of a file message without one.
  ///
  /// In en, this message translates to:
  /// **'Attachment'**
  String get messagePreviewAttachment;

  /// No description provided for @messagePreviewPoll.
  ///
  /// In en, this message translates to:
  /// **'Poll: {question}'**
  String messagePreviewPoll(String question);

  /// Room list preview in a one-to-one chat when the other person reacted to a message of the user.
  ///
  /// In en, this message translates to:
  /// **'Reacted with {reaction} to your message \"{message}\"'**
  String messagePreviewReaction(String reaction, String message);

  /// Room list preview when someone reacted to a message of the user.
  ///
  /// In en, this message translates to:
  /// **'{sender} reacted with {reaction} to your message \"{message}\"'**
  String messagePreviewReactionBy(
    String sender,
    String reaction,
    String message,
  );

  /// An emote (/me) message, written as an action of its sender, in the timeline, previews and notifications.
  ///
  /// In en, this message translates to:
  /// **'* {sender} {message}'**
  String messageEmote(String sender, String message);

  /// One-line preview of a message without text or attachment.
  ///
  /// In en, this message translates to:
  /// **'Message'**
  String get messagePreviewGeneric;

  /// Preview of a message that could not be decrypted.
  ///
  /// In en, this message translates to:
  /// **'Unable to decrypt message'**
  String get messagePreviewUnableToDecrypt;

  /// Notification preview of a message that is still encrypted.
  ///
  /// In en, this message translates to:
  /// **'Encrypted message'**
  String get messagePreviewEncrypted;

  /// Preview of a deleted message.
  ///
  /// In en, this message translates to:
  /// **'Message deleted'**
  String get messagePreviewDeleted;

  /// Shown in the timeline where the user deleted their own message.
  ///
  /// In en, this message translates to:
  /// **'You deleted a message'**
  String get messageDeletedByYou;

  /// Shown in the timeline where the user deleted someone else's message.
  ///
  /// In en, this message translates to:
  /// **'You deleted {sender}\'s message'**
  String messageDeletedOthersByYou(String sender);

  /// Shown in the timeline where someone deleted their own message.
  ///
  /// In en, this message translates to:
  /// **'{name} deleted a message'**
  String messageDeletedOwnBy(String name);

  /// Shown in the timeline where someone, usually a moderator, deleted another person's message.
  ///
  /// In en, this message translates to:
  /// **'{name} deleted {sender}\'s message'**
  String messageDeletedOthersBy(String name, String sender);

  /// A deleted message note followed by the reason the deleter gave.
  ///
  /// In en, this message translates to:
  /// **'{deletion}. Reason: {reason}'**
  String messageDeletedWithReason(String deletion, String reason);

  /// Chat header button that starts a voice call in the room.
  ///
  /// In en, this message translates to:
  /// **'Start voice call'**
  String get callStartVoice;

  /// Chat header button when someone is in the room's call already.
  ///
  /// In en, this message translates to:
  /// **'Join call'**
  String get callJoin;

  /// Chat header button and ongoing call bar: shows the call this device is in.
  ///
  /// In en, this message translates to:
  /// **'Return to call'**
  String get callReturn;

  /// No description provided for @callOpenSlotTitle.
  ///
  /// In en, this message translates to:
  /// **'Calls are off in this room'**
  String get callOpenSlotTitle;

  /// No description provided for @callOpenSlotBody.
  ///
  /// In en, this message translates to:
  /// **'Turn calls on so that every member can start and join them.'**
  String get callOpenSlotBody;

  /// Button for admins and moderators that opens a room for calls.
  ///
  /// In en, this message translates to:
  /// **'Turn on calls'**
  String get callOpenSlotAction;

  /// No description provided for @callOpenSlotFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not turn on calls'**
  String get callOpenSlotFailed;

  /// No description provided for @callUnavailableTitle.
  ///
  /// In en, this message translates to:
  /// **'Calls unavailable'**
  String get callUnavailableTitle;

  /// No description provided for @callNotOpened.
  ///
  /// In en, this message translates to:
  /// **'An admin has not turned on calls in this room yet.'**
  String get callNotOpened;

  /// No description provided for @callKeptOut.
  ///
  /// In en, this message translates to:
  /// **'Your role in this room does not allow joining calls.'**
  String get callKeptOut;

  /// No description provided for @callUnknownEncryption.
  ///
  /// In en, this message translates to:
  /// **'Calls in this room use an encryption Meteor does not support.'**
  String get callUnknownEncryption;

  /// No description provided for @callNoSfu.
  ///
  /// In en, this message translates to:
  /// **'Your homeserver does not offer calls.'**
  String get callNoSfu;

  /// No description provided for @callIncomingVoice.
  ///
  /// In en, this message translates to:
  /// **'Incoming voice call'**
  String get callIncomingVoice;

  /// No description provided for @callIncomingInRoom.
  ///
  /// In en, this message translates to:
  /// **'Call in {room}'**
  String callIncomingInRoom(String room);

  /// No description provided for @callAnswer.
  ///
  /// In en, this message translates to:
  /// **'Answer'**
  String get callAnswer;

  /// No description provided for @callDecline.
  ///
  /// In en, this message translates to:
  /// **'Decline'**
  String get callDecline;

  /// Name of the Android notification channel that rings for calls.
  ///
  /// In en, this message translates to:
  /// **'Incoming calls'**
  String get callChannelRinging;

  /// Name of the Android notification channel of the call this device is in.
  ///
  /// In en, this message translates to:
  /// **'Ongoing calls'**
  String get callChannelOngoing;

  /// Status of a call this device started while nobody else is in it.
  ///
  /// In en, this message translates to:
  /// **'Calling…'**
  String get callCalling;

  /// No description provided for @callWaiting.
  ///
  /// In en, this message translates to:
  /// **'Waiting for others…'**
  String get callWaiting;

  /// No description provided for @callConnecting.
  ///
  /// In en, this message translates to:
  /// **'Connecting…'**
  String get callConnecting;

  /// No description provided for @callReconnecting.
  ///
  /// In en, this message translates to:
  /// **'Reconnecting…'**
  String get callReconnecting;

  /// No description provided for @callEnded.
  ///
  /// In en, this message translates to:
  /// **'Call ended'**
  String get callEnded;

  /// No description provided for @callEndOthersLeft.
  ///
  /// In en, this message translates to:
  /// **'{name} hung up'**
  String callEndOthersLeft(String name);

  /// No description provided for @callEndRemovedElsewhere.
  ///
  /// In en, this message translates to:
  /// **'The call was ended on another device'**
  String get callEndRemovedElsewhere;

  /// No description provided for @callEndSlotClosed.
  ///
  /// In en, this message translates to:
  /// **'Calls were turned off in this room'**
  String get callEndSlotClosed;

  /// The one a call this device started rang declined it.
  ///
  /// In en, this message translates to:
  /// **'{name} declined'**
  String callEndDeclined(String name);

  /// Nobody answered the ring of a call this device started before it ran out.
  ///
  /// In en, this message translates to:
  /// **'No answer'**
  String get callEndUnanswered;

  /// The media server (SFU) of the call, which sees the user's IP address.
  ///
  /// In en, this message translates to:
  /// **'Connected via {host}'**
  String callSfu(String host);

  /// No description provided for @callSfuExplanation.
  ///
  /// In en, this message translates to:
  /// **'This server relays the call\'s audio and can see your IP address.'**
  String get callSfuExplanation;

  /// No description provided for @callMediaNotEncrypted.
  ///
  /// In en, this message translates to:
  /// **'Media is not encrypted'**
  String get callMediaNotEncrypted;

  /// No description provided for @callMediaNotEncryptedDetails.
  ///
  /// In en, this message translates to:
  /// **'This room is not encrypted, so the call\'s audio passes the server unencrypted.'**
  String get callMediaNotEncryptedDetails;

  /// No description provided for @callPeerUnverified.
  ///
  /// In en, this message translates to:
  /// **'The other device is not verified'**
  String get callPeerUnverified;

  /// No description provided for @callPeerUnverifiedDetails.
  ///
  /// In en, this message translates to:
  /// **'Its owner has not set up cross-signing, so nobody can vouch for it.'**
  String get callPeerUnverifiedDetails;

  /// No description provided for @callPeerUndecryptable.
  ///
  /// In en, this message translates to:
  /// **'Cannot decrypt {name}\'s audio'**
  String callPeerUndecryptable(String name);

  /// Shown next to the other person's name while their microphone is off.
  ///
  /// In en, this message translates to:
  /// **'Muted'**
  String get callPeerMuted;

  /// No description provided for @callMute.
  ///
  /// In en, this message translates to:
  /// **'Mute'**
  String get callMute;

  /// No description provided for @callUnmute.
  ///
  /// In en, this message translates to:
  /// **'Unmute'**
  String get callUnmute;

  /// No description provided for @callHangUp.
  ///
  /// In en, this message translates to:
  /// **'Hang up'**
  String get callHangUp;

  /// No description provided for @callAudioDevices.
  ///
  /// In en, this message translates to:
  /// **'Audio devices'**
  String get callAudioDevices;

  /// Section of the audio device menu listing where call audio plays.
  ///
  /// In en, this message translates to:
  /// **'Speaker'**
  String get callAudioOutput;

  /// No description provided for @callAudioInput.
  ///
  /// In en, this message translates to:
  /// **'Microphone'**
  String get callAudioInput;

  /// Entry of the call device menu that uses whatever speaker or microphone the system uses, also when that changes.
  ///
  /// In en, this message translates to:
  /// **'System default'**
  String get callSystemDevice;

  /// Shown in the call device menu when the system lists no device to play call audio on.
  ///
  /// In en, this message translates to:
  /// **'No speaker found'**
  String get callNoSpeaker;

  /// Shown in the call device menu when the system lists no microphone.
  ///
  /// In en, this message translates to:
  /// **'No microphone found'**
  String get callNoMicrophone;

  /// No description provided for @callMinimize.
  ///
  /// In en, this message translates to:
  /// **'Minimize call'**
  String get callMinimize;

  /// No description provided for @callRouteEarpiece.
  ///
  /// In en, this message translates to:
  /// **'Earpiece'**
  String get callRouteEarpiece;

  /// No description provided for @callRouteSpeaker.
  ///
  /// In en, this message translates to:
  /// **'Speaker'**
  String get callRouteSpeaker;

  /// Notice in a call when the system did not switch the audio to the earpiece, speaker or headset the user chose.
  ///
  /// In en, this message translates to:
  /// **'The call could not be played there.'**
  String get callRouteRefused;

  /// No description provided for @callRouteWiredHeadset.
  ///
  /// In en, this message translates to:
  /// **'Wired headset'**
  String get callRouteWiredHeadset;

  /// No description provided for @callClose.
  ///
  /// In en, this message translates to:
  /// **'Close'**
  String get callClose;

  /// Call screen app bar button that goes to the chat of the call's room.
  ///
  /// In en, this message translates to:
  /// **'Open chat'**
  String get callOpenChat;

  /// Button on a call warning banner or the SFU chip that explains it.
  ///
  /// In en, this message translates to:
  /// **'Learn more'**
  String get callLearnMore;

  /// Title of the full-page incoming call screen on phones.
  ///
  /// In en, this message translates to:
  /// **'Incoming call'**
  String get callIncomingTitle;

  /// Minimized call bar while talking.
  ///
  /// In en, this message translates to:
  /// **'In call · {duration}'**
  String callMiniInCall(String duration);

  /// Keyboard hint on the incoming call dialog.
  ///
  /// In en, this message translates to:
  /// **'{answer} to answer · {decline} to decline'**
  String callIncomingShortcuts(String answer, String decline);

  /// No description provided for @callRetry.
  ///
  /// In en, this message translates to:
  /// **'Try again'**
  String get callRetry;

  /// No description provided for @callMicrophoneDenied.
  ///
  /// In en, this message translates to:
  /// **'Meteor may not use the microphone, so nobody hears you.'**
  String get callMicrophoneDenied;

  /// No description provided for @callAllowMicrophone.
  ///
  /// In en, this message translates to:
  /// **'Allow microphone'**
  String get callAllowMicrophone;

  /// No description provided for @callMicrophoneFailed.
  ///
  /// In en, this message translates to:
  /// **'The microphone could not be used.'**
  String get callMicrophoneFailed;

  /// No description provided for @callJoinFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not join the call'**
  String get callJoinFailed;

  /// No description provided for @callNoAudioService.
  ///
  /// In en, this message translates to:
  /// **'No sound service is running, which calls need.'**
  String get callNoAudioService;

  /// No description provided for @callSessionFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not get into the call'**
  String get callSessionFailed;

  /// No description provided for @callSfuUnreachable.
  ///
  /// In en, this message translates to:
  /// **'Could not reach the call server'**
  String get callSfuUnreachable;

  /// No description provided for @callReplaced.
  ///
  /// In en, this message translates to:
  /// **'The call was taken over on another device'**
  String get callReplaced;

  /// No description provided for @callMediaFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not start the call\'s audio'**
  String get callMediaFailed;

  /// Spoken name of the minimized call bar, which opens the call screen.
  ///
  /// In en, this message translates to:
  /// **'Call with {name}'**
  String callWith(String name);

  /// Header button that starts the room's call with the camera on.
  ///
  /// In en, this message translates to:
  /// **'Start video call'**
  String get callStartVideo;

  /// Header button that joins the room's ongoing call with the camera on.
  ///
  /// In en, this message translates to:
  /// **'Join with video'**
  String get callJoinVideo;

  /// Name on the tile of the user's own camera in a call.
  ///
  /// In en, this message translates to:
  /// **'You'**
  String get callSelf;

  /// Name on the tile of call media that no member of the room's call claims.
  ///
  /// In en, this message translates to:
  /// **'Unknown participant'**
  String get callUnknownParticipant;

  /// Tooltip on the tile of call media that no member of the room's call claims.
  ///
  /// In en, this message translates to:
  /// **'Not a member of this call'**
  String get callUnknownParticipantDetails;

  /// Notice for call media on the server that no member of the room's call claims.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 unknown participant is in the call} other{{count} unknown participants are in the call}}'**
  String callUnknownParticipants(int count);

  /// Details of callUnknownParticipants.
  ///
  /// In en, this message translates to:
  /// **'The call server has media from them, but no member of this room claims it, so who sends it is unknown.'**
  String get callUnknownParticipantsDetails;

  /// State of a call tile whose device has not reached the call server yet.
  ///
  /// In en, this message translates to:
  /// **'Connecting media…'**
  String get callTileNoMedia;

  /// State of a call tile, for screen readers.
  ///
  /// In en, this message translates to:
  /// **'Speaking'**
  String get callTileSpeaking;

  /// Indicator on a call tile whose media does not decrypt.
  ///
  /// In en, this message translates to:
  /// **'Cannot decrypt media'**
  String get callTileUndecryptable;

  /// Action on a call tile that puts it in the spotlight.
  ///
  /// In en, this message translates to:
  /// **'Show large'**
  String get callTilePin;

  /// Action on the call tile in the spotlight that goes back to the grid.
  ///
  /// In en, this message translates to:
  /// **'Show everyone'**
  String get callTileUnpin;

  /// Why a group call ended.
  ///
  /// In en, this message translates to:
  /// **'Everyone else left'**
  String get callEndEveryoneLeft;

  /// Notice in a call when capturing the camera failed.
  ///
  /// In en, this message translates to:
  /// **'The camera could not be used.'**
  String get callCameraFailed;

  /// Call control.
  ///
  /// In en, this message translates to:
  /// **'Turn on camera'**
  String get callCameraOn;

  /// Call control.
  ///
  /// In en, this message translates to:
  /// **'Turn off camera'**
  String get callCameraOff;

  /// Call control on phones: front or back camera.
  ///
  /// In en, this message translates to:
  /// **'Switch camera'**
  String get callSwitchCamera;

  /// Call control: menu of microphones, speakers and cameras.
  ///
  /// In en, this message translates to:
  /// **'Devices'**
  String get callDevices;

  /// Section of the call's device menu.
  ///
  /// In en, this message translates to:
  /// **'Camera'**
  String get callCamera;

  /// Ongoing call bar of a group call while the call screen is closed.
  ///
  /// In en, this message translates to:
  /// **'Call in {room}'**
  String callInRoom(String room);

  /// Keyboard shortcut help.
  ///
  /// In en, this message translates to:
  /// **'Turn the camera on or off in a call'**
  String get shortcutsToggleCamera;

  /// No description provided for @shortcutsCallsSection.
  ///
  /// In en, this message translates to:
  /// **'Calls'**
  String get shortcutsCallsSection;

  /// No description provided for @shortcutsAnswerCall.
  ///
  /// In en, this message translates to:
  /// **'Answer the ringing call'**
  String get shortcutsAnswerCall;

  /// No description provided for @shortcutsDeclineCall.
  ///
  /// In en, this message translates to:
  /// **'Decline the ringing call'**
  String get shortcutsDeclineCall;

  /// No description provided for @shortcutsToggleMute.
  ///
  /// In en, this message translates to:
  /// **'Mute or unmute in a call'**
  String get shortcutsToggleMute;

  /// Notification preview of a call invitation.
  ///
  /// In en, this message translates to:
  /// **'Incoming call'**
  String get messagePreviewIncomingCall;

  /// A call in the room list, the timeline and notifications; kind is video or voice.
  ///
  /// In en, this message translates to:
  /// **'{kind, select, video{Video call} other{Voice call}}'**
  String messagePreviewCall(String kind);

  /// Title of a call in the timeline that is still going on; kind is video or voice.
  ///
  /// In en, this message translates to:
  /// **'{kind, select, video{Video call in progress} other{Voice call in progress}}'**
  String callTileOngoing(String kind);

  /// Title of a call in the timeline that rang for the user, who never answered it; kind is video or voice.
  ///
  /// In en, this message translates to:
  /// **'{kind, select, video{Missed video call} other{Missed voice call}}'**
  String callTileMissed(String kind);

  /// Title of a call in the timeline that the user declined; kind is video or voice.
  ///
  /// In en, this message translates to:
  /// **'{kind, select, video{Declined video call} other{Declined voice call}}'**
  String callTileDeclined(String kind);

  /// Title of a call the user started that the others declined; kind is video or voice.
  ///
  /// In en, this message translates to:
  /// **'{kind, select, video{Video call declined} other{Voice call declined}}'**
  String callTileDeclinedByOthers(String kind);

  /// Title of a call the user started that nobody answered; kind is video or voice.
  ///
  /// In en, this message translates to:
  /// **'{kind, select, video{Video call, no answer} other{Voice call, no answer}}'**
  String callTileNoAnswer(String kind);

  /// Who started a call, in the call's timeline item.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{Started by you} other{Started by {name}}}'**
  String callTileStartedBy(String perspective, String name);

  /// Who declined a call the user started.
  ///
  /// In en, this message translates to:
  /// **'Declined by {names}'**
  String callTileDeclinedBy(String names);

  /// Who was in a call, in the call's timeline item.
  ///
  /// In en, this message translates to:
  /// **'With {names}'**
  String callTileParticipants(String names);

  /// The user, in the list of who was in a call.
  ///
  /// In en, this message translates to:
  /// **'You'**
  String get callTileYou;

  /// Separator between names in a call's timeline item.
  ///
  /// In en, this message translates to:
  /// **', '**
  String get callTileNameSeparator;

  /// Separator between who started a call, when, and how long it lasted.
  ///
  /// In en, this message translates to:
  /// **' · '**
  String get callTileFactSeparator;

  /// Button that joins a call still going on.
  ///
  /// In en, this message translates to:
  /// **'Join'**
  String get callTileJoin;

  /// Button that leaves a call the user is in.
  ///
  /// In en, this message translates to:
  /// **'Hang up'**
  String get callTileHangUp;

  /// Room list preview while the user's own message is being sent.
  ///
  /// In en, this message translates to:
  /// **'Sending…'**
  String get messagePreviewSending;

  /// A member joined the room.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You joined the room} other{{name} joined the room}}'**
  String roomEventMemberJoined(String perspective, String name);

  /// A member left the room.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You left the room} other{{name} left the room}}'**
  String roomEventMemberLeft(String perspective, String name);

  /// A member invited someone.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, sender{You invited {target}} target{{sender} invited you} other{{sender} invited {target}}}'**
  String roomEventMemberInvited(
    String perspective,
    String sender,
    String target,
  );

  /// A member accepted their invitation.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You accepted the invitation} other{{name} accepted the invitation}}'**
  String roomEventInvitationAccepted(String perspective, String name);

  /// A member declined their invitation.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You declined the invitation} other{{name} declined the invitation}}'**
  String roomEventInvitationRejected(String perspective, String name);

  /// A member revoked someone's invitation.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, sender{You revoked the invitation for {target}} target{{sender} revoked your invitation} other{{sender} revoked the invitation for {target}}}'**
  String roomEventInvitationRevoked(
    String perspective,
    String sender,
    String target,
  );

  /// A member kicked someone.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, sender{You removed {target} from the room} target{{sender} removed you from the room} other{{sender} removed {target} from the room}}'**
  String roomEventMemberKicked(
    String perspective,
    String sender,
    String target,
  );

  /// A member banned someone.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, sender{You banned {target}} target{{sender} banned you} other{{sender} banned {target}}}'**
  String roomEventMemberBanned(
    String perspective,
    String sender,
    String target,
  );

  /// A member lifted someone's ban.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, sender{You unbanned {target}} target{{sender} unbanned you} other{{sender} unbanned {target}}}'**
  String roomEventMemberUnbanned(
    String perspective,
    String sender,
    String target,
  );

  /// A member kicked and banned someone.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, sender{You removed and banned {target}} target{{sender} removed and banned you} other{{sender} removed and banned {target}}}'**
  String roomEventMemberKickedAndBanned(
    String perspective,
    String sender,
    String target,
  );

  /// A user asked to join the room.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You requested to join the room} other{{name} requested to join the room}}'**
  String roomEventKnockRequested(String perspective, String name);

  /// A member accepted someone's join request.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, sender{You accepted the join request from {target}} target{{sender} accepted your join request} other{{sender} accepted the join request from {target}}}'**
  String roomEventKnockAccepted(
    String perspective,
    String sender,
    String target,
  );

  /// A user withdrew their join request.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You withdrew the join request} other{{name} withdrew the join request}}'**
  String roomEventKnockRetracted(String perspective, String name);

  /// A member denied someone's join request.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, sender{You denied the join request from {target}} target{{sender} denied your join request} other{{sender} denied the join request from {target}}}'**
  String roomEventKnockDenied(String perspective, String sender, String target);

  /// A member changed their display name; name is the previous one.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You changed your display name to {newName}} other{{name} changed their display name to {newName}}}'**
  String roomEventDisplayNameChanged(
    String perspective,
    String name,
    String newName,
  );

  /// A member removed their display name.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You removed your display name} other{{name} removed their display name}}'**
  String roomEventDisplayNameRemoved(String perspective, String name);

  /// A member changed their avatar.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You changed your avatar} other{{name} changed their avatar}}'**
  String roomEventAvatarChanged(String perspective, String name);

  /// A member removed their avatar.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You removed your avatar} other{{name} removed their avatar}}'**
  String roomEventAvatarRemoved(String perspective, String name);

  /// A member created the room.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You created the room} other{{name} created the room}}'**
  String roomEventRoomCreated(String perspective, String name);

  /// A member renamed the room.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You changed the room name to {roomName}} other{{name} changed the room name to {roomName}}}'**
  String roomEventRoomNameChanged(
    String perspective,
    String name,
    String roomName,
  );

  /// A member removed the room name.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You removed the room name} other{{name} removed the room name}}'**
  String roomEventRoomNameRemoved(String perspective, String name);

  /// A member changed the room topic.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You changed the topic to {topic}} other{{name} changed the topic to {topic}}}'**
  String roomEventTopicChanged(String perspective, String name, String topic);

  /// A member removed the room topic.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You removed the topic} other{{name} removed the topic}}'**
  String roomEventTopicRemoved(String perspective, String name);

  /// A member changed the room avatar.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You changed the room avatar} other{{name} changed the room avatar}}'**
  String roomEventRoomAvatarChanged(String perspective, String name);

  /// A member removed the room avatar.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You removed the room avatar} other{{name} removed the room avatar}}'**
  String roomEventRoomAvatarRemoved(String perspective, String name);

  /// A member enabled encryption in the room.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You enabled end-to-end encryption} other{{name} enabled end-to-end encryption}}'**
  String roomEventEncryptionEnabled(String perspective, String name);

  /// A member pinned a message.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You pinned a message} other{{name} pinned a message}}'**
  String roomEventMessagePinned(String perspective, String name);

  /// A member unpinned a message.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You unpinned a message} other{{name} unpinned a message}}'**
  String roomEventMessageUnpinned(String perspective, String name);

  /// A member changed the pinned messages.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You changed the pinned messages} other{{name} changed the pinned messages}}'**
  String roomEventPinnedMessagesChanged(String perspective, String name);

  /// Fallback for a room event this version cannot describe.
  ///
  /// In en, this message translates to:
  /// **'{perspective, select, you{You updated the room} other{{name} updated the room}}'**
  String roomEventGeneric(String perspective, String name);

  /// No description provided for @spacesAddTooltip.
  ///
  /// In en, this message translates to:
  /// **'Add Space'**
  String get spacesAddTooltip;

  /// No description provided for @spacesCreate.
  ///
  /// In en, this message translates to:
  /// **'Create a space'**
  String get spacesCreate;

  /// No description provided for @spacesCreateSubtitle.
  ///
  /// In en, this message translates to:
  /// **'Group rooms and people together'**
  String get spacesCreateSubtitle;

  /// No description provided for @spacesJoin.
  ///
  /// In en, this message translates to:
  /// **'Join a space'**
  String get spacesJoin;

  /// No description provided for @spacesJoinSubtitle.
  ///
  /// In en, this message translates to:
  /// **'Browse public spaces or enter an address'**
  String get spacesJoinSubtitle;

  /// No description provided for @newSpaceTitle.
  ///
  /// In en, this message translates to:
  /// **'New Space'**
  String get newSpaceTitle;

  /// No description provided for @newSpaceName.
  ///
  /// In en, this message translates to:
  /// **'Space name'**
  String get newSpaceName;

  /// No description provided for @newSpaceTopic.
  ///
  /// In en, this message translates to:
  /// **'Topic (optional)'**
  String get newSpaceTopic;

  /// No description provided for @newSpaceVisibility.
  ///
  /// In en, this message translates to:
  /// **'Who can join'**
  String get newSpaceVisibility;

  /// No description provided for @newSpacePrivate.
  ///
  /// In en, this message translates to:
  /// **'Private'**
  String get newSpacePrivate;

  /// No description provided for @newSpacePublic.
  ///
  /// In en, this message translates to:
  /// **'Public'**
  String get newSpacePublic;

  /// No description provided for @newSpacePrivateDescription.
  ///
  /// In en, this message translates to:
  /// **'Only people you invite can join this space.'**
  String get newSpacePrivateDescription;

  /// No description provided for @newSpacePublicDescription.
  ///
  /// In en, this message translates to:
  /// **'Anyone can find this space in the directory and join it.'**
  String get newSpacePublicDescription;

  /// No description provided for @newSpaceAddress.
  ///
  /// In en, this message translates to:
  /// **'Space address'**
  String get newSpaceAddress;

  /// No description provided for @newSpaceAddressHint.
  ///
  /// In en, this message translates to:
  /// **'my-space'**
  String get newSpaceAddressHint;

  /// No description provided for @newSpaceCreate.
  ///
  /// In en, this message translates to:
  /// **'Create Space'**
  String get newSpaceCreate;

  /// No description provided for @newSpaceNameRequired.
  ///
  /// In en, this message translates to:
  /// **'Space name is required'**
  String get newSpaceNameRequired;

  /// No description provided for @newSpaceCreateFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not create space'**
  String get newSpaceCreateFailed;

  /// No description provided for @newSpaceChooseAvatar.
  ///
  /// In en, this message translates to:
  /// **'Choose space avatar'**
  String get newSpaceChooseAvatar;

  /// No description provided for @spaceAddRoomsTooltip.
  ///
  /// In en, this message translates to:
  /// **'Add Rooms'**
  String get spaceAddRoomsTooltip;

  /// No description provided for @spaceAddToSpaceTitle.
  ///
  /// In en, this message translates to:
  /// **'Add to {spaceName}'**
  String spaceAddToSpaceTitle(String spaceName);

  /// No description provided for @spaceAddExistingRooms.
  ///
  /// In en, this message translates to:
  /// **'Add existing rooms'**
  String get spaceAddExistingRooms;

  /// No description provided for @spaceAddExistingRoomsSubtitle.
  ///
  /// In en, this message translates to:
  /// **'Rooms and spaces you have joined'**
  String get spaceAddExistingRoomsSubtitle;

  /// No description provided for @spaceCreateRoomInSpace.
  ///
  /// In en, this message translates to:
  /// **'Create a new room'**
  String get spaceCreateRoomInSpace;

  /// No description provided for @spaceCreateRoomInSpaceSubtitle.
  ///
  /// In en, this message translates to:
  /// **'The new room is added to this space'**
  String get spaceCreateRoomInSpaceSubtitle;

  /// No description provided for @spaceAddRoomsAction.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =0{Add} other{Add {count}}}'**
  String spaceAddRoomsAction(int count);

  /// No description provided for @spaceAddRoomsEmpty.
  ///
  /// In en, this message translates to:
  /// **'No other rooms to add. Join or create a room first.'**
  String get spaceAddRoomsEmpty;

  /// No description provided for @spaceAddRoomsFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not add the rooms to the space'**
  String get spaceAddRoomsFailed;

  /// No description provided for @discoverSpacesTitle.
  ///
  /// In en, this message translates to:
  /// **'Join a Space'**
  String get discoverSpacesTitle;

  /// No description provided for @discoverSpacesHint.
  ///
  /// In en, this message translates to:
  /// **'Search spaces, or enter #address or !id'**
  String get discoverSpacesHint;

  /// No description provided for @discoverRoomsHint.
  ///
  /// In en, this message translates to:
  /// **'Search, or enter #address or !id'**
  String get discoverRoomsHint;

  /// No description provided for @discoverSpaceSubtitle.
  ///
  /// In en, this message translates to:
  /// **'Space · {address}'**
  String discoverSpaceSubtitle(String address);

  /// No description provided for @discoverJoinSpaceFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not join space'**
  String get discoverJoinSpaceFailed;

  /// No description provided for @discoverOpen.
  ///
  /// In en, this message translates to:
  /// **'Open'**
  String get discoverOpen;

  /// No description provided for @discoverEmptyDirectory.
  ///
  /// In en, this message translates to:
  /// **'No public rooms in this directory'**
  String get discoverEmptyDirectory;

  /// No description provided for @discoverEmptySpaceDirectory.
  ///
  /// In en, this message translates to:
  /// **'No public spaces in this directory'**
  String get discoverEmptySpaceDirectory;

  /// No description provided for @discoverEmptyHint.
  ///
  /// In en, this message translates to:
  /// **'Search by name, enter an address such as #room:example.org, or browse another server\'s directory.'**
  String get discoverEmptyHint;

  /// No description provided for @discoverBrowseOtherServer.
  ///
  /// In en, this message translates to:
  /// **'Browse another server'**
  String get discoverBrowseOtherServer;

  /// No description provided for @discoverNoMatches.
  ///
  /// In en, this message translates to:
  /// **'No rooms match “{query}”'**
  String discoverNoMatches(String query);

  /// No description provided for @discoverNoSpaceMatches.
  ///
  /// In en, this message translates to:
  /// **'No spaces match “{query}”'**
  String discoverNoSpaceMatches(String query);

  /// No description provided for @discoverClearServer.
  ///
  /// In en, this message translates to:
  /// **'Back to the current server'**
  String get discoverClearServer;

  /// No description provided for @roomLinkMessageHint.
  ///
  /// In en, this message translates to:
  /// **'The link points to a message in this room.'**
  String get roomLinkMessageHint;

  /// No description provided for @roomLinkAcceptInvite.
  ///
  /// In en, this message translates to:
  /// **'Accept invite'**
  String get roomLinkAcceptInvite;

  /// No description provided for @newRoomInSpaceTitle.
  ///
  /// In en, this message translates to:
  /// **'New Room in {spaceName}'**
  String newRoomInSpaceTitle(String spaceName);

  /// No description provided for @newRoomNotAddedToSpace.
  ///
  /// In en, this message translates to:
  /// **'The room was created, but it could not be added to {spaceName}'**
  String newRoomNotAddedToSpace(String spaceName);

  /// No description provided for @settingsKeyboardShortcuts.
  ///
  /// In en, this message translates to:
  /// **'Keyboard shortcuts'**
  String get settingsKeyboardShortcuts;

  /// No description provided for @shortcutsTitle.
  ///
  /// In en, this message translates to:
  /// **'Keyboard shortcuts'**
  String get shortcutsTitle;

  /// No description provided for @shortcutsDone.
  ///
  /// In en, this message translates to:
  /// **'Done'**
  String get shortcutsDone;

  /// No description provided for @shortcutsNavigationSection.
  ///
  /// In en, this message translates to:
  /// **'Navigation'**
  String get shortcutsNavigationSection;

  /// No description provided for @shortcutsOpenRoomSwitcher.
  ///
  /// In en, this message translates to:
  /// **'Jump to a room'**
  String get shortcutsOpenRoomSwitcher;

  /// No description provided for @shortcutsSearchRoom.
  ///
  /// In en, this message translates to:
  /// **'Search messages in this room'**
  String get shortcutsSearchRoom;

  /// No description provided for @shortcutsJumpToDate.
  ///
  /// In en, this message translates to:
  /// **'Jump to a date in this room'**
  String get shortcutsJumpToDate;

  /// No description provided for @shortcutsFocusComposer.
  ///
  /// In en, this message translates to:
  /// **'Return to the message field'**
  String get shortcutsFocusComposer;

  /// No description provided for @shortcutsShowHelp.
  ///
  /// In en, this message translates to:
  /// **'Show keyboard shortcuts'**
  String get shortcutsShowHelp;

  /// No description provided for @shortcutsRoomSwitcherSection.
  ///
  /// In en, this message translates to:
  /// **'Room switcher'**
  String get shortcutsRoomSwitcherSection;

  /// No description provided for @shortcutsMoveSelection.
  ///
  /// In en, this message translates to:
  /// **'Move the selection'**
  String get shortcutsMoveSelection;

  /// No description provided for @shortcutsOpenSelection.
  ///
  /// In en, this message translates to:
  /// **'Open the selected room'**
  String get shortcutsOpenSelection;

  /// No description provided for @shortcutsClose.
  ///
  /// In en, this message translates to:
  /// **'Close'**
  String get shortcutsClose;

  /// No description provided for @shortcutsComposerSection.
  ///
  /// In en, this message translates to:
  /// **'Message field'**
  String get shortcutsComposerSection;

  /// No description provided for @shortcutsSend.
  ///
  /// In en, this message translates to:
  /// **'Send'**
  String get shortcutsSend;

  /// No description provided for @shortcutsNewLine.
  ///
  /// In en, this message translates to:
  /// **'New line'**
  String get shortcutsNewLine;

  /// No description provided for @shortcutsCancelReplyOrEdit.
  ///
  /// In en, this message translates to:
  /// **'Cancel reply or edit'**
  String get shortcutsCancelReplyOrEdit;

  /// No description provided for @shortcutsFormattingSection.
  ///
  /// In en, this message translates to:
  /// **'Formatting'**
  String get shortcutsFormattingSection;

  /// No description provided for @shortcutsFormattingNote.
  ///
  /// In en, this message translates to:
  /// **'Applies to the selected text. With no text selected, the link shortcut opens the room switcher.'**
  String get shortcutsFormattingNote;

  /// No description provided for @shortcutsImageViewerSection.
  ///
  /// In en, this message translates to:
  /// **'Image viewer'**
  String get shortcutsImageViewerSection;

  /// No description provided for @shortcutsPreviousNextImage.
  ///
  /// In en, this message translates to:
  /// **'Previous or next image'**
  String get shortcutsPreviousNextImage;

  /// No description provided for @shortcutsSelectionSection.
  ///
  /// In en, this message translates to:
  /// **'Selecting messages'**
  String get shortcutsSelectionSection;

  /// No description provided for @shortcutsClick.
  ///
  /// In en, this message translates to:
  /// **'click'**
  String get shortcutsClick;

  /// No description provided for @shortcutsSelectUpToClicked.
  ///
  /// In en, this message translates to:
  /// **'Select everything up to the clicked message'**
  String get shortcutsSelectUpToClicked;

  /// No description provided for @shortcutsExtendSelection.
  ///
  /// In en, this message translates to:
  /// **'Extend or shrink the selection by a message'**
  String get shortcutsExtendSelection;

  /// No description provided for @shortcutsPreviousNextRoom.
  ///
  /// In en, this message translates to:
  /// **'Previous or next room'**
  String get shortcutsPreviousNextRoom;

  /// No description provided for @shortcutsPreviousNextUnreadRoom.
  ///
  /// In en, this message translates to:
  /// **'Previous or next room with unread messages'**
  String get shortcutsPreviousNextUnreadRoom;

  /// No description provided for @shortcutsEditLastMessage.
  ///
  /// In en, this message translates to:
  /// **'Edit your last message, in an empty message field'**
  String get shortcutsEditLastMessage;

  /// No description provided for @shortcutsReplyToAdjacentMessage.
  ///
  /// In en, this message translates to:
  /// **'Reply to the previous or next message'**
  String get shortcutsReplyToAdjacentMessage;

  /// No description provided for @roomSwitcherHint.
  ///
  /// In en, this message translates to:
  /// **'Jump to a room'**
  String get roomSwitcherHint;

  /// No description provided for @roomSwitcherNoResults.
  ///
  /// In en, this message translates to:
  /// **'No matching rooms'**
  String get roomSwitcherNoResults;

  /// Stands in for the sender in "Replying to {name}" when a restored draft's target message is not loaded.
  ///
  /// In en, this message translates to:
  /// **'a message'**
  String get composeDraftTargetSender;

  /// Prefix before an unsent draft in the room list preview.
  ///
  /// In en, this message translates to:
  /// **'Draft: '**
  String get roomTileDraftPrefix;

  /// Room list preview while the other person in a direct chat is typing; an animated ellipsis follows.
  ///
  /// In en, this message translates to:
  /// **'typing'**
  String get roomTileTypingDirect;

  /// Room list preview while one person is typing; an animated ellipsis follows.
  ///
  /// In en, this message translates to:
  /// **'{name} is typing'**
  String roomTileTypingOne(String name);

  /// Room list preview while two people are typing; an animated ellipsis follows.
  ///
  /// In en, this message translates to:
  /// **'{first} and {second} are typing'**
  String roomTileTypingTwo(String first, String second);

  /// Room list preview while more than two people are typing; an animated ellipsis follows.
  ///
  /// In en, this message translates to:
  /// **'{count} people are typing'**
  String roomTileTypingMany(int count);

  /// Subtitle under a group chat's name with the number of joined members.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 member} other{{count} members}}'**
  String chatHeaderMemberCount(int count);

  /// Banner above the composer when an edit failed to send while another message was being written.
  ///
  /// In en, this message translates to:
  /// **'An edit is not saved yet'**
  String get composePendingEdit;

  /// Action in the pending edit banner that switches the composer to the edit.
  ///
  /// In en, this message translates to:
  /// **'Continue editing'**
  String get composeContinueEdit;

  /// No description provided for @directorySearchFailed.
  ///
  /// In en, this message translates to:
  /// **'Search failed'**
  String get directorySearchFailed;

  /// Title of the per-room notification mode picker and its entry points.
  ///
  /// In en, this message translates to:
  /// **'Notifications'**
  String get roomNotificationModeTitle;

  /// Room notification mode that notifies for every message.
  ///
  /// In en, this message translates to:
  /// **'All messages'**
  String get roomNotificationModeAllMessages;

  /// Room notification mode that notifies only when the user is mentioned.
  ///
  /// In en, this message translates to:
  /// **'Mentions only'**
  String get roomNotificationModeMentionsOnly;

  /// Room notification mode that never notifies.
  ///
  /// In en, this message translates to:
  /// **'Mute'**
  String get roomNotificationModeMute;

  /// Shown in the room notification picker when saving the mode failed.
  ///
  /// In en, this message translates to:
  /// **'Could not change notifications for this room'**
  String get roomNotificationModeSaveFailed;

  /// Hint in the room notification picker while notifications are disabled globally.
  ///
  /// In en, this message translates to:
  /// **'Notifications are turned off in Settings, so no room notifies.'**
  String get roomNotificationModeGloballyOff;

  /// Hint in the room notification picker while the global mentions-only setting is on.
  ///
  /// In en, this message translates to:
  /// **'Mentions only on this device is on in Settings, so rooms set to all messages also notify only for mentions here.'**
  String get roomNotificationModeGloballyMentionsOnly;

  /// Accessibility label of the room list's muted room marker.
  ///
  /// In en, this message translates to:
  /// **'Muted'**
  String get roomTileMuted;

  /// Accessibility label of the room list's marker for rooms that notify only for mentions.
  ///
  /// In en, this message translates to:
  /// **'Mentions only'**
  String get roomTileMentionsOnly;

  /// Room list context menu action that switches a room from all messages to mentions only.
  ///
  /// In en, this message translates to:
  /// **'Mute'**
  String get roomTileMute;

  /// Room list context menu action that switches a muted or mentions-only room back to all messages.
  ///
  /// In en, this message translates to:
  /// **'Unmute'**
  String get roomTileUnmute;

  /// Room list filter chip showing rooms with unread messages or a manual unread mark.
  ///
  /// In en, this message translates to:
  /// **'Unread'**
  String get roomListFilterUnread;

  /// Room list filter chip showing rooms with unread mentions.
  ///
  /// In en, this message translates to:
  /// **'Mentions'**
  String get roomListFilterMentions;

  /// Room list filter chip showing direct chats.
  ///
  /// In en, this message translates to:
  /// **'Direct'**
  String get roomListFilterDirect;

  /// Room list filter chip text: the filter name followed by how many rooms it matches.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =0{{label}} other{{label} {count}}}'**
  String roomListFilterLabel(String label, int count);

  /// No description provided for @roomListFilterNoUnread.
  ///
  /// In en, this message translates to:
  /// **'No unread chats'**
  String get roomListFilterNoUnread;

  /// No description provided for @roomListFilterNoMentions.
  ///
  /// In en, this message translates to:
  /// **'No unread mentions'**
  String get roomListFilterNoMentions;

  /// No description provided for @roomListFilterNoDirect.
  ///
  /// In en, this message translates to:
  /// **'No direct chats'**
  String get roomListFilterNoDirect;

  /// Room list filter chip showing group rooms, everything that is not a direct chat.
  ///
  /// In en, this message translates to:
  /// **'Rooms'**
  String get roomListFilterRooms;

  /// Room list filter chip showing pinned (favourite) rooms.
  ///
  /// In en, this message translates to:
  /// **'Pinned'**
  String get roomListFilterPinned;

  /// Room list filter chip showing rooms marked as low priority.
  ///
  /// In en, this message translates to:
  /// **'Low priority'**
  String get roomListFilterLowPriority;

  /// Room list filter chip showing pending room invites.
  ///
  /// In en, this message translates to:
  /// **'Invites'**
  String get roomListFilterInvites;

  /// No description provided for @roomListFilterNoRooms.
  ///
  /// In en, this message translates to:
  /// **'No rooms'**
  String get roomListFilterNoRooms;

  /// No description provided for @roomListFilterNoPinned.
  ///
  /// In en, this message translates to:
  /// **'No pinned chats'**
  String get roomListFilterNoPinned;

  /// No description provided for @roomListFilterNoLowPriority.
  ///
  /// In en, this message translates to:
  /// **'No low priority chats'**
  String get roomListFilterNoLowPriority;

  /// No description provided for @roomListFilterNoInvites.
  ///
  /// In en, this message translates to:
  /// **'No invites'**
  String get roomListFilterNoInvites;

  /// Shown when several room list filters are selected together and no room matches all of them.
  ///
  /// In en, this message translates to:
  /// **'No chats match these filters'**
  String get roomListFilterNoMatches;

  /// Room list context menu action that moves the room to the bottom of the list.
  ///
  /// In en, this message translates to:
  /// **'Mark as low priority'**
  String get roomTileMarkLowPriority;

  /// No description provided for @roomTileRemoveLowPriority.
  ///
  /// In en, this message translates to:
  /// **'Remove low priority'**
  String get roomTileRemoveLowPriority;

  /// No description provided for @roomTileMarkingLowPriority.
  ///
  /// In en, this message translates to:
  /// **'Marking as low priority…'**
  String get roomTileMarkingLowPriority;

  /// No description provided for @roomTileRemovingLowPriority.
  ///
  /// In en, this message translates to:
  /// **'Removing low priority…'**
  String get roomTileRemovingLowPriority;

  /// No description provided for @roomListLowPriorityFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to update low priority'**
  String get roomListLowPriorityFailed;

  /// No description provided for @roomListFilterEmptyHint.
  ///
  /// In en, this message translates to:
  /// **'Clear the filter to see all chats.'**
  String get roomListFilterEmptyHint;

  /// No description provided for @roomListFolderEmpty.
  ///
  /// In en, this message translates to:
  /// **'No chats in this folder'**
  String get roomListFolderEmpty;

  /// No description provided for @roomListFolderSaveFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to update folders'**
  String get roomListFolderSaveFailed;

  /// No description provided for @roomListFolderDeleteFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to delete folder'**
  String get roomListFolderDeleteFailed;

  /// Title of the dialog that picks the custom folders, kept as room tags, a room is in.
  ///
  /// In en, this message translates to:
  /// **'Folders'**
  String get roomFoldersTitle;

  /// No description provided for @roomFoldersMessage.
  ///
  /// In en, this message translates to:
  /// **'Choose the folders {roomName} appears in.'**
  String roomFoldersMessage(String roomName);

  /// Shown in the folders dialog while the user has no folders yet.
  ///
  /// In en, this message translates to:
  /// **'Folders group your chats into filters above the list. They are saved to your account, so other Matrix apps can show them too.'**
  String get roomFoldersIntro;

  /// Chip and action that start a new custom folder of chats.
  ///
  /// In en, this message translates to:
  /// **'New folder'**
  String get roomFolderNew;

  /// No description provided for @roomFolderEdit.
  ///
  /// In en, this message translates to:
  /// **'Edit folder'**
  String get roomFolderEdit;

  /// No description provided for @roomFolderDelete.
  ///
  /// In en, this message translates to:
  /// **'Delete folder'**
  String get roomFolderDelete;

  /// Tooltip of the dropdown icon on a selected folder chip.
  ///
  /// In en, this message translates to:
  /// **'Folder options'**
  String get roomFolderOptions;

  /// Tooltip of the button that adds the typed folder name.
  ///
  /// In en, this message translates to:
  /// **'Add'**
  String get roomFolderAdd;

  /// Label of the folder name field.
  ///
  /// In en, this message translates to:
  /// **'Name'**
  String get roomFolderNameLabel;

  /// Example folder name shown in the empty name field.
  ///
  /// In en, this message translates to:
  /// **'e.g. Work'**
  String get roomFolderNameHint;

  /// No description provided for @roomFolderNameTooLong.
  ///
  /// In en, this message translates to:
  /// **'This name is too long'**
  String get roomFolderNameTooLong;

  /// No description provided for @roomFolderNameTaken.
  ///
  /// In en, this message translates to:
  /// **'A folder with this name already exists'**
  String get roomFolderNameTaken;

  /// Header over the chats to put in a folder.
  ///
  /// In en, this message translates to:
  /// **'Chats'**
  String get roomFolderChats;

  /// How many chats are picked for a folder.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 selected} other{{count} selected}}'**
  String roomFolderSelectedCount(int count);

  /// Shown while no chat is picked for a folder, which only exists while it holds one.
  ///
  /// In en, this message translates to:
  /// **'Pick at least one chat'**
  String get roomFolderPickChatsHint;

  /// No description provided for @roomFolderDeleteTitle.
  ///
  /// In en, this message translates to:
  /// **'Delete “{name}”?'**
  String roomFolderDeleteTitle(String name);

  /// No description provided for @roomFolderDeleteMessage.
  ///
  /// In en, this message translates to:
  /// **'The chats stay in your list. The folder is also removed from other Matrix apps that show it.'**
  String get roomFolderDeleteMessage;

  /// Room list context menu action that puts the room in custom folders.
  ///
  /// In en, this message translates to:
  /// **'Add to folder'**
  String get roomTileAddToFolder;

  /// Room list context menu action for a room that is in a custom folder already.
  ///
  /// In en, this message translates to:
  /// **'Change folders'**
  String get roomTileChangeFolders;

  /// Room list context menu action that flags a read room as unread without changing its unread count.
  ///
  /// In en, this message translates to:
  /// **'Mark as unread'**
  String get roomTileMarkUnread;

  /// Room list context menu action that clears the manual unread flag.
  ///
  /// In en, this message translates to:
  /// **'Remove unread mark'**
  String get roomTileRemoveUnreadMark;

  /// Accessibility label of the dot shown on rooms manually marked as unread.
  ///
  /// In en, this message translates to:
  /// **'Marked as unread'**
  String get roomTileMarkedUnread;

  /// No description provided for @roomListMarkUnreadFailed.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t update the unread mark'**
  String get roomListMarkUnreadFailed;

  /// No description provided for @emojiGroupSmileysAndEmotion.
  ///
  /// In en, this message translates to:
  /// **'Smileys & emotion'**
  String get emojiGroupSmileysAndEmotion;

  /// No description provided for @emojiGroupPeopleAndBody.
  ///
  /// In en, this message translates to:
  /// **'People & body'**
  String get emojiGroupPeopleAndBody;

  /// No description provided for @emojiGroupAnimalsAndNature.
  ///
  /// In en, this message translates to:
  /// **'Animals & nature'**
  String get emojiGroupAnimalsAndNature;

  /// No description provided for @emojiGroupFoodAndDrink.
  ///
  /// In en, this message translates to:
  /// **'Food & drink'**
  String get emojiGroupFoodAndDrink;

  /// No description provided for @emojiGroupTravelAndPlaces.
  ///
  /// In en, this message translates to:
  /// **'Travel & places'**
  String get emojiGroupTravelAndPlaces;

  /// No description provided for @emojiGroupActivities.
  ///
  /// In en, this message translates to:
  /// **'Activities'**
  String get emojiGroupActivities;

  /// No description provided for @emojiGroupObjects.
  ///
  /// In en, this message translates to:
  /// **'Objects'**
  String get emojiGroupObjects;

  /// No description provided for @emojiGroupSymbols.
  ///
  /// In en, this message translates to:
  /// **'Symbols'**
  String get emojiGroupSymbols;

  /// No description provided for @emojiSearchHint.
  ///
  /// In en, this message translates to:
  /// **'Search emoji'**
  String get emojiSearchHint;

  /// No description provided for @emojiSearchNoResults.
  ///
  /// In en, this message translates to:
  /// **'No emoji found'**
  String get emojiSearchNoResults;

  /// No description provided for @emojiSkinTones.
  ///
  /// In en, this message translates to:
  /// **'Skin tones'**
  String get emojiSkinTones;

  /// Picker tab of the user's own emoji; short.
  ///
  /// In en, this message translates to:
  /// **'My emoji'**
  String get customEmojiTab;

  /// No description provided for @customEmojiTitle.
  ///
  /// In en, this message translates to:
  /// **'My emoji'**
  String get customEmojiTitle;

  /// No description provided for @customEmojiEmptyHint.
  ///
  /// In en, this message translates to:
  /// **'Add emoji that aren\'t in the picker, such as flags'**
  String get customEmojiEmptyHint;

  /// No description provided for @customEmojiAdd.
  ///
  /// In en, this message translates to:
  /// **'Add emoji'**
  String get customEmojiAdd;

  /// No description provided for @customEmojiAddToMine.
  ///
  /// In en, this message translates to:
  /// **'Add to my emoji'**
  String get customEmojiAddToMine;

  /// No description provided for @customEmojiAlreadyMine.
  ///
  /// In en, this message translates to:
  /// **'In my emoji'**
  String get customEmojiAlreadyMine;

  /// No description provided for @customEmojiRename.
  ///
  /// In en, this message translates to:
  /// **'Rename'**
  String get customEmojiRename;

  /// No description provided for @customEmojiMoveToFront.
  ///
  /// In en, this message translates to:
  /// **'Move to front'**
  String get customEmojiMoveToFront;

  /// No description provided for @customEmojiUndo.
  ///
  /// In en, this message translates to:
  /// **'Undo'**
  String get customEmojiUndo;

  /// No description provided for @customEmojiInputHint.
  ///
  /// In en, this message translates to:
  /// **'Type or paste emoji'**
  String get customEmojiInputHint;

  /// Chip status in the add dialog for text that is not an emoji.
  ///
  /// In en, this message translates to:
  /// **'Not an emoji'**
  String get customEmojiNotEmoji;

  /// Chip status in the add dialog for an emoji already in My emoji.
  ///
  /// In en, this message translates to:
  /// **'Added'**
  String get customEmojiAlreadyAdded;

  /// No description provided for @customEmojiLabelHint.
  ///
  /// In en, this message translates to:
  /// **'Name or keywords (optional)'**
  String get customEmojiLabelHint;

  /// No description provided for @customEmojiAddButton.
  ///
  /// In en, this message translates to:
  /// **'Add'**
  String get customEmojiAddButton;

  /// No description provided for @customEmojiEditHint.
  ///
  /// In en, this message translates to:
  /// **'Drag to reorder'**
  String get customEmojiEditHint;

  /// Inline note after removing one of the user's own emoji, next to an undo button.
  ///
  /// In en, this message translates to:
  /// **'Removed {emoji}'**
  String customEmojiRemoved(String emoji);

  /// Shown where adding is disabled because the list is full.
  ///
  /// In en, this message translates to:
  /// **'My emoji can hold up to {max} emoji'**
  String customEmojiFull(int max);

  /// Shown in the add dialog when the entered emoji would not fit.
  ///
  /// In en, this message translates to:
  /// **'Only {remaining} more can be added (up to {max})'**
  String customEmojiTooMany(int remaining, int max);

  /// Setting of the skin tone the emoji picker applies to emoji that take one.
  ///
  /// In en, this message translates to:
  /// **'Default skin tone'**
  String get settingsEmojiSkinTone;

  /// No description provided for @settingsEmojiSkinToneDescription.
  ///
  /// In en, this message translates to:
  /// **'Long-press or right-click an emoji in the picker for other tones'**
  String get settingsEmojiSkinToneDescription;

  /// Switch for reacting to a message with an emoji by tapping or clicking its bubble twice.
  ///
  /// In en, this message translates to:
  /// **'Double-tap to react'**
  String get settingsDoubleTapReaction;

  /// No description provided for @settingsDoubleTapReactionDescription.
  ///
  /// In en, this message translates to:
  /// **'Double-tap a message to react to it, and again to take the reaction back'**
  String get settingsDoubleTapReactionDescription;

  /// Setting that opens the emoji picker to choose the emoji a double tap reacts with; the current emoji is shown beside it.
  ///
  /// In en, this message translates to:
  /// **'Double-tap reaction'**
  String get settingsDoubleTapReactionEmoji;

  /// Picker tab of the account's recently used emoji; short.
  ///
  /// In en, this message translates to:
  /// **'Recently used'**
  String get recentEmojiTab;

  /// No description provided for @settingsSendMessageShortcut.
  ///
  /// In en, this message translates to:
  /// **'Send messages'**
  String get settingsSendMessageShortcut;

  /// One choice of keys in the message field, e.g. 'Enter to send, Shift+Enter for a new line'.
  ///
  /// In en, this message translates to:
  /// **'{send} to send, {newLine} for a new line'**
  String settingsSendMessageShortcutOption(String send, String newLine);

  /// No description provided for @emojiSkinToneNone.
  ///
  /// In en, this message translates to:
  /// **'Default (yellow)'**
  String get emojiSkinToneNone;

  /// No description provided for @emojiSkinToneLight.
  ///
  /// In en, this message translates to:
  /// **'Light'**
  String get emojiSkinToneLight;

  /// No description provided for @emojiSkinToneMediumLight.
  ///
  /// In en, this message translates to:
  /// **'Medium-light'**
  String get emojiSkinToneMediumLight;

  /// No description provided for @emojiSkinToneMedium.
  ///
  /// In en, this message translates to:
  /// **'Medium'**
  String get emojiSkinToneMedium;

  /// No description provided for @emojiSkinToneMediumDark.
  ///
  /// In en, this message translates to:
  /// **'Medium-dark'**
  String get emojiSkinToneMediumDark;

  /// No description provided for @emojiSkinToneDark.
  ///
  /// In en, this message translates to:
  /// **'Dark'**
  String get emojiSkinToneDark;

  /// No description provided for @attachmentSendTitle.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{Send attachment} other{Send {count} attachments}}'**
  String attachmentSendTitle(int count);

  /// No description provided for @attachmentCaptionHint.
  ///
  /// In en, this message translates to:
  /// **'Add a caption'**
  String get attachmentCaptionHint;

  /// No description provided for @attachmentRemove.
  ///
  /// In en, this message translates to:
  /// **'Remove {name}'**
  String attachmentRemove(String name);

  /// No description provided for @attachmentEditImage.
  ///
  /// In en, this message translates to:
  /// **'Edit image'**
  String get attachmentEditImage;

  /// Stands in for dropped or pasted files whose names are unknown because the desktop portal did not hand them over
  ///
  /// In en, this message translates to:
  /// **'Files from another app'**
  String get attachmentUnnamed;

  /// No description provided for @attachmentRemoveUnusable.
  ///
  /// In en, this message translates to:
  /// **'Remove the attachments that cannot be sent to continue'**
  String get attachmentRemoveUnusable;

  /// No description provided for @attachmentDropHint.
  ///
  /// In en, this message translates to:
  /// **'Drop files to send them'**
  String get attachmentDropHint;

  /// No description provided for @attachmentProblemMissing.
  ///
  /// In en, this message translates to:
  /// **'This file no longer exists'**
  String get attachmentProblemMissing;

  /// No description provided for @attachmentProblemStale.
  ///
  /// In en, this message translates to:
  /// **'Access to this file has expired. Add it again.'**
  String get attachmentProblemStale;

  /// No description provided for @attachmentProblemNotShared.
  ///
  /// In en, this message translates to:
  /// **'Meteor was not given access to this file. Drop it from a file manager or pick it again.'**
  String get attachmentProblemNotShared;

  /// No description provided for @attachmentProblemPortalFailed.
  ///
  /// In en, this message translates to:
  /// **'The files could not be received through the desktop portal. Try again or pick them instead.'**
  String get attachmentProblemPortalFailed;

  /// No description provided for @attachmentProblemPermission.
  ///
  /// In en, this message translates to:
  /// **'No permission to read this file'**
  String get attachmentProblemPermission;

  /// No description provided for @attachmentProblemFolder.
  ///
  /// In en, this message translates to:
  /// **'Folders cannot be sent'**
  String get attachmentProblemFolder;

  /// No description provided for @attachmentProblemUnreadable.
  ///
  /// In en, this message translates to:
  /// **'This file cannot be read'**
  String get attachmentProblemUnreadable;

  /// No description provided for @attachmentAddFailed.
  ///
  /// In en, this message translates to:
  /// **'The attachments could not be added'**
  String get attachmentAddFailed;

  /// No description provided for @attachmentPasteUnreadable.
  ///
  /// In en, this message translates to:
  /// **'The copied image could not be read from the clipboard'**
  String get attachmentPasteUnreadable;

  /// No description provided for @attachmentPasteUndecodable.
  ///
  /// In en, this message translates to:
  /// **'The copied image is damaged or in an unsupported format'**
  String get attachmentPasteUndecodable;

  /// No description provided for @attachmentPasteUnencodable.
  ///
  /// In en, this message translates to:
  /// **'The copied image could not be converted for sending'**
  String get attachmentPasteUnencodable;

  /// No description provided for @transferPreparingUpload.
  ///
  /// In en, this message translates to:
  /// **'Waiting to upload…'**
  String get transferPreparingUpload;

  /// No description provided for @transferPreparingDownload.
  ///
  /// In en, this message translates to:
  /// **'Starting download…'**
  String get transferPreparingDownload;

  /// No description provided for @transferEncrypting.
  ///
  /// In en, this message translates to:
  /// **'Encrypting…'**
  String get transferEncrypting;

  /// No description provided for @transferUploading.
  ///
  /// In en, this message translates to:
  /// **'Uploading…'**
  String get transferUploading;

  /// No description provided for @transferSending.
  ///
  /// In en, this message translates to:
  /// **'Sending…'**
  String get transferSending;

  /// No description provided for @transferDownloading.
  ///
  /// In en, this message translates to:
  /// **'Downloading…'**
  String get transferDownloading;

  /// No description provided for @transferDecrypting.
  ///
  /// In en, this message translates to:
  /// **'Decrypting…'**
  String get transferDecrypting;

  /// No description provided for @transferSaving.
  ///
  /// In en, this message translates to:
  /// **'Saving…'**
  String get transferSaving;

  /// No description provided for @transferSent.
  ///
  /// In en, this message translates to:
  /// **'Sent'**
  String get transferSent;

  /// No description provided for @transferSaved.
  ///
  /// In en, this message translates to:
  /// **'Saved'**
  String get transferSaved;

  /// No description provided for @transferCancelled.
  ///
  /// In en, this message translates to:
  /// **'Cancelled'**
  String get transferCancelled;

  /// No description provided for @transferWaitingToRetry.
  ///
  /// In en, this message translates to:
  /// **'Upload interrupted, retrying automatically…'**
  String get transferWaitingToRetry;

  /// No description provided for @transferUploadFailed.
  ///
  /// In en, this message translates to:
  /// **'Upload failed'**
  String get transferUploadFailed;

  /// No description provided for @transferDownloadFailed.
  ///
  /// In en, this message translates to:
  /// **'Download failed'**
  String get transferDownloadFailed;

  /// Bytes transferred so far against the file size, e.g. 1.2 MB of 5.0 MB.
  ///
  /// In en, this message translates to:
  /// **'{transferred} of {total}'**
  String transferBytesOfTotal(String transferred, String total);

  /// No description provided for @transferFailureNetwork.
  ///
  /// In en, this message translates to:
  /// **'No connection to the server'**
  String get transferFailureNetwork;

  /// No description provided for @transferFailureTimeout.
  ///
  /// In en, this message translates to:
  /// **'The server took too long to respond'**
  String get transferFailureTimeout;

  /// No description provided for @transferFailureRateLimited.
  ///
  /// In en, this message translates to:
  /// **'The server is limiting requests'**
  String get transferFailureRateLimited;

  /// No description provided for @transferFailureForbidden.
  ///
  /// In en, this message translates to:
  /// **'Not allowed by the server'**
  String get transferFailureForbidden;

  /// No description provided for @transferFailureSignedOut.
  ///
  /// In en, this message translates to:
  /// **'Signed out, sign in again'**
  String get transferFailureSignedOut;

  /// No description provided for @transferFailureNotFound.
  ///
  /// In en, this message translates to:
  /// **'The file is no longer on the server'**
  String get transferFailureNotFound;

  /// No description provided for @transferFailureTooLarge.
  ///
  /// In en, this message translates to:
  /// **'The file is too large for the server'**
  String get transferFailureTooLarge;

  /// No description provided for @transferFailureServer.
  ///
  /// In en, this message translates to:
  /// **'Server error'**
  String get transferFailureServer;

  /// No description provided for @transferFailureUnsupported.
  ///
  /// In en, this message translates to:
  /// **'The server doesn\'t support this'**
  String get transferFailureUnsupported;

  /// No description provided for @transferFailureInvalid.
  ///
  /// In en, this message translates to:
  /// **'The server did not accept the request'**
  String get transferFailureInvalid;

  /// No description provided for @transferFailureDecryption.
  ///
  /// In en, this message translates to:
  /// **'The file is damaged or could not be decrypted'**
  String get transferFailureDecryption;

  /// No description provided for @transferFailureSaveDenied.
  ///
  /// In en, this message translates to:
  /// **'The chosen location cannot be written to'**
  String get transferFailureSaveDenied;

  /// No description provided for @transferFailureStorageFull.
  ///
  /// In en, this message translates to:
  /// **'Not enough storage space'**
  String get transferFailureStorageFull;

  /// No description provided for @transferFailureFileChanged.
  ///
  /// In en, this message translates to:
  /// **'The file changed or is gone'**
  String get transferFailureFileChanged;

  /// No description provided for @transferFailureUnknown.
  ///
  /// In en, this message translates to:
  /// **'Something went wrong'**
  String get transferFailureUnknown;

  /// No description provided for @transferCancel.
  ///
  /// In en, this message translates to:
  /// **'Cancel'**
  String get transferCancel;

  /// No description provided for @transferRetry.
  ///
  /// In en, this message translates to:
  /// **'Retry'**
  String get transferRetry;

  /// No description provided for @transferDismiss.
  ///
  /// In en, this message translates to:
  /// **'Remove from list'**
  String get transferDismiss;

  /// No description provided for @transfersTitle.
  ///
  /// In en, this message translates to:
  /// **'Transfers'**
  String get transfersTitle;

  /// No description provided for @transfersButtonTooltip.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =0{Transfers} =1{Transfers, 1 running} other{Transfers, {count} running}}'**
  String transfersButtonTooltip(int count);

  /// No description provided for @transfersEmpty.
  ///
  /// In en, this message translates to:
  /// **'No uploads or downloads'**
  String get transfersEmpty;

  /// No description provided for @transfersClearFinished.
  ///
  /// In en, this message translates to:
  /// **'Clear finished'**
  String get transfersClearFinished;

  /// No description provided for @transferFileFailedTapToRetry.
  ///
  /// In en, this message translates to:
  /// **'{reason}, tap to try again'**
  String transferFileFailedTapToRetry(String reason);

  /// No description provided for @messageFileSaveCancelled.
  ///
  /// In en, this message translates to:
  /// **'Not saved'**
  String get messageFileSaveCancelled;

  /// No description provided for @messageFileExporting.
  ///
  /// In en, this message translates to:
  /// **'Saving…'**
  String get messageFileExporting;

  /// No description provided for @avatarCropTitle.
  ///
  /// In en, this message translates to:
  /// **'Crop avatar'**
  String get avatarCropTitle;

  /// No description provided for @avatarCropPreview.
  ///
  /// In en, this message translates to:
  /// **'Avatar preview'**
  String get avatarCropPreview;

  /// No description provided for @avatarCropHint.
  ///
  /// In en, this message translates to:
  /// **'Drag to reposition. Pinch, scroll or use the slider to zoom.'**
  String get avatarCropHint;

  /// No description provided for @avatarCropAnimatedNote.
  ///
  /// In en, this message translates to:
  /// **'Animated images are saved as a still of their first frame.'**
  String get avatarCropAnimatedNote;

  /// No description provided for @avatarCropZoomIn.
  ///
  /// In en, this message translates to:
  /// **'Zoom in'**
  String get avatarCropZoomIn;

  /// No description provided for @avatarCropZoomOut.
  ///
  /// In en, this message translates to:
  /// **'Zoom out'**
  String get avatarCropZoomOut;

  /// No description provided for @avatarCropZoomValue.
  ///
  /// In en, this message translates to:
  /// **'Zoom {zoom}×'**
  String avatarCropZoomValue(String zoom);

  /// Accessibility label of a video message's play button.
  ///
  /// In en, this message translates to:
  /// **'Play video {fileName}'**
  String messageVideoPlay(String fileName);

  /// No description provided for @videoPlayerPreparing.
  ///
  /// In en, this message translates to:
  /// **'Preparing the video…'**
  String get videoPlayerPreparing;

  /// No description provided for @videoPlayerLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'The video could not be loaded.'**
  String get videoPlayerLoadFailed;

  /// No description provided for @videoPlayerPlay.
  ///
  /// In en, this message translates to:
  /// **'Play'**
  String get videoPlayerPlay;

  /// No description provided for @videoPlayerPause.
  ///
  /// In en, this message translates to:
  /// **'Pause'**
  String get videoPlayerPause;

  /// No description provided for @playbackMissingCodecsTitle.
  ///
  /// In en, this message translates to:
  /// **'Codecs needed to play this are not installed'**
  String get playbackMissingCodecsTitle;

  /// GStreamer's descriptions of the missing decoders, joined by commas.
  ///
  /// In en, this message translates to:
  /// **'Missing: {codecs}'**
  String playbackMissingCodecsList(String codecs);

  /// No description provided for @playbackInstallCodecsFlatpak.
  ///
  /// In en, this message translates to:
  /// **'Install the codecs extension from Flathub, then try again:'**
  String get playbackInstallCodecsFlatpak;

  /// No description provided for @playbackInstallCodecsSystem.
  ///
  /// In en, this message translates to:
  /// **'Install the GStreamer plugins gst-libav, gst-plugins-good and gst-plugins-bad with your distribution\'s package manager, then try again.'**
  String get playbackInstallCodecsSystem;

  /// No description provided for @playbackUnavailableTitle.
  ///
  /// In en, this message translates to:
  /// **'Media playback is not available'**
  String get playbackUnavailableTitle;

  /// No description provided for @playbackUnavailableBody.
  ///
  /// In en, this message translates to:
  /// **'Meteor plays media with GStreamer, which could not be loaded. Install GStreamer with gst-plugins-base and gst-plugins-good, then restart Meteor.'**
  String get playbackUnavailableBody;

  /// No description provided for @playbackFailedTitle.
  ///
  /// In en, this message translates to:
  /// **'This cannot be played here'**
  String get playbackFailedTitle;

  /// No description provided for @playbackFailedBody.
  ///
  /// In en, this message translates to:
  /// **'Download it to open it in another app.'**
  String get playbackFailedBody;

  /// No description provided for @playbackTooLargeTitle.
  ///
  /// In en, this message translates to:
  /// **'Too large to play here'**
  String get playbackTooLargeTitle;

  /// No description provided for @playbackTooLargeBody.
  ///
  /// In en, this message translates to:
  /// **'Download it to play it in another app.'**
  String get playbackTooLargeBody;

  /// No description provided for @playbackDownload.
  ///
  /// In en, this message translates to:
  /// **'Download'**
  String get playbackDownload;

  /// No description provided for @identityWarningChanged.
  ///
  /// In en, this message translates to:
  /// **'{name}\'s identity has changed'**
  String identityWarningChanged(String name);

  /// No description provided for @identityWarningManyChanged.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 member\'s identity has changed} other{{count} members\' identities have changed}}'**
  String identityWarningManyChanged(int count);

  /// No description provided for @identityWarningVerifiedHint.
  ///
  /// In en, this message translates to:
  /// **'You had verified them. Verify them again, or accept the new identity if you trust it.'**
  String get identityWarningVerifiedHint;

  /// No description provided for @identityWarningPinnedHint.
  ///
  /// In en, this message translates to:
  /// **'They may have reset their encryption identity.'**
  String get identityWarningPinnedHint;

  /// No description provided for @identityWarningManyHint.
  ///
  /// In en, this message translates to:
  /// **'Review each of them before you continue.'**
  String get identityWarningManyHint;

  /// No description provided for @identityWarningVerificationRequested.
  ///
  /// In en, this message translates to:
  /// **'Verification request sent. The warning goes away once they accept it and you compare emoji.'**
  String get identityWarningVerificationRequested;

  /// No description provided for @identityWarningVerifyAgain.
  ///
  /// In en, this message translates to:
  /// **'Verify again'**
  String get identityWarningVerifyAgain;

  /// No description provided for @identityWarningAcknowledge.
  ///
  /// In en, this message translates to:
  /// **'Got it'**
  String get identityWarningAcknowledge;

  /// No description provided for @identityWarningReview.
  ///
  /// In en, this message translates to:
  /// **'Review'**
  String get identityWarningReview;

  /// No description provided for @identityWarningAcknowledgeFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not accept the new identity'**
  String get identityWarningAcknowledgeFailed;

  /// No description provided for @userProfileWithdrawVerification.
  ///
  /// In en, this message translates to:
  /// **'Withdraw verification'**
  String get userProfileWithdrawVerification;

  /// No description provided for @userProfileWithdrawVerificationConfirm.
  ///
  /// In en, this message translates to:
  /// **'Withdraw your verification of {name}? Their new identity will be treated as unverified, and messages held back for it can be sent again.'**
  String userProfileWithdrawVerificationConfirm(String name);

  /// No description provided for @userProfileWithdrawVerificationConfirmAction.
  ///
  /// In en, this message translates to:
  /// **'Withdraw'**
  String get userProfileWithdrawVerificationConfirmAction;

  /// No description provided for @userProfileWithdrawVerificationFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not withdraw the verification'**
  String get userProfileWithdrawVerificationFailed;

  /// No description provided for @memberIdentityVerified.
  ///
  /// In en, this message translates to:
  /// **'Verified'**
  String get memberIdentityVerified;

  /// No description provided for @memberIdentityChanged.
  ///
  /// In en, this message translates to:
  /// **'Identity changed'**
  String get memberIdentityChanged;

  /// No description provided for @memberIdentityAccept.
  ///
  /// In en, this message translates to:
  /// **'Accept new identity'**
  String get memberIdentityAccept;

  /// No description provided for @roomDetailsSecurity.
  ///
  /// In en, this message translates to:
  /// **'Security & privacy'**
  String get roomDetailsSecurity;

  /// No description provided for @roomSecurityTitle.
  ///
  /// In en, this message translates to:
  /// **'Security & privacy'**
  String get roomSecurityTitle;

  /// No description provided for @roomSecurityLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load the security settings'**
  String get roomSecurityLoadFailed;

  /// No description provided for @roomSecurityReadOnly.
  ///
  /// In en, this message translates to:
  /// **'You don\'t have permission to change these settings, but you can add addresses'**
  String get roomSecurityReadOnly;

  /// No description provided for @roomSecurityAccessTitle.
  ///
  /// In en, this message translates to:
  /// **'Who can join'**
  String get roomSecurityAccessTitle;

  /// No description provided for @roomSecurityJoinInvite.
  ///
  /// In en, this message translates to:
  /// **'Invite only'**
  String get roomSecurityJoinInvite;

  /// No description provided for @roomSecurityJoinInviteHelp.
  ///
  /// In en, this message translates to:
  /// **'Only invited people can join'**
  String get roomSecurityJoinInviteHelp;

  /// No description provided for @roomSecurityJoinKnock.
  ///
  /// In en, this message translates to:
  /// **'Ask to join'**
  String get roomSecurityJoinKnock;

  /// No description provided for @roomSecurityJoinKnockHelp.
  ///
  /// In en, this message translates to:
  /// **'Anyone can ask to join; members decide whether to invite them'**
  String get roomSecurityJoinKnockHelp;

  /// No description provided for @roomSecurityJoinSpaces.
  ///
  /// In en, this message translates to:
  /// **'Space members'**
  String get roomSecurityJoinSpaces;

  /// No description provided for @roomSecurityJoinSpacesHelp.
  ///
  /// In en, this message translates to:
  /// **'Members of the spaces you choose can join without an invite'**
  String get roomSecurityJoinSpacesHelp;

  /// No description provided for @roomSecurityJoinSpacesChosen.
  ///
  /// In en, this message translates to:
  /// **'Members of {spaces} can join without an invite'**
  String roomSecurityJoinSpacesChosen(String spaces);

  /// No description provided for @roomSecurityJoinKnockSpaces.
  ///
  /// In en, this message translates to:
  /// **'Space members, or ask to join'**
  String get roomSecurityJoinKnockSpaces;

  /// No description provided for @roomSecurityJoinKnockSpacesHelp.
  ///
  /// In en, this message translates to:
  /// **'Members of the chosen spaces can join without an invite; anyone else can ask to join'**
  String get roomSecurityJoinKnockSpacesHelp;

  /// No description provided for @roomSecurityJoinKnockSpacesChosen.
  ///
  /// In en, this message translates to:
  /// **'Members of {spaces} can join without an invite; anyone else can ask to join'**
  String roomSecurityJoinKnockSpacesChosen(String spaces);

  /// No description provided for @roomSecurityJoinPublic.
  ///
  /// In en, this message translates to:
  /// **'Anyone'**
  String get roomSecurityJoinPublic;

  /// No description provided for @roomSecurityJoinPublicHelp.
  ///
  /// In en, this message translates to:
  /// **'Anyone who finds the room can join'**
  String get roomSecurityJoinPublicHelp;

  /// No description provided for @roomSecurityJoinOther.
  ///
  /// In en, this message translates to:
  /// **'This room uses a join rule Meteor doesn\'t know'**
  String get roomSecurityJoinOther;

  /// No description provided for @roomSecurityChooseSpaces.
  ///
  /// In en, this message translates to:
  /// **'Choose spaces'**
  String get roomSecurityChooseSpaces;

  /// No description provided for @roomSecurityChooseSpacesHelp.
  ///
  /// In en, this message translates to:
  /// **'Members of these spaces can join without an invite.'**
  String get roomSecurityChooseSpacesHelp;

  /// No description provided for @roomSecurityNoSpaces.
  ///
  /// In en, this message translates to:
  /// **'You haven\'t joined any space yet.'**
  String get roomSecurityNoSpaces;

  /// No description provided for @roomSecurityJoinRuleFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not change who can join'**
  String get roomSecurityJoinRuleFailed;

  /// No description provided for @roomSecurityHistoryTitle.
  ///
  /// In en, this message translates to:
  /// **'Who can read history'**
  String get roomSecurityHistoryTitle;

  /// No description provided for @roomSecurityHistoryShared.
  ///
  /// In en, this message translates to:
  /// **'Members, including messages from before they joined'**
  String get roomSecurityHistoryShared;

  /// No description provided for @roomSecurityHistoryInvited.
  ///
  /// In en, this message translates to:
  /// **'Members, from the moment they were invited'**
  String get roomSecurityHistoryInvited;

  /// No description provided for @roomSecurityHistoryJoined.
  ///
  /// In en, this message translates to:
  /// **'Members, from the moment they joined'**
  String get roomSecurityHistoryJoined;

  /// No description provided for @roomSecurityHistoryWorldReadable.
  ///
  /// In en, this message translates to:
  /// **'Anyone, even without joining'**
  String get roomSecurityHistoryWorldReadable;

  /// No description provided for @roomSecurityHistoryHelp.
  ///
  /// In en, this message translates to:
  /// **'Changes only apply to messages sent from now on.'**
  String get roomSecurityHistoryHelp;

  /// No description provided for @roomSecurityHistoryFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not change who can read history'**
  String get roomSecurityHistoryFailed;

  /// No description provided for @roomSecurityEncryptionTitle.
  ///
  /// In en, this message translates to:
  /// **'Encryption'**
  String get roomSecurityEncryptionTitle;

  /// No description provided for @roomSecurityEncryptionOn.
  ///
  /// In en, this message translates to:
  /// **'End-to-end encrypted'**
  String get roomSecurityEncryptionOn;

  /// No description provided for @roomSecurityEncryptionOnHelp.
  ///
  /// In en, this message translates to:
  /// **'Messages can only be read by the members\' devices. Encryption can\'t be turned off.'**
  String get roomSecurityEncryptionOnHelp;

  /// No description provided for @roomSecurityEncryptionUnknown.
  ///
  /// In en, this message translates to:
  /// **'Confirming whether the room is encrypted'**
  String get roomSecurityEncryptionUnknown;

  /// No description provided for @roomSecurityEncryptionUnknownHelp.
  ///
  /// In en, this message translates to:
  /// **'Encryption can be enabled once the homeserver confirms it\'s still off.'**
  String get roomSecurityEncryptionUnknownHelp;

  /// No description provided for @roomSecurityEncryptionEnable.
  ///
  /// In en, this message translates to:
  /// **'Enable end-to-end encryption'**
  String get roomSecurityEncryptionEnable;

  /// No description provided for @roomSecurityEncryptionEnableHelp.
  ///
  /// In en, this message translates to:
  /// **'Once enabled, encryption can\'t be turned off.'**
  String get roomSecurityEncryptionEnableHelp;

  /// No description provided for @roomSecurityEncryptionConfirmTitle.
  ///
  /// In en, this message translates to:
  /// **'Enable encryption?'**
  String get roomSecurityEncryptionConfirmTitle;

  /// No description provided for @roomSecurityEncryptionConfirmBody.
  ///
  /// In en, this message translates to:
  /// **'Once enabled, encryption for this room can\'t be turned off.\n\nOnly the members\' devices will be able to read new messages. Bridges and bots that don\'t support encryption will stop working, and messages can\'t be found by searching on the server.\n\nPeople who join later can\'t read earlier messages unless someone shares the keys with them.'**
  String get roomSecurityEncryptionConfirmBody;

  /// No description provided for @roomSecurityEncryptionConfirm.
  ///
  /// In en, this message translates to:
  /// **'Enable encryption'**
  String get roomSecurityEncryptionConfirm;

  /// No description provided for @roomSecurityEncryptionFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not enable encryption'**
  String get roomSecurityEncryptionFailed;

  /// No description provided for @roomSecurityDirectoryTitle.
  ///
  /// In en, this message translates to:
  /// **'Room directory'**
  String get roomSecurityDirectoryTitle;

  /// No description provided for @roomSecurityDirectoryPublish.
  ///
  /// In en, this message translates to:
  /// **'Publish in the room directory'**
  String get roomSecurityDirectoryPublish;

  /// No description provided for @roomSecurityDirectoryPublishHelp.
  ///
  /// In en, this message translates to:
  /// **'People can find this room by searching the directory of {server}'**
  String roomSecurityDirectoryPublishHelp(String server);

  /// No description provided for @roomSecurityDirectoryUnknown.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t check whether the room is published'**
  String get roomSecurityDirectoryUnknown;

  /// No description provided for @roomSecurityDirectoryFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not change the room directory listing'**
  String get roomSecurityDirectoryFailed;

  /// No description provided for @roomSecurityAddressesTitle.
  ///
  /// In en, this message translates to:
  /// **'Addresses'**
  String get roomSecurityAddressesTitle;

  /// No description provided for @roomSecurityAddressesEmpty.
  ///
  /// In en, this message translates to:
  /// **'This room has no address yet'**
  String get roomSecurityAddressesEmpty;

  /// No description provided for @roomSecurityAddressesUnknown.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load the addresses on {server}'**
  String roomSecurityAddressesUnknown(String server);

  /// No description provided for @roomSecurityMainAddress.
  ///
  /// In en, this message translates to:
  /// **'Main address'**
  String get roomSecurityMainAddress;

  /// No description provided for @roomSecurityMakeMainAddress.
  ///
  /// In en, this message translates to:
  /// **'Make main address'**
  String get roomSecurityMakeMainAddress;

  /// No description provided for @roomSecurityAddressActions.
  ///
  /// In en, this message translates to:
  /// **'Actions for {address}'**
  String roomSecurityAddressActions(String address);

  /// No description provided for @roomSecurityMainAddressFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not change the main address'**
  String get roomSecurityMainAddressFailed;

  /// No description provided for @roomSecurityRemoveAddressFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not remove {address}'**
  String roomSecurityRemoveAddressFailed(String address);

  /// No description provided for @roomSecurityAddAddress.
  ///
  /// In en, this message translates to:
  /// **'Add address'**
  String get roomSecurityAddAddress;

  /// No description provided for @roomSecurityAddressLabel.
  ///
  /// In en, this message translates to:
  /// **'Address'**
  String get roomSecurityAddressLabel;

  /// No description provided for @roomSecurityAddressMalformed.
  ///
  /// In en, this message translates to:
  /// **'Addresses can\'t contain spaces, # or :'**
  String get roomSecurityAddressMalformed;

  /// No description provided for @roomSecurityAddressTaken.
  ///
  /// In en, this message translates to:
  /// **'This address is already in use'**
  String get roomSecurityAddressTaken;

  /// No description provided for @roomSecurityAddAddressFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not add the address'**
  String get roomSecurityAddAddressFailed;

  /// No description provided for @roomSecurityAddedNotMain.
  ///
  /// In en, this message translates to:
  /// **'{address} was added but couldn\'t be made the main address'**
  String roomSecurityAddedNotMain(String address);

  /// No description provided for @roomSecurityAdd.
  ///
  /// In en, this message translates to:
  /// **'Add'**
  String get roomSecurityAdd;

  /// No description provided for @roomDetailsRoles.
  ///
  /// In en, this message translates to:
  /// **'Roles & permissions'**
  String get roomDetailsRoles;

  /// No description provided for @rolesTitle.
  ///
  /// In en, this message translates to:
  /// **'Roles & permissions'**
  String get rolesTitle;

  /// No description provided for @rolesLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load the roles and permissions'**
  String get rolesLoadFailed;

  /// No description provided for @rolesReadOnly.
  ///
  /// In en, this message translates to:
  /// **'You don\'t have permission to change roles or permissions'**
  String get rolesReadOnly;

  /// No description provided for @rolesAdminsTitle.
  ///
  /// In en, this message translates to:
  /// **'Admins'**
  String get rolesAdminsTitle;

  /// No description provided for @rolesModeratorsTitle.
  ///
  /// In en, this message translates to:
  /// **'Moderators'**
  String get rolesModeratorsTitle;

  /// No description provided for @rolesNoAdmins.
  ///
  /// In en, this message translates to:
  /// **'No admins'**
  String get rolesNoAdmins;

  /// No description provided for @rolesNoModerators.
  ///
  /// In en, this message translates to:
  /// **'No moderators'**
  String get rolesNoModerators;

  /// No description provided for @rolesMembersLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load the admins and moderators'**
  String get rolesMembersLoadFailed;

  /// No description provided for @rolesYou.
  ///
  /// In en, this message translates to:
  /// **'You'**
  String get rolesYou;

  /// No description provided for @rolesMemberActions.
  ///
  /// In en, this message translates to:
  /// **'Role actions for {name}'**
  String rolesMemberActions(String name);

  /// No description provided for @rolesRemoveRole.
  ///
  /// In en, this message translates to:
  /// **'Remove role'**
  String get rolesRemoveRole;

  /// No description provided for @rolesRemoveRoleFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not remove the role of {name}'**
  String rolesRemoveRoleFailed(String name);

  /// No description provided for @rolesRemoveOwnRoleTitle.
  ///
  /// In en, this message translates to:
  /// **'Remove your own role?'**
  String get rolesRemoveOwnRoleTitle;

  /// No description provided for @rolesRemoveOwnRoleBody.
  ///
  /// In en, this message translates to:
  /// **'You will become a member. You cannot undo this yourself: only someone with a higher role can give it back.'**
  String get rolesRemoveOwnRoleBody;

  /// No description provided for @rolesLosePermissionsWarning.
  ///
  /// In en, this message translates to:
  /// **'You will no longer be able to change roles and permissions in this room.'**
  String get rolesLosePermissionsWarning;

  /// No description provided for @rolesRemoveOwnRoleConfirm.
  ///
  /// In en, this message translates to:
  /// **'Remove my role'**
  String get rolesRemoveOwnRoleConfirm;

  /// No description provided for @rolesPermissionsHelp.
  ///
  /// In en, this message translates to:
  /// **'Choose the lowest role that can do each of these.'**
  String get rolesPermissionsHelp;

  /// No description provided for @rolesMessagesTitle.
  ///
  /// In en, this message translates to:
  /// **'Messages and content'**
  String get rolesMessagesTitle;

  /// No description provided for @rolesMembershipTitle.
  ///
  /// In en, this message translates to:
  /// **'Member moderation'**
  String get rolesMembershipTitle;

  /// No description provided for @rolesDetailsTitle.
  ///
  /// In en, this message translates to:
  /// **'Room details'**
  String get rolesDetailsTitle;

  /// No description provided for @rolesSettingsTitle.
  ///
  /// In en, this message translates to:
  /// **'Room settings'**
  String get rolesSettingsTitle;

  /// No description provided for @rolesActionSendMessages.
  ///
  /// In en, this message translates to:
  /// **'Send messages'**
  String get rolesActionSendMessages;

  /// No description provided for @rolesActionRedactOthers.
  ///
  /// In en, this message translates to:
  /// **'Delete messages from others'**
  String get rolesActionRedactOthers;

  /// No description provided for @rolesActionPinMessages.
  ///
  /// In en, this message translates to:
  /// **'Pin messages'**
  String get rolesActionPinMessages;

  /// No description provided for @rolesActionNotifyRoom.
  ///
  /// In en, this message translates to:
  /// **'Notify the whole room (@room)'**
  String get rolesActionNotifyRoom;

  /// No description provided for @rolesActionInvite.
  ///
  /// In en, this message translates to:
  /// **'Invite people'**
  String get rolesActionInvite;

  /// No description provided for @rolesActionKick.
  ///
  /// In en, this message translates to:
  /// **'Remove people'**
  String get rolesActionKick;

  /// No description provided for @rolesActionBan.
  ///
  /// In en, this message translates to:
  /// **'Ban people'**
  String get rolesActionBan;

  /// No description provided for @rolesActionChangeName.
  ///
  /// In en, this message translates to:
  /// **'Change the room name'**
  String get rolesActionChangeName;

  /// No description provided for @rolesActionChangeTopic.
  ///
  /// In en, this message translates to:
  /// **'Change the topic'**
  String get rolesActionChangeTopic;

  /// No description provided for @rolesActionChangeAvatar.
  ///
  /// In en, this message translates to:
  /// **'Change the room avatar'**
  String get rolesActionChangeAvatar;

  /// No description provided for @rolesActionChangeJoinRule.
  ///
  /// In en, this message translates to:
  /// **'Change who can join'**
  String get rolesActionChangeJoinRule;

  /// No description provided for @rolesActionChangeHistoryVisibility.
  ///
  /// In en, this message translates to:
  /// **'Change who can read the history'**
  String get rolesActionChangeHistoryVisibility;

  /// No description provided for @rolesActionEnableEncryption.
  ///
  /// In en, this message translates to:
  /// **'Enable encryption'**
  String get rolesActionEnableEncryption;

  /// No description provided for @rolesActionChangePowerLevels.
  ///
  /// In en, this message translates to:
  /// **'Change roles and permissions'**
  String get rolesActionChangePowerLevels;

  /// No description provided for @rolesActionChangeOtherSettings.
  ///
  /// In en, this message translates to:
  /// **'Change other settings'**
  String get rolesActionChangeOtherSettings;

  /// No description provided for @rolesCustomLevel.
  ///
  /// In en, this message translates to:
  /// **'Custom ({level})'**
  String rolesCustomLevel(int level);

  /// No description provided for @rolesAboveOwnRole.
  ///
  /// In en, this message translates to:
  /// **'Needs a higher role than yours'**
  String get rolesAboveOwnRole;

  /// No description provided for @rolesThresholdFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not change “{permission}”'**
  String rolesThresholdFailed(String permission);

  /// No description provided for @knockRequestsTitle.
  ///
  /// In en, this message translates to:
  /// **'Requests to join'**
  String get knockRequestsTitle;

  /// No description provided for @knockRequestsEmpty.
  ///
  /// In en, this message translates to:
  /// **'No pending requests to join'**
  String get knockRequestsEmpty;

  /// No description provided for @knockRequestsPendingCount.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 pending} other{{count} pending}}'**
  String knockRequestsPendingCount(int count);

  /// No description provided for @knockRequestsAccept.
  ///
  /// In en, this message translates to:
  /// **'Accept'**
  String get knockRequestsAccept;

  /// No description provided for @knockRequestsDecline.
  ///
  /// In en, this message translates to:
  /// **'Decline'**
  String get knockRequestsDecline;

  /// No description provided for @knockRequestsDeclineAndBan.
  ///
  /// In en, this message translates to:
  /// **'Decline and ban'**
  String get knockRequestsDeclineAndBan;

  /// No description provided for @knockRequestsAcceptFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not accept {name}\'s request'**
  String knockRequestsAcceptFailed(String name);

  /// No description provided for @knockRequestsDeclineFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not decline {name}\'s request'**
  String knockRequestsDeclineFailed(String name);

  /// No description provided for @knockRequestsBanFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not decline and ban {name}'**
  String knockRequestsBanFailed(String name);

  /// No description provided for @knockRequestsNoLongerPending.
  ///
  /// In en, this message translates to:
  /// **'The request was withdrawn or already answered'**
  String get knockRequestsNoLongerPending;

  /// No description provided for @knockRequestsDeclineTitle.
  ///
  /// In en, this message translates to:
  /// **'Decline {name}\'s request?'**
  String knockRequestsDeclineTitle(String name);

  /// No description provided for @knockRequestsDeclineDescription.
  ///
  /// In en, this message translates to:
  /// **'They can ask to join again later.'**
  String get knockRequestsDeclineDescription;

  /// No description provided for @knockRequestsBanTitle.
  ///
  /// In en, this message translates to:
  /// **'Decline and ban {name}?'**
  String knockRequestsBanTitle(String name);

  /// No description provided for @knockRequestsBanDescription.
  ///
  /// In en, this message translates to:
  /// **'They can neither join nor ask to join again until they are unbanned.'**
  String get knockRequestsBanDescription;

  /// No description provided for @knockRequestsReasonHelp.
  ///
  /// In en, this message translates to:
  /// **'Visible to them and to the room\'s members'**
  String get knockRequestsReasonHelp;

  /// No description provided for @knockRequestsBannerOne.
  ///
  /// In en, this message translates to:
  /// **'{name} asks to join this room'**
  String knockRequestsBannerOne(String name);

  /// No description provided for @knockRequestsBannerMany.
  ///
  /// In en, this message translates to:
  /// **'{count} people ask to join this room'**
  String knockRequestsBannerMany(int count);

  /// No description provided for @knockRequestsView.
  ///
  /// In en, this message translates to:
  /// **'View'**
  String get knockRequestsView;

  /// No description provided for @knockRequestsDismiss.
  ///
  /// In en, this message translates to:
  /// **'Dismiss'**
  String get knockRequestsDismiss;

  /// No description provided for @knockDialogTitle.
  ///
  /// In en, this message translates to:
  /// **'Ask to join {roomName}'**
  String knockDialogTitle(String roomName);

  /// No description provided for @knockDialogDescription.
  ///
  /// In en, this message translates to:
  /// **'The room\'s members decide whether to let you in. Until then you can withdraw the request.'**
  String get knockDialogDescription;

  /// No description provided for @knockDialogReason.
  ///
  /// In en, this message translates to:
  /// **'Message (optional)'**
  String get knockDialogReason;

  /// No description provided for @knockDialogReasonHelp.
  ///
  /// In en, this message translates to:
  /// **'Visible to the room\'s members'**
  String get knockDialogReasonHelp;

  /// No description provided for @knockDialogSend.
  ///
  /// In en, this message translates to:
  /// **'Send request'**
  String get knockDialogSend;

  /// No description provided for @knockFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not ask to join'**
  String get knockFailed;

  /// No description provided for @knockPending.
  ///
  /// In en, this message translates to:
  /// **'Request sent, waiting for approval'**
  String get knockPending;

  /// No description provided for @knockAccepted.
  ///
  /// In en, this message translates to:
  /// **'Your request was accepted'**
  String get knockAccepted;

  /// No description provided for @knockDeclined.
  ///
  /// In en, this message translates to:
  /// **'Your request was declined'**
  String get knockDeclined;

  /// No description provided for @knockBanned.
  ///
  /// In en, this message translates to:
  /// **'You are banned from this room'**
  String get knockBanned;

  /// No description provided for @knockWithdraw.
  ///
  /// In en, this message translates to:
  /// **'Withdraw'**
  String get knockWithdraw;

  /// No description provided for @knockWithdrawFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not withdraw the request'**
  String get knockWithdrawFailed;

  /// No description provided for @knockAskAgain.
  ///
  /// In en, this message translates to:
  /// **'Ask again'**
  String get knockAskAgain;

  /// No description provided for @newRoomJoinRule.
  ///
  /// In en, this message translates to:
  /// **'Who can join'**
  String get newRoomJoinRule;

  /// Banner shown in place of the composer once a room was upgraded to a new room.
  ///
  /// In en, this message translates to:
  /// **'This room has been replaced'**
  String get roomReplacedTitle;

  /// No description provided for @roomReplacedHint.
  ///
  /// In en, this message translates to:
  /// **'Messages can no longer be sent here. The conversation continues in the new room.'**
  String get roomReplacedHint;

  /// No description provided for @roomReplacedOpen.
  ///
  /// In en, this message translates to:
  /// **'Go to new room'**
  String get roomReplacedOpen;

  /// No description provided for @roomReplacedJoinFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not join the new room'**
  String get roomReplacedJoinFailed;

  /// Banner shown in place of the composer once the user is no longer in the open room: left from another session, removed, or seen on a page opened afterwards.
  ///
  /// In en, this message translates to:
  /// **'You\'re no longer in this room'**
  String get roomLeftTitle;

  /// No description provided for @roomLeftHint.
  ///
  /// In en, this message translates to:
  /// **'You left this room or were removed from it. Messages can no longer be sent here.'**
  String get roomLeftHint;

  /// Banner shown in place of the composer once the user was banned from the open room.
  ///
  /// In en, this message translates to:
  /// **'You were banned from this room'**
  String get roomBannedTitle;

  /// No description provided for @roomBannedHint.
  ///
  /// In en, this message translates to:
  /// **'Messages can no longer be sent here.'**
  String get roomBannedHint;

  /// Room list preview of a room that was upgraded, while the user has not joined the new room yet.
  ///
  /// In en, this message translates to:
  /// **'Replaced by a new room'**
  String get roomTileReplaced;

  /// No description provided for @messageListPredecessorHint.
  ///
  /// In en, this message translates to:
  /// **'This room continues an older conversation.'**
  String get messageListPredecessorHint;

  /// Button at the start of an upgraded room's timeline that opens the room it replaced.
  ///
  /// In en, this message translates to:
  /// **'View older messages'**
  String get messageListOpenPredecessor;

  /// No description provided for @roomDetailsUpgrade.
  ///
  /// In en, this message translates to:
  /// **'Upgrade room'**
  String get roomDetailsUpgrade;

  /// No description provided for @roomDetailsUpgradeSubtitle.
  ///
  /// In en, this message translates to:
  /// **'Move to room version {version}, recommended by your server'**
  String roomDetailsUpgradeSubtitle(String version);

  /// No description provided for @roomUpgradeTitle.
  ///
  /// In en, this message translates to:
  /// **'Upgrade this room?'**
  String get roomUpgradeTitle;

  /// No description provided for @roomUpgradeVersions.
  ///
  /// In en, this message translates to:
  /// **'Room version {current} → {target}'**
  String roomUpgradeVersions(String current, String target);

  /// No description provided for @roomUpgradeDescription.
  ///
  /// In en, this message translates to:
  /// **'A new room is created with the same name, topic, avatar, aliases and permissions, and this room is closed: no one can send messages here any more. Members are not moved: each of them has to join the new room, which this room points them to. Its history stays here and can still be opened from the new room. This cannot be undone.'**
  String get roomUpgradeDescription;

  /// No description provided for @roomUpgradeConfirm.
  ///
  /// In en, this message translates to:
  /// **'Upgrade'**
  String get roomUpgradeConfirm;

  /// No description provided for @roomUpgradeFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not upgrade the room'**
  String get roomUpgradeFailed;

  /// Separator between the names of people who reacted to a message.
  ///
  /// In en, this message translates to:
  /// **', '**
  String get messageReactionNameSeparator;

  /// A shortened list of people who reacted, followed by how many are left out.
  ///
  /// In en, this message translates to:
  /// **'{names} and {count} more'**
  String messageReactionNamesAndMore(String names, int count);

  /// Shown when hovering a reaction under a message.
  ///
  /// In en, this message translates to:
  /// **'{names} reacted with {reaction}'**
  String messageReactionSendersTooltip(String names, String reaction);

  /// Accessibility label of a reaction under a message.
  ///
  /// In en, this message translates to:
  /// **'{reaction}, {count, plural, =1{1 reaction} other{{count} reactions}}: {names}'**
  String messageReactionChipLabel(String reaction, int count, String names);

  /// Accessibility hint for long-pressing a reaction under a message.
  ///
  /// In en, this message translates to:
  /// **'Show who reacted'**
  String get messageReactionShowSenders;

  /// Title of the sheet listing who reacted to a message.
  ///
  /// In en, this message translates to:
  /// **'Reactions'**
  String get messageReactions;

  /// Accessibility label of a tab of one reaction in the reactions sheet.
  ///
  /// In en, this message translates to:
  /// **'{reaction}, {count}'**
  String messageReactionTab(String reaction, int count);

  /// No description provided for @chatRoomEditPollTitle.
  ///
  /// In en, this message translates to:
  /// **'Edit poll'**
  String get chatRoomEditPollTitle;

  /// Shown in the poll editor when a vote arrived after it was opened.
  ///
  /// In en, this message translates to:
  /// **'Someone has voted, so this poll can no longer be edited.'**
  String get chatRoomEditPollHasVotes;

  /// No description provided for @chatRoomEditPollEnded.
  ///
  /// In en, this message translates to:
  /// **'This poll has ended and can no longer be edited.'**
  String get chatRoomEditPollEnded;

  /// No description provided for @chatRoomEditPollFailed.
  ///
  /// In en, this message translates to:
  /// **'Failed to edit poll'**
  String get chatRoomEditPollFailed;

  /// Label of the setting for how many answers each voter may choose.
  ///
  /// In en, this message translates to:
  /// **'Choices per voter'**
  String get chatRoomPollMaxSelections;

  /// No description provided for @chatRoomPollMaxSelectionsDescription.
  ///
  /// In en, this message translates to:
  /// **'How many options each voter can pick'**
  String get chatRoomPollMaxSelectionsDescription;

  /// Accessibility label of a value in the choices per voter menu.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 choice} other{Up to {count} choices}}'**
  String chatRoomPollMaxSelectionsValue(int count);

  /// Button under a poll that lists who voted for each option.
  ///
  /// In en, this message translates to:
  /// **'Voters'**
  String get messagePollShowVoters;

  /// Hint under a multiple choice poll.
  ///
  /// In en, this message translates to:
  /// **'Choose up to {count}'**
  String messagePollChooseUpTo(int count);

  /// Status line of a multiple choice poll: the vote status, then how many options can be chosen.
  ///
  /// In en, this message translates to:
  /// **'{status} · {choices}'**
  String messagePollStatusWithChoices(String status, String choices);

  /// Accessibility label of a tab of one poll option in the voters sheet.
  ///
  /// In en, this message translates to:
  /// **'{answer}, {count, plural, =1{1 vote} other{{count} votes}}'**
  String messagePollVotersTab(String answer, int count);

  /// No description provided for @messagePollNoVoters.
  ///
  /// In en, this message translates to:
  /// **'Nobody chose this option'**
  String get messagePollNoVoters;

  /// No description provided for @chatBackgroundTitle.
  ///
  /// In en, this message translates to:
  /// **'Chat background'**
  String get chatBackgroundTitle;

  /// No description provided for @chatBackgroundNone.
  ///
  /// In en, this message translates to:
  /// **'None'**
  String get chatBackgroundNone;

  /// No description provided for @chatBackgroundFollowAccount.
  ///
  /// In en, this message translates to:
  /// **'Account default'**
  String get chatBackgroundFollowAccount;

  /// No description provided for @chatBackgroundChooseImage.
  ///
  /// In en, this message translates to:
  /// **'Choose image'**
  String get chatBackgroundChooseImage;

  /// Slider on the chat background page in dark mode: how much the chosen image is darkened.
  ///
  /// In en, this message translates to:
  /// **'Image dimming'**
  String get chatBackgroundImageDimming;

  /// Slider on the chat background page in light mode: how much the chosen image is covered by a light veil.
  ///
  /// In en, this message translates to:
  /// **'Image fading'**
  String get chatBackgroundImageFading;

  /// No description provided for @chatBackgroundSolidColors.
  ///
  /// In en, this message translates to:
  /// **'Solid colors'**
  String get chatBackgroundSolidColors;

  /// No description provided for @chatBackgroundGradients.
  ///
  /// In en, this message translates to:
  /// **'Gradients'**
  String get chatBackgroundGradients;

  /// No description provided for @chatBackgroundImageUnreadable.
  ///
  /// In en, this message translates to:
  /// **'Could not use this image as a background'**
  String get chatBackgroundImageUnreadable;

  /// No description provided for @chatBackgroundGradientLabel.
  ///
  /// In en, this message translates to:
  /// **'Gradient {number}'**
  String chatBackgroundGradientLabel(int number);

  /// No description provided for @chatBackgroundSolidColorLabel.
  ///
  /// In en, this message translates to:
  /// **'Solid color {number}'**
  String chatBackgroundSolidColorLabel(int number);

  /// No description provided for @qrScannerStarting.
  ///
  /// In en, this message translates to:
  /// **'Starting the camera'**
  String get qrScannerStarting;

  /// No description provided for @qrScannerHint.
  ///
  /// In en, this message translates to:
  /// **'Point the camera at a QR code'**
  String get qrScannerHint;

  /// No description provided for @qrScannerSwitchCamera.
  ///
  /// In en, this message translates to:
  /// **'Switch camera'**
  String get qrScannerSwitchCamera;

  /// No description provided for @qrScannerScanned.
  ///
  /// In en, this message translates to:
  /// **'QR code read'**
  String get qrScannerScanned;

  /// No description provided for @qrScannerPermissionDenied.
  ///
  /// In en, this message translates to:
  /// **'Camera access was denied'**
  String get qrScannerPermissionDenied;

  /// No description provided for @qrScannerPermissionDeniedHint.
  ///
  /// In en, this message translates to:
  /// **'Allow Meteor to use the camera in your system settings, then try again.'**
  String get qrScannerPermissionDeniedHint;

  /// No description provided for @qrScannerOpenSettings.
  ///
  /// In en, this message translates to:
  /// **'Open settings'**
  String get qrScannerOpenSettings;

  /// No description provided for @qrScannerNoCamera.
  ///
  /// In en, this message translates to:
  /// **'No camera found'**
  String get qrScannerNoCamera;

  /// No description provided for @qrScannerNoCameraHint.
  ///
  /// In en, this message translates to:
  /// **'Connect a camera, then try again.'**
  String get qrScannerNoCameraHint;

  /// No description provided for @qrScannerBusy.
  ///
  /// In en, this message translates to:
  /// **'The camera is in use'**
  String get qrScannerBusy;

  /// No description provided for @qrScannerBusyHint.
  ///
  /// In en, this message translates to:
  /// **'Another app or a call is using the camera. Close it, then try again.'**
  String get qrScannerBusyHint;

  /// No description provided for @qrScannerUnavailable.
  ///
  /// In en, this message translates to:
  /// **'The camera can\'t be used here'**
  String get qrScannerUnavailable;

  /// No description provided for @qrScannerUnavailableHint.
  ///
  /// In en, this message translates to:
  /// **'Scanning QR codes isn\'t available on this device yet.'**
  String get qrScannerUnavailableHint;

  /// No description provided for @qrScannerFailed.
  ///
  /// In en, this message translates to:
  /// **'The camera stopped working'**
  String get qrScannerFailed;

  /// No description provided for @qrScannerFailedHint.
  ///
  /// In en, this message translates to:
  /// **'Try again, or use another camera.'**
  String get qrScannerFailedHint;

  /// No description provided for @qrScannerDebugTitle.
  ///
  /// In en, this message translates to:
  /// **'QR scanner (debug)'**
  String get qrScannerDebugTitle;

  /// No description provided for @qrScannerDebugScanAgain.
  ///
  /// In en, this message translates to:
  /// **'Scan again'**
  String get qrScannerDebugScanAgain;

  /// Heading of the notification settings that are the account's push rules on the server
  ///
  /// In en, this message translates to:
  /// **'Rules for this account'**
  String get notificationRulesTitle;

  /// Note under the account notification rules heading
  ///
  /// In en, this message translates to:
  /// **'Saved on your homeserver, so they apply on all your devices and in other Matrix apps. A room\'s own setting comes first.'**
  String get notificationRulesDescription;

  /// Default notification setting for chats with one other person
  ///
  /// In en, this message translates to:
  /// **'Direct chats'**
  String get notificationRulesDirectChats;

  /// Default notification setting for rooms with more people
  ///
  /// In en, this message translates to:
  /// **'Group chats'**
  String get notificationRulesGroupChats;

  /// Shown when the rules for encrypted and unencrypted chats of a kind disagree
  ///
  /// In en, this message translates to:
  /// **'Encrypted and unencrypted chats differ. Tap to fix'**
  String get notificationRulesMismatched;

  /// Explanation in the picker when the encrypted and unencrypted rules disagree
  ///
  /// In en, this message translates to:
  /// **'Encrypted and unencrypted chats are set differently, perhaps by another app. Choose one setting for both.'**
  String get notificationRulesMismatchedDescription;

  /// Switch for notifications when someone mentions the whole room
  ///
  /// In en, this message translates to:
  /// **'@room'**
  String get notificationRulesRoomMentions;

  /// Description of the @room switch
  ///
  /// In en, this message translates to:
  /// **'When someone notifies the whole room'**
  String get notificationRulesRoomMentionsDescription;

  /// Switch for notifications about invitations
  ///
  /// In en, this message translates to:
  /// **'Invitations'**
  String get notificationRulesInvites;

  /// Description of the invitations switch
  ///
  /// In en, this message translates to:
  /// **'When someone invites you to a room'**
  String get notificationRulesInvitesDescription;

  /// Switch for notifications about calls
  ///
  /// In en, this message translates to:
  /// **'Calls'**
  String get notificationRulesCalls;

  /// Description of the calls switch
  ///
  /// In en, this message translates to:
  /// **'When someone calls you'**
  String get notificationRulesCallsDescription;

  /// Shown when the account's notification rules could not be read
  ///
  /// In en, this message translates to:
  /// **'Could not load the notification rules'**
  String get notificationRulesLoadFailed;

  /// Shown when a change of the notification rules failed
  ///
  /// In en, this message translates to:
  /// **'Could not change the notification rules'**
  String get notificationRulesSaveFailed;

  /// No description provided for @mediaPreviewShowImage.
  ///
  /// In en, this message translates to:
  /// **'Show image'**
  String get mediaPreviewShowImage;

  /// No description provided for @mediaPreviewShowVideo.
  ///
  /// In en, this message translates to:
  /// **'Show video'**
  String get mediaPreviewShowVideo;

  /// No description provided for @mediaPreviewHidden.
  ///
  /// In en, this message translates to:
  /// **'Media hidden'**
  String get mediaPreviewHidden;

  /// No description provided for @mediaPreviewSettingsTitle.
  ///
  /// In en, this message translates to:
  /// **'Media previews'**
  String get mediaPreviewSettingsTitle;

  /// No description provided for @mediaPreviewShowGroup.
  ///
  /// In en, this message translates to:
  /// **'Show images and videos'**
  String get mediaPreviewShowGroup;

  /// No description provided for @mediaPreviewAlways.
  ///
  /// In en, this message translates to:
  /// **'Always'**
  String get mediaPreviewAlways;

  /// No description provided for @mediaPreviewAlwaysHelp.
  ///
  /// In en, this message translates to:
  /// **'In every room'**
  String get mediaPreviewAlwaysHelp;

  /// No description provided for @mediaPreviewPrivate.
  ///
  /// In en, this message translates to:
  /// **'In private rooms'**
  String get mediaPreviewPrivate;

  /// No description provided for @mediaPreviewPrivateHelp.
  ///
  /// In en, this message translates to:
  /// **'In direct chats and rooms people join by invite or request. Elsewhere, tap to show.'**
  String get mediaPreviewPrivateHelp;

  /// No description provided for @mediaPreviewNever.
  ///
  /// In en, this message translates to:
  /// **'Never'**
  String get mediaPreviewNever;

  /// No description provided for @mediaPreviewNeverHelp.
  ///
  /// In en, this message translates to:
  /// **'Tap an image or video to show it.'**
  String get mediaPreviewNeverHelp;

  /// No description provided for @mediaPreviewOwnNote.
  ///
  /// In en, this message translates to:
  /// **'Your own images and videos always show. These settings are kept in your account, so other apps you sign in to follow them too.'**
  String get mediaPreviewOwnNote;

  /// No description provided for @mediaPreviewInvitesGroup.
  ///
  /// In en, this message translates to:
  /// **'Invites'**
  String get mediaPreviewInvitesGroup;

  /// No description provided for @mediaPreviewHideInviteAvatars.
  ///
  /// In en, this message translates to:
  /// **'Hide avatars in invites'**
  String get mediaPreviewHideInviteAvatars;

  /// No description provided for @mediaPreviewHideInviteAvatarsHelp.
  ///
  /// In en, this message translates to:
  /// **'Don\'t show the avatars of rooms and people that invite you'**
  String get mediaPreviewHideInviteAvatarsHelp;

  /// No description provided for @mediaPreviewSaveFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not change media previews'**
  String get mediaPreviewSaveFailed;

  /// No description provided for @mediaPreviewLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load media preview settings'**
  String get mediaPreviewLoadFailed;

  /// No description provided for @roomPreviewRecentMessages.
  ///
  /// In en, this message translates to:
  /// **'Recent messages'**
  String get roomPreviewRecentMessages;

  /// No description provided for @roomPreviewJoinToTakePart.
  ///
  /// In en, this message translates to:
  /// **'Join the room to take part.'**
  String get roomPreviewJoinToTakePart;

  /// No description provided for @invitePreviewInvitedBy.
  ///
  /// In en, this message translates to:
  /// **'{name} invited you'**
  String invitePreviewInvitedBy(String name);

  /// No description provided for @settingsDeveloperOptions.
  ///
  /// In en, this message translates to:
  /// **'Developer options'**
  String get settingsDeveloperOptions;

  /// No description provided for @settingsDeveloperOptionsSwitch.
  ///
  /// In en, this message translates to:
  /// **'Use developer options'**
  String get settingsDeveloperOptionsSwitch;

  /// No description provided for @settingsDeveloperOptionsSwitchDescription.
  ///
  /// In en, this message translates to:
  /// **'Turning them off also turns off the options below and hides this page'**
  String get settingsDeveloperOptionsSwitchDescription;

  /// No description provided for @messageActionViewSource.
  ///
  /// In en, this message translates to:
  /// **'View source'**
  String get messageActionViewSource;

  /// No description provided for @eventSourceTitle.
  ///
  /// In en, this message translates to:
  /// **'Event source'**
  String get eventSourceTitle;

  /// No description provided for @eventSourceEventId.
  ///
  /// In en, this message translates to:
  /// **'Event ID'**
  String get eventSourceEventId;

  /// No description provided for @eventSourceRoomId.
  ///
  /// In en, this message translates to:
  /// **'Room ID'**
  String get eventSourceRoomId;

  /// No description provided for @eventSourceSender.
  ///
  /// In en, this message translates to:
  /// **'Sender'**
  String get eventSourceSender;

  /// No description provided for @eventSourceTime.
  ///
  /// In en, this message translates to:
  /// **'Time'**
  String get eventSourceTime;

  /// No description provided for @eventSourceEvent.
  ///
  /// In en, this message translates to:
  /// **'Event'**
  String get eventSourceEvent;

  /// No description provided for @eventSourceEncrypted.
  ///
  /// In en, this message translates to:
  /// **'Encrypted event'**
  String get eventSourceEncrypted;

  /// No description provided for @eventSourceDecrypted.
  ///
  /// In en, this message translates to:
  /// **'Decrypted event'**
  String get eventSourceDecrypted;

  /// No description provided for @eventSourceNotDecrypted.
  ///
  /// In en, this message translates to:
  /// **'Not decrypted'**
  String get eventSourceNotDecrypted;

  /// No description provided for @eventSourceCopyJson.
  ///
  /// In en, this message translates to:
  /// **'Copy JSON'**
  String get eventSourceCopyJson;

  /// No description provided for @eventSourceCopyEventId.
  ///
  /// In en, this message translates to:
  /// **'Copy event ID'**
  String get eventSourceCopyEventId;

  /// No description provided for @eventSourceJsonCopied.
  ///
  /// In en, this message translates to:
  /// **'JSON copied'**
  String get eventSourceJsonCopied;

  /// No description provided for @eventSourceEventIdCopied.
  ///
  /// In en, this message translates to:
  /// **'Event ID copied'**
  String get eventSourceEventIdCopied;

  /// No description provided for @eventSourceLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not load the event'**
  String get eventSourceLoadFailed;

  /// No description provided for @eventSourceMissingKey.
  ///
  /// In en, this message translates to:
  /// **'This device does not have the key of this message.'**
  String get eventSourceMissingKey;

  /// No description provided for @eventSourceMissingKeyOfSession.
  ///
  /// In en, this message translates to:
  /// **'This device does not have the key of this message\'s session {sessionId}.'**
  String eventSourceMissingKeyOfSession(String sessionId);

  /// No description provided for @eventSourceWithheld.
  ///
  /// In en, this message translates to:
  /// **'The sender\'s device withheld the key ({code}).'**
  String eventSourceWithheld(String code);

  /// No description provided for @eventSourceUnknownMessageIndex.
  ///
  /// In en, this message translates to:
  /// **'The key on this device only opens later messages of this session.'**
  String get eventSourceUnknownMessageIndex;

  /// No description provided for @eventSourceMalformedEvent.
  ///
  /// In en, this message translates to:
  /// **'The encrypted event is malformed.'**
  String get eventSourceMalformedEvent;

  /// No description provided for @eventSourceDecryptionFailed.
  ///
  /// In en, this message translates to:
  /// **'The key on this device does not open this message.'**
  String get eventSourceDecryptionFailed;

  /// No description provided for @eventSourceInvalidPayload.
  ///
  /// In en, this message translates to:
  /// **'The decrypted content is not a valid event.'**
  String get eventSourceInvalidPayload;

  /// No description provided for @eventSourceMismatchedIdentityKeys.
  ///
  /// In en, this message translates to:
  /// **'The key came from a device other than the one it names as its sender.'**
  String get eventSourceMismatchedIdentityKeys;

  /// No description provided for @eventSourceSenderNotTrusted.
  ///
  /// In en, this message translates to:
  /// **'The sender is not trusted enough for this message to be decrypted.'**
  String get eventSourceSenderNotTrusted;

  /// No description provided for @eventSourceRedacted.
  ///
  /// In en, this message translates to:
  /// **'The message was deleted, which removed its ciphertext.'**
  String get eventSourceRedacted;

  /// No description provided for @eventSourceUnknownFailure.
  ///
  /// In en, this message translates to:
  /// **'Decrypting failed for an unknown reason.'**
  String get eventSourceUnknownFailure;

  /// No description provided for @shareTitle.
  ///
  /// In en, this message translates to:
  /// **'Share to'**
  String get shareTitle;

  /// No description provided for @shareSearchHint.
  ///
  /// In en, this message translates to:
  /// **'Search chats'**
  String get shareSearchHint;

  /// No description provided for @shareRecentChats.
  ///
  /// In en, this message translates to:
  /// **'Recent chats'**
  String get shareRecentChats;

  /// No description provided for @shareSearchResults.
  ///
  /// In en, this message translates to:
  /// **'Results'**
  String get shareSearchResults;

  /// No description provided for @shareNoChats.
  ///
  /// In en, this message translates to:
  /// **'No chats you can send to'**
  String get shareNoChats;

  /// No description provided for @shareNoMatchingChats.
  ///
  /// In en, this message translates to:
  /// **'No matching chats'**
  String get shareNoMatchingChats;

  /// No description provided for @shareDirectChat.
  ///
  /// In en, this message translates to:
  /// **'Direct chat'**
  String get shareDirectChat;

  /// No description provided for @shareMemberCount.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 member} other{{count} members}}'**
  String shareMemberCount(int count);

  /// No description provided for @shareFileCount.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 file} other{{count} files}}'**
  String shareFileCount(int count);

  /// Shown with a share when the app that shared it gave no access to some of its files.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 file could not be read} other{{count} files could not be read}}'**
  String shareUnreadableFiles(int count);

  /// No description provided for @sharePreparing.
  ///
  /// In en, this message translates to:
  /// **'Getting ready…'**
  String get sharePreparing;

  /// No description provided for @shareNothingToSend.
  ///
  /// In en, this message translates to:
  /// **'Nothing of this can be sent'**
  String get shareNothingToSend;

  /// No description provided for @shareSignInNotice.
  ///
  /// In en, this message translates to:
  /// **'Sign in to send what you shared with Meteor. It waits here until then.'**
  String get shareSignInNotice;

  /// No description provided for @shareDiscard.
  ///
  /// In en, this message translates to:
  /// **'Discard'**
  String get shareDiscard;

  /// No description provided for @shareMessageHint.
  ///
  /// In en, this message translates to:
  /// **'Message'**
  String get shareMessageHint;

  /// No description provided for @shareSendFailed.
  ///
  /// In en, this message translates to:
  /// **'Could not send'**
  String get shareSendFailed;

  /// No description provided for @shareNeedsSignInTitle.
  ///
  /// In en, this message translates to:
  /// **'Not signed in'**
  String get shareNeedsSignInTitle;

  /// No description provided for @shareNeedsSignIn.
  ///
  /// In en, this message translates to:
  /// **'Sign in to Meteor first, then share again.'**
  String get shareNeedsSignIn;

  /// No description provided for @shareLoadingChats.
  ///
  /// In en, this message translates to:
  /// **'Loading chats…'**
  String get shareLoadingChats;

  /// No description provided for @shareChatsUnavailable.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load chats'**
  String get shareChatsUnavailable;

  /// No description provided for @shareSendingTo.
  ///
  /// In en, this message translates to:
  /// **'Sending to {name}'**
  String shareSendingTo(String name);

  /// No description provided for @shareSendingCount.
  ///
  /// In en, this message translates to:
  /// **'{current} of {total}'**
  String shareSendingCount(int current, int total);

  /// No description provided for @shareCancelling.
  ///
  /// In en, this message translates to:
  /// **'Cancelling'**
  String get shareCancelling;

  /// No description provided for @shareCancelledTitle.
  ///
  /// In en, this message translates to:
  /// **'Sending cancelled'**
  String get shareCancelledTitle;

  /// No description provided for @shareItemSent.
  ///
  /// In en, this message translates to:
  /// **'Sent'**
  String get shareItemSent;

  /// No description provided for @shareItemNotSent.
  ///
  /// In en, this message translates to:
  /// **'Not sent'**
  String get shareItemNotSent;

  /// Shown when sending several messages stopped part of the way.
  ///
  /// In en, this message translates to:
  /// **'{sent} of {total} sent. What was sent stays in the chat.'**
  String shareSentSoFar(int sent, int total);

  /// Call control that starts sharing the screen.
  ///
  /// In en, this message translates to:
  /// **'Share screen'**
  String get callShareScreen;

  /// Call control, notice action and ongoing call bar button that stops sharing the screen.
  ///
  /// In en, this message translates to:
  /// **'Stop sharing'**
  String get callStopScreenShare;

  /// Text of the ongoing call notification on Android while the call shares the screen.
  ///
  /// In en, this message translates to:
  /// **'Sharing your screen'**
  String get callSharingScreen;

  /// Notice in a call when starting to share the screen failed.
  ///
  /// In en, this message translates to:
  /// **'Your screen could not be shared.'**
  String get callScreenShareFailed;

  /// Notice in a call when sharing the screen failed because the system does not allow the app to record the screen.
  ///
  /// In en, this message translates to:
  /// **'Meteor may not record the screen, so it cannot be shared.'**
  String get callScreenShareDenied;

  /// Action of the notice that the app may not record the screen, opening the system settings where the user allows it.
  ///
  /// In en, this message translates to:
  /// **'Open System Settings'**
  String get callOpenScreenRecordingSettings;

  /// Name on the tile of a screen a call participant shares.
  ///
  /// In en, this message translates to:
  /// **'{name}\'s screen'**
  String callScreenShareOf(String name);

  /// Tooltip on the icon of a tile that shows a shared screen.
  ///
  /// In en, this message translates to:
  /// **'Shared screen'**
  String get callTileScreenShare;

  /// Call top bar button that takes shared screens out of the spotlight, back to the grid.
  ///
  /// In en, this message translates to:
  /// **'Show everyone'**
  String get callShowEveryone;

  /// Call top bar button that puts a shared screen in the spotlight.
  ///
  /// In en, this message translates to:
  /// **'Show shared screen'**
  String get callShowScreenShare;

  /// Title of the dialog that asks which screen or window to share.
  ///
  /// In en, this message translates to:
  /// **'Share your screen'**
  String get callScreenSharePickerTitle;

  /// Section of the screen share dialog.
  ///
  /// In en, this message translates to:
  /// **'Screens'**
  String get callScreenShareScreens;

  /// Section of the screen share dialog.
  ///
  /// In en, this message translates to:
  /// **'Windows'**
  String get callScreenShareWindows;

  /// Name of a screen without a name of its own in the screen share dialog.
  ///
  /// In en, this message translates to:
  /// **'Screen {number}'**
  String callScreenShareScreen(int number);

  /// Screen share dialog with nothing to list.
  ///
  /// In en, this message translates to:
  /// **'There is no screen or window to share.'**
  String get callScreenShareNoSources;

  /// Screen share dialog when listing failed.
  ///
  /// In en, this message translates to:
  /// **'The screens and windows could not be listed.'**
  String get callScreenShareSourcesFailed;

  /// Login page button and the title of the page it opens.
  ///
  /// In en, this message translates to:
  /// **'Sign in with QR code'**
  String get qrLoginSignInEntry;

  /// Devices settings row and the title of the page it opens.
  ///
  /// In en, this message translates to:
  /// **'Sign in another device'**
  String get qrLoginLetInEntry;

  /// No description provided for @qrLoginLetInEntrySubtitle.
  ///
  /// In en, this message translates to:
  /// **'Use a QR code to sign in a new device with this one'**
  String get qrLoginLetInEntrySubtitle;

  /// No description provided for @qrLoginScanSignedInDevice.
  ///
  /// In en, this message translates to:
  /// **'On a device that is already signed in, choose to sign in another device, and scan the QR code it shows.'**
  String get qrLoginScanSignedInDevice;

  /// No description provided for @qrLoginScanNewDevice.
  ///
  /// In en, this message translates to:
  /// **'On the new device, choose to sign in with a QR code, and scan the code it shows.'**
  String get qrLoginScanNewDevice;

  /// No description provided for @qrLoginShowToSignedInDevice.
  ///
  /// In en, this message translates to:
  /// **'Scan this code with a device that is already signed in, after choosing to sign in another device there.'**
  String get qrLoginShowToSignedInDevice;

  /// No description provided for @qrLoginShowToNewDevice.
  ///
  /// In en, this message translates to:
  /// **'Scan this code with the device you want to sign in.'**
  String get qrLoginShowToNewDevice;

  /// Semantic label of the QR code.
  ///
  /// In en, this message translates to:
  /// **'QR code for signing in'**
  String get qrLoginQrCodeLabel;

  /// No description provided for @qrLoginShowInstead.
  ///
  /// In en, this message translates to:
  /// **'Show a QR code instead'**
  String get qrLoginShowInstead;

  /// No description provided for @qrLoginScanInstead.
  ///
  /// In en, this message translates to:
  /// **'Scan a QR code instead'**
  String get qrLoginScanInstead;

  /// No description provided for @qrLoginNotALoginCode.
  ///
  /// In en, this message translates to:
  /// **'This is not a QR code for signing in.'**
  String get qrLoginNotALoginCode;

  /// No description provided for @qrLoginCodeOfNewDevice.
  ///
  /// In en, this message translates to:
  /// **'This code is from a device that is signing in as well. Scan the code of a signed-in device.'**
  String get qrLoginCodeOfNewDevice;

  /// No description provided for @qrLoginCodeOfSignedInDevice.
  ///
  /// In en, this message translates to:
  /// **'This code is from a signed-in device. Scan the code the new device shows.'**
  String get qrLoginCodeOfSignedInDevice;

  /// No description provided for @qrLoginConnecting.
  ///
  /// In en, this message translates to:
  /// **'Connecting…'**
  String get qrLoginConnecting;

  /// No description provided for @qrLoginEnterCheckCode.
  ///
  /// In en, this message translates to:
  /// **'Enter the two-digit code the other device shows.'**
  String get qrLoginEnterCheckCode;

  /// No description provided for @qrLoginCheckCodeLabel.
  ///
  /// In en, this message translates to:
  /// **'Check code'**
  String get qrLoginCheckCodeLabel;

  /// No description provided for @qrLoginCheckCodeHint.
  ///
  /// In en, this message translates to:
  /// **'Enter it on the other device when it asks.'**
  String get qrLoginCheckCodeHint;

  /// No description provided for @qrLoginUserCodeLabel.
  ///
  /// In en, this message translates to:
  /// **'Confirmation code'**
  String get qrLoginUserCodeLabel;

  /// No description provided for @qrLoginUserCodeHint.
  ///
  /// In en, this message translates to:
  /// **'Your account\'s page opens on the other device. Enter this code there if it asks for one, and approve only if a code it shows is this one.'**
  String get qrLoginUserCodeHint;

  /// No description provided for @qrLoginWaitingForOtherDevice.
  ///
  /// In en, this message translates to:
  /// **'Waiting for the other device…'**
  String get qrLoginWaitingForOtherDevice;

  /// No description provided for @qrLoginApproveOnAccountPage.
  ///
  /// In en, this message translates to:
  /// **'Approve the new device on your account\'s page. If the page asks for a code, enter the one the new device shows; if it shows a code, make sure it is the same.'**
  String get qrLoginApproveOnAccountPage;

  /// No description provided for @qrLoginOpenAccountPageAgain.
  ///
  /// In en, this message translates to:
  /// **'Open the page again'**
  String get qrLoginOpenAccountPageAgain;

  /// No description provided for @qrLoginSigningIn.
  ///
  /// In en, this message translates to:
  /// **'Signing in…'**
  String get qrLoginSigningIn;

  /// No description provided for @qrLoginSettingUpNewDevice.
  ///
  /// In en, this message translates to:
  /// **'Setting up the new device…'**
  String get qrLoginSettingUpNewDevice;

  /// No description provided for @qrLoginSignedInTitle.
  ///
  /// In en, this message translates to:
  /// **'Signed in'**
  String get qrLoginSignedInTitle;

  /// No description provided for @qrLoginLetInDoneTitle.
  ///
  /// In en, this message translates to:
  /// **'The new device is signed in'**
  String get qrLoginLetInDoneTitle;

  /// No description provided for @qrLoginLetInDoneMessage.
  ///
  /// In en, this message translates to:
  /// **'It is verified and can read your encrypted messages.'**
  String get qrLoginLetInDoneMessage;

  /// No description provided for @qrLoginFailedTitle.
  ///
  /// In en, this message translates to:
  /// **'Could not sign in with the QR code'**
  String get qrLoginFailedTitle;

  /// No description provided for @qrLoginCancelled.
  ///
  /// In en, this message translates to:
  /// **'The sign-in was cancelled.'**
  String get qrLoginCancelled;

  /// No description provided for @qrLoginOtherDeviceCancelled.
  ///
  /// In en, this message translates to:
  /// **'The other device cancelled the sign-in.'**
  String get qrLoginOtherDeviceCancelled;

  /// No description provided for @qrLoginDeclined.
  ///
  /// In en, this message translates to:
  /// **'The new device was not approved.'**
  String get qrLoginDeclined;

  /// No description provided for @qrLoginExpired.
  ///
  /// In en, this message translates to:
  /// **'The sign-in took too long and has expired.'**
  String get qrLoginExpired;

  /// No description provided for @qrLoginInsecure.
  ///
  /// In en, this message translates to:
  /// **'The connection between the two devices could not be secured. Make sure nobody else can see the code, and try again.'**
  String get qrLoginInsecure;

  /// No description provided for @qrLoginWrongCheckCode.
  ///
  /// In en, this message translates to:
  /// **'The check code did not match.'**
  String get qrLoginWrongCheckCode;

  /// No description provided for @qrLoginUnsupported.
  ///
  /// In en, this message translates to:
  /// **'The homeserver or the other device does not support signing in this way.'**
  String get qrLoginUnsupported;

  /// No description provided for @qrLoginDeviceAlreadyExists.
  ///
  /// In en, this message translates to:
  /// **'The new device is already signed in.'**
  String get qrLoginDeviceAlreadyExists;

  /// No description provided for @qrLoginDeviceNotFound.
  ///
  /// In en, this message translates to:
  /// **'The new device did not show up in your account.'**
  String get qrLoginDeviceNotFound;

  /// No description provided for @qrLoginCannotOpenAccountPage.
  ///
  /// In en, this message translates to:
  /// **'Your account\'s page could not be opened.'**
  String get qrLoginCannotOpenAccountPage;

  /// No description provided for @qrLoginNotVerified.
  ///
  /// In en, this message translates to:
  /// **'This device is not verified, so it cannot pass your encryption keys on. Verify it first.'**
  String get qrLoginNotVerified;

  /// No description provided for @qrLoginOtherDeviceFailed.
  ///
  /// In en, this message translates to:
  /// **'Something went wrong on the other device.'**
  String get qrLoginOtherDeviceFailed;

  /// No description provided for @appLockTitle.
  ///
  /// In en, this message translates to:
  /// **'App lock'**
  String get appLockTitle;

  /// No description provided for @appLockEnable.
  ///
  /// In en, this message translates to:
  /// **'Lock Meteor with a PIN'**
  String get appLockEnable;

  /// Below the switch that turns the app lock on.
  ///
  /// In en, this message translates to:
  /// **'{minutes, plural, =1{Meteor asks for the PIN when it is opened, and after 1 minute in the background.} other{Meteor asks for the PIN when it is opened, and after {minutes} minutes in the background.}}'**
  String appLockEnableDescription(int minutes);

  /// No description provided for @appLockChangePin.
  ///
  /// In en, this message translates to:
  /// **'Change PIN'**
  String get appLockChangePin;

  /// No description provided for @appLockSetPin.
  ///
  /// In en, this message translates to:
  /// **'Set PIN'**
  String get appLockSetPin;

  /// Switch and button label; method is Touch ID, Face ID, Windows Hello and the like.
  ///
  /// In en, this message translates to:
  /// **'Unlock with {method}'**
  String appLockUnlockWith(String method);

  /// No description provided for @appLockBiometrics.
  ///
  /// In en, this message translates to:
  /// **'fingerprint or face'**
  String get appLockBiometrics;

  /// Explains the app lock below its settings.
  ///
  /// In en, this message translates to:
  /// **'{attempts, plural, =1{After 1 wrong PIN, Meteor signs out of every account on this device.} other{After {attempts} wrong PINs in a row, Meteor signs out of every account on this device.}} Sync and notifications go on while Meteor is locked.'**
  String appLockAttemptsNote(int attempts);

  /// No description provided for @appLockDisableTitle.
  ///
  /// In en, this message translates to:
  /// **'Turn off app lock?'**
  String get appLockDisableTitle;

  /// No description provided for @appLockDisableMessage.
  ///
  /// In en, this message translates to:
  /// **'Meteor will open without asking for a PIN.'**
  String get appLockDisableMessage;

  /// No description provided for @appLockDisableConfirm.
  ///
  /// In en, this message translates to:
  /// **'Turn off'**
  String get appLockDisableConfirm;

  /// No description provided for @appLockDisable.
  ///
  /// In en, this message translates to:
  /// **'Turn off app lock'**
  String get appLockDisable;

  /// No description provided for @appLockEnterCurrentPin.
  ///
  /// In en, this message translates to:
  /// **'Enter your current PIN'**
  String get appLockEnterCurrentPin;

  /// No description provided for @appLockSaveFailed.
  ///
  /// In en, this message translates to:
  /// **'The app lock could not be saved.'**
  String get appLockSaveFailed;

  /// Turning on unlocking with a fingerprint or face failed; method is Touch ID and the like, or the generic words for it.
  ///
  /// In en, this message translates to:
  /// **'Could not confirm it is you with {method}.'**
  String appLockBiometricsFailed(String method);

  /// First step of setting a PIN.
  ///
  /// In en, this message translates to:
  /// **'{digits, plural, other{Choose a PIN of {digits} digits}}'**
  String appLockChoosePin(int digits);

  /// No description provided for @appLockConfirmPin.
  ///
  /// In en, this message translates to:
  /// **'Enter the PIN again'**
  String get appLockConfirmPin;

  /// No description provided for @appLockPinMismatch.
  ///
  /// In en, this message translates to:
  /// **'The PINs did not match. Start again.'**
  String get appLockPinMismatch;

  /// No description provided for @appLockPinTooEasy.
  ///
  /// In en, this message translates to:
  /// **'This PIN is too easy to guess. Choose another.'**
  String get appLockPinTooEasy;

  /// No description provided for @appLockEnterPin.
  ///
  /// In en, this message translates to:
  /// **'Enter your PIN'**
  String get appLockEnterPin;

  /// Lock screen after a wrong PIN, with the attempts left before every account is signed out.
  ///
  /// In en, this message translates to:
  /// **'{attempts, plural, =1{Wrong PIN. 1 attempt left.} other{Wrong PIN. {attempts} attempts left.}}'**
  String appLockWrongPin(int attempts);

  /// Lock screen when wrong PINs were entered before the app was restarted.
  ///
  /// In en, this message translates to:
  /// **'{attempts, plural, =1{1 attempt left.} other{{attempts} attempts left.}}'**
  String appLockAttemptsLeft(int attempts);

  /// Screen reader label of the dots that fill up as a PIN is typed.
  ///
  /// In en, this message translates to:
  /// **'{entered} of {digits} digits entered'**
  String appLockPinProgress(int entered, int digits);

  /// No description provided for @appLockDeleteDigit.
  ///
  /// In en, this message translates to:
  /// **'Delete digit'**
  String get appLockDeleteDigit;

  /// No description provided for @appLockForgotPin.
  ///
  /// In en, this message translates to:
  /// **'Forgot PIN?'**
  String get appLockForgotPin;

  /// No description provided for @appLockForgotPinMessage.
  ///
  /// In en, this message translates to:
  /// **'Meteor can only be opened without the PIN by signing out of every account on this device. After signing in again you can set a new PIN.'**
  String get appLockForgotPinMessage;

  /// No description provided for @appLockSignOut.
  ///
  /// In en, this message translates to:
  /// **'Sign out'**
  String get appLockSignOut;

  /// No description provided for @appLockSigningOut.
  ///
  /// In en, this message translates to:
  /// **'Signing out of every account…'**
  String get appLockSigningOut;

  /// No description provided for @appLockSignOutFailed.
  ///
  /// In en, this message translates to:
  /// **'Signing out did not finish.'**
  String get appLockSignOutFailed;

  /// No description provided for @appLockSignOutRetry.
  ///
  /// In en, this message translates to:
  /// **'Try again'**
  String get appLockSignOutRetry;

  /// No description provided for @appLockOpenApp.
  ///
  /// In en, this message translates to:
  /// **'Too many wrong PINs. Open Meteor to go on.'**
  String get appLockOpenApp;

  /// No description provided for @appLockOpenAppToSignOut.
  ///
  /// In en, this message translates to:
  /// **'Signing out did not finish. Open Meteor to go on.'**
  String get appLockOpenAppToSignOut;

  /// No description provided for @appLockStorageNotWritable.
  ///
  /// In en, this message translates to:
  /// **'Can\'t write to device storage, so the PIN was not checked. Free up space and try again.'**
  String get appLockStorageNotWritable;

  /// No description provided for @appLockUnlockReason.
  ///
  /// In en, this message translates to:
  /// **'Unlock Meteor'**
  String get appLockUnlockReason;

  /// The line a run of deleted messages in a chat is folded into.
  ///
  /// In en, this message translates to:
  /// **'{count} deleted messages'**
  String deletedMessagesRun(int count);

  /// The line a run of messages that one other person deleted is folded into.
  ///
  /// In en, this message translates to:
  /// **'{name} deleted {count} messages'**
  String deletedMessagesRunBy(int count, String name);

  /// The line a run of messages the user deleted is folded into.
  ///
  /// In en, this message translates to:
  /// **'You deleted {count} messages'**
  String deletedMessagesRunByYou(int count);

  /// Navigation destination with the call log.
  ///
  /// In en, this message translates to:
  /// **'Calls'**
  String get roomListCalls;

  /// No description provided for @callsSearchHint.
  ///
  /// In en, this message translates to:
  /// **'Search calls'**
  String get callsSearchHint;

  /// Filter showing every call.
  ///
  /// In en, this message translates to:
  /// **'All'**
  String get callsFilterAll;

  /// Filter showing missed calls only.
  ///
  /// In en, this message translates to:
  /// **'Missed'**
  String get callsFilterMissed;

  /// Section of calls going on now.
  ///
  /// In en, this message translates to:
  /// **'Ongoing'**
  String get callsOngoing;

  /// An ongoing call: its kind and how many people are in it.
  ///
  /// In en, this message translates to:
  /// **'{kind, select, video{Video call} other{Voice call}} · {count, plural, =1{1 person} other{{count} people}}'**
  String callsOngoingKind(String kind, int count);

  /// Joins an ongoing call.
  ///
  /// In en, this message translates to:
  /// **'Join'**
  String get callsJoin;

  /// A call someone else started that the user was in.
  ///
  /// In en, this message translates to:
  /// **'{kind, select, video{Incoming video call} other{Incoming voice call}}'**
  String callsIncoming(String kind);

  /// A call the user started that someone joined.
  ///
  /// In en, this message translates to:
  /// **'{kind, select, video{Outgoing video call} other{Outgoing voice call}}'**
  String callsOutgoing(String kind);

  /// How many took part in a group call.
  ///
  /// In en, this message translates to:
  /// **'{count, plural, =1{1 person} other{{count} people}}'**
  String callsPeople(int count);

  /// How many calls one row of the call log stands for.
  ///
  /// In en, this message translates to:
  /// **'({count})'**
  String callsMergedCount(int count);

  /// No description provided for @callsCallBack.
  ///
  /// In en, this message translates to:
  /// **'Call back'**
  String get callsCallBack;

  /// No description provided for @callsCallBackVoice.
  ///
  /// In en, this message translates to:
  /// **'Call back (voice)'**
  String get callsCallBackVoice;

  /// No description provided for @callsCallBackVideo.
  ///
  /// In en, this message translates to:
  /// **'Call back (video)'**
  String get callsCallBackVideo;

  /// No description provided for @callsOpenRoom.
  ///
  /// In en, this message translates to:
  /// **'Open room'**
  String get callsOpenRoom;

  /// No description provided for @callsRemove.
  ///
  /// In en, this message translates to:
  /// **'Remove from call log'**
  String get callsRemove;

  /// No description provided for @callsEmptyTitle.
  ///
  /// In en, this message translates to:
  /// **'No calls yet'**
  String get callsEmptyTitle;

  /// No description provided for @callsEmptyBody.
  ///
  /// In en, this message translates to:
  /// **'Your incoming, outgoing and missed calls show up here. Calls from before you signed in on this device don\'t.'**
  String get callsEmptyBody;

  /// No description provided for @callsNoMissed.
  ///
  /// In en, this message translates to:
  /// **'No missed calls'**
  String get callsNoMissed;

  /// No description provided for @callsNoMatches.
  ///
  /// In en, this message translates to:
  /// **'No calls match'**
  String get callsNoMatches;

  /// No description provided for @callsLoadFailed.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t load the call log'**
  String get callsLoadFailed;

  /// No description provided for @callsStartCall.
  ///
  /// In en, this message translates to:
  /// **'Start a call'**
  String get callsStartCall;

  /// No description provided for @startCallSearchHint.
  ///
  /// In en, this message translates to:
  /// **'Search people and groups'**
  String get startCallSearchHint;

  /// No description provided for @startCallPrompt.
  ///
  /// In en, this message translates to:
  /// **'Pick someone to call, or a group to start a group call in.'**
  String get startCallPrompt;

  /// Rooms the user is in, to call in.
  ///
  /// In en, this message translates to:
  /// **'Chats'**
  String get startCallChats;

  /// People found in the user directory.
  ///
  /// In en, this message translates to:
  /// **'People'**
  String get startCallPeople;

  /// No description provided for @startCallVoice.
  ///
  /// In en, this message translates to:
  /// **'Voice call'**
  String get startCallVoice;

  /// No description provided for @startCallVideo.
  ///
  /// In en, this message translates to:
  /// **'Video call'**
  String get startCallVideo;

  /// No description provided for @startCallFailed.
  ///
  /// In en, this message translates to:
  /// **'Couldn\'t start the call'**
  String get startCallFailed;
}

class _AppLocalizationsDelegate
    extends LocalizationsDelegate<AppLocalizations> {
  const _AppLocalizationsDelegate();

  @override
  Future<AppLocalizations> load(Locale locale) {
    return SynchronousFuture<AppLocalizations>(lookupAppLocalizations(locale));
  }

  @override
  bool isSupported(Locale locale) =>
      <String>['en', 'zh'].contains(locale.languageCode);

  @override
  bool shouldReload(_AppLocalizationsDelegate old) => false;
}

AppLocalizations lookupAppLocalizations(Locale locale) {
  // Lookup logic when language+script codes are specified.
  switch (locale.languageCode) {
    case 'zh':
      {
        switch (locale.scriptCode) {
          case 'Hans':
            return AppLocalizationsZhHans();
        }
        break;
      }
  }

  // Lookup logic when only language code is specified.
  switch (locale.languageCode) {
    case 'en':
      return AppLocalizationsEn();
    case 'zh':
      return AppLocalizationsZh();
  }

  throw FlutterError(
    'AppLocalizations.delegate failed to load unsupported locale "$locale". This is likely '
    'an issue with the localizations generation tool. Please file an issue '
    'on GitHub with a reproducible sample app and the gen-l10n configuration '
    'that was used.',
  );
}
