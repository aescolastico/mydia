//! RAR volume naming conventions and first-volume detection.
//!
//! All extraction paths begin with the first RAR volume. The extractor follows
//! subsequent volumes itself; opening those again can report a false CRC error.

use crate::error::{Error, PostProcessError, Result};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

/// Check if a filename is the first volume of a RAR archive set.
///
/// Recognizes these naming conventions:
/// - `archive.rar` (single file or first volume of old-style naming)
/// - `archive.part01.rar`, `archive.part001.rar` (new-style multi-volume)
/// Old-style `.r00`, `.r01`, ... are continuations; `.rar` is their first volume.
///
/// Returns `false` for non-first volumes like `.r01`, `.part02.rar`, etc.
pub(crate) fn is_first_rar_volume(filename: &str) -> bool {
    volume(filename).is_some_and(|(_, first)| first)
}

/// Check if a filename is any part of a RAR archive (first or subsequent volume).
pub(crate) fn is_rar_file(filename: &str) -> bool {
    volume(filename).is_some()
}

fn volume(filename: &str) -> Option<(String, bool)> {
    let lower = filename.to_ascii_lowercase();

    if let Some(stem) = lower.strip_suffix(".rar") {
        if let Some((base, number)) = stem.rsplit_once(".part")
            && !number.is_empty()
            && number.bytes().all(|c| c.is_ascii_digit())
        {
            return Some((
                format!("part:{base}"),
                number.trim_start_matches('0') == "1",
            ));
        }
        return Some((format!("old:{stem}"), true));
    }

    if let Some((stem, extension)) = lower.rsplit_once('.')
        && extension.len() == 3
        && extension.starts_with('r')
        && extension.as_bytes()[1..].iter().all(u8::is_ascii_digit)
    {
        return Some((format!("old:{stem}"), false));
    }

    None
}

struct ArchiveSet {
    member: PathBuf,
    first: Option<PathBuf>,
}

/// Select each RAR set once, and fail if a continuation has no first volume.
/// Keeping incomplete sets visible prevents successful siblings from hiding them.
pub(crate) fn select_archives(paths: &[PathBuf]) -> Result<Vec<PathBuf>> {
    let mut sets: BTreeMap<(PathBuf, String), ArchiveSet> = BTreeMap::new();

    for path in paths {
        let Some((name, first)) = path.file_name().and_then(|n| n.to_str()).and_then(volume) else {
            continue;
        };
        let key = (path.parent().unwrap_or(Path::new("")).to_path_buf(), name);
        let set = sets.entry(key).or_insert_with(|| ArchiveSet {
            member: path.clone(),
            first: None,
        });

        if first && set.first.replace(path.clone()).is_some() {
            return Err(archive_error(
                path,
                "multiple first volumes for the same RAR archive set",
            ));
        }
    }

    sets.into_values()
        .map(|set| {
            set.first
                .ok_or_else(|| archive_error(&set.member, "first RAR volume is missing"))
        })
        .collect()
}

fn archive_error(path: &Path, reason: &str) -> Error {
    Error::PostProcess(PostProcessError::ExtractionFailed {
        archive: path.to_path_buf(),
        reason: reason.to_string(),
    })
}

/// Check if a filename is a PAR2 file.
pub(crate) fn is_par2_file(filename: &str) -> bool {
    let lower = filename.to_lowercase();
    lower.ends_with(".par2")
}

#[allow(clippy::unwrap_used, clippy::expect_used)]
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plain_rar_is_first_volume() {
        assert!(is_first_rar_volume("movie.rar"));
        assert!(is_first_rar_volume("Movie.RAR"));
        assert!(is_first_rar_volume("some.file.name.rar"));
    }

    #[test]
    fn part01_rar_is_first_volume() {
        assert!(is_first_rar_volume("movie.part01.rar"));
        assert!(is_first_rar_volume("movie.part001.rar"));
        assert!(is_first_rar_volume("movie.part0001.rar"));
        assert!(is_first_rar_volume("movie.part1.rar"));
        assert!(is_first_rar_volume("Movie.Part01.RAR"));
    }

    #[test]
    fn part02_rar_is_not_first_volume() {
        assert!(!is_first_rar_volume("movie.part02.rar"));
        assert!(!is_first_rar_volume("movie.part002.rar"));
        assert!(!is_first_rar_volume("movie.part10.rar"));
        assert!(!is_first_rar_volume("movie.part2.rar"));
    }

    #[test]
    fn old_style_split_is_not_first_volume() {
        assert!(!is_first_rar_volume("movie.r00"));
        assert!(!is_first_rar_volume("movie.r01"));
        assert!(!is_first_rar_volume("movie.r99"));
    }

    #[test]
    fn non_rar_files_are_not_first_volume() {
        assert!(!is_first_rar_volume("movie.mkv"));
        assert!(!is_first_rar_volume("movie.par2"));
        assert!(!is_first_rar_volume("movie.zip"));
        assert!(!is_first_rar_volume("movie.7z"));
    }

    #[test]
    fn is_rar_file_detects_all_rar_extensions() {
        assert!(is_rar_file("movie.rar"));
        assert!(is_rar_file("movie.part01.rar"));
        assert!(is_rar_file("movie.r00"));
        assert!(is_rar_file("movie.r01"));
        assert!(is_rar_file("movie.r99"));
        assert!(is_rar_file("Movie.RAR"));
    }

    #[test]
    fn is_rar_file_rejects_non_rar() {
        assert!(!is_rar_file("movie.mkv"));
        assert!(!is_rar_file("movie.par2"));
        assert!(!is_rar_file("movie.zip"));
    }

    #[test]
    fn is_par2_file_works() {
        assert!(is_par2_file("movie.par2"));
        assert!(is_par2_file("movie.vol00+01.PAR2"));
        assert!(!is_par2_file("movie.rar"));
        assert!(!is_par2_file("movie.par"));
    }
}
