//! `read_pgm <file.pgm>`: prints the bytes of the QR code in a binary PGM
//! image as hex, the camera of `tool/element-interop`.

use std::process::ExitCode;

/// The pixels of a `P5` image with 8-bit samples.
fn parse_pgm(data: &[u8]) -> Option<(u32, u32, &[u8])> {
    let mut fields = Vec::new();
    let mut at = 0;
    while fields.len() < 4 {
        while data.get(at)?.is_ascii_whitespace() {
            at += 1;
        }
        if *data.get(at)? == b'#' {
            while *data.get(at)? != b'\n' {
                at += 1;
            }
            continue;
        }
        let start = at;
        while !data.get(at)?.is_ascii_whitespace() {
            at += 1;
        }
        fields.push(std::str::from_utf8(&data[start..at]).ok()?);
    }
    if fields[0] != "P5" || fields[3] != "255" {
        return None;
    }
    let width = fields[1].parse().ok()?;
    let height = fields[2].parse().ok()?;
    Some((width, height, data.get(at + 1..)?))
}

fn main() -> ExitCode {
    let Some(path) = std::env::args().nth(1) else {
        eprintln!("usage: read_pgm <file.pgm>");
        return ExitCode::from(64);
    };
    let data = match std::fs::read(&path) {
        Ok(data) => data,
        Err(error) => {
            eprintln!("{path}: {error}");
            return ExitCode::FAILURE;
        }
    };
    let Some((width, height, pixels)) = parse_pgm(&data) else {
        eprintln!("{path}: not an 8-bit binary PGM");
        return ExitCode::FAILURE;
    };
    let plane = meteor_qr::GrayPlane {
        data: pixels,
        width,
        height,
        stride: width as usize,
    };
    match meteor_qr::decode(&plane) {
        Some(code) => {
            let hex: String = code
                .bytes
                .iter()
                .map(|byte| format!("{byte:02x}"))
                .collect();
            println!("{hex}");
            ExitCode::SUCCESS
        }
        None => {
            eprintln!("{path}: no QR code");
            ExitCode::FAILURE
        }
    }
}
