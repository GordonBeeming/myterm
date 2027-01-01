//! What a terminal showed, written as output that makes another terminal show it again.
//!
//! A checkpoint is made for a client's view and cannot be put into this emulator. Output can, and
//! it goes through the same parser as everything else. It has the lines of the normal screen and
//! none of the terminal's modes, so a program that left one on does not pass it to the next.

use crate::{Geometry, MAXIMUM_CHECKPOINT_BYTES};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::Deserialize;
use std::fmt::Write;
use std::io;

const CHECKPOINT_VERSION: u8 = 3;
const CELL_HEADER: usize = 13;

pub struct History {
    pub output: Vec<u8>,
    pub geometry: Geometry,
    /// What the checkpoint has, or had to leave out, that the output does not.
    pub missing: Option<Missing>,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Missing {
    Images,
    OldestLines,
}

#[derive(Deserialize)]
struct Checkpoint {
    version: u8,
    state: State,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct State {
    columns: u16,
    rows: u16,
    cell_pixels: [u16; 2],
    omitted_scrollback_lines: usize,
    attributes: Vec<Attribute>,
    normal: Screen,
    graphics: Vec<serde::de::IgnoredAny>,
}

#[derive(Deserialize)]
struct Screen {
    lines: Vec<Line>,
}

#[derive(Deserialize)]
struct Line {
    wrapped: bool,
    cells: String,
    images: Vec<serde::de::IgnoredAny>,
}

#[derive(Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
struct Attribute {
    fg: [u8; 4],
    bg: [u8; 4],
    style: u8,
    underline_color: [u8; 4],
    link: Option<String>,
}

struct Cell<'a> {
    column: usize,
    count: usize,
    width: usize,
    attribute: &'a Attribute,
    text: &'a str,
}

fn damaged() -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, "The saved screen cannot be read")
}

impl History {
    pub fn from_checkpoint(checkpoint: &[u8]) -> io::Result<Self> {
        if checkpoint.len() > MAXIMUM_CHECKPOINT_BYTES {
            return Err(damaged());
        }
        let Checkpoint { version, state } =
            serde_json::from_slice(checkpoint).map_err(|_| damaged())?;
        if version != CHECKPOINT_VERSION {
            return Err(damaged());
        }
        let geometry = Geometry {
            columns: state.columns,
            rows: state.rows,
            cell_width: state.cell_pixels[0],
            cell_height: state.cell_pixels[1],
        };
        geometry.validate()?;
        let images =
            !state.graphics.is_empty() || state.normal.lines.iter().any(|line| !line.images.is_empty());
        let missing = if images {
            Some(Missing::Images)
        } else if state.omitted_scrollback_lines != 0 {
            Some(Missing::OldestLines)
        } else {
            None
        };
        let packed = state
            .normal
            .lines
            .iter()
            .map(|line| STANDARD.decode(&line.cells).map_err(|_| damaged()))
            .collect::<io::Result<Vec<_>>>()?;
        let mut rows = packed
            .iter()
            .map(|row| cells(row, &state.attributes))
            .collect::<io::Result<Vec<_>>>()?;
        // What is below the last thing written is room for what comes next.
        while rows.last().is_some_and(|row| row.iter().all(Cell::is_empty)) {
            rows.pop();
        }
        let mut writer = Writer::new(usize::from(state.columns));
        for (index, (row, line)) in rows.iter().zip(&state.normal.lines).enumerate() {
            // A row that goes on into one that was left out ends here.
            writer.row(row, line.wrapped && index + 1 < rows.len())?;
        }
        Ok(Self {
            output: writer.output.into_bytes(),
            geometry,
            missing,
        })
    }
}

/// Plain text as terminal output. Of what else it may hold, only colours and styles are kept.
pub fn from_text(text: &str) -> Vec<u8> {
    let mut output = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(character) = rest.chars().next() {
        let after = &rest[character.len_utf8()..];
        rest = after;
        match character {
            '\n' => output.push_str("\x1b[m\r\n"),
            '\t' => output.push('\t'),
            '\x1b' => {
                let (sequence, after) = after.split_at(escape_length(after));
                let style = sequence.strip_prefix('[').and_then(|body| body.strip_suffix('m'));
                if style.is_some_and(|style| {
                    style.chars().all(|character| matches!(character, '0'..='9' | ';' | ':'))
                }) {
                    output.push('\x1b');
                    output.push_str(sequence);
                }
                rest = after;
            }
            character if character.is_control() => {}
            character => output.push(character),
        }
    }
    if !output.is_empty() {
        output.push_str("\x1b[m");
        if !text.ends_with('\n') {
            output.push_str("\r\n");
        }
    }
    output.into_bytes()
}

/// How much of `text` belongs to the escape sequence whose escape character came before it.
fn escape_length(text: &str) -> usize {
    let after = |found: Option<usize>| found.map_or(text.len(), |index| index + 1);
    match text.as_bytes().first() {
        Some(b'[') => after(
            text.bytes()
                .skip(1)
                .position(|byte| !(0x20..=0x3f).contains(&byte))
                .map(|index| index + 1)
                .filter(|index| text.is_char_boundary(index + 1)),
        ),
        // These carry text of their own, up to a bell or a closing sequence.
        Some(b']' | b'P' | b'_' | b'^' | b'X') => {
            let closed = text.find("\x1b\\").map(|index| index + 1);
            after(match (text.find('\x07'), closed) {
                (Some(bell), Some(closed)) => Some(bell.min(closed)),
                (bell, closed) => bell.or(closed),
            })
        }
        Some(0x20..=0x7e) => 1,
        _ => 0,
    }
}

fn cells<'a>(mut packed: &'a [u8], attributes: &'a [Attribute]) -> io::Result<Vec<Cell<'a>>> {
    let mut row = Vec::new();
    while !packed.is_empty() {
        let (header, rest) = packed.split_first_chunk::<CELL_HEADER>().ok_or_else(damaged)?;
        let [a, b, c, d, e, f, g, h, width, i, j, k, l] = *header;
        let size = u32::from_be_bytes([i, j, k, l]) as usize;
        let text = rest.get(..size).ok_or_else(damaged)?;
        let text = std::str::from_utf8(text).map_err(|_| damaged())?;
        if text.chars().any(char::is_control) {
            return Err(damaged());
        }
        let attribute = u32::from_be_bytes([e, f, g, h]) as usize;
        row.push(Cell {
            column: u16::from_be_bytes([a, b]).into(),
            count: u16::from_be_bytes([c, d]).into(),
            width: width.into(),
            attribute: attributes.get(attribute).ok_or_else(damaged)?,
            text,
        });
        packed = &rest[size..];
    }
    Ok(row)
}

impl Cell<'_> {
    fn is_empty(&self) -> bool {
        self.text.trim().is_empty() && self.attribute.is_plain()
    }

    fn end(&self) -> usize {
        self.column + self.count * self.width.max(1)
    }
}

impl Attribute {
    const PLAIN: Self = Self {
        fg: [2, 0, 0, 0],
        bg: [2, 0, 0, 0],
        style: 0,
        underline_color: [2, 0, 0, 0],
        link: None,
    };

    fn is_plain(&self) -> bool {
        *self == Self::PLAIN
    }
}

struct Writer<'a> {
    output: String,
    columns: usize,
    column: usize,
    attribute: &'a Attribute,
}

impl<'a> Writer<'a> {
    fn new(columns: usize) -> Self {
        Self {
            output: String::new(),
            columns,
            column: 0,
            attribute: &Attribute::PLAIN,
        }
    }

    fn row(&mut self, cells: &[Cell<'a>], wrapped: bool) -> io::Result<()> {
        for cell in cells {
            if cell.column > self.column {
                // Nothing was ever written there, which is not the same as spaces.
                self.style(&Attribute::PLAIN)?;
                self.write(format_args!("\x1b[{}C", cell.column - self.column))?;
                self.column = cell.column;
            }
            self.style(cell.attribute)?;
            let text = if cell.text.is_empty() { " " } else { cell.text };
            for _ in 0..cell.count {
                self.output.push_str(text);
            }
            self.column = cell.end();
        }
        if wrapped {
            // The terminal goes to the next row by itself once this one is full. It does so for a
            // wide character that has one column left as well.
            let room = self.columns.saturating_sub(self.column);
            if room > 1 {
                self.style(&Attribute::PLAIN)?;
                self.output.extend(std::iter::repeat_n(' ', room));
            }
            self.column = 0;
            return Ok(());
        }
        self.end()
    }

    fn end(&mut self) -> io::Result<()> {
        self.style(&Attribute::PLAIN)?;
        self.output.push_str("\r\n");
        self.column = 0;
        Ok(())
    }

    fn write(&mut self, text: std::fmt::Arguments<'_>) -> io::Result<()> {
        self.output.write_fmt(text).map_err(io::Error::other)
    }

    fn style(&mut self, next: &'a Attribute) -> io::Result<()> {
        let previous = std::mem::replace(&mut self.attribute, next);
        if previous.link != next.link {
            self.link(previous.link.is_some(), next.link.as_deref())?;
        }
        let drawn = |attribute: &Attribute| {
            (attribute.fg, attribute.bg, attribute.style, attribute.underline_color)
        };
        if drawn(previous) == drawn(next) {
            return Ok(());
        }
        self.output.push_str("\x1b[0");
        for (bit, code) in [(1, 1), (32, 2), (64, 3), (2, 4), (4, 5), (8, 7), (16, 8), (128, 9)] {
            if next.style & bit != 0 {
                self.write(format_args!(";{code}"))?;
            }
        }
        for (code, colour) in [(38, next.fg), (48, next.bg), (58, next.underline_color)] {
            match colour {
                [0, index, ..] => self.write(format_args!(";{code};5;{index}"))?,
                [1, red, green, blue] => {
                    self.write(format_args!(";{code};2;{red};{green};{blue}"))?;
                }
                _ => {}
            }
        }
        self.output.push('m');
        Ok(())
    }

    fn link(&mut self, open: bool, next: Option<&str>) -> io::Result<()> {
        if next.is_some_and(|link| link.chars().any(char::is_control)) {
            return Err(damaged());
        }
        // Closing a link also links the cell after it, which the cells already have where it
        // happened the first time. From the first column there is no such cell.
        let aside = open && self.column != 0 && self.column < self.columns;
        if aside {
            self.output.push_str("\x1b[G");
        }
        if open {
            self.output.push_str("\x1b]8;;\x1b\\");
        }
        if aside {
            self.write(format_args!("\x1b[{}G", self.column + 1))?;
        }
        if let Some(link) = next {
            self.write(format_args!("\x1b]8;{link}\x1b\\"))?;
        }
        Ok(())
    }
}
