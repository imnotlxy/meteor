use super::*;
use std::io::Cursor;

fn boxed(kind: &[u8; 4], content: &[u8]) -> Vec<u8> {
    let size = u32::try_from(content.len() + 8).unwrap_or(u32::MAX);
    [&size.to_be_bytes()[..], kind, content].concat()
}

/// A box that gives its size in the 64 bits after its type.
fn large_boxed(kind: &[u8; 4], content: &[u8]) -> Vec<u8> {
    let size = (content.len() + 16) as u64;
    [&1u32.to_be_bytes()[..], kind, &size.to_be_bytes(), content].concat()
}

fn ftyp() -> Vec<u8> {
    boxed(b"ftyp", b"isom\0\0\x02\0isomiso2mp41")
}

/// The header of a movie, track or media, with its times and what follows
/// them.
fn header(kind: &[u8; 4], version: u8) -> Vec<u8> {
    let times: &[u8] = match version {
        0 => &[0x11; 8],
        _ => &[0x11; 16],
    };
    boxed(
        kind,
        &[&[version, 0, 0, 0][..], times, b"rest of it"].concat(),
    )
}

/// Where an Android phone puts the place a video was recorded.
fn android_location() -> Vec<u8> {
    boxed(
        b"udta",
        &boxed(b"\xA9xyz", b"\0\x12\x15\xc7+31.2304+121.4737/"),
    )
}

/// Where an iPhone does.
fn apple_location() -> Vec<u8> {
    let keys = boxed(b"keys", b"com.apple.quicktime.location.ISO6709");
    let items = boxed(b"ilst", b"+31.2304+121.4737+010.000/");
    boxed(b"meta", &[keys, items].concat())
}

fn track(children: &[Vec<u8>]) -> Vec<u8> {
    boxed(b"trak", &children.concat())
}

fn media(version: u8) -> Vec<u8> {
    boxed(
        b"mdia",
        &[header(b"mdhd", version), boxed(b"hdlr", b"vide")].concat(),
    )
}

fn movie(children: &[Vec<u8>]) -> Vec<u8> {
    boxed(b"moov", &children.concat())
}

fn mdat() -> Vec<u8> {
    boxed(b"mdat", b"the pictures and the sound")
}

fn video(boxes: &[Vec<u8>]) -> Vec<u8> {
    boxes.concat()
}

fn cleaned(bytes: &[u8]) -> Option<Vec<u8>> {
    let blanks = find_video_metadata(&mut Cursor::new(bytes), bytes.len() as u64)?;
    let mut cleaned = bytes.to_vec();
    apply_blanks(&blanks, 0, &mut cleaned);
    Some(cleaned)
}

fn expect_cleaned(bytes: &[u8]) -> Vec<u8> {
    let cleaned = cleaned(bytes);
    assert!(cleaned.is_some(), "the video must be readable");
    cleaned.unwrap_or_default()
}

/// A `free` box as large as `original`, of nothing but zeros.
fn freed(original: &[u8]) -> Vec<u8> {
    let mut freed = vec![0; original.len()];
    freed[..4].copy_from_slice(&original[..4]);
    freed[4..8].copy_from_slice(b"free");
    freed
}

fn zero_times(header: &[u8]) -> Vec<u8> {
    let mut zeroed = header.to_vec();
    let width = if header[8] == 0 { 4 } else { 8 };
    zeroed[12..12 + 2 * width].fill(0);
    zeroed
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack
        .windows(needle.len())
        .any(|window| window == needle)
}

#[test]
fn the_place_a_phone_recorded_becomes_free_space_of_the_same_size() {
    let original = video(&[
        ftyp(),
        movie(&[header(b"mvhd", 0), apple_location(), android_location()]),
        mdat(),
    ]);

    let cleaned = expect_cleaned(&original);

    let expected = video(&[
        ftyp(),
        movie(&[
            zero_times(&header(b"mvhd", 0)),
            freed(&apple_location()),
            freed(&android_location()),
        ]),
        mdat(),
    ]);
    assert_eq!(cleaned, expected);
    assert!(!contains(&cleaned, b"+31.2304"));
}

#[test]
fn tracks_lose_their_metadata_and_times_of_either_width() {
    let original = video(&[
        ftyp(),
        movie(&[
            header(b"mvhd", 1),
            track(&[header(b"tkhd", 0), media(1), android_location()]),
            track(&[header(b"tkhd", 1), media(0), apple_location()]),
        ]),
        mdat(),
    ]);

    let cleaned = expect_cleaned(&original);

    let zeroed_media = |version| {
        boxed(
            b"mdia",
            &[
                zero_times(&header(b"mdhd", version)),
                boxed(b"hdlr", b"vide"),
            ]
            .concat(),
        )
    };
    let expected = video(&[
        ftyp(),
        movie(&[
            zero_times(&header(b"mvhd", 1)),
            track(&[
                zero_times(&header(b"tkhd", 0)),
                zeroed_media(1),
                freed(&android_location()),
            ]),
            track(&[
                zero_times(&header(b"tkhd", 1)),
                zeroed_media(0),
                freed(&apple_location()),
            ]),
        ]),
        mdat(),
    ]);
    assert_eq!(cleaned, expected);
}

#[test]
fn metadata_beside_the_movie_goes_and_the_media_stays() {
    let xmp = boxed(b"uuid", b"\xBE\x7A\xCF\xCB\x97\xA9\x42\xE8<x:xmpmeta/>");
    let leftover = boxed(b"free", b"what an editor left");
    let original = video(&[
        ftyp(),
        xmp.clone(),
        leftover.clone(),
        movie(&[header(b"mvhd", 0)]),
        mdat(),
    ]);

    let cleaned = expect_cleaned(&original);

    let mut emptied = leftover.clone();
    emptied[8..].fill(0);
    let expected = video(&[
        ftyp(),
        freed(&xmp),
        emptied,
        movie(&[zero_times(&header(b"mvhd", 0))]),
        mdat(),
    ]);
    assert_eq!(cleaned, expected);
}

#[test]
fn a_box_with_a_large_size_keeps_it() {
    let location = large_boxed(b"udta", &boxed(b"\xA9xyz", b"+31.2304+121.4737/"));
    let original = video(&[
        ftyp(),
        movie(&[header(b"mvhd", 0), location.clone()]),
        large_boxed(b"mdat", b"the pictures"),
    ]);

    let cleaned = expect_cleaned(&original);

    let mut freed_location = freed(&location);
    freed_location[8..16].copy_from_slice(&location[8..16]);
    let expected = video(&[
        ftyp(),
        movie(&[zero_times(&header(b"mvhd", 0)), freed_location]),
        large_boxed(b"mdat", b"the pictures"),
    ]);
    // The size runs on in the large field, which a player reads as such only
    // while the small one says 1.
    assert_eq!(&expected[..], &cleaned[..]);
    let freed_at = ftyp().len() + 8 + header(b"mvhd", 0).len();
    assert_eq!(&cleaned[freed_at..freed_at + 4], &1u32.to_be_bytes());
    assert_eq!(
        &cleaned[freed_at + 8..freed_at + 16],
        &(location.len() as u64).to_be_bytes()
    );
}

#[test]
fn media_that_runs_to_the_end_of_the_file_is_followed() {
    let mut open_ended = mdat();
    open_ended[..4].copy_from_slice(&0u32.to_be_bytes());
    let original = video(&[ftyp(), movie(&[android_location()]), open_ended.clone()]);

    let cleaned = expect_cleaned(&original);

    assert_eq!(
        cleaned,
        video(&[ftyp(), movie(&[freed(&android_location())]), open_ended])
    );
}

#[test]
fn a_quicktime_list_may_end_in_four_zero_bytes() {
    let mut children = android_location();
    children.extend([0; 4]);
    let original = video(&[ftyp(), boxed(b"moov", &children), mdat()]);

    let cleaned = expect_cleaned(&original);

    let mut expected = freed(&android_location());
    expected.extend([0; 4]);
    assert_eq!(cleaned, video(&[ftyp(), boxed(b"moov", &expected), mdat()]));
}

#[test]
fn what_cannot_be_followed_is_not_said_to_be_clean() {
    let mut overrunning = movie(&[android_location()]);
    overrunning[3] += 1;
    let mut open_ended_inside = android_location();
    open_ended_inside[..4].copy_from_slice(&0u32.to_be_bytes());
    let full = video(&[ftyp(), movie(&[android_location()]), mdat()]);
    let unreadable = [
        b"not much of a video".to_vec(),
        // The start of a WebM file.
        b"\x1A\x45\xDF\xA3\x9F\x42\x86\x81\x01\x42\xF7\x81\x01".to_vec(),
        video(&[ftyp(), mdat()]),
        video(&[ftyp(), overrunning, mdat()]),
        video(&[ftyp(), movie(&[open_ended_inside]), mdat()]),
        video(&[ftyp(), movie(&[boxed(b"cmov", b"zlib")]), mdat()]),
        video(&[ftyp(), movie(&[boxed(b"mvhd", b"\0")]), mdat()]),
        video(&[ftyp(), movie(&[header(b"mvhd", 2)]), mdat()]),
        full[..full.len() - 3].to_vec(),
        Vec::new(),
    ];

    for bytes in unreadable {
        assert_eq!(cleaned(&bytes), None, "{bytes:?}");
    }
}

#[test]
fn a_file_of_too_many_boxes_is_not_walked_to_its_end() {
    let original = video(&[ftyp(), movie(&[]), boxed(b"skip", b"").repeat(MAX_BOXES)]);

    assert_eq!(cleaned(&original), None);
}

#[test]
fn blanks_land_the_same_whatever_the_pieces_are_read_in() {
    let original = video(&[
        ftyp(),
        movie(&[header(b"mvhd", 0), apple_location(), android_location()]),
        mdat(),
    ]);
    let blanks = find_video_metadata(&mut Cursor::new(&original), original.len() as u64);
    let blanks = blanks.unwrap_or_default();
    let whole = expect_cleaned(&original);

    for piece in [1, 3, 5, 7, 64] {
        let mut pieces = original.clone();
        for (index, chunk) in pieces.chunks_mut(piece).enumerate() {
            apply_blanks(&blanks, (index * piece) as u64, chunk);
        }
        assert_eq!(pieces, whole, "pieces of {piece}");
    }
}

#[test]
fn blanks_survive_the_recipe() {
    let blank = Blank {
        start: 4,
        end: 8,
        fill: Fill::FreeBoxType,
    };

    let encoded = serde_json::to_value(blank).unwrap_or_default();
    let decoded = serde_json::from_value::<Blank>(encoded.clone());

    assert_eq!(
        encoded,
        serde_json::json!({ "start": 4, "end": 8, "fill": "freeBoxType" })
    );
    assert_eq!(decoded.ok(), Some(blank));
}
