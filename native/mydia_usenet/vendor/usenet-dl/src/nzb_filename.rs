//! Conservative filename hints from NZB subjects, without changing source paths.

/// Recover an explicit filename from an NZB subject.
///
/// A nonempty quoted name takes precedence. Some posts instead put the filename
/// in brackets and leave the usual quoted name empty. Accept that form only when
/// one distinct bracketed value is a safe, recognizable filename. Counters,
/// advertising labels, conflicting names and path-bearing values are not hints.
pub fn filename_hint(subject: &str) -> Option<String> {
    if let Some((_, after_quote)) = subject.split_once('"') {
        let (quoted, _) = after_quote.split_once('"')?;
        if !quoted.is_empty() {
            return safe_filename(quoted).then(|| quoted.to_string());
        }
    }

    let mut remaining = subject;
    let mut found: Option<&str> = None;

    while let Some((_, after_open)) = remaining.split_once('[') {
        let (candidate, after_close) = after_open.split_once(']')?;
        remaining = after_close;

        if candidate.contains('[') {
            return None;
        }

        if recognizable_filename(candidate) {
            if !safe_filename(candidate) || found.is_some_and(|name| name != candidate) {
                return None;
            }
            found = Some(candidate);
        }
    }

    found.map(str::to_string)
}

fn safe_filename(name: &str) -> bool {
    !name.is_empty()
        && name.trim() == name
        && name != "."
        && name != ".."
        && !name
            .chars()
            .any(|c| c.is_control() || matches!(c, '/' | '\\' | ':' | '"' | '[' | ']'))
}

fn recognizable_filename(name: &str) -> bool {
    let Some((stem, extension)) = name.rsplit_once('.') else {
        return false;
    };
    if stem.is_empty() {
        return false;
    }

    let extension = extension.to_ascii_lowercase();
    matches!(
        extension.as_str(),
        "mkv"
            | "mp4"
            | "m4v"
            | "avi"
            | "mov"
            | "wmv"
            | "ts"
            | "m2ts"
            | "mpg"
            | "mpeg"
            | "flv"
            | "webm"
            | "ogv"
            | "mp3"
            | "flac"
            | "wav"
            | "m4a"
            | "aac"
            | "ogg"
            | "opus"
            | "rar"
            | "7z"
            | "zip"
            | "par2"
            | "nfo"
            | "sfv"
            | "srt"
            | "ass"
            | "ssa"
            | "sub"
            | "idx"
    ) || (extension.len() == 3
        && extension.starts_with('r')
        && extension.as_bytes()[1..].iter().all(u8::is_ascii_digit))
}

#[cfg(test)]
mod tests {
    use super::filename_hint;

    #[test]
    fn quoted_name_has_precedence_over_bracketed_release_labels() {
        assert_eq!(
            filename_hint(r#"[Show.S01E01.mkv] - "release.part01.rar" yEnc (1/100)"#),
            Some("release.part01.rar".to_string())
        );
        assert_eq!(
            filename_hint(r#""opaque-file" yEnc"#),
            Some("opaque-file".to_string())
        );
    }

    #[test]
    fn empty_quoted_name_recovers_explicit_bracketed_episode_filename() {
        let subject =
            r#"[01/04] [Our.Living.World.S01E01.2024.2160p.WEB-DL.mkv] - "" yEnc (1/5000)"#;
        assert_eq!(
            filename_hint(subject),
            Some("Our.Living.World.S01E01.2024.2160p.WEB-DL.mkv".to_string())
        );
    }

    #[test]
    fn unquoted_bracketed_filename_supports_unicode_spaces_and_uppercase() {
        assert_eq!(
            filename_hint("[publisher] [Épisode One.MKV] yEnc (1/10)"),
            Some("Épisode One.MKV".to_string())
        );
    }

    #[test]
    fn conflicting_bracketed_filenames_are_not_guessed() {
        assert_eq!(
            filename_hint(r#"[Show.S01E01.mkv] [Show.S01E02.mkv] "" yEnc"#),
            None
        );
        assert_eq!(filename_hint("[movie.mkv] [movie.part01.rar]"), None);
        assert_eq!(
            filename_hint("[movie.mkv] [movie.mkv]"),
            Some("movie.mkv".to_string())
        );
    }

    #[test]
    fn counters_and_advertising_are_not_filenames() {
        for subject in [
            "",
            "[01/04] [5000] yEnc",
            r#"[www.example.com] "" yEnc"#,
            "random subject",
        ] {
            assert_eq!(filename_hint(subject), None, "{subject}");
        }
    }

    #[test]
    fn unsafe_names_never_become_download_paths_or_identity_hints() {
        for name in [
            "../episode.mkv",
            "/episode.mkv",
            "C:\\episode.mkv",
            "folder\\episode.mkv",
            "episode\nmkv",
            "..",
            " episode.mkv",
        ] {
            assert_eq!(filename_hint(&format!("\"{name}\" yEnc")), None);
            assert_eq!(filename_hint(&format!("[{name}] \"\" yEnc")), None);
        }
        assert_eq!(filename_hint(r#"[safe.mkv] "../unsafe.mkv""#), None);
        assert_eq!(filename_hint("[[episode.mkv]]"), None);
        assert_eq!(filename_hint(r#"[episode.mkv] "unterminated"#), None);
    }
}
