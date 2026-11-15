//! Finds the metadata of an MP4 or QuickTime video, such as where it was
//! recorded, the device and the software, and the times it was made, so that
//! it can be left out of what is uploaded without moving a single byte: each
//! box that holds metadata turns into a `free` box of the same size, filled
//! with zeros, and the times become zero. The tables of the movie keep the
//! offsets of its samples, which would all have to change if anything moved.
//! Nothing moving is also what lets a large file be cleaned while it is read
//! for upload rather than copied first.
//!
//! What a track records along the video, such as the positions an action
//! camera writes into a track of its own, stays: removing that would mean
//! rewriting the movie.

use serde::{Deserialize, Serialize};
use std::{
    io::{self, Read, Seek, SeekFrom},
    ops::Range,
};

const FREE: [u8; 4] = *b"free";
/// A file of more boxes than this is no video anyone recorded, and would take
/// long to walk.
const MAX_BOXES: usize = 200_000;
/// Bounds what the recipe of an attachment carries.
const MAX_BLANKS: usize = 4_096;

/// Bytes of a file to replace with others as it is read.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Blank {
    pub start: u64,
    pub end: u64,
    pub fill: Fill,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) enum Fill {
    Zeros,
    /// The four bytes that name a box `free`.
    FreeBoxType,
}

/// Replaces what `blanks` say of the `bytes` that start at `offset` of the
/// file. `blanks` are sorted and do not overlap. They come back from a recipe
/// on disk, so whatever they say, nothing outside `bytes` is touched.
pub(super) fn apply_blanks(blanks: &[Blank], offset: u64, bytes: &mut [u8]) {
    let end = offset + bytes.len() as u64;
    let first = blanks.partition_point(|blank| blank.end <= offset);
    for blank in blanks[first..].iter().take_while(|blank| blank.start < end) {
        let from = blank.start.max(offset);
        let to = blank.end.min(end);
        let Some(target) = bytes.get_mut((from - offset) as usize..(to - offset) as usize) else {
            continue;
        };
        let skipped = (from - blank.start) as usize;
        match (blank.fill, FREE.get(skipped..skipped + target.len())) {
            (Fill::FreeBoxType, Some(free)) => target.copy_from_slice(free),
            _ => target.fill(0),
        }
    }
}

/// What to blank in the video of `size` bytes that `file` holds, which may be
/// nothing. `None` when it is no MP4 or QuickTime file that can be followed to
/// its end: then nothing can be said about what it carries.
pub(super) fn find_video_metadata(file: &mut (impl Read + Seek), size: u64) -> Option<Vec<Blank>> {
    let mut walk = Walk {
        file,
        boxes: 0,
        blanks: Vec::new(),
    };
    walk.walk(0..size, Level::File).ok()??;
    (walk.blanks.len() <= MAX_BLANKS).then_some(walk.blanks)
}

/// A box of the file: where it starts, where its content starts and where it
/// ends.
struct BoxAt {
    kind: [u8; 4],
    start: u64,
    content: u64,
    end: u64,
}

impl BoxAt {
    fn content(&self) -> Range<u64> {
        self.content..self.end
    }
}

/// Where the boxes that hold metadata are.
#[derive(Clone, Copy)]
enum Level {
    File,
    Movie,
    Track,
    Media,
}

struct Walk<'a, F> {
    file: &'a mut F,
    boxes: usize,
    blanks: Vec<Blank>,
}

/// `Ok(None)` for a file this cannot follow.
type Walked<T = ()> = io::Result<Option<T>>;

impl<F: Read + Seek> Walk<'_, F> {
    fn walk(&mut self, range: Range<u64>, level: Level) -> Walked {
        let is_file = matches!(level, Level::File);
        let Some(boxes) = self.boxes_in(range, is_file)? else {
            return Ok(None);
        };
        if is_file && !boxes.iter().any(|found| &found.kind == b"moov") {
            return Ok(None);
        }
        for found in &boxes {
            let walked = match (level, &found.kind) {
                (Level::File, b"moov") => self.walk(found.content(), Level::Movie)?,
                (Level::Movie, b"trak") => self.walk(found.content(), Level::Track)?,
                (Level::Track, b"mdia") => self.walk(found.content(), Level::Media)?,
                (Level::Movie, b"mvhd") | (Level::Track, b"tkhd") | (Level::Media, b"mdhd") => {
                    self.times(found)?
                }
                // A compressed movie, whose metadata can't be seen.
                (Level::Movie, b"cmov") => None,
                (Level::File | Level::Movie | Level::Track, b"meta" | b"udta")
                | (Level::File, b"uuid") => {
                    self.hide(found);
                    Some(())
                }
                // What an editor left behind of metadata it removed.
                (Level::File | Level::Movie | Level::Track, b"free" | b"skip") => {
                    self.blank(found.content(), Fill::Zeros);
                    Some(())
                }
                _ => Some(()),
            };
            if walked.is_none() {
                return Ok(None);
            }
        }
        Ok(Some(()))
    }

    /// The creation and modification times that open the headers of the
    /// movie, its tracks and their media, in seconds since 1904.
    fn times(&mut self, header: &BoxAt) -> Walked {
        let mut version = [0u8; 1];
        if header.end - header.content < 4 {
            return Ok(None);
        }
        self.read_at(header.content, &mut version)?;
        let width = match version[0] {
            0 => 4,
            1 => 8,
            _ => return Ok(None),
        };
        let times = header.content + 4..header.content + 4 + 2 * width;
        if times.end > header.end {
            return Ok(None);
        }
        self.blank(times, Fill::Zeros);
        Ok(Some(()))
    }

    /// Turns the box into a `free` one of the same size, which a large size
    /// goes on saying. A `uuid` box loses its user type along with the rest.
    fn hide(&mut self, found: &BoxAt) {
        let kind = found.start + 4;
        self.blank(kind..kind + 4, Fill::FreeBoxType);
        self.blank(found.content(), Fill::Zeros);
    }

    fn blank(&mut self, range: Range<u64>, fill: Fill) {
        if range.is_empty() {
            return;
        }
        match self.blanks.last_mut() {
            Some(last) if last.end == range.start && last.fill == fill => last.end = range.end,
            _ => self.blanks.push(Blank {
                start: range.start,
                end: range.end,
                fill,
            }),
        }
    }

    /// The boxes that fill `range` exactly. Only a box at the top level may
    /// say it runs to the end of the file. QuickTime may end a list of boxes
    /// with four zero bytes.
    fn boxes_in(&mut self, range: Range<u64>, top_level: bool) -> Walked<Vec<BoxAt>> {
        let mut boxes = Vec::new();
        let mut position = range.start;
        while position < range.end {
            let left = range.end - position;
            if left < 8 {
                let mut rest = [0u8; 4];
                if top_level || left != 4 {
                    return Ok(None);
                }
                self.read_at(position, &mut rest)?;
                if rest != [0; 4] {
                    return Ok(None);
                }
                break;
            }
            self.boxes += 1;
            if self.boxes > MAX_BOXES {
                return Ok(None);
            }
            let mut header = [0u8; 8];
            self.read_at(position, &mut header)?;
            let kind: [u8; 4] = header[4..].try_into().unwrap_or_default();
            if !kind
                .iter()
                .all(|&byte| byte.is_ascii_graphic() || byte == b' ' || byte == 0xA9)
            {
                return Ok(None);
            }
            let (size, header_size) =
                match u32::from_be_bytes(header[..4].try_into().unwrap_or_default()) {
                    0 if top_level => (left, 8),
                    1 if left >= 16 => {
                        let mut large = [0u8; 8];
                        self.read_at(position + 8, &mut large)?;
                        (u64::from_be_bytes(large), 16)
                    }
                    size if size >= 8 => (u64::from(size), 8),
                    _ => return Ok(None),
                };
            if size < header_size || size > left {
                return Ok(None);
            }
            boxes.push(BoxAt {
                kind,
                start: position,
                content: position + header_size,
                end: position + size,
            });
            position += size;
        }
        Ok(Some(boxes))
    }

    fn read_at(&mut self, position: u64, buffer: &mut [u8]) -> io::Result<()> {
        self.file.seek(SeekFrom::Start(position))?;
        self.file.read_exact(buffer)
    }
}

#[cfg(test)]
#[path = "video_metadata_tests.rs"]
mod tests;
