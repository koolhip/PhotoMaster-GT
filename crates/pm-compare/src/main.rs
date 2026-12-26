mod folder_compare;
#[cfg(unix)]
mod organize_visual;
#[cfg(unix)]
mod photo_compare;
#[cfg(unix)]
mod photo_pixels;
#[cfg(unix)]
mod photo_worker;
mod preview_metadata;
mod preview_worker;

use std::{collections::HashMap, env, io::Write, path::Path, process::ExitCode};

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

fn usage() -> &'static str {
    "pm-compare: read-only photo comparison\n\
     organize-visual --inventory PATH --inventory-sha256 SHA256 [--helper PATH] [--cache PATH]\n\
     find-duplicates --origin PATH [--helper PATH] [--cache PATH] [--exclude-system]\n\
     compare-photos --origin PATH --copy-one PATH --copy-two PATH [--helper PATH] [--cache PATH] [--exclude-system]\n\
     compare-folders --origin PATH --copy-one PATH --copy-two PATH [--exclude-system]\n\
     render-preview --source PATH --helper PATH --output NEW_FILE"
}

fn parse_options(
    args: impl IntoIterator<Item = String>,
) -> Result<(String, HashMap<String, String>), String> {
    let mut args = args.into_iter().peekable();
    let command = args.next().ok_or_else(|| usage().to_string())?;
    let allowed: &[&str] = match command.as_str() {
        "help" | "--help" => &[],
        "organize-visual" => &["--inventory", "--inventory-sha256", "--helper", "--cache"],
        "find-duplicates" => &[
            "--origin",
            "--helper",
            "--cache",
            "--exclude-system",
            "--visual-only",
        ],
        "compare-photos" => &[
            "--origin",
            "--copy-one",
            "--copy-two",
            "--helper",
            "--cache",
            "--exclude-system",
            "--visual-only",
        ],
        "compare-folders" => &["--origin", "--copy-one", "--copy-two", "--exclude-system"],
        "render-preview" => &["--source", "--helper", "--output"],
        _ => return Err("unknown comparison command".into()),
    };
    let mut options = HashMap::new();
    while let Some(key) = args.next() {
        if !allowed.contains(&key.as_str()) {
            return Err("unknown comparison option".into());
        }
        let value = if key == "--exclude-system" && args.peek().is_none_or(|v| v.starts_with("--"))
        {
            "YES".to_string()
        } else {
            args.next()
                .filter(|v| !v.starts_with("--"))
                .ok_or("option value required")?
        };
        if options.insert(key, value).is_some() {
            return Err("duplicate option".into());
        }
    }
    Ok((command, options))
}

fn progress_reporter() -> impl FnMut(&str, usize, usize) {
    let mut last = std::time::Instant::now();
    move |phase, current, total| {
        if current == 0
            || current == total
            || last.elapsed() >= std::time::Duration::from_millis(200)
        {
            eprintln!(
                "{}",
                serde_json::json!({"event":"progress","phase":phase,"current":current,"total":total})
            );
            last = std::time::Instant::now();
        }
    }
}

fn record(value: &serde_json::Value) -> Result<(), String> {
    let mut output = std::io::stdout().lock();
    serde_json::to_writer(&mut output, value).map_err(|e| e.to_string())?;
    writeln!(output).map_err(|e| e.to_string())
}

fn run() -> Result<(), String> {
    let (command, options) = parse_options(env::args().skip(1))?;
    let required = |key: &str| {
        options
            .get(key)
            .map(String::as_str)
            .ok_or_else(|| format!("{key} required"))
    };
    let helper = options.get("--helper").map(Path::new);
    let cache = options.get("--cache").map(Path::new);
    let exclude = options
        .get("--exclude-system")
        .is_some_and(|v| v == "YES" || v == "true");
    match command.as_str() {
        "help" | "--help" => println!("{}", usage()),
        #[cfg(unix)]
        "organize-visual" => organize_visual::run(
            Path::new(required("--inventory")?),
            required("--inventory-sha256")?,
            helper,
            cache,
            &mut progress_reporter(),
            &mut record,
        )?,
        #[cfg(unix)]
        "compare-photos" | "find-duplicates" => {
            let origin = Path::new(required("--origin")?);
            let single = command == "find-duplicates";
            if options.get("--visual-only").is_some_and(|v| v == "YES") {
                let roots = if single {
                    vec![origin]
                } else {
                    vec![
                        origin,
                        Path::new(required("--copy-one")?),
                        Path::new(required("--copy-two")?),
                    ]
                };
                photo_compare::visual_candidates(
                    &roots,
                    helper,
                    cache,
                    &mut progress_reporter(),
                    &mut record,
                )?;
            } else if single {
                photo_compare::duplicates_with_options(
                    origin,
                    helper,
                    cache,
                    exclude,
                    &mut progress_reporter(),
                    &mut record,
                )?;
            } else {
                photo_compare::run_with_options(
                    origin,
                    Path::new(required("--copy-one")?),
                    Path::new(required("--copy-two")?),
                    helper,
                    cache,
                    exclude,
                    &mut progress_reporter(),
                    &mut record,
                )?;
            }
        }
        "compare-folders" => {
            let report = folder_compare::compare_with_filter(
                Path::new(required("--origin")?),
                Path::new(required("--copy-one")?),
                Path::new(required("--copy-two")?),
                exclude,
            )?;
            println!(
                "{}",
                serde_json::to_string(&report).map_err(|e| e.to_string())?
            );
        }
        #[cfg(target_os = "macos")]
        "render-preview" => {
            let preview = preview_worker::render_file_with_helper(
                Path::new(required("--source")?),
                Path::new(required("--helper")?),
            )?;
            write_new_preview_file(Path::new(required("--output")?), &preview.png_bytes)?;
            println!(
                "{}",
                serde_json::json!({"schema_version":1,"state":"generated","original_byte_size":preview.report.original_byte_size,"width":preview.preview_width,"height":preview.preview_height})
            );
        }
        _ => return Err("comparison command unavailable on this platform".into()),
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn write_new_preview_file(path: &Path, bytes: &[u8]) -> Result<(), String> {
    use std::os::unix::fs::OpenOptionsExt;
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .map_err(|_| "preview output must be a new local file")?;
    if let Err(error) = file.write_all(bytes).and_then(|()| file.sync_all()) {
        drop(file);
        let _ = std::fs::remove_file(path);
        return Err(format!("preview output could not be committed: {error}"));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn parse(args: &[&str]) -> Result<(String, HashMap<String, String>), String> {
        parse_options(args.iter().map(|v| v.to_string()))
    }
    #[test]
    fn storage_and_unknown_options_are_rejected() {
        for command in [
            "archive-folder",
            "restore-source",
            "initialize-target",
            "enroll-node-trust",
        ] {
            assert!(parse(&[command]).is_err());
        }
        assert!(parse(&["find-duplicates", "--target", "ignored"]).is_err());
        assert!(parse(&["find-duplicates", "--origin", "a", "--origin", "b"]).is_err());
        assert!(parse(&["find-duplicates", "--origin"]).is_err());
    }
    #[test]
    fn exclude_system_keeps_explicit_and_implicit_values() {
        assert_eq!(
            parse(&["find-duplicates", "--exclude-system", "--origin", "a"])
                .unwrap()
                .1["--exclude-system"],
            "YES"
        );
        assert_eq!(
            parse(&["find-duplicates", "--exclude-system", "NO"])
                .unwrap()
                .1["--exclude-system"],
            "NO"
        );
    }
    #[cfg(target_os = "macos")]
    #[test]
    fn preview_output_is_exclusive_and_private() {
        let temp = tempfile::tempdir().unwrap();
        let output = temp.path().join("preview.png");
        write_new_preview_file(&output, b"first").unwrap();
        assert!(write_new_preview_file(&output, b"second").is_err());
        assert_eq!(std::fs::read(&output).unwrap(), b"first");
    }
}
