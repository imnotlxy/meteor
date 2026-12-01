//! Every command of the hub, once: see [`commands!`](super::commands).

use super::commands;
use super::support::Bytes;
use meteor_dto::{
    ChangeDesktopMessageArgs, DataDirArgs, DesktopCallArgs, DesktopOwnLineArgs,
    DesktopPresenceArgs, DesktopShownData, ShowDesktopCallArgs, ShowDesktopMessageArgs,
    UnifiedPushDistributorsData, UnifiedPushReachData, UnifiedPushRegisterArgs,
    UnifiedPushRegistrationData, WithdrawDesktopMessageArgs,
    AcceptFlowArgs, AcceptedMessage, AccountArgs, AccountAvatarArgs, AccountInfoData,
    AccountManagementData, AccountsData, AddImageToUserPackArgs, AddMessageImageToUserPackArgs,
    AddRoomAliasArgs, AddRoomsToSpaceArgs, AddRoomsToSpaceData, AddedRoomAliasData,
    BrowserLoginAttemptArgs, BrowserLoginSchemeArgs, BrowserLoginUrl, CallLogArgs, CallLogPageData,
    CallMediaKeyData, CallSessionData, CallSlotOpenedData, CallTokenData, ChangePasswordArgs,
    ComposerDraftData, CreateRoomArgs, CreateSpaceArgs, CreatedRoomData, DeactivateAccountArgs,
    DeclineKnockRequestArgs, DeleteDeviceArgs, DeleteDeviceOutcome, DeletePusherArgs,
    DeleteRoomFolderArgs, DeviceInfoData, DirectChatUserData, DiscoverPushGatewayArgs,
    DiscoverRoomData, DiscoverRoomsArgs, DraftArgs, EditMessageArgs, EditPollArgs, EmojiListArgs,
    EventSourceData, FileDownloadArgs, FlowArgs, FocusedTimelineArgs, FocusedTimelineData,
    ForwardMessagesArgs, ForwardMessagesResultData, GlobalMessageSearchArgs,
    GlobalMessageSearchPage, HideUnknownEventsArgs, IdentityResetStep, ImagePackData,
    IncomingCallData, InterruptedRoomFolderSaveArgs, InterruptedRoomFolderSaveData, JoinCallArgs,
    JoinRoomArgs, JoinSpaceRoomArgs, JoinSpaceRoomOutcomeData, KeepComposerDraftsArgs,
    KnockOutcomeData, KnockRequestsData, KnockRoomArgs, LeaseArgs, LeaveSpaceArgs,
    LeaveSpaceRoomData, LinkPreviewAnswerData, LinkPreviewArgs, LoginArgs, LookupRoomAddressArgs,
    MarkKnockRequestsSeenArgs, MarkRoomReadUpToArgs, MediaFileArgs, MediaFileLease,
    MediaPreviewConfigData, MemberPowerLevelArgs, MessageEditHistoryArgs, MessageEditHistoryData,
    MessageImageArgs, MessageSearchArgs, MessageSearchPage, MessageSenderData, ModerationArgs,
    MxcImageArgs, NotificationAvatarArgs, NotificationDefaultsData, NotificationLocalesArgs,
    NotificationSwitchesArgs, OAuthLoginArgs, OAuthRedirectArgs, OptionalRoomArgs,
    OwnMembershipData, PasswordArgs, PinnedMessagesData, PollAnswerArgs, PollArgs, PollEditOutcome,
    PowerLevelThresholdArgs, PreviewRoomArgs, ProbeLoginTypesResponse, PushGatewayData,
    PushNotificationData, QrAttemptArgs, QrCheckCodeArgs, QrLoginStartArgs,
    QrVerificationOpenedArgs, QueryArgs, RecoveryKeyArgs, RemoveImageFromUserPackArgs,
    RenameDeviceArgs, ReportMessageArgs, ReportRoomArgs, RoomAliasArgs, RoomArgs, RoomAvatarArgs,
    RoomDetailsData, RoomEventArgs, RoomEventAtArgs, RoomIdentityWarningsData,
    RoomMediaHistoryArgs, RoomMediaHistoryPageData, RoomMediaPageArgs, RoomMediaPageData,
    RoomMemberProfilesArgs, RoomMemberProfilesData, RoomMembersData, RoomOrThreadArgs,
    RoomOrThreadEventArgs, RoomPermalinkData, RoomPowerLevelSettingsData, RoomPreviewData,
    RoomSecuritySettingsData, RoomThreadsArgs, RoomThreadsPageData, RoomUserArgs, SaveDraftArgs,
    SaveFileArgs, SaveRoomFolderArgs, SearchIndexCoverageData, SendAudioArgs, SendFileArgs,
    SendImageArgs, SendMessageArgs, SendPollArgs, SendReadReceiptsArgs, SendStickerArgs,
    SendTypingNoticeArgs, SendVideoArgs, ServerArgs, SetDefaultNotificationModeArgs,
    SetImagePackEnabledGloballyArgs, SetMediaPreviewConfigArgs, SetMyRoomNicknameArgs,
    SetNotificationSwitchArgs, SetOwnPresenceArgs, SetPusherArgs, SetRoomAvatarArgs,
    SetRoomCanonicalAliasArgs, SetRoomDirectArgs, SetRoomDirectoryVisibilityArgs,
    SetRoomFavouriteOrdersArgs, SetRoomFoldersArgs, SetRoomHistoryVisibilityArgs,
    SetRoomJoinRuleArgs, SetRoomMarkedUnreadArgs, SetRoomNameArgs, SetRoomNotificationModeArgs,
    SetRoomPriorityArgs, SetRoomTopicArgs, SetUserIgnoredArgs, ShareAccountArgs, ShareAccountsData,
    ShareAvatarArgs, ShareCancelArgs, ShareRoomsData, ShareScopeArgs, ShareSendArgs, SpaceArgs,
    SpaceRoomData, SpaceRoomListData, SsoLoginArgs, SsoProviderIconArgs, StorageArgs,
    SyncStatusData, ThreadArgs, ThreadEventPreviewData, TimelineEventArgs, TimelinePageArgs,
    ToggleReactionArgs, TransactionArgs, TransferArgs, TransferData, TypingUsersData,
    UpdateAccountProfileArgs, UserArgs, UserPresenceData, UserPresencesArgs,
    UserVerificationStatusResponse, VerificationScanResultData, VerificationStatusResponse,
    VerifyDeviceArgs, VerifyUserArgs,
};
use meteor_matrix::accounts::QrGrantSupport;

commands! {
    session {
        /// Also applies [hideUnknownEvents] and [sendReadReceipts] before the
        /// session is restored, so the first timelines, previews and receipts
        /// already follow them.
        #[app]
        #[dart(positional(data_dir))]
        configure_storage(StorageArgs);
        #[app]
        #[dart(positional(server_name_or_url))]
        probe_login_types(ServerArgs) -> ProbeLoginTypesResponse;
        #[app]
        #[dart(omit(device_id))]
        login(LoginArgs);
        logout();
        /// [expectedUserId] is the account the login has to end up in, for signing
        /// in again to one that lost its session. With [createAccount] the browser
        /// starts at the server's registration, which only a server whose
        /// [LoginTypes.supportsRegistration] is set has.
        #[app]
        #[dart(positional(server_name_or_url))]
        oauth_login(OAuthLoginArgs) -> BrowserLoginUrl;
        /// Like [oauthLogin], for a server with only `m.login.sso`. [idpId] is the
        /// identity provider the user chose, if the server names any.
        #[app]
        #[dart(positional(server_name_or_url))]
        sso_login(SsoLoginArgs) -> BrowserLoginUrl;
        /// Null when the server has no icon to give before signing in.
        #[app]
        sso_provider_icon(SsoProviderIconArgs) -> Bytes;
        /// Makes logins that come back to the app's scheme come back to
        /// [scheme], the one Android's manifest claims for this build.
        #[app]
        #[dart(positional(scheme))]
        set_browser_login_scheme(BrowserLoginSchemeArgs);
        #[app]
        #[dart(positional(attempt))]
        oauth_abort_login(BrowserLoginAttemptArgs);
        #[app]
        #[dart(positional(attempt, redirect_url))]
        oauth_redirect(OAuthRedirectArgs);
        /// Signs in with the help of a signed-in device, see [QrLoginProgress]:
        /// with the QR code of that device in [scanned], or else by showing one
        /// for it to scan. Answers the attempt `qr_login_progress` tells of; one
        /// that succeeds also ends in `login_completed`.
        #[app]
        #[dart(payload = "scanned?")]
        #[payload]
        qr_login_start(QrLoginStartArgs) -> u64;
        /// Whether this account can let a new device in over a QR code.
        qr_login_support() -> QrGrantSupport;
        /// Lets a new device into this account: with the QR code it shows in
        /// [scanned], or else by showing one for it to scan. Answers the attempt
        /// `qr_login_progress` tells of.
        #[dart(payload = "scanned?")]
        #[payload]
        qr_login_grant() -> u64;
        /// The two digits the device that scanned shows.
        #[app]
        #[dart(positional(attempt, code))]
        qr_login_check_code(QrCheckCodeArgs);
        /// Whether [QrLoginProgress.verificationUri] could be put before the user.
        #[app]
        #[dart(positional(attempt))]
        qr_login_verification_opened(QrVerificationOpenedArgs);
        #[app]
        #[dart(positional(attempt))]
        qr_login_cancel(QrAttemptArgs);
        sync_state() -> SyncStatusData;
        /// Skips the remaining backoff delay after a failed sync.
        retry_sync_now();
        /// Lets the accounts behind the one in front fetch what they missed where
        /// they do not stay connected, as on phones. Returns before they have.
        #[app]
        catch_up_other_accounts();
        /// Refreshes the tokens of the running accounts whose access token is past
        /// half its life, so that the processes the system cuts short, like the
        /// notification service extension, rarely have to. Returns before that.
        #[app]
        refresh_tokens_ahead();
        /// Returns once the answers to the refresh tokens that went out are stored,
        /// and keeps any other from going out. For quitting: an answer the process
        /// takes with it costs the session where the server takes a token once.
        #[app]
        land_refreshes_before_quitting();
        #[app]
        #[dart(name = "accountList", nullable_answer)]
        list_accounts() -> AccountsData;
        /// Where the running account's chat backgrounds belong; it may not exist
        /// yet. Rust removes it along with the account.
        chat_background_dir() -> String;
        /// Ends the running account's session and restores [accountId]'s.
        /// [HubEvents.accountSwitching] and then [HubEvents.sessionRestored]
        /// follow, like a launch.
        #[app]
        #[dart(positional(account_id))]
        switch_account(AccountArgs);
        /// Removes [accountId], an account that needs a new login, with everything
        /// stored of it on this device.
        #[app]
        #[dart(positional(account_id))]
        remove_account(AccountArgs);
        /// Stores [drafts] in [accountId], which has left the front, or does
        /// nothing when it is gone.
        #[app]
        #[dart(positional(account_id, drafts))]
        keep_composer_drafts(KeepComposerDraftsArgs);
        /// Rebuilds open timelines and refreshes room previews to follow the
        /// "Hide unknown events" setting.
        #[app]
        #[dart(positional(hide))]
        set_hide_unknown_events(HideUnknownEventsArgs);
        /// Whether reading a room sends public `m.read` receipts rather than
        /// `m.read.private` ones.
        #[app]
        #[dart(positional(send))]
        set_send_read_receipts(SendReadReceiptsArgs);
        /// The switches for notifications as the app has them, which Rust goes by
        /// for what it tells of from here on, whatever the settings file says.
        #[app]
        set_notification_switches(NotificationSwitchesArgs);
        /// The languages Rust words notifications in where the settings name
        /// none, best first and separated by commas: the one the interface shows.
        #[app]
        #[dart(positional(locales))]
        set_notification_locales(NotificationLocalesArgs);
    }
    rooms {
        create_room(CreateRoomArgs) -> CreatedRoomData;
        /// Returns the direct chat room id.
        #[dart(positional(user_id))]
        create_direct_chat(UserArgs) -> String;
        #[dart(positional(room_id, user_id))]
        invite_user_to_room(RoomUserArgs);
        #[dart(positional(room_id))]
        accept_room_invite(RoomArgs);
        #[dart(positional(room_id))]
        reject_room_invite(RoomArgs);
        #[dart(positional(room_id))]
        leave_room(RoomArgs);
        /// Reports the room itself, not a message in it, to the homeserver
        /// administrators. The reason may be empty.
        report_room(ReportRoomArgs);
        #[dart(positional(room_id, is_direct))]
        set_room_direct(SetRoomDirectArgs);
        #[dart(positional(room_id))]
        room_members(RoomArgs) -> RoomMembersData;
        /// The profiles of just [userIds], from the local member store or, for
        /// those it lacks, their member events; far cheaper than [roomMembers]
        /// in a big room.
        #[dart(positional(room_id, user_ids))]
        room_member_profiles(RoomMemberProfilesArgs) -> RoomMemberProfilesData;
        /// The people of the joined rooms whose name or user ID contains [query],
        /// those last in touch first, and the user themself; for picking whose
        /// messages a search across rooms looks for. Only the first few dozen:
        /// more come with a narrower [query].
        #[dart(positional(query))]
        message_senders(QueryArgs) -> Vec<MessageSenderData>;
        /// Each moderation command throws a [HubErrorCode.forbidden] error when
        /// the caller's power level does not allow it, checked against the latest
        /// synced power levels before anything is sent, and resolves once sync has
        /// delivered the change. A null or blank [reason] sends none.
        #[dart(positional(room_id, user_id))]
        kick_room_member(ModerationArgs);
        #[dart(positional(room_id, user_id))]
        ban_room_member(ModerationArgs);
        #[dart(positional(room_id, user_id))]
        unban_room_member(RoomUserArgs);
        /// Lowering the caller's own level is allowed; raising anyone above it is
        /// not.
        #[dart(positional(room_id, user_id, power_level))]
        set_room_member_power_level(MemberPowerLevelArgs);
        /// Reads the power level each room action needs from the synced power
        /// levels.
        #[dart(positional(room_id))]
        room_power_level_settings(RoomArgs) -> RoomPowerLevelSettingsData;
        /// Throws a [HubErrorCode.forbidden] error when the caller may not change
        /// power levels, or when the current or the new [powerLevel] is above
        /// their own; resolves once sync has delivered the change, or after a
        /// short wait if sync is slow.
        #[dart(positional(room_id, action, power_level))]
        set_room_power_level_threshold(PowerLevelThresholdArgs);
        /// Reads the room's access, history, encryption and address settings;
        /// the directory listing and the addresses come from the homeserver and
        /// are `null` when it could not be asked.
        /// The room's pending requests to join, as last published; changes arrive
        /// through [HubEvents.knockRequests] while its live timeline is open.
        #[dart(positional(room_id))]
        knock_requests(RoomArgs) -> KnockRequestsData;
        /// Invites the user; fails with [HubErrorCode.notFound] once the request
        /// is no longer pending.
        #[dart(positional(room_id, user_id))]
        accept_knock_request(RoomUserArgs);
        /// Declines by removing the user from the room, or banning them with
        /// [ban], so they cannot ask again.
        #[dart(positional(room_id, user_id))]
        decline_knock_request(DeclineKnockRequestArgs);
        #[dart(positional(room_id, user_ids))]
        mark_knock_requests_seen(MarkKnockRequestsSeenArgs);
        #[ends_with_its_page]
        discover_rooms(DiscoverRoomsArgs) -> Vec<DiscoverRoomData>;
        /// The room an entered address or ID points to, or `null` when [query] is
        /// neither. Offered even when the room cannot be previewed. [via] names
        /// servers that know the room, as a link to it does.
        #[dart(positional(query))]
        lookup_room_address(LookupRoomAddressArgs) -> Option<DiscoverRoomData>;
        /// The summary of a room the user is not in, and its recent history when
        /// anyone may read it. Stores nothing: closing the preview leaves no trace
        /// of the room.
        #[dart(positional(room_id_or_alias))]
        preview_room(PreviewRoomArgs) -> RoomPreviewData;
        /// Asks to join a room that lets people in on request. A room that also
        /// lets space members in ([SpaceJoinAction.joinOrKnock]) is joined right
        /// away when the user is one of them.
        #[dart(name = "knockRoom", positional(room_id_or_alias))]
        knock_discovered_room(KnockRoomArgs) -> KnockOutcomeData;
        /// The user's own membership of the room now, which
        /// [HubEvents.ownMembershipChanged] keeps current from then on.
        #[dart(positional(room_id))]
        own_membership(RoomArgs) -> OwnMembershipData;
        /// Withdraws a pending request to join.
        #[dart(positional(room_id))]
        retract_knock(RoomArgs);
        /// Returns the joined room id.
        #[dart(positional(room_id_or_alias))]
        join_discovered_room(JoinRoomArgs) -> String;
        /// May load the room's members first, to pick the servers that route it.
        #[dart(positional(room_id))]
        room_permalink(RoomArgs) -> RoomPermalinkData;
        #[dart(positional(query))]
        #[ends_with_its_page]
        search_direct_chat_users(QueryArgs) -> Vec<DirectChatUserData>;
        /// The user an entered full user ID names, or `null` when [query] is not
        /// one. Offered even when the profile cannot be fetched.
        #[dart(positional(query))]
        lookup_direct_chat_user(QueryArgs) -> Option<DirectChatUserData>;
        /// The joined spaces that are not a child of another joined space.
        space_list() -> Vec<SpaceRoomData>;
        /// Starts loading the space's hierarchy; later changes arrive through
        /// [HubEvents.spaceRoomList]. Balance every call with [closeSpaceRoomList].
        #[dart(positional(space_id))]
        open_space_room_list(SpaceArgs) -> SpaceRoomListData;
        #[dart(positional(space_id))]
        paginate_space_room_list(SpaceArgs);
        #[dart(positional(space_id))]
        reload_space_room_list(SpaceArgs);
        #[dart(positional(space_id))]
        #[releases]
        close_space_room_list(SpaceArgs);
        #[dart(name = "joinSpaceRoomById")]
        join_space_room(JoinSpaceRoomArgs) -> JoinSpaceRoomOutcomeData;
        /// Returns the new space's room id. [aliasLocalpart] is only used for
        /// public spaces.
        #[dart(payload = "avatarBytes?")]
        #[payload]
        create_space(CreateSpaceArgs) -> String;
        /// Adds joined rooms or subspaces to a space as its children.
        #[dart(positional(space_id, room_ids))]
        add_rooms_to_space(AddRoomsToSpaceArgs) -> AddRoomsToSpaceData;
        /// The space itself and the joined rooms below it that leaving can include.
        #[dart(positional(space_id))]
        leave_space_preview(SpaceArgs) -> Vec<LeaveSpaceRoomData>;
        /// Leaves the space along with the given rooms below it.
        #[dart(positional(space_id, room_ids))]
        leave_space(LeaveSpaceArgs);
        /// Throws when the read receipt could not be sent; Rust then retries it
        /// once sync recovers from a failure.
        #[dart(positional(room_id))]
        mark_room_as_read(RoomArgs);
        #[dart(positional(room_id, unread))]
        set_room_marked_unread(SetRoomMarkedUnreadArgs);
        /// Makes the room a favourite, one of low priority or neither; it is
        /// never both.
        #[dart(positional(room_id, priority))]
        #[ends_with_its_page]
        set_room_priority(SetRoomPriorityArgs);
        #[dart(name = "setRoomFavouriteOrderList")]
        #[ends_with_its_page]
        set_room_favourite_orders(SetRoomFavouriteOrdersArgs);
        /// Puts the room in the custom folders [added] and takes it out of
        /// [removed], kept as its `u.*` tags. Its other folders stay.
        #[dart(positional(room_id))]
        #[ends_with_its_page]
        set_room_folders(SetRoomFoldersArgs);
        /// Creates folder [name], or edits folder [previousName], renaming it to
        /// [name] on every room it is on, even those the user was not offered:
        /// [addedRoomIds] go in and [removedRoomIds] go out, the rest stay. Fails
        /// with [HubErrorCode.folderExists] when another folder has the name.
        #[ends_with_its_page]
        save_room_folder(SaveRoomFolderArgs);
        /// What is left of a rename of folder [previousName] that stopped part way
        /// in this session, or null when there is none. Saving it finishes the
        /// rename.
        #[dart(positional(previous_name))]
        interrupted_room_folder_save(InterruptedRoomFolderSaveArgs) -> Option<InterruptedRoomFolderSaveData>;
        /// Takes folder [name] off every room. The rooms themselves stay.
        #[dart(positional(name))]
        #[ends_with_its_page]
        delete_room_folder(DeleteRoomFolderArgs);
        /// Whether the room is encrypted, asked of the homeserver while sync has
        /// not told yet; see `RoomSummary.isEncryptionKnown`.
        #[dart(positional(room_id))]
        room_encryption(RoomArgs) -> bool;
        #[dart(positional(room_id))]
        room_details(RoomArgs) -> RoomDetailsData;
        /// Sets the caller's display name within a single room. A null or blank
        /// [nickname] reverts to the account-wide display name.
        #[dart(positional(room_id, nickname))]
        set_my_room_nickname(SetMyRoomNicknameArgs);
        /// Throws a [HubErrorCode.forbidden] error when the caller's power level no
        /// longer allows the change. Each of these resolves once sync has delivered
        /// the change, or after a short wait if sync is slow.
        ///
        /// An empty [name] removes the room's own name, leaving one computed from
        /// its members.
        #[dart(positional(room_id, name))]
        set_room_name(SetRoomNameArgs);
        /// A null or blank [topic] removes it.
        #[dart(positional(room_id, topic))]
        set_room_topic(SetRoomTopicArgs);
        room_avatar(RoomAvatarArgs) -> Bytes;
        #[dart(positional(room_id), payload = "bytes")]
        #[payload]
        set_room_avatar(SetRoomAvatarArgs);
        #[dart(positional(room_id))]
        remove_room_avatar(RoomArgs);
        #[dart(positional(room_id))]
        room_security_settings(RoomArgs) -> RoomSecuritySettingsData;
        /// Like [setRoomName], these throw a [HubErrorCode.forbidden] error when
        /// the caller's power level does not allow the change, and resolve once
        /// sync has delivered it, or after a short wait if sync is slow.
        ///
        /// [allowedSpaceIds] names the spaces whose members may join a restricted
        /// room and must not be empty for one.
        #[dart(positional(room_id, join_rule))]
        set_room_join_rule(SetRoomJoinRuleArgs);
        #[dart(positional(room_id, history_visibility))]
        set_room_history_visibility(SetRoomHistoryVisibilityArgs);
        /// Encryption can never be turned off again.
        #[dart(positional(room_id))]
        enable_room_encryption(RoomArgs);
        #[dart(positional(room_id))]
        set_room_directory_visibility(SetRoomDirectoryVisibilityArgs);
        /// Publishes `#[localpart]:` the user's homeserver for the room; a room
        /// without a main address gets it as one when the user may set it. Throws
        /// a [HubErrorCode.invalid] error for a malformed [localpart].
        #[dart(positional(room_id, localpart))]
        add_room_alias(AddRoomAliasArgs) -> AddedRoomAliasData;
        /// Also drops [alias] from the room's main and alternative addresses,
        /// which needs [RoomSecurityPermissions.canChangeMainAddress]; deleting
        /// the address itself is up to the homeserver.
        #[dart(positional(room_id, alias))]
        remove_room_alias(RoomAliasArgs);
        /// [alias] must already be published; `null` removes the main address.
        #[dart(positional(room_id, alias))]
        set_room_canonical_alias(SetRoomCanonicalAliasArgs);
        /// Each notice that the user is typing lasts a few seconds; see
        /// `TypingNoticeSender` for how they are renewed and throttled.
        #[dart(positional(room_id))]
        send_typing_notice(SendTypingNoticeArgs);
        /// Upgrades [roomId] to the version its details offered, and returns the
        /// id of the new room, which the user is already in.
        #[dart(positional(room_id))]
        upgrade_room(RoomArgs) -> String;
        /// Joins the room that replaced the upgraded [roomId], unless the user is
        /// in it already, and returns its id.
        #[dart(positional(room_id))]
        join_successor_room(RoomArgs) -> String;
    }
    messages {
        /// Sends an `m.text`, or an `m.emote` when [isEmote].
        send_message(SendMessageArgs);
        #[headless]
        send_message_accepted(SendMessageArgs) -> AcceptedMessage;
        /// Sends the image at [sourcePath], which Rust reads itself, or [bytes] for
        /// an image that only exists in memory. Rust compresses it and removes its
        /// metadata, unless [sendOriginal] asks for the file as it is.
        #[dart(payload = "bytes?", assert = "(sourcePath == null) != (bytes == null)")]
        #[payload]
        send_image(SendImageArgs);
        send_audio(SendAudioArgs);
        /// Like [sendVideo], a file [isTemporary] may be deleted once this
        /// returns.
        send_file(SendFileArgs);
        /// Sends a video with the size, length and still frame the platform read
        /// of it. Without a [thumbnail] it is sent without a still frame. Its
        /// metadata, such as where it was recorded, is left out unless
        /// [sendOriginal] asks for the file as it is; a video whose metadata cannot
        /// be found fails with [HubErrorCode.metadataNotRemovable] then.
        ///
        /// A file [isTemporary] is copied before this returns, so the caller may
        /// delete it then; others may be read from where they are until uploaded.
        send_video(SendVideoArgs);
        send_sticker(SendStickerArgs);
        edit_message(EditMessageArgs);
        #[dart(positional(room_id, event_id))]
        delete_message(RoomOrThreadEventArgs);
        /// [transactionId] names a message of the account's send queue, whatever
        /// room or thread it is in.
        #[dart(positional(transaction_id))]
        retry_message(TransactionArgs);
        #[dart(positional(transaction_id))]
        discard_unsent_message(TransactionArgs);
        report_message(ReportMessageArgs);
        forward_messages(ForwardMessagesArgs) -> ForwardMessagesResultData;
        /// Returns whether the reaction was added (true) or removed (false).
        /// [shortcode] names a custom image reaction whose [key] is an mxc URI
        /// (MSC4027); it is sent when the reaction is added.
        toggle_reaction(ToggleReactionArgs) -> bool;
        send_poll(SendPollArgs);
        /// Replaces the user's own poll while it is open and nobody has voted;
        /// otherwise nothing is sent and the outcome says why.
        edit_poll(EditPollArgs) -> PollEditOutcome;
        #[dart(positional(room_id, poll_event_id))]
        end_poll(PollArgs);
        /// Chooses [answerId] of a poll, or takes it back; the hub works out the
        /// whole choice from the user's latest one, sent or not.
        toggle_poll_answer(PollAnswerArgs);
        #[dart(positional(room_id, slot))]
        load_composer_draft(DraftArgs) -> Option<ComposerDraftData>;
        /// Stores [draft] in [slot], or removes the stored draft when it is empty.
        #[dart(positional(room_id, slot, draft))]
        save_composer_draft(SaveDraftArgs);
        /// Loads one event outside any timeline, e.g. the reply target of a
        /// restored draft that the timeline has not paginated to.
        #[dart(positional(room_id, event_id))]
        room_event_preview(RoomEventArgs) -> Option<ThreadEventPreviewData>;
    }
    timeline {
        #[dart(positional(room_id))]
        timeline_open(RoomOrThreadArgs);
        /// Releases a room's main timeline opened with [timelineOpen]. Rust keeps
        /// it for a while for the room list, but may drop it once released.
        #[dart(positional(room_id))]
        #[releases]
        timeline_close(RoomArgs);
        /// Releases a thread timeline opened with [timelineOpen].
        #[dart(positional(room_id, thread_root_event_id))]
        #[releases]
        thread_timeline_close(ThreadArgs);
        /// Loads the timeline around [eventId] with a single request, however old
        /// the event is. Fails when the event cannot be loaded (offline, no access,
        /// deleted).
        #[dart(positional(room_id, focused_event_id))]
        focused_timeline_open(FocusedTimelineArgs) -> FocusedTimelineData;
        /// Releases a timeline opened with [focusedTimelineOpen].
        #[dart(positional(room_id, focused_event_id))]
        #[releases]
        focused_timeline_close(FocusedTimelineArgs);
        /// Returns whether the start of the room (or thread) history has been
        /// reached.
        #[dart(positional(room_id, limit))]
        timeline_load_previous(TimelinePageArgs) -> bool;
        /// Returns whether the newest message has been reached, which a live
        /// timeline always has.
        #[dart(positional(room_id, limit))]
        timeline_load_next(TimelinePageArgs) -> bool;
        /// Fetches the message the reply [eventId] quotes with a single request;
        /// the reply's `replyDetails` in the timeline then show it.
        ///
        /// Returns `false` when the timeline does not hold the reply yet, e.g. one
        /// carried over from the timeline a rebuilt one replaced.
        #[dart(positional(room_id, event_id))]
        timeline_fetch_reply_details(TimelineEventArgs) -> bool;
        /// The event to load a focused timeline around to show where the room's
        /// unread messages start, when the live timeline has not loaded that far
        /// back; `null` when it has, or nothing is unread.
        #[dart(positional(room_id))]
        timeline_unloaded_oldest_unread_event(RoomArgs) -> Option<String>;
        /// Moves the room's read marker and read receipt up to [eventId], the
        /// newest message the user has seen; with [reachedLatest] the whole room
        /// counts as read, as with [markRoomAsRead]. Neither ever moves back.
        /// Without [showsDeletedMessages] the page hides them, so none of them is
        /// a message the user has yet to see.
        #[dart(positional(room_id, event_id))]
        mark_room_read_up_to(MarkRoomReadUpToArgs);
        /// The event IDs of the room's unread mentions of the user, oldest first:
        /// the messages that make up the room's unread mention count.
        #[dart(positional(room_id))]
        room_unread_mentions(RoomArgs) -> Vec<String>;
        /// Whether the homeserver can find a room's event by date
        /// (`timestamp_to_event`).
        jump_to_date_supported() -> bool;
        /// The first event at or after [time] that the room's main view can be
        /// focused on, or null when the room has nothing from then on. Throws with
        /// [HubErrorCode.unsupported] when the homeserver cannot look it up.
        #[dart(positional(room_id, timestamp_ms))]
        room_event_at(RoomEventAtArgs) -> Option<String>;
        /// Without [loadMore] the list is reloaded from the first page.
        #[dart(positional(room_id))]
        room_threads(RoomThreadsArgs) -> RoomThreadsPageData;
        /// Fetches the latest reply of a thread whose summary arrived without one.
        #[dart(positional(room_id, thread_root_event_id))]
        thread_latest_reply(ThreadArgs) -> Option<ThreadEventPreviewData>;
        room_media_page(RoomMediaPageArgs) -> RoomMediaPageData;
        /// Downloads the keys of the room's undecryptable messages from key backup
        /// and retries decrypting them. Throws with the reason when some keys could
        /// not be obtained.
        #[dart(positional(room_id))]
        retry_room_decryption(RoomArgs);
        /// Fails with a readable reason when the user may not change the pins.
        #[dart(positional(room_id, event_id))]
        pin_message(RoomEventArgs);
        #[dart(positional(room_id, event_id))]
        unpin_message(RoomEventArgs);
        /// Updates arrive through [HubEvents.pinnedMessages] while the room's
        /// timeline is open.
        #[dart(positional(room_id))]
        pinned_messages(RoomArgs) -> PinnedMessagesData;
        /// Fetched from the homeserver on every call, since edits of a message
        /// the timeline has not loaded are not known locally.
        ///
        /// [shownEditEventId] is the edit the timeline item shows, which the
        /// history marks as current.
        #[dart(positional(room_id, event_id))]
        message_edit_history(MessageEditHistoryArgs) -> MessageEditHistoryData;
        /// Read from the store, fetching the event only if it is not there.
        #[dart(positional(room_id, event_id))]
        event_source(RoomEventArgs) -> EventSourceData;
        /// Updates arrive through [HubEvents.typingUsers].
        #[dart(positional(room_id))]
        typing_users(RoomArgs) -> TypingUsersData;
        /// The rooms where someone is typing now; updates arrive through
        /// [HubEvents.typingUsers].
        all_typing_users() -> Vec<TypingUsersData>;
    }
    encryption {
        verification_status() -> VerificationStatusResponse;
        #[dart(positional(user_id))]
        user_verification_status(UserArgs) -> UserVerificationStatusResponse;
        #[dart(positional(recovery_key))]
        recover_with_key(RecoveryKeyArgs);
        /// Returns the new recovery key when the server issued one.
        #[dart(nullable_answer)]
        enable_backup() -> String;
        /// Returns the new recovery key when the server issued one.
        #[dart(nullable_answer)]
        reset_backup() -> String;
        /// Returns the flow ID; the flow shows up in [VerificationStatus.flows].
        /// [canScanQrCode] tells whether this device has a camera to scan the
        /// other device's QR code with.
        #[dart(positional(device_id))]
        start_sas_verification(VerifyDeviceArgs) -> String;
        /// Returns the flow ID; the flow shows up in [VerificationStatus.flows].
        #[dart(positional(user_id))]
        start_user_verification(VerifyUserArgs) -> String;
        accept_sas_verification(AcceptFlowArgs);
        /// Starts the emoji comparison of an accepted request whose other side
        /// has not started it, see [VerificationFlow.canStart].
        start_sas_comparison(FlowArgs);
        /// Declines or withdraws a request, or stops a running comparison.
        cancel_sas_verification(FlowArgs);
        confirm_sas_verification(FlowArgs);
        /// Cancels the emoji comparison with the mismatched-SAS code.
        mismatch_sas_verification(FlowArgs);
        /// The device that scanned our QR code shows the verification as
        /// successful.
        confirm_qr_verification(FlowArgs);
        /// The device that scanned our QR code does not show success; cancels.
        deny_qr_verification(FlowArgs);
        /// Hands over the content of the other device's QR code the user scanned,
        /// see [VerificationFlow.canScanQrCode].
        #[dart(payload = "code")]
        #[payload]
        scan_qr_verification(FlowArgs) -> VerificationScanResultData;
        /// Forgets a finished flow once its outcome has been shown.
        dismiss_sas_verification(FlowArgs);
        /// Deletes the key backup and secret storage and replaces the
        /// cross-signing identity; the homeserver usually asks to authenticate.
        start_identity_reset() -> IdentityResetStep;
        #[dart(positional(password))]
        submit_identity_reset_password(PasswordArgs) -> IdentityResetStep;
        /// Completes once the user approved the reset in the browser, or with
        /// [IdentityResetCancelled] after [cancelIdentityReset].
        await_identity_reset_approval() -> IdentityResetStep;
        /// Makes [awaitIdentityResetApproval] ask the homeserver again at once,
        /// as when the user is back from the browser.
        retry_identity_reset_approval();
        #[releases]
        cancel_identity_reset();
        /// Updates arrive through [HubEvents.roomIdentityWarnings] while a chat
        /// view shows the room.
        #[dart(positional(room_id))]
        room_identity_warnings(RoomArgs) -> RoomIdentityWarningsData;
        /// Accepts the user's changed identity so it no longer raises a warning: a
        /// verification the identity no longer satisfies is withdrawn, an
        /// unverified one is pinned.
        #[dart(positional(user_id))]
        acknowledge_identity_change(UserArgs);
    }
    media {
        message_image(MessageImageArgs) -> Bytes;
        /// Fetches an image addressed only by its mxc URI, such as an inline
        /// emoticon; [original] skips thumbnailing so animations survive. With
        /// [refetch] (and in [messageImage]), copies in Rust's media cache are
        /// dropped first, for when the stored copy did not decode.
        mxc_image(MxcImageArgs) -> Bytes;
        /// What the homeserver reads of the web page at [url], linked to in a
        /// message of [roomId], cached in Rust by URL. Its preview is null when
        /// there is nothing to show, also where the server could not read the page
        /// or has no previews. Rust refuses where the room is encrypted, unless
        /// [inEncryptedRooms], or not known to be either.
        #[dart(positional(room_id, url))]
        link_preview(LinkPreviewArgs) -> LinkPreviewAnswerData;
        message_media_file(MediaFileArgs) -> MediaFileLease;
        #[releases]
        message_media_file_release(LeaseArgs);
        /// Starts saving a message's file to [destinationPath] and returns the id
        /// of the [Transfer] that reports its progress. [declaredSize], the size
        /// the message states, is the total shown when the server sends no length.
        #[dart(name = "startFileDownload")]
        message_file_download(FileDownloadArgs) -> String;
        /// Saves [bytes] to [destinationPath], replacing a file there only once
        /// all of them are written, so a failed save keeps it as it was.
        #[dart(payload = "bytes")]
        #[payload]
        save_file(SaveFileArgs);
        /// Room images and videos older than [from] (the newest when omitted),
        /// paged through the room's history without touching the open timeline.
        room_media_history(RoomMediaHistoryArgs) -> RoomMediaHistoryPageData;
        #[dart(name = "transfers")]
        transfer_list() -> Vec<TransferData>;
        #[dart(name = "dismissTransfer", positional(transfer_id))]
        transfer_dismiss(TransferArgs);
        /// Returns `false` when the transfer finished before it could be stopped.
        #[dart(name = "cancelTransfer", positional(transfer_id))]
        transfer_cancel(TransferArgs) -> bool;
        #[dart(name = "retryTransfer", positional(transfer_id))]
        transfer_retry(TransferArgs);
    }
    account {
        /// `null` when no session is active.
        account_info() -> Option<AccountInfoData>;
        /// The profile from the local store only; `null` before the first
        /// successful [accountInfo] fetch of this session.
        cached_account_info() -> Option<AccountInfoData>;
        account_avatar(AccountAvatarArgs) -> Bytes;
        account_management() -> AccountManagementData;
        #[dart(name = "updateAccountProfileWith", payload = "bytes?")]
        #[payload]
        update_account_profile(UpdateAccountProfileArgs) -> AccountInfoData;
        change_password(ChangePasswordArgs);
        /// Permanently deactivates the account. On success Rust drops the local
        /// session and emits `HubEvents.loggedOut`, exactly like a logout.
        deactivate_account(DeactivateAccountArgs);
        ignored_users() -> Vec<String>;
        #[dart(positional(user_id, ignored))]
        set_user_ignored(SetUserIgnoredArgs);
        /// Asks the server when sync has not delivered this user's presence yet.
        #[dart(positional(user_id))]
        user_presence(UserArgs) -> UserPresenceData;
        /// Locally known presence only; never touches the network.
        #[dart(positional(user_ids))]
        user_presences(UserPresencesArgs) -> Vec<UserPresenceData>;
        /// Sets our presence on the server and announces it with every sync.
        #[dart(name = "setOwnPresenceByName")]
        set_own_presence(SetOwnPresenceArgs);
        /// Registers (or replaces) the HTTP pusher for this device on the
        /// homeserver. [dataMessage] selects the gateway's payload flavour
        /// (`android` / `ios` for hedwig). An empty [deviceDisplayName] lets Rust
        /// fall back to the device name known to the homeserver.
        set_pusher(SetPusherArgs);
        delete_pusher(DeletePusherArgs);
        #[dart(positional(room_id, mode))]
        set_room_notification_mode(SetRoomNotificationModeArgs);
        /// The account's notification defaults as its stored push rules say.
        notification_defaults() -> NotificationDefaultsData;
        /// Writes the push rules of [chats], encrypted and not, to [mode]; the
        /// change comes back through [HubEvents.notificationDefaults].
        #[dart(positional(chats, mode))]
        #[writes_push_rules]
        set_default_notification_mode(SetDefaultNotificationModeArgs);
        #[dart(positional(switch, enabled))]
        #[writes_push_rules]
        set_notification_switch(SetNotificationSwitchArgs);
        list_devices() -> Vec<DeviceInfoData>;
        rename_device(RenameDeviceArgs);
        /// Logs out another session. Pass [password] to answer a
        /// [DevicePasswordRequired] outcome from a previous attempt.
        delete_device(DeleteDeviceArgs) -> DeleteDeviceOutcome;
        /// What sync last stored, with Element's defaults for what is not set.
        media_preview_config() -> MediaPreviewConfigData;
        /// Changes what is given and keeps the rest; the change comes back through
        /// [HubEvents.mediaPreviewConfig] once sync brings it.
        set_media_preview_config(SetMediaPreviewConfigArgs);
        /// The account's recently used emoji, most used first.
        #[dart(unmodifiable)]
        recent_emoji() -> Vec<String>;
        /// Counts one use of each of [emoji]; Rust writes them in the background
        /// and reports the new list through [HubEvents.recentEmoji].
        #[dart(positional(emoji))]
        record_recent_emoji(EmojiListArgs);
        /// The user's personal pack first, then packs of [roomId], then room packs
        /// enabled in every room.
        image_packs(OptionalRoomArgs) -> Vec<ImagePackData>;
        /// Adds the image of a message, whose `MediaSource` JSON is [source], to
        /// the personal pack. One that came encrypted is uploaded again readable,
        /// as packs cannot carry keys, and the `url` of [image] is replaced by
        /// where it went. An image the pack already has is not added again.
        ///
        /// Pack edits answer with the refreshed pack list for [roomId].
        add_message_image_to_user_pack(AddMessageImageToUserPackArgs) -> Vec<ImagePackData>;
        /// Uploads [bytes] and adds them to the personal pack; the `url` of [image]
        /// is replaced by the uploaded content URI.
        #[dart(payload = "bytes")]
        #[payload]
        upload_image_to_user_pack(AddImageToUserPackArgs) -> Vec<ImagePackData>;
        remove_image_from_user_pack(RemoveImageFromUserPackArgs) -> Vec<ImagePackData>;
        set_image_pack_enabled_globally(SetImagePackEnabledGloballyArgs) -> Vec<ImagePackData>;
    }
    search {
        /// Searches the room's recent history for messages matching [query] and
        /// [filter]; an empty query lists every message the filter lets through.
        ///
        /// With [useServerSearch], a query in an unencrypted room is searched on
        /// the homeserver instead, across all of its history; its pages continue
        /// from [serverNextBatch] rather than [anchorMessageId].
        #[dart(name = "searchMessages")]
        message_search(MessageSearchArgs) -> MessageSearchPage;
        /// Stops the room's in-flight search from backfilling further history.
        #[dart(name = "cancelMessageSearch", positional(room_id))]
        #[releases]
        message_search_cancel(RoomArgs);
        /// Searches every room the account is in for [query], newest first: the
        /// encrypted ones in the local index, the others on the homeserver with
        /// [useServerSearch] and otherwise in what this device holds of them.
        ///
        /// Without a [cursor] this starts a search, which ends the one before;
        /// the cursor of a page gets the next one.
        #[dart(name = "searchAllMessages")]
        global_message_search(GlobalMessageSearchArgs) -> GlobalMessageSearchPage;
        /// Stops the search across rooms that is in flight, if any.
        #[dart(name = "cancelGlobalMessageSearch")]
        global_message_search_cancel();
        #[dart(positional(room_id))]
        search_index_coverage(RoomArgs) -> SearchIndexCoverageData;
    }
    push {
        /// The Matrix push gateway on the server of the UnifiedPush [endpoint].
        #[app]
        #[dart(positional(endpoint))]
        discover_push_gateway(DiscoverPushGatewayArgs) -> PushGatewayData;
        /// What there is to tell of the event right now, which Rust told of
        /// through [HubEvents.notifications] a moment ago: it may be read by now,
        /// taken back, or switched off, and then nothing
        /// [PushNotificationContent.shows] of it.
        standing_notification(RoomEventArgs) -> PushNotificationData;
        /// The file Rust keeps a small picture of [avatarUrl] in for a
        /// notification to show, fetched unless it is there; `null` if it can't
        /// be had.
        #[dart(positional(avatar_url))]
        notification_avatar(NotificationAvatarArgs) -> Option<String>;
    }
    calls {
        /// The room's call; changes arrive through [HubEvents.callSession] from
        /// here on.
        #[dart(positional(room_id))]
        call_session(RoomArgs) -> CallSessionData;
        /// Joins the room's call, or changes the intent of the call this device is
        /// in. Fails with [HubErrorCode.forbidden] where the slot or the power
        /// levels don't allow it, and [HubErrorCode.unsupported] where the
        /// homeserver names no SFU.
        #[dart(positional(room_id, intent))]
        join_call(JoinCallArgs);
        /// Returns once the leave is out.
        #[dart(positional(room_id))]
        leave_call(RoomArgs);
        /// Leaves the calls of every account, as quitting does.
        #[app]
        leave_all_calls();
        /// Opens the room for calls, as admins and moderators may by default,
        /// and lets every member write call memberships where the user may change
        /// the power levels, as admins may by default.
        #[dart(positional(room_id))]
        open_call_slot(RoomArgs) -> CallSlotOpenedData;
        /// A token for the SFU this device is in the room's call on.
        #[dart(positional(room_id))]
        call_livekit_token(RoomArgs) -> CallTokenData;
        /// The media keys of the room's call this device knows now, its own among
        /// them; later ones arrive through [HubEvents.callMediaKey]. Empty unless
        /// this device is in the call, and in calls of unencrypted rooms.
        #[dart(positional(room_id))]
        call_media_keys(RoomArgs) -> Vec<CallMediaKeyData>;
        /// The call's media is connected to the SFU, which takes over the leave
        /// that goes out when this device drops out of the call.
        #[dart(positional(room_id))]
        call_media_connected(RoomArgs);
        own_calls() -> Vec<CallSessionData>;
        /// The calls this device is joining or in, each as [callSession] tells
        /// of it, which outlive a hot restart of the user interface.
        /// The calls going on in the account's rooms, and those this device is
        /// joining or in, each as [callSession] tells of it; later changes arrive
        /// through [HubEvents.callSession], and a call starting through
        /// [HubEvents.callLogChanged].
        ongoing_calls() -> Vec<CallSessionData>;
        /// A page of the calls of the account's joined rooms, the newest first,
        /// older than [before] when given. [query] keeps the calls of rooms named
        /// like it or with someone named like it.
        call_log(CallLogArgs) -> CallLogPageData;
        /// Removes the call from the log on this device only.
        #[dart(positional(room_id, event_id))]
        hide_call_log_entry(RoomEventArgs);
        /// The user has seen the missed calls, which badge the calls no more.
        mark_missed_calls_seen();
        /// The missed calls the user has not seen; changes arrive through
        /// [HubEvents.callLogChanged].
        unseen_missed_calls() -> u64;
        /// The calls ringing for the account now; changes arrive through
        /// [HubEvents.incomingCalls].
        incoming_calls() -> Vec<IncomingCallData>;
        /// Takes the call [eventId] rang in the room with as answered on this
        /// device, which it then rings no more whatever becomes of the join, and
        /// tells whether it would still ring had it not been answered.
        #[dart(positional(room_id, event_id))]
        answer_call(RoomEventArgs) -> bool;
        /// Declines the call [eventId] rang in the room with, on every device of
        /// the account and for the caller. Answering is [answerCall], then
        /// [joinCall].
        #[dart(positional(room_id, event_id))]
        decline_call(RoomEventArgs);
    }
    desktop {
        /// Connects to the session bus ahead of the first notification,
        /// without waiting for it. After a hot restart, takes back the
        /// notifications of calls the interface before left up. Nothing else
        /// of the desktop is to be asked before this returns.
        desktop_notifications_start(DataDirArgs);
        /// What only the app knows of whether a notification Rust tells of
        /// may show: whether it shows any, whether it is in front and which
        /// room it has open, whether the user wants notifications then, which
        /// kinds of calls its own alerts tell of, and the words on the buttons.
        #[in_desktop_order]
        desktop_set_presence(DesktopPresenceArgs);
        /// Shows a message in its room's notification: [message] as given, or
        /// with [standingButForCalls] the event as it stands by then, unless
        /// its call rings with one of those kinds.
        #[in_desktop_order]
        desktop_show_message(ShowDesktopMessageArgs) -> DesktopShownData;
        /// Has the line of [message], shown before, say what it says now,
        /// without alerting anyone.
        #[in_desktop_order]
        desktop_replace_message(ChangeDesktopMessageArgs);
        /// Takes [line] out of its room's notification.
        #[in_desktop_order]
        desktop_withdraw_message(WithdrawDesktopMessageArgs);
        /// Adds what the user wrote from the notification of [conversation]
        /// to it, or that it was not sent. One that is gone by now, of another
        /// account or begun since stays as it is.
        #[in_desktop_order]
        desktop_add_own_line(DesktopOwnLineArgs);
        /// Takes the room's notification away.
        #[in_desktop_order]
        #[dart(positional(room_id))]
        desktop_close_room(RoomArgs);
        /// Takes every room's notification away, for when the account changes.
        #[in_desktop_order]
        desktop_close_all();
        /// Shows the notification of a ringing call; whether the desktop took
        /// it.
        #[in_desktop_order]
        desktop_show_call(ShowDesktopCallArgs) -> bool;
        /// Takes the notification of the call back.
        #[in_desktop_order]
        #[dart(positional(call_id))]
        desktop_close_call(DesktopCallArgs);
        /// The UnifiedPush distributors on the session bus, and those it can
        /// start.
        #[dart(positional(data_dir))]
        unified_push_distributors(DataDirArgs) -> UnifiedPushDistributorsData;
        /// The UnifiedPush registration as it is kept on the device.
        #[dart(positional(data_dir))]
        unified_push_registration(DataDirArgs) -> UnifiedPushRegistrationData;
        /// Chooses [distributor] and asks it for an endpoint, which comes
        /// through [HubEvents.unifiedPush].
        #[dart(positional(data_dir, distributor))]
        unified_push_register(UnifiedPushRegisterArgs) -> UnifiedPushReachData;
        /// Ends the registration and keeps the choice of distributor.
        #[dart(positional(data_dir))]
        unified_push_unregister(DataDirArgs) -> UnifiedPushReachData;
        /// Lets go of the app's UnifiedPush name on the bus, which the next
        /// UnifiedPush command takes again.
        unified_push_close();
    }
    share {
        #[share]
        share_accounts(ShareScopeArgs) -> ShareAccountsData;
        #[share]
        share_rooms(ShareAccountArgs) -> ShareRoomsData;
        #[share]
        share_refresh_rooms(ShareAccountArgs) -> ShareRoomsData;
        #[share]
        share_avatar(ShareAvatarArgs) -> Option<String>;
        #[share]
        share_send(ShareSendArgs);
        #[share]
        share_cancel(ShareCancelArgs);
        #[share]
        share_close();
    }
}
