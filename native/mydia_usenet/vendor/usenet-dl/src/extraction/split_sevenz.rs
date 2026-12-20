//! Seekable multipart 7z input without concatenating large volumes on disk or in RAM.
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

pub(super) fn volume(path: &Path) -> Option<(String, u32)> {
    let name = path.file_name()?.to_str()?;
    let (base, suffix) = name.rsplit_once('.')?;
    if !base.to_ascii_lowercase().ends_with(".7z")
        || suffix.len() != 3
        || !suffix.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    Some((base.to_owned(), suffix.parse().ok()?))
}

pub(super) fn primary(path: &Path) -> bool {
    matches!(volume(path), Some((_, 1)))
}

pub(super) struct SplitReader {
    parts: Vec<(PathBuf, u64)>,
    length: u64,
    position: u64,
    current: Option<(usize, File)>,
}

impl SplitReader {
    pub(super) fn open(first: &Path) -> io::Result<Self> {
        let (base, 1) = volume(first).ok_or_else(|| invalid("not a split 7z volume"))? else {
            return Err(invalid("split 7z must start with volume 001"));
        };
        let parent = first
            .parent()
            .ok_or_else(|| invalid("missing archive directory"))?;
        let mut volumes = Vec::new();
        for entry in std::fs::read_dir(parent)? {
            let entry = entry?;
            if let Some((candidate, number)) = volume(&entry.path())
                && candidate == base
            {
                if !entry.file_type()?.is_file() {
                    return Err(invalid("split 7z volumes must be regular files"));
                }
                volumes.push((number, entry.path(), entry.metadata()?.len()));
            }
        }
        volumes.sort_by_key(|(number, _, _)| *number);
        let mut parts = Vec::new();
        let mut length = 0u64;
        for (index, (number, path, size)) in volumes.into_iter().enumerate() {
            if number as usize != index + 1 || size == 0 {
                return Err(invalid("split 7z has a missing or empty volume"));
            }
            length = length
                .checked_add(size)
                .ok_or_else(|| invalid("archive too large"))?;
            parts.push((path, size));
        }
        if parts.is_empty() {
            return Err(invalid("split 7z has no volumes"));
        }
        Ok(Self {
            parts,
            length,
            position: 0,
            current: None,
        })
    }
}

fn invalid(message: &str) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

impl Read for SplitReader {
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        if buffer.is_empty() || self.position >= self.length {
            return Ok(0);
        }
        let mut offset = self.position;
        for (index, (path, size)) in self.parts.iter().enumerate() {
            if offset >= *size {
                offset -= size;
                continue;
            }
            if self.current.as_ref().map(|(part, _)| *part) != Some(index) {
                self.current = Some((index, File::open(path)?));
            }
            let Some((_, file)) = self.current.as_mut() else {
                return Err(invalid("split 7z volume could not be opened"));
            };
            file.seek(SeekFrom::Start(offset))?;
            let limit = (*size - offset).min(buffer.len() as u64) as usize;
            let read = file.read(&mut buffer[..limit])?;
            if read == 0 {
                return Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    "split 7z volume truncated",
                ));
            }
            self.position += read as u64;
            return Ok(read);
        }
        Err(invalid("invalid split 7z position"))
    }
}

impl Seek for SplitReader {
    fn seek(&mut self, from: SeekFrom) -> io::Result<u64> {
        let next = match from {
            SeekFrom::Start(n) => i128::from(n),
            SeekFrom::Current(n) => i128::from(self.position) + i128::from(n),
            SeekFrom::End(n) => i128::from(self.length) + i128::from(n),
        };
        self.position = u64::try_from(next).map_err(|_| invalid("invalid split 7z seek"))?;
        Ok(self.position)
    }
}

#[cfg(test)]
#[allow(clippy::unwrap_used, clippy::expect_used)]
mod tests {
    use super::*;
    #[test]
    fn reads_and_seeks_across_volumes_and_rejects_gaps() {
        let dir = tempfile::tempdir().unwrap();
        let first = dir.path().join("video.7z.001");
        std::fs::write(&first, b"abc").unwrap();
        std::fs::write(dir.path().join("video.7z.002"), b"defg").unwrap();
        let mut reader = SplitReader::open(&first).unwrap();
        assert_eq!(reader.seek(SeekFrom::End(-5)).unwrap(), 2);
        let mut bytes = Vec::new();
        reader.read_to_end(&mut bytes).unwrap();
        assert_eq!(bytes, b"cdefg");
        assert!(reader.seek(SeekFrom::Start(0)).is_ok());
        assert!(reader.seek(SeekFrom::Current(-1)).is_err());
        std::fs::rename(
            dir.path().join("video.7z.002"),
            dir.path().join("video.7z.003"),
        )
        .unwrap();
        assert!(SplitReader::open(&first).is_err());
    }
}
