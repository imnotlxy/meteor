use super::{super::test_server::Rig, *};
use image::{ImageFormat, Rgb, RgbImage};
use ruma::{TransactionId, owned_room_id};
use std::io::Cursor;

fn destination() -> Destination {
    Destination {
        room_id: owned_room_id!("!room:localhost"),
        message_transaction: TransactionId::new(),
    }
}

fn write(path: &Path, bytes: &[u8]) {
    if let Err(error) = std::fs::write(path, bytes) {
        panic!("{path:?}: {error}");
    }
}

fn file_attachment(
    path: &Path,
    mime_type: &str,
    size: u64,
    caption: Option<&str>,
) -> FileAttachment {
    FileAttachment {
        file_name: "report.pdf".to_owned(),
        mime_type: mime_type.to_owned(),
        path: path.to_owned(),
        size,
        caption: caption.map(str::to_owned),
        is_temporary: false,
    }
}

fn image_attachment() -> ImageAttachment {
    ImageAttachment {
        file_name: "photo.bmp".to_owned(),
        mime_type: "image/bmp".to_owned(),
        width: 0,
        height: 0,
        caption: None,
        send_original: false,
        spoiler: None,
    }
}

/// Photo-like noise, which stays large as a bitmap and shrinks a lot as JPEG.
fn uncompressed_photo(side: u32) -> Vec<u8> {
    let picture = RgbImage::from_fn(side, side, |x, y| {
        Rgb([(x * 255 / side) as u8, (y * 255 / side) as u8, 90])
    });
    let mut bytes = Cursor::new(Vec::new());
    if let Err(error) = picture.write_to(&mut bytes, ImageFormat::Bmp) {
        panic!("{error}");
    }
    bytes.into_inner()
}

fn expect(staged: Result<Recipe, HubError>) -> Recipe {
    match staged {
        Ok(recipe) => recipe,
        Err(error) => panic!("{error:?}"),
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_file_is_copied_and_named_by_its_type() {
    let rig = Rig::start("stage-file").await;
    let picked = rig.path("picked");
    write(&picked, b"12345");
    let file = file_attachment(&picked, "application/pdf", 5, None);

    let recipe = expect(rig.media.stage_file(destination(), file, json!({})).await);

    assert_eq!(recipe.source, None);
    assert!(!recipe.is_large());
    assert_eq!(recipe.message()["msgtype"], "m.file");
    assert_eq!(recipe.message()["body"], "report.pdf");
    assert_eq!(recipe.message()["info"]["size"], 5);
    assert_eq!(recipe.message()["info"]["mimetype"], "application/pdf");
    assert!(recipe.message().get("filename").is_none());

    let removed = std::fs::remove_file(&picked);
    assert!(removed.is_ok());
    let copy = rig
        .media
        .inner
        .outbox
        .file_path(&recipe)
        .unwrap_or_default();
    assert_eq!(std::fs::read(copy).ok().as_deref(), Some(&b"12345"[..]));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_caption_is_the_body_and_the_file_name_moves_aside() {
    let rig = Rig::start("stage-caption").await;
    let picked = rig.path("picked");
    write(&picked, b"12345");
    let file = file_attachment(&picked, "video/mp4", 5, Some("look at this"));

    let recipe = expect(rig.media.stage_file(destination(), file, json!({})).await);

    assert_eq!(recipe.message()["msgtype"], "m.video");
    assert_eq!(recipe.message()["body"], "look at this");
    assert_eq!(recipe.message()["filename"], "report.pdf");
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn what_the_place_in_the_room_adds_lands_in_the_message() {
    let rig = Rig::start("stage-frame").await;
    let picked = rig.path("picked");
    write(&picked, b"12345");
    let file = file_attachment(&picked, "text/plain", 5, None);
    let frame = json!({
        "m.relates_to": { "m.in_reply_to": { "event_id": "$parent" } },
        "m.mentions": {},
    });

    let recipe = expect(
        rig.media
            .stage_file(destination(), file, frame.clone())
            .await,
    );

    assert_eq!(recipe.message()["m.relates_to"], frame["m.relates_to"]);
    assert_eq!(recipe.message()["m.mentions"], json!({}));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_large_file_stays_where_it_is_and_says_what_it_is() {
    let rig = Rig::start("stage-large").await;
    let picked = rig.path("picked");
    let created = File::create(&picked).and_then(|file| file.set_len(LARGE_FILE_BYTES));
    assert!(created.is_ok());
    let file = file_attachment(&picked, "video/mp4", LARGE_FILE_BYTES, None);

    let recipe = expect(rig.media.stage_file(destination(), file, json!({})).await);

    assert!(recipe.is_large());
    assert_eq!(
        recipe.source.as_ref().map(|source| &source.path),
        Some(&picked)
    );
    assert_eq!(recipe.message()["msgtype"], "m.file");
    assert_eq!(recipe.message()["filename"], "report.pdf");
}

/// The app deletes a shared file's copy once it is queued, so however large
/// it is, the outbox keeps its own.
#[tokio::test(crate = "crate::testing::scoped")]
async fn a_large_temporary_file_is_copied_into_the_outbox() {
    let rig = Rig::start("stage-temporary").await;
    let picked = rig.path("shared");
    let created = File::create(&picked).and_then(|file| file.set_len(LARGE_FILE_BYTES));
    assert!(created.is_ok());
    let file = FileAttachment {
        is_temporary: true,
        ..file_attachment(&picked, "video/mp4", LARGE_FILE_BYTES, None)
    };

    let recipe = expect(rig.media.stage_file(destination(), file, json!({})).await);
    assert!(std::fs::remove_file(&picked).is_ok());

    assert_eq!(recipe.source, None);
    let kept = rig
        .media
        .inner
        .outbox
        .file_path(&recipe)
        .and_then(std::fs::metadata);
    assert_eq!(kept.ok().map(|kept| kept.len()), Some(LARGE_FILE_BYTES));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_file_that_differs_from_what_was_shown_is_refused() {
    let rig = Rig::start("stage-differs").await;
    let picked = rig.path("picked");
    write(&picked, b"12345");
    let file = file_attachment(&picked, "text/plain", 6, None);

    let staged = rig.media.stage_file(destination(), file, json!({})).await;

    assert_eq!(
        staged.err().map(|error| error.code),
        Some(file_changed().code)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_empty_file_is_refused() {
    let rig = Rig::start("stage-empty").await;
    let picked = rig.path("picked");
    write(&picked, b"");
    let file = file_attachment(&picked, "text/plain", 0, None);

    let staged = rig.media.stage_file(destination(), file, json!({})).await;

    assert!(staged.is_err());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_file_over_the_upload_limit_is_refused_and_leaves_nothing() {
    let rig = Rig::start("stage-limit").await;
    rig.server.set_max_upload_size(4);
    let picked = rig.path("picked");
    write(&picked, b"12345");
    let file = file_attachment(&picked, "text/plain", 5, None);

    let staged = rig.media.stage_file(destination(), file, json!({})).await;

    assert_eq!(
        staged.err().map(|error| error.code),
        Some(ErrorCode::TooLarge)
    );
    assert_eq!(rig.server.count("/client/v1/media/config"), 1);
    let left = std::fs::read_dir(rig.path("media/outbox"))
        .into_iter()
        .flatten()
        .count();
    assert_eq!(left, 0);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn an_older_server_is_asked_for_its_limit_where_it_keeps_it() {
    let rig = Rig::start("stage-limit-legacy").await;
    rig.server.speak_only_legacy_media();
    rig.server.set_max_upload_size(4);
    let picked = rig.path("picked");
    write(&picked, b"12345");
    let file = file_attachment(&picked, "text/plain", 5, None);

    let staged = rig.media.stage_file(destination(), file, json!({})).await;

    assert_eq!(
        staged.err().map(|error| error.code),
        Some(ErrorCode::TooLarge)
    );
    assert_eq!(rig.server.count("/media/v3/config"), 1);
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_server_that_keeps_its_limit_to_itself_gets_the_file() {
    let rig = Rig::start("stage-no-limit").await;
    let picked = rig.path("picked");
    write(&picked, b"12345");
    let file = file_attachment(&picked, "text/plain", 5, None);

    assert!(
        rig.media
            .stage_file(destination(), file, json!({}))
            .await
            .is_ok()
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_photo_over_the_upload_limit_goes_out_once_compressed_below_it() {
    let rig = Rig::start("stage-photo").await;
    rig.server.set_max_upload_size(500_000);
    let photo = uncompressed_photo(1000);
    assert!(photo.len() > 500_000);

    let staged = rig
        .media
        .stage_image(
            destination(),
            image_attachment(),
            AttachmentBytes::Memory(photo),
            json!({}),
        )
        .await;

    let recipe = expect(staged);
    assert!(recipe.size < 500_000);
    assert_eq!(recipe.message()["msgtype"], "m.image");
    assert_eq!(recipe.message()["info"]["w"], 1000);
    assert!(recipe.message()["info"]["xyz.amorgan.blurhash"].is_string());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_photo_still_over_the_upload_limit_once_compressed_is_not_queued() {
    let rig = Rig::start("stage-photo-large").await;
    rig.server.set_max_upload_size(1_000);

    let staged = rig
        .media
        .stage_image(
            destination(),
            image_attachment(),
            AttachmentBytes::Memory(uncompressed_photo(800)),
            json!({}),
        )
        .await;

    assert_eq!(
        staged.err().map(|error| error.code),
        Some(ErrorCode::TooLarge)
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_spoiler_says_so_and_gives_no_preview_away() {
    let rig = Rig::start("stage-spoiler").await;
    let mut image = image_attachment();
    image.spoiler = Some(Some("birds".to_owned()));

    let staged = rig
        .media
        .stage_image(
            destination(),
            image,
            AttachmentBytes::Memory(uncompressed_photo(64)),
            json!({}),
        )
        .await;

    let recipe = expect(staged);
    assert_eq!(recipe.message()[MSC4193_SPOILER_KEY], true);
    assert_eq!(recipe.message()[MSC4193_SPOILER_REASON_KEY], "birds");
    assert!(
        recipe.message()["info"]
            .get("xyz.amorgan.blurhash")
            .is_none()
    );
    assert!(recipe.message().get("filename").is_some());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_voice_message_says_so_and_outlives_its_recording() {
    let rig = Rig::start("stage-voice").await;
    let recording = rig.path("recording.ogg");
    write(&recording, b"sound");
    let voice = VoiceAttachment {
        file_name: "recording.ogg".to_owned(),
        mime_type: "audio/ogg".to_owned(),
        path: recording.clone(),
        duration_millis: 1500,
    };

    let recipe = expect(rig.media.stage_voice(destination(), voice, json!({})).await);

    assert_eq!(recipe.message()["msgtype"], "m.audio");
    assert_eq!(recipe.message()["info"]["duration"], 1500);
    assert_eq!(recipe.message()["org.matrix.msc3245.voice"], json!({}));
    assert!(std::fs::remove_file(&recording).is_ok());
    assert!(
        rig.media
            .inner
            .outbox
            .file_path(&recipe)
            .is_ok_and(|path| path.exists())
    );
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_video_without_a_usable_thumbnail_goes_without_one() {
    let rig = Rig::start("stage-video").await;
    let picked = rig.path("clip.mp4");
    write(&picked, b"12345");
    let video = VideoAttachment {
        file: file_attachment(&picked, "video/mp4", 5, None),
        width: 640,
        height: 480,
        duration_millis: Some(2000),
        thumbnail: Some(VideoThumbnailFile {
            path: rig.path("missing.jpg"),
            mime_type: "image/jpeg".to_owned(),
            width: 64,
            height: 48,
        }),
        keep_metadata: KeepMetadata::Always,
    };

    let recipe = expect(rig.media.stage_video(destination(), video, json!({})).await);

    assert_eq!(recipe.thumbnail, None);
    assert_eq!(recipe.message()["msgtype"], "m.video");
    assert_eq!(recipe.message()["info"]["w"], 640);
    assert_eq!(recipe.message()["info"]["duration"], 2000);
}

async fn staged_video(
    rig: &Rig,
    bytes: &[u8],
    keep_metadata: KeepMetadata,
) -> Result<Recipe, HubError> {
    let picked = rig.path("clip.mp4");
    write(&picked, bytes);
    let video = VideoAttachment {
        file: file_attachment(&picked, "video/mp4", bytes.len() as u64, None),
        width: 640,
        height: 480,
        duration_millis: None,
        thumbnail: None,
        keep_metadata,
    };
    rig.media.stage_video(destination(), video, json!({})).await
}

/// The smallest file a video's metadata can be found in.
fn recorded_video() -> Vec<u8> {
    let boxed = |kind: &[u8], content: &[u8]| {
        [
            &((content.len() + 8) as u32).to_be_bytes()[..],
            kind,
            content,
        ]
        .concat()
    };
    let location = boxed(b"\xA9xyz", b"+31.2304+121.4737/");
    [
        boxed(b"ftyp", b"isom"),
        boxed(b"moov", &boxed(b"udta", &location)),
        boxed(b"mdat", b"the pictures"),
    ]
    .concat()
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_video_says_what_of_it_stays_behind() {
    let rig = Rig::start("stage-video-metadata").await;

    let recipe = expect(staged_video(&rig, &recorded_video(), KeepMetadata::Never).await);

    assert!(!recipe.blanks.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_video_whose_metadata_cannot_be_found_waits_for_the_user() {
    let rig = Rig::start("stage-video-unknown").await;
    let unknown = b"\x1A\x45\xDF\xA3 a WebM file";

    let refused = staged_video(&rig, unknown, KeepMetadata::Never).await;
    let shared = expect(staged_video(&rig, unknown, KeepMetadata::WhenNotRemovable).await);
    let original = expect(staged_video(&rig, &recorded_video(), KeepMetadata::Always).await);

    assert_eq!(
        refused.err().map(|error| error.code),
        Some(ErrorCode::MetadataNotRemovable)
    );
    assert!(shared.blanks.is_empty());
    assert!(original.blanks.is_empty());
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_video_too_large_to_send_says_so_before_anything_about_metadata() {
    let rig = Rig::start("stage-video-too-large").await;
    rig.server.set_max_upload_size(3);

    let refused = staged_video(&rig, b"\x1A\x45\xDF\xA3", KeepMetadata::Never).await;

    assert_eq!(
        refused.err().map(|error| error.code),
        Some(ErrorCode::TooLarge)
    );
}

fn sparse_photo(rig: &Rig) -> AttachmentBytes {
    let picked = rig.path("huge.jpg");
    write(&picked, &uncompressed_photo(4));
    let grown = File::options()
        .write(true)
        .open(&picked)
        .and_then(|file| file.set_len(MAX_IMAGE_INPUT_BYTES + 1));
    assert!(grown.is_ok());
    AttachmentBytes::File(picked)
}

async fn refusal_of(rig: &Rig, photo: AttachmentBytes, send_original: bool) -> Option<ErrorCode> {
    let attachment = ImageAttachment {
        send_original,
        ..image_attachment()
    };
    let staged = rig
        .media
        .stage_image(destination(), attachment, photo, json!({}))
        .await;
    staged.err().map(|error| error.code)
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_photo_past_what_can_be_processed_waits_for_the_switch_to_the_original() {
    let rig = Rig::start("stage-past-processing").await;
    rig.server.set_max_upload_size(1 << 45);

    let refused = refusal_of(&rig, sparse_photo(&rig), false).await;

    assert_eq!(refused, Some(ErrorCode::MetadataNotRemovable));
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_photo_past_what_can_be_processed_and_the_upload_limit_is_too_large_either_way() {
    let rig = Rig::start("stage-past-limit").await;
    rig.server.set_max_upload_size(1 << 20);

    for send_original in [false, true] {
        let refused = refusal_of(&rig, sparse_photo(&rig), send_original).await;
        assert_eq!(refused, Some(ErrorCode::TooLarge));
    }
}

#[tokio::test(crate = "crate::testing::scoped")]
async fn a_file_that_is_no_image_is_refused() {
    let rig = Rig::start("stage-no-image").await;
    let picked = rig.path("notes.jpg");
    write(&picked, b"just some text, whatever it is called");

    let refused = refusal_of(&rig, AttachmentBytes::File(picked), false).await;

    assert_eq!(refused, Some(ErrorCode::MetadataNotRemovable));
}
