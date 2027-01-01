use myterm_terminal_state::{from_text, Geometry, History, Missing, TerminalState};
use serde_json::{from_slice, Value};
use std::error::Error;

const GEOMETRY: Geometry = Geometry {
    columns: 40,
    rows: 10,
    cell_width: 9,
    cell_height: 16,
};

/// Every row with its attributes spelled out, since each terminal numbers them for itself.
fn rows(terminal: &TerminalState) -> Result<Vec<String>, Box<dyn Error>> {
    use base64::{engine::general_purpose::STANDARD, Engine};
    let snapshot: Value = from_slice(&terminal.checkpoint(1)?)?;
    let attributes = &snapshot["state"]["attributes"];
    let lines = snapshot["state"]["normal"]["lines"].as_array().ok_or("no lines")?;
    let mut rows = Vec::new();
    for line in lines {
        let packed = STANDARD.decode(line["cells"].as_str().ok_or("no cells")?)?;
        let mut rest = packed.as_slice();
        let mut row = format!("wrapped={} ", line["wrapped"]);
        while let Some((header, after)) = rest.split_first_chunk::<13>() {
            let size = u32::from_be_bytes(header[9..13].try_into()?) as usize;
            let attribute = u32::from_be_bytes(header[4..8].try_into()?) as usize;
            row.push_str(&format!(
                "[{:?} {:?} {}]",
                &header[..4],
                std::str::from_utf8(&after[..size])?,
                attributes[attribute]
            ));
            rest = &after[size..];
        }
        rows.push(row);
    }
    Ok(rows)
}

fn carried(before: &TerminalState) -> Result<(TerminalState, History), Box<dyn Error>> {
    let history = History::from_checkpoint(&before.checkpoint(9)?)?;
    let mut after = TerminalState::new(history.geometry)?;
    after.advance(&history.output)?;
    assert!(after.take_replies()?.is_empty());
    Ok((after, history))
}

fn assert_same_lines(before: &TerminalState, after: &TerminalState) -> Result<(), Box<dyn Error>> {
    let (before, after) = (rows(before)?, rows(after)?);
    let written = |rows: &[String]| {
        rows.iter()
            .rposition(|row| row.contains(|c: char| c == '"') && !is_blank(row))
            .map_or(0, |last| last + 1)
    };
    let (before, after) = (&before[..written(&before)], &after[..written(&after)]);
    // The next shell's first line pushes the oldest out when the history is full.
    assert!(before.len() - after.len() <= 1, "{} and {}", before.len(), after.len());
    let kept = &before[before.len() - after.len()..];
    for (index, (before, after)) in kept.iter().zip(after).enumerate() {
        assert_eq!(before, after, "line {index}");
    }
    Ok(())
}

fn text_of(row: &str) -> String {
    row.split('[').filter_map(|cell| cell.split('"').nth(1).filter(|_| cell.contains("] \""))).collect()
}

fn is_blank(row: &str) -> bool {
    !row.split('[').any(|cell| {
        cell.split('"').nth(1).is_some_and(|text| !text.trim().is_empty())
    })
}

#[test]
fn five_thousand_styled_lines_come_back_row_by_row() -> Result<(), Box<dyn Error>> {
    let mut before = TerminalState::new(GEOMETRY)?;
    for line in 0..5_000 {
        let text = match line % 8 {
            0 => format!("\x1b[1;38;5;{}mcolour {line}\x1b[m plain", line % 256),
            1 => format!("\x1b[3;48;2;10;20;{}mtrue {line}\x1b[m", line % 256),
            2 => format!("see \x1b]8;id=a{line};https://example.test/{line}\x1b\\link {line}\x1b]8;;\x1b\\ end"),
            3 => format!("wide \u{1f600} \u{6f22}\u{5b57} e\u{301} {line}"),
            4 => format!("{line} {}", "long ".repeat(20)),
            5 => format!("{line}{}", "\u{6f22}".repeat(45)),
            6 => format!("a\x1b[12Cgap {line}\x1b[4;58;5;9munder\x1b[m   "),
            _ => String::new(),
        };
        before.advance(text.as_bytes())?;
        before.advance(b"\r\n")?;
    }
    before.advance(b"$ ")?;
    let (after, history) = carried(&before)?;
    assert_eq!(history.missing, None);
    assert_same_lines(&before, &after)?;
    // And again, so that nothing builds up over several updates.
    let (again, _) = carried(&after)?;
    assert_same_lines(&before, &again)
}

#[test]
fn a_link_that_ends_at_the_edge_of_a_wrapped_row_comes_back() -> Result<(), Box<dyn Error>> {
    for length in [38, 39, 40, 41, 80] {
        let mut before = TerminalState::new(GEOMETRY)?;
        let link = "x".repeat(length);
        before.advance(
            format!("\x1b]8;;https://example.test\x1b\\{link}\x1b]8;;\x1b\\after \x1b[7mmore\x1b[m\r\nlast").as_bytes(),
        )?;
        let (after, _) = carried(&before)?;
        assert_same_lines(&before, &after)?;
    }
    Ok(())
}

#[test]
fn a_full_screen_program_leaves_neither_its_screen_nor_its_modes() -> Result<(), Box<dyn Error>> {
    let mut before = TerminalState::new(GEOMETRY)?;
    before.advance(b"before\r\n\x1b[?1049h\x1b[?1h\x1b[?25l\x1b[?1003h\x1b[?2004h\x1b[2;5rinside\x1b[6")?;
    let (mut after, _) = carried(&before)?;
    let snapshot: Value = from_slice(&after.checkpoint(1)?)?;
    let fresh: Value = from_slice(&TerminalState::new(GEOMETRY)?.checkpoint(1)?)?;
    assert_eq!(snapshot["state"]["alternateActive"], false);
    for state in ["modes", "margins", "keyboard", "pen", "title"] {
        assert_eq!(snapshot["state"][state], fresh["state"][state], "{state}");
    }
    let text: Vec<String> = rows(&after)?.iter().map(|row| text_of(row)).collect();
    assert_eq!(text[0].trim_end(), "before");
    assert!(text[1..].iter().all(|row| row.trim().is_empty()), "{text:?}");
    // The next shell starts on a line of its own.
    after.advance(b"\x1b[6n")?;
    assert_eq!(after.take_replies()?, b"\x1b[2;1R");
    Ok(())
}

#[test]
fn what_cannot_be_carried_is_said() -> Result<(), Box<dyn Error>> {
    let mut before = TerminalState::new(GEOMETRY)?;
    before.advance(b"text\r\n\x1b_Ga=T,i=7,f=24,s=1,v=1;AAAA\x1b\\")?;
    before.take_replies()?;
    assert_eq!(carried(&before)?.1.missing, Some(Missing::Images));
    assert!(History::from_checkpoint(b"{}").is_err());
    Ok(())
}

#[test]
fn plain_text_becomes_lines_and_nothing_else() -> Result<(), Box<dyn Error>> {
    let text = "one\n\x1b[31mred\x1b[6n\x1b]0;title\x07\n\x1b[?1049htwo\x1b";
    let output = from_text(text);
    let mut terminal = TerminalState::new(GEOMETRY)?;
    terminal.advance(&output)?;
    assert!(terminal.take_replies()?.is_empty());
    let snapshot: Value = from_slice(&terminal.checkpoint(1)?)?;
    assert_eq!(snapshot["state"]["alternateActive"], false);
    assert_eq!(snapshot["state"]["title"], from_slice::<Value>(&TerminalState::new(GEOMETRY)?.checkpoint(1)?)?["state"]["title"]);
    let rows = rows(&terminal)?;
    assert!(rows[1].contains("[0,1,0,0]"), "{rows:?}");
    let shown: Vec<String> = rows[..4].iter().map(|row| text_of(row).trim_end().to_owned()).collect();
    assert_eq!(shown, ["one", "red", "two", ""]);
    assert_eq!(snapshot["state"]["normal"]["cursor"][1], 0);
    assert!(from_text("").is_empty());
    Ok(())
}
