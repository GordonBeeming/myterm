//! Codex's skills, as the entries of a catalogue.

use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::fs::{File, OpenOptions};
use std::io::Read;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Component, Path, PathBuf};
use std::sync::{mpsc, LazyLock};
use std::thread;
use std::time::{Duration, Instant};

use crate::conversation::agent::{Catalogue, CatalogueEntry, EntryKind, EntrySource, Listing};

/// How much of a skill's file is read to find its argument hint.
const FRONTMATTER_LIMIT: u64 = 4096;
/// How long the skills' files are given, all together.
pub const HINT_DEADLINE: Duration = Duration::from_secs(2);
const NO_SLASH: &str = "Codex keeps its / commands to its own terminal. Type $ for its skills.";

pub fn params(folder: &Path) -> Value {
    // Without this Codex answers from what it read before.
    json!({"cwds": [folder], "forceReload": true})
}

/// The catalogue in an answer to `skills/list`, before any file has been read.
pub fn catalogue(result: &Value) -> Catalogue {
    let Some(folders) = result["data"].as_array() else {
        return Catalogue::unavailable("Codex did not list its skills.");
    };
    let entries = folders
        .iter()
        .flat_map(|folder| folder["skills"].as_array().into_iter().flatten())
        .filter_map(entry)
        .collect();
    Catalogue::ready(
        BTreeMap::from([("$".into(), Listing::List), ("/".into(), Listing::None)]),
        BTreeMap::from([("/".into(), NO_SLASH.into())]),
        entries,
    )
}

fn entry(skill: &Value) -> Option<CatalogueEntry> {
    let text = |value: &Value| {
        value
            .as_str()
            .filter(|text| !text.is_empty())
            .map(str::to_owned)
    };
    let plugin = skill["pluginId"]
        .as_str()
        .and_then(|id| id.split('@').next())
        .filter(|name| !name.is_empty())
        .map(str::to_owned);
    let source = match skill["scope"].as_str() {
        _ if plugin.is_some() => Some(EntrySource::Plugin),
        Some("repo") => Some(EntrySource::Project),
        Some("user") => Some(EntrySource::User),
        Some("system") => Some(EntrySource::Builtin),
        _ => None,
    };
    let path = text(&skill["path"]);
    Some(CatalogueEntry {
        name: text(&skill["name"])?,
        trigger: "$".into(),
        kind: EntryKind::Skill,
        description: text(&skill["description"]).or_else(|| text(&skill["shortDescription"])),
        argument_hint: None,
        source,
        plugin,
        aliases: Vec::new(),
        path,
        enabled: skill["enabled"].as_bool() != Some(false),
    })
}

/// Codex does not report argument hints, so they are read from the files it named. This reads
/// the disk, so it never runs on the thread that reads from Codex. A file that does not answer
/// in time is left without its hint.
pub fn add_hints(catalogue: &mut Catalogue, limit: Duration) {
    static READER: LazyLock<HintReader> = LazyLock::new(|| HintReader::start(argument_hint));
    READER.add(catalogue, limit);
}

/// Listings waiting their turn for the reader. More than this go without hints.
const QUEUED_LISTINGS: usize = 4;

struct Hinted {
    paths: Vec<(usize, PathBuf)>,
    deadline: Instant,
    found: mpsc::Sender<(usize, Option<String>)>,
}

/// One thread reads every listing's files. A file system that hangs holds up that thread and
/// nothing else: later listings wait in a short queue or go without, and none starts another.
struct HintReader {
    listings: Option<mpsc::SyncSender<Hinted>>,
}

impl HintReader {
    fn start(read: impl Fn(&Path) -> Option<String> + Send + 'static) -> Self {
        let (listings, waiting) = mpsc::sync_channel::<Hinted>(QUEUED_LISTINGS);
        let started = thread::Builder::new()
            .name("codex-skill-hints".into())
            .spawn(move || {
                for listing in waiting {
                    for (at, path) in listing.paths {
                        // Nobody is left to tell once the deadline has passed.
                        if Instant::now() >= listing.deadline
                            || listing.found.send((at, read(&path))).is_err()
                        {
                            break;
                        }
                    }
                }
            });
        match started {
            Ok(_) => Self {
                listings: Some(listings),
            },
            Err(error) => {
                log_error!("Could not start reading skills' argument hints: {error}.");
                Self { listings: None }
            }
        }
    }

    fn add(&self, catalogue: &mut Catalogue, limit: Duration) {
        let paths = catalogue
            .entries
            .iter()
            .enumerate()
            .filter_map(|(at, entry)| Some((at, PathBuf::from(entry.path.as_deref()?))))
            .collect();
        let (found, hints) = mpsc::channel();
        let deadline = Instant::now() + limit;
        let listing = Hinted {
            paths,
            deadline,
            found,
        };
        // A full queue means the reader is stuck: the listing goes without.
        let queued = self
            .listings
            .as_ref()
            .is_some_and(|listings| listings.try_send(listing).is_ok());
        if !queued {
            return;
        }
        while let Ok((at, hint)) =
            hints.recv_timeout(deadline.saturating_duration_since(Instant::now()))
        {
            catalogue.entries[at].argument_hint = hint;
        }
    }
}

/// Opens a skill's file only if the path Codex gave still leads straight to a regular file.
/// The path can be changed by anything that can write the project, at any moment, so nothing is
/// checked by name: one open refuses every symbolic link along the way, and the descriptor it
/// gives is what is looked at.
fn open_skill(path: &Path) -> Option<File> {
    let straight = path.is_absolute()
        && path.file_name()? == "SKILL.md"
        && path
            .components()
            .all(|part| matches!(part, Component::RootDir | Component::Normal(_)));
    if !straight {
        return None;
    }
    let file = OpenOptions::new()
        .read(true)
        // Without O_NONBLOCK, opening a pipe would wait for a writer.
        .custom_flags(libc::O_NOFOLLOW_ANY | libc::O_NONBLOCK | libc::O_CLOEXEC)
        .open(path)
        .ok()?;
    file.metadata().ok()?.is_file().then_some(file)
}

fn argument_hint(path: &Path) -> Option<String> {
    let mut start = Vec::new();
    open_skill(path)?
        .take(FRONTMATTER_LIMIT)
        .read_to_end(&mut start)
        .ok()?;
    let start = String::from_utf8_lossy(&start);
    let mut lines = start.lines();
    if lines.next()?.trim_end() != "---" {
        return None;
    }
    let value = lines
        .take_while(|line| line.trim_end() != "---")
        .find_map(|line| line.strip_prefix("argument-hint:"))?
        .trim();
    let unquoted = ['"', '\'']
        .iter()
        .find_map(|quote| value.strip_prefix(*quote)?.strip_suffix(*quote));
    let value = unquoted.unwrap_or(value);
    (!value.is_empty()).then(|| value.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    const SKILL: &str = "---\nargument-hint: <host>\n---\n";

    fn hints(paths: &[&Path]) -> Vec<Option<String>> {
        let skills: Vec<_> = paths
            .iter()
            .map(|path| json!({"name": "s", "scope": "repo", "path": path}))
            .collect();
        let mut listed = catalogue(&json!({"data": [{"skills": skills}]}));
        add_hints(&mut listed, HINT_DEADLINE);
        listed
            .entries
            .into_iter()
            .map(|entry| entry.argument_hint)
            .collect()
    }

    #[test]
    fn only_a_regular_file_reached_without_links_is_read() {
        let folder = tempfile::tempdir().unwrap();
        // The way to the temporary folder itself goes through a link on macOS.
        let root = folder.path().canonicalize().unwrap();
        let directory = |name: &str| {
            let directory = root.join(name);
            std::fs::create_dir_all(&directory).unwrap();
            directory
        };
        let real = directory("real").join("SKILL.md");
        std::fs::write(&real, SKILL).unwrap();
        let outside = directory("outside").join("secret");
        std::fs::write(&outside, SKILL).unwrap();

        let linked = directory("linked").join("SKILL.md");
        symlink(&outside, &linked).unwrap();
        symlink(root.join("real"), root.join("through")).unwrap();
        let through = root.join("through/SKILL.md");
        let pipe = directory("pipe").join("SKILL.md");
        let name = std::ffi::CString::new(pipe.to_str().unwrap()).unwrap();
        // SAFETY: the name is a valid C string for the length of the call.
        assert_eq!(unsafe { libc::mkfifo(name.as_ptr(), 0o600) }, 0);
        let nested = directory("nested/SKILL.md");
        let dotted = root.join("outside/../real/SKILL.md");
        let large = directory("large").join("SKILL.md");
        std::fs::write(
            &large,
            format!("---\n{}\nargument-hint: late\n---\n", "x".repeat(5000)),
        )
        .unwrap();

        assert_eq!(
            hints(&[&real, &linked, &through, &pipe, &nested, &dotted, &large]),
            [Some("<host>".into()), None, None, None, None, None, None]
        );
    }

    #[test]
    fn a_path_swapped_after_listing_is_not_followed() {
        let folder = tempfile::tempdir().unwrap();
        let root = folder.path().canonicalize().unwrap();
        for name in ["skill", "outside"] {
            std::fs::create_dir(root.join(name)).unwrap();
            std::fs::write(root.join(name).join("SKILL.md"), SKILL).unwrap();
        }
        let path = root.join("skill/SKILL.md");
        let mut listed = catalogue(&json!({"data": [{"skills": [{"name": "s", "path": path}]}]}));
        std::fs::remove_dir_all(root.join("skill")).unwrap();
        symlink(root.join("outside"), root.join("skill")).unwrap();
        add_hints(&mut listed, HINT_DEADLINE);
        assert_eq!(listed.entries[0].argument_hint, None);
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: conversations")]
    fn a_reader_that_is_stuck_is_not_joined_by_another() {
        let (started, starts) = mpsc::channel();
        let (release, released) = mpsc::channel::<()>();
        let reader = HintReader::start(move |_| {
            let _ = started.send(thread::current().id());
            let _ = released.recv();
            None
        });
        let listed = || catalogue(&json!({"data": [{"skills": [{"name": "s", "path": "/s"}]}]}));
        // Far more refreshes than the queue holds, each given up on.
        for _ in 0..QUEUED_LISTINGS * 3 {
            reader.add(&mut listed(), Duration::from_millis(5));
        }
        let first = starts.recv_timeout(Duration::from_secs(5)).unwrap();
        assert!(
            starts.try_recv().is_err(),
            "a second read began beside the stuck one"
        );
        drop(release);
        // What waited has expired, so nothing is read for it.
        reader.add(&mut listed(), Duration::from_secs(5));
        assert!(starts.try_iter().all(|thread| thread == first));
    }
}
