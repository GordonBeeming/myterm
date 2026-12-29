//! What can be typed after a trigger character, from the command list the CLI gives when it is
//! initialized.

use serde_json::Value;
use std::collections::BTreeMap;

use crate::conversation::agent::{Catalogue, CatalogueEntry, EntryKind, EntrySource, Listing};

/// Claude lists on `/`. `$` is just a character to it.
pub fn catalogue(commands: &[Value]) -> Catalogue {
    Catalogue::ready(
        BTreeMap::from([
            ("/".to_owned(), Listing::List),
            ("$".to_owned(), Listing::None),
        ]),
        BTreeMap::new(),
        commands.iter().filter_map(entry).collect(),
    )
}

fn entry(command: &Value) -> Option<CatalogueEntry> {
    let field = |key: &str| {
        command
            .get(key)
            .and_then(Value::as_str)
            .filter(|value| !value.is_empty())
    };
    let name = field("name")?;
    let builtin = command["builtin"].as_bool() == Some(true);
    let mut description = field("description").unwrap_or_default();
    if let Some(ending) = field("descriptionEnding") {
        description = description.strip_suffix(ending).unwrap_or(description);
    }
    let mut plugin = field("plugin");
    let source = if builtin {
        Some(EntrySource::Builtin)
    } else {
        match field("source") {
            Some("project") => Some(EntrySource::Project),
            // Skills kept on the person's Claude account.
            Some("user" | "synced") => Some(EntrySource::User),
            Some(_) => None,
            // A plugin's entry names no source. Its name or description says which it is.
            None => {
                let described = description
                    .strip_prefix('(')
                    .and_then(|rest| rest.split_once(") "));
                plugin = plugin
                    .or_else(|| name.split_once(':').map(|(plugin, _)| plugin))
                    .or_else(|| described.map(|(plugin, _)| plugin));
                plugin.map(|_| EntrySource::Plugin)
            }
        }
    };
    // The plugin has its own field, so its name is not repeated in front of the description.
    if let Some(plugin) = plugin {
        let label = format!("({plugin}) ");
        description = description.strip_prefix(&label).unwrap_or(description);
    }
    Some(CatalogueEntry {
        name: name.to_owned(),
        trigger: "/".to_owned(),
        // The list does not tell a skill from a command, so everything built in is called a
        // command and everything added is called a skill.
        kind: if builtin {
            EntryKind::Command
        } else {
            EntryKind::Skill
        },
        description: (!description.is_empty()).then(|| description.to_owned()),
        argument_hint: field("argumentHint").map(str::to_owned),
        source,
        plugin: plugin.map(str::to_owned),
        aliases: command["aliases"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_str)
            .map(str::to_owned)
            .collect(),
        path: None,
        enabled: true,
    })
}
