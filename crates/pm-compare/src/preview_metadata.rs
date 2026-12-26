use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MediaFormat {
    Jpeg,
    Png,
    Gif,
    Heif,
    Avif,
    TiffOrRaw,
    Xmp,
    Unknown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum InspectionStatus {
    MetadataOnly,
    InvalidHeader,
    Unsupported,
    PixelLimitExceeded,
    HeaderLimitExceeded,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MediaInspection {
    pub format: MediaFormat,
    pub status: InspectionStatus,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub pixel_count: Option<u64>,
    pub orientation: Option<u16>,
    pub exif_segment_present: bool,
    pub icc_segment_present: bool,
}

/// Inspect a bounded prefix only. This deliberately does not decode pixels,
/// rewrite source bytes, follow external metadata references, or load plugins.
pub fn inspect_header(
    filename: &str,
    header: &[u8],
    max_header_bytes: usize,
    max_pixels: u64,
) -> Result<MediaInspection, String> {
    if max_header_bytes == 0 || max_pixels == 0 {
        return Err("media inspection limits must be non-zero".into());
    }
    if header.len() > max_header_bytes {
        return Ok(result(
            MediaFormat::Unknown,
            InspectionStatus::HeaderLimitExceeded,
            None,
            None,
            false,
            false,
        ));
    }
    let extension = filename
        .rsplit_once('.')
        .map(|(_, extension)| extension.to_ascii_lowercase());
    if extension.as_deref() == Some("xmp") {
        return Ok(result(
            MediaFormat::Xmp,
            InspectionStatus::MetadataOnly,
            None,
            None,
            false,
            false,
        ));
    }
    let detected = if header.starts_with(b"\xff\xd8\xff") {
        MediaFormat::Jpeg
    } else if header.starts_with(b"\x89PNG\r\n\x1a\n") {
        MediaFormat::Png
    } else if header.starts_with(b"GIF87a") || header.starts_with(b"GIF89a") {
        MediaFormat::Gif
    } else if header.len() >= 12 && &header[4..8] == b"ftyp" {
        let brand = &header[8..12];
        if matches!(brand, b"avif" | b"avis") {
            MediaFormat::Avif
        } else if matches!(
            brand,
            b"heic" | b"heix" | b"hevc" | b"hevx" | b"mif1" | b"msf1"
        ) {
            MediaFormat::Heif
        } else {
            MediaFormat::Unknown
        }
    } else if header.starts_with(b"II*\0") || header.starts_with(b"MM\0*") {
        MediaFormat::TiffOrRaw
    } else {
        MediaFormat::Unknown
    };
    match detected {
        MediaFormat::Jpeg => inspect_jpeg(header, max_pixels),
        MediaFormat::Png => inspect_png(header, max_pixels),
        MediaFormat::Gif => inspect_gif(header, max_pixels),
        MediaFormat::Heif | MediaFormat::Avif | MediaFormat::TiffOrRaw => Ok(result(
            detected,
            InspectionStatus::Unsupported,
            None,
            None,
            false,
            false,
        )),
        MediaFormat::Unknown => Ok(result(
            detected,
            InspectionStatus::Unsupported,
            None,
            None,
            false,
            false,
        )),
        MediaFormat::Xmp => unreachable!(),
    }
}

fn inspect_jpeg(header: &[u8], max_pixels: u64) -> Result<MediaInspection, String> {
    if header.len() < 4 {
        return Ok(result(
            MediaFormat::Jpeg,
            InspectionStatus::InvalidHeader,
            None,
            None,
            false,
            false,
        ));
    }
    let mut offset = 2usize;
    let mut exif = false;
    let mut icc = false;
    let mut orientation = None;
    while offset < header.len() {
        while offset < header.len() && header[offset] != 0xff {
            offset += 1;
        }
        while offset < header.len() && header[offset] == 0xff {
            offset += 1;
        }
        if offset >= header.len() {
            break;
        }
        let marker = header[offset];
        offset += 1;
        if marker == 0xda || marker == 0xd9 {
            break;
        }
        if marker == 0x01 || (0xd0..=0xd7).contains(&marker) {
            continue;
        }
        let Some(length_bytes) = header.get(offset..offset + 2) else {
            break;
        };
        let segment_length = usize::from(u16::from_be_bytes([length_bytes[0], length_bytes[1]]));
        if segment_length < 2 {
            return Ok(result(
                MediaFormat::Jpeg,
                InspectionStatus::InvalidHeader,
                None,
                None,
                exif,
                icc,
            ));
        }
        let Some(segment_end) = offset.checked_add(segment_length) else {
            return Ok(result(
                MediaFormat::Jpeg,
                InspectionStatus::InvalidHeader,
                None,
                None,
                exif,
                icc,
            ));
        };
        let Some(segment) = header.get(offset + 2..segment_end) else {
            break;
        };
        if marker == 0xe1 && segment.starts_with(b"Exif\0\0") {
            exif = true;
            orientation = parse_exif_orientation(segment);
        }
        icc |= marker == 0xe2 && segment.starts_with(b"ICC_PROFILE\0");
        if is_sof(marker) {
            if segment.len() < 5 {
                return Ok(result(
                    MediaFormat::Jpeg,
                    InspectionStatus::InvalidHeader,
                    None,
                    None,
                    exif,
                    icc,
                ));
            }
            let height = u32::from(u16::from_be_bytes([segment[1], segment[2]]));
            let width = u32::from(u16::from_be_bytes([segment[3], segment[4]]));
            let mut inspection =
                dimensions_result(MediaFormat::Jpeg, width, height, max_pixels, exif, icc);
            inspection.orientation = orientation;
            return Ok(inspection);
        }
        offset = segment_end;
    }
    Ok(result(
        MediaFormat::Jpeg,
        InspectionStatus::InvalidHeader,
        None,
        None,
        exif,
        icc,
    ))
}

fn parse_exif_orientation(segment: &[u8]) -> Option<u16> {
    let tiff = segment.strip_prefix(b"Exif\0\0")?;
    let little_endian = match tiff.get(..2)? {
        b"II" => true,
        b"MM" => false,
        _ => return None,
    };
    let read_u16 = |bytes: &[u8]| -> Option<u16> {
        let pair: [u8; 2] = bytes.get(..2)?.try_into().ok()?;
        Some(if little_endian {
            u16::from_le_bytes(pair)
        } else {
            u16::from_be_bytes(pair)
        })
    };
    let read_u32 = |bytes: &[u8]| -> Option<u32> {
        let quad: [u8; 4] = bytes.get(..4)?.try_into().ok()?;
        Some(if little_endian {
            u32::from_le_bytes(quad)
        } else {
            u32::from_be_bytes(quad)
        })
    };
    if read_u16(tiff.get(2..)?)? != 42 {
        return None;
    }
    let ifd_offset = usize::try_from(read_u32(tiff.get(4..)?)?).ok()?;
    let count = usize::from(read_u16(tiff.get(ifd_offset..)?)?);
    let entries_start = ifd_offset.checked_add(2)?;
    for index in 0..count {
        let entry_offset = entries_start.checked_add(index.checked_mul(12)?)?;
        let entry = tiff.get(entry_offset..entry_offset.checked_add(12)?)?;
        if read_u16(entry)? != 0x0112 || read_u16(entry.get(2..)?)? != 3 {
            continue;
        }
        let value_count = read_u32(entry.get(4..)?)?;
        if value_count != 1 {
            return None;
        }
        let orientation = read_u16(entry.get(8..)?)?;
        return (1..=8).contains(&orientation).then_some(orientation);
    }
    None
}

fn inspect_png(header: &[u8], max_pixels: u64) -> Result<MediaInspection, String> {
    if header.len() < 24 || &header[12..16] != b"IHDR" {
        return Ok(result(
            MediaFormat::Png,
            InspectionStatus::InvalidHeader,
            None,
            None,
            false,
            false,
        ));
    }
    let width = u32::from_be_bytes(header[16..20].try_into().map_err(|_| "invalid PNG width")?);
    let height = u32::from_be_bytes(
        header[20..24]
            .try_into()
            .map_err(|_| "invalid PNG height")?,
    );
    Ok(dimensions_result(
        MediaFormat::Png,
        width,
        height,
        max_pixels,
        false,
        false,
    ))
}

fn inspect_gif(header: &[u8], max_pixels: u64) -> Result<MediaInspection, String> {
    if header.len() < 10 {
        return Ok(result(
            MediaFormat::Gif,
            InspectionStatus::InvalidHeader,
            None,
            None,
            false,
            false,
        ));
    }
    let width = u32::from(u16::from_le_bytes([header[6], header[7]]));
    let height = u32::from(u16::from_le_bytes([header[8], header[9]]));
    Ok(dimensions_result(
        MediaFormat::Gif,
        width,
        height,
        max_pixels,
        false,
        false,
    ))
}

fn is_sof(marker: u8) -> bool {
    matches!(marker, 0xc0..=0xc3 | 0xc5..=0xc7 | 0xc9..=0xcb | 0xcd..=0xcf)
}

fn dimensions_result(
    format: MediaFormat,
    width: u32,
    height: u32,
    max_pixels: u64,
    exif: bool,
    icc: bool,
) -> MediaInspection {
    let pixels = u64::from(width).checked_mul(u64::from(height));
    let status = match pixels {
        None | Some(0) => InspectionStatus::InvalidHeader,
        Some(count) if count > max_pixels => InspectionStatus::PixelLimitExceeded,
        Some(_) => InspectionStatus::MetadataOnly,
    };
    result(format, status, Some(width), Some(height), exif, icc)
}

fn result(
    format: MediaFormat,
    status: InspectionStatus,
    width: Option<u32>,
    height: Option<u32>,
    exif: bool,
    icc: bool,
) -> MediaInspection {
    let pixel_count = width
        .zip(height)
        .and_then(|(width, height)| u64::from(width).checked_mul(u64::from(height)));
    MediaInspection {
        format,
        status,
        width,
        height,
        pixel_count,
        orientation: None,
        exif_segment_present: exif,
        icc_segment_present: icc,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn bounded_headers_detect_common_formats_without_decoding() {
        let png = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR\0\0\0\x02\0\0\0\x03";
        let inspected = inspect_header("x.png", png, 64, 100).unwrap();
        assert_eq!(inspected.format, MediaFormat::Png);
        assert_eq!((inspected.width, inspected.height), (Some(2), Some(3)));
        assert_eq!(inspected.status, InspectionStatus::MetadataOnly);
        let gif = b"GIF89a\x01\0\x01\0";
        assert_eq!(
            inspect_header("x.gif", gif, 64, 100).unwrap().format,
            MediaFormat::Gif
        );
        let heic = b"\0\0\0\x18ftypheic\0\0\0\0";
        assert_eq!(
            inspect_header("x.heic", heic, 64, 100).unwrap().format,
            MediaFormat::Heif
        );
        let mut jpeg = vec![0xff, 0xd8, 0xff, 0xe1, 0x00, 0x22];
        jpeg.extend_from_slice(
            b"Exif\0\0II*\0\x08\0\0\0\x01\0\x12\x01\x03\0\x01\0\0\0\x06\0\0\0\0\0\0\0",
        );
        jpeg.extend_from_slice(&[
            0xff, 0xc0, 0x00, 0x11, 0x08, 0x00, 0x03, 0x00, 0x04, 0x03, 1, 0x11, 0, 2, 0x11, 0, 3,
            0x11, 0,
        ]);
        let jpeg_inspection = inspect_header("x.jpg", &jpeg, 128, 100).unwrap();
        assert_eq!(jpeg_inspection.orientation, Some(6));
        assert!(jpeg_inspection.exif_segment_present);
    }

    #[test]
    fn malformed_and_over_pixel_headers_are_fail_closed() {
        let corrupt = inspect_header("broken.jpg", b"\xff\xd8\xff", 64, 100).unwrap();
        assert_eq!(corrupt.status, InspectionStatus::InvalidHeader);
        let mut png = b"\x89PNG\r\n\x1a\n\0\0\0\rIHDR".to_vec();
        png.extend_from_slice(&100_000u32.to_be_bytes());
        png.extend_from_slice(&100_000u32.to_be_bytes());
        let oversized = inspect_header("large.png", &png, 64, 40_000_000).unwrap();
        assert_eq!(oversized.status, InspectionStatus::PixelLimitExceeded);
    }
}
