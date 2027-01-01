//! Images that go with a message, as files on this computer.

use base64::Engine;
use serde_json::{json, Value};
use std::ffi::OsStr;
use std::fs::{File, OpenOptions};
use std::io::{Read, Write};
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
use std::path::Path;

use super::agent::Input;
use super::events::Image;
use super::protocol::Failure;

const COUNT_LIMIT: usize = 10;
const NAME_LIMIT: usize = 40;
/// For one message. An agent may repeat a message back on one line, which has a limit of its own.
const BYTES_LIMIT: u64 = 8 * 1024 * 1024;

/// Refuses images that could not be handed to an agent.
pub fn check(images: &[Image]) -> Result<(), Failure> {
    if images.len() > COUNT_LIMIT {
        return Err(Failure::invalid(format!(
            "A message can have up to {COUNT_LIMIT} images."
        )));
    }
    let mut total = 0;
    for image in images {
        let name = &image.name;
        if name.is_empty() || name.len() > NAME_LIMIT || name.chars().any(char::is_control) {
            return Err(Failure::invalid("An image has no usable name."));
        }
        let Some((_, bytes)) = read(image) else {
            return Err(Failure::invalid(format!("{name} could not be read.")));
        };
        total += bytes.len() as u64;
    }
    if total > BYTES_LIMIT {
        return Err(Failure::invalid(
            "The images are too large to send together.",
        ));
    }
    Ok(())
}

/// The server's folder of images that clients sent. A file in it is opened without following
/// links, so what was accepted cannot be turned into another file before it is read.
pub(super) const UPLOADS: &str = "server-images";

/// Whether this is, by its exact name, a plain file directly in the uploads folder.
pub(super) fn is_upload(folder: &Path, path: &Path) -> bool {
    let Some(name) = path.file_name() else {
        return false;
    };
    // Compared as text: paths that differ by ".." or a doubled slash are not the same name.
    folder.file_name() == Some(OsStr::new(UPLOADS))
        && folder.join(name).as_os_str() == path.as_os_str()
        && open(path).is_some()
}

/// Opens a plain file, and checks what was opened rather than what the name said before.
fn open(path: &Path) -> Option<File> {
    let uploaded = path
        .parent()
        .is_some_and(|folder| folder.file_name() == Some(OsStr::new(UPLOADS)));
    let mut options = OpenOptions::new();
    // Never waits for the writer of a named pipe.
    options.read(true).custom_flags(libc::O_NONBLOCK);
    if uploaded {
        options.custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW);
        if !path.parent()?.symlink_metadata().ok()?.is_dir() {
            return None;
        }
    }
    let file = options.open(path).ok()?;
    let found = file.metadata().ok()?;
    // Another name for the same file would be a way out of the folder.
    (found.is_file() && (!uploaded || found.nlink() == 1)).then_some(file)
}

/// Copies an image into the folder of images that clients sent, under a name like theirs, so that
/// it is kept for as long as they are.
pub(super) fn keep(image: &Image, folder: &Path) -> Result<Image, Failure> {
    let failed = |error: std::io::Error| {
        log_error!("Could not keep an image: {error}");
        Failure::internal(format!("{} could not be kept.", image.name))
    };
    let Some((kind, bytes)) = read(image) else {
        return Err(Failure::invalid(format!(
            "{} could not be read.",
            image.name
        )));
    };
    let extension = match kind {
        "image/jpeg" => "jpg",
        "image/gif" => "gif",
        "image/webp" => "webp",
        _ => "png",
    };
    std::fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(folder)
        .map_err(failed)?;
    let name = super::util::uuid().replace('-', "");
    let path = folder.join(format!("{name}.{extension}"));
    let text = path
        .to_str()
        .ok_or_else(|| failed(std::io::ErrorKind::InvalidFilename.into()))?;
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)
        .map_err(failed)?;
    file.write_all(&bytes)
        .and_then(|()| file.sync_all())
        .map_err(failed)?;
    Ok(Image {
        name: image.name.clone(),
        path: text.to_owned(),
    })
}

/// The file and its type, unless it is not an image an agent takes.
fn read(image: &Image) -> Option<(&'static str, Vec<u8>)> {
    let path = Path::new(&image.path);
    if !path.is_absolute() {
        return None;
    }
    let mut bytes = Vec::new();
    open(path)?
        .take(BYTES_LIMIT + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    let kind = match bytes.as_slice() {
        [0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, ..] => "image/png",
        [0xFF, 0xD8, 0xFF, ..] => "image/jpeg",
        [b'G', b'I', b'F', b'8', ..] => "image/gif",
        [b'R', b'I', b'F', b'F', _, _, _, _, b'W', b'E', b'B', b'P', ..] => "image/webp",
        _ => return None,
    };
    Some((kind, bytes))
}

/// Says which image follows, by the name the text uses, and where it is should the agent need
/// the file itself.
fn label(image: &Image, found: bool) -> String {
    let Image { name, path } = image;
    match found {
        true => format!("[{name}] is the next image, from {path}"),
        false => format!("[{name}] can no longer be read, from {path}"),
    }
}

/// A message's content as Claude takes it.
pub fn for_claude(input: Input) -> Value {
    if input.images.is_empty() {
        return json!(input.text);
    }
    embedded(
        input,
        |kind, data| json!({"type":"image","source":{"type":"base64","media_type":kind,"data":data}}),
    )
}

pub fn for_grok(input: Input) -> Value {
    embedded(
        input,
        |kind, data| json!({"type":"image","mimeType":kind,"data":data}),
    )
}

fn embedded(input: Input, image_block: impl Fn(&str, String) -> Value) -> Value {
    let mut content = vec![json!({"type": "text", "text": input.text})];
    for image in input.images {
        let found = read(image);
        content.push(json!({"type": "text", "text": label(image, found.is_some())}));
        if let Some((kind, bytes)) = found {
            let data = base64::engine::general_purpose::STANDARD.encode(bytes);
            content.push(image_block(kind, data));
        }
    }
    Value::Array(content)
}

/// A message's input as Codex takes it, which reads the files itself.
pub fn for_codex(input: Input) -> Value {
    let mut content = vec![json!({"type": "text", "text": input.text})];
    for image in input.images {
        let found = read(image).is_some();
        content.push(json!({"type": "text", "text": label(image, found)}));
        if found {
            content.push(json!({"type": "localImage", "path": image.path}));
        }
    }
    Value::Array(content)
}

#[cfg(test)]
mod tests {
    use super::*;

    const PNG: &[u8] = b"\x89PNG\r\n\x1a\nrest";

    fn image(name: &str, path: &Path) -> Image {
        Image {
            name: name.into(),
            path: path.to_str().unwrap().into(),
        }
    }

    #[test]
    fn each_agent_gets_the_image_after_the_name_the_text_uses() {
        let folder = tempfile::tempdir().unwrap();
        let path = folder.path().join("a.png");
        std::fs::write(&path, PNG).unwrap();
        let images = [
            image("Image 1", &path),
            image("Image 2", &folder.path().join("gone.png")),
        ];
        let input = Input {
            text: "Look at [Image 1]",
            images: &images,
        };

        let claude = for_claude(input);
        assert_eq!(claude[0]["text"], "Look at [Image 1]");
        assert!(claude[1]["text"].as_str().unwrap().starts_with("[Image 1]"));
        assert_eq!(claude[2]["source"]["media_type"], "image/png");
        let data = base64::engine::general_purpose::STANDARD.encode(PNG);
        assert_eq!(claude[2]["source"]["data"], data);
        assert!(claude[3]["text"].as_str().unwrap().contains("no longer"));
        assert_eq!(claude.as_array().unwrap().len(), 4);

        let grok = for_grok(input);
        assert_eq!(grok[2], json!({"type":"image", "mimeType":"image/png", "data":data}));
        assert_eq!(grok[3],claude[3]);
        assert_eq!(grok.as_array().unwrap().len(),4);

        let codex = for_codex(input);
        assert_eq!(codex[2], json!({"type": "localImage", "path": path}));
        assert_eq!(codex.as_array().unwrap().len(), 4);

        // Without images the shape is what it always was.
        assert_eq!(for_claude("hi".into()), json!("hi"));
        assert_eq!(for_codex("hi".into()).as_array().unwrap().len(), 1);
    }

    #[test]
    fn only_readable_images_within_the_limits_are_taken() {
        let folder = tempfile::tempdir().unwrap();
        let png = folder.path().join("a.png");
        std::fs::write(&png, PNG).unwrap();
        assert!(check(&[]).is_ok());
        assert!(check(&[image("Image 1", &png)]).is_ok());

        let text = folder.path().join("b.png");
        std::fs::write(&text, "not an image").unwrap();
        let large = folder.path().join("c.png");
        let half = [PNG, &vec![0; BYTES_LIMIT as usize / 2]].concat();
        std::fs::write(&large, half).unwrap();
        for refused in [
            vec![image("Image 1", &text)],
            vec![image("Image 1", folder.path())],
            vec![image("Image 1", &folder.path().join("gone.png"))],
            vec![image("Image 1", Path::new("a.png"))],
            vec![image("", &png)],
            vec![image("two\nlines", &png)],
            vec![image("Image 1", &large), image("Image 2", &large)],
            vec![image("Image 1", &png); COUNT_LIMIT + 1],
        ] {
            assert!(check(&refused).is_err(), "{refused:?}");
        }
    }
}
