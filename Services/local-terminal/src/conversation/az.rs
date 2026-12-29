//! The Azure DevOps CLI's part in a shell command: which `az` calls concern particular work
//! items and pull requests, and what its answers say about them.

use serde_json::Value;

use super::artifacts::{self, Found, Origin, LIMIT};

const WORK_ITEM_VERBS: &[&str] = &["show", "create", "update", "delete"];
const PULL_VERBS: &[&str] = &["show", "create", "update", "set-vote", "checkout"];

/// `None` if `program arguments` is not such a call. `Some(None)` if it is one that does not
/// say enough for an address. What the command leaves out is taken from `origin`, as far as
/// what it does say agrees with it; no configuration is read.
pub fn invocation(
    program: &str,
    arguments: &[&str],
    origin: Option<&Origin>,
) -> Option<Option<Found>> {
    if program != "az" && !program.ends_with("/az") {
        return None;
    }
    let work_item = match arguments {
        ["boards", "work-item", verb, ..] if WORK_ITEM_VERBS.contains(verb) => true,
        ["repos", "pr", verb, ..] if PULL_VERBS.contains(verb) => false,
        _ => return None,
    };
    let value = |long: &str, short: &str| {
        arguments.iter().enumerate().find_map(|(at, word)| {
            if *word == long || *word == short {
                arguments.get(at + 1).copied()
            } else {
                word.strip_prefix(long)?.strip_prefix('=')
            }
        })
    };
    let organization = value("--organization", "--org").or_else(|| value("--org", "--org"));
    Some((|| {
        let number = value("--id", "--id")?.parse().ok()?;
        let (mut organization, mut project, mut repository) = (
            match organization {
                Some(url) => Some(organization_of(url)?),
                None => None,
            },
            value("--project", "-p").map(encoded),
            value("--repository", "-r").map(encoded),
        );
        if let Some(Origin::Azure {
            organization: theirs,
            project: their_project,
            repository: their_repository,
        }) = origin
        {
            let agrees = |ours: &Option<&str>, theirs: &str| {
                ours.is_none_or(|ours| ours.eq_ignore_ascii_case(theirs))
            };
            if agrees(&organization, theirs) {
                organization = organization.or(Some(theirs));
                if agrees(&project.as_deref(), their_project) {
                    project = project.or_else(|| Some(their_project.clone()));
                    repository = repository.or_else(|| Some(their_repository.clone()));
                }
            }
        }
        let repository = if work_item { None } else { Some(repository?) };
        let mut found =
            artifacts::azure_numbered(organization?, &project?, repository.as_deref(), number)?;
        found.definitive = false;
        Some(found)
    })())
}

/// Takes what an answer says about the things it is about. Other URLs in it, such as those of
/// linked items or in a description, are not looked at.
pub fn answered(answer: &Value, found: &mut Vec<Found>) {
    let each = answer
        .as_array()
        .map_or_else(|| std::slice::from_ref(answer), Vec::as_slice);
    for one in each {
        if found.len() >= LIMIT {
            return;
        }
        let project = one["fields"]["System.TeamProject"].as_str();
        let web = ["/_links/html/href", "/_links/web/href", "/url", "/webUrl"]
            .iter()
            .filter_map(|at| one.pointer(at)?.as_str())
            .find_map(|url| address(url, project));
        // A pull request's answer has no address of its own, only its repository's.
        let pull = || {
            let repository = one["repository"]["webUrl"].as_str()?;
            let number = one["pullRequestId"].as_u64()?;
            artifacts::item(&format!("{repository}/pullrequest/{number}"))
        };
        found.extend(web.or_else(pull));
    }
}

/// The item at `url`, which is either its page or a work item's REST address. That one needs a
/// project name: `known`, or the address's own if it is not an identifier.
pub fn address(url: &str, known: Option<&str>) -> Option<Found> {
    if let Some(found) = artifacts::item(url) {
        return Some(found);
    }
    let (before, number) = url.split_once("/_apis/wit/workItems/")?;
    let rest = before.strip_prefix("https://")?;
    let mut parts = rest.split('/');
    let host = parts.next()?;
    let organization = if host == "dev.azure.com" {
        parts.next()?
    } else {
        host.strip_suffix(".visualstudio.com")?
    };
    let spelled = parts.find(|part| *part != "DefaultCollection");
    let project = match known {
        Some(name) => encoded(name),
        None => spelled.filter(|part| !is_identifier(part))?.to_owned(),
    };
    artifacts::azure_numbered(organization, &project, None, number.parse().ok()?)
}

fn organization_of(url: &str) -> Option<&str> {
    let rest = url.strip_prefix("https://")?.trim_end_matches('/');
    match rest.strip_prefix("dev.azure.com/") {
        Some(organization) => Some(organization),
        None => rest.strip_suffix(".visualstudio.com"),
    }
}

/// A name as a URL spells it.
fn encoded(name: &str) -> String {
    let mut url = String::new();
    for byte in name.bytes() {
        if byte.is_ascii_alphanumeric() || b"-_.~".contains(&byte) {
            url.push(char::from(byte));
        } else {
            url.push_str(&format!("%{byte:02X}"));
        }
    }
    url
}

fn is_identifier(part: &str) -> bool {
    part.len() == 36 && part.chars().all(|c| c.is_ascii_hexdigit() || c == '-')
}

#[cfg(test)]
mod tests {
    use super::super::artifacts;
    use super::super::gh::looked_up;
    use serde_json::json;
    use std::path::Path;

    const WORK: &str = "https://dev.azure.com/client-a/App%20Project/_workitems/edit/5";
    const PULL: &str = "https://dev.azure.com/client-a/App%20Project/_git/app/pullrequest/7";
    const ORG: &str = "--org https://dev.azure.com/client-a";

    fn found(command: &str, output: &str) -> Vec<String> {
        let folder = Path::new("/work");
        looked_up(
            command,
            Some(&output.into()),
            folder,
            None,
            &Default::default(),
        )
        .into_iter()
        .map(|found| found.url)
        .collect()
    }

    #[test]
    fn an_id_needs_an_organization_and_a_project() {
        for command in [
            format!("az boards work-item update --id 5 {ORG} -p 'App Project'"),
            "az boards work-item show --id=5 --organization=https://client-a.visualstudio.com/ \
             --project \"App Project\""
                .to_owned(),
        ] {
            assert_eq!(found(&command, ""), [WORK], "{command}");
        }
        assert_eq!(
            found(
                &format!("az repos pr show --id 7 {ORG} -p 'App Project' -r app"),
                ""
            ),
            [PULL]
        );
        for command in [
            "az boards work-item show --id 5".to_owned(),
            format!("az boards work-item show --id 5 {ORG}"),
            format!("az repos pr show --id 7 {ORG} -p app"),
            format!("az boards query --id 5 {ORG} -p app"),
            "az account show".to_owned(),
        ] {
            assert!(found(&command, "").is_empty(), "{command}");
        }
    }

    #[test]
    fn an_id_alone_means_the_folders_origin() {
        let origin =
            artifacts::remote_origin("git@ssh.dev.azure.com:v3/client-a/App%20Project/app");
        let urls = |command: &str| {
            looked_up(
                command,
                None,
                Path::new("/work"),
                origin.as_ref(),
                &Default::default(),
            )
            .into_iter()
            .map(|found| found.url)
            .collect::<Vec<_>>()
        };
        assert_eq!(urls("az boards work-item show --id 5"), [WORK]);
        assert_eq!(urls("az repos pr show --id 7"), [PULL]);
        for command in [
            "cd /tmp && az boards work-item show --id 5",
            "az boards work-item show --id 5 --org https://dev.azure.com/client-b",
        ] {
            assert!(urls(command).is_empty(), "{command}");
        }
        assert!(urls("az repos pr show --id 7 -p other").is_empty());
    }

    #[test]
    fn answers_give_the_page_of_what_they_are_about() {
        let rest = "https://dev.azure.com/client-a/0f0f0f0f-0000-0000-0000-000000000000";
        let work = json!({
            "id": 5,
            "fields": {"System.TeamProject": "App Project",
                       "System.Description": "https://dev.azure.com/client-a/x/_workitems/edit/9"},
            "relations": [{"url": format!("{rest}/_apis/wit/workItems/8")}],
            "url": format!("{rest}/_apis/wit/workItems/5"),
        });
        assert_eq!(
            found("az boards work-item show --id 5", &work.to_string()),
            [WORK]
        );
        let linked = json!({"_links": {"html": {"href": WORK}}});
        assert_eq!(
            found("az boards work-item create --title t", &linked.to_string()),
            [WORK]
        );
        let pull = json!({"pullRequestId": 7, "repository":
            {"webUrl": "https://dev.azure.com/client-a/App%20Project/_git/app"}});
        assert_eq!(
            found("az repos pr create --title t", &pull.to_string()),
            [PULL]
        );
    }

    #[test]
    fn beside_another_command_nothing_printed_counts() {
        let output = format!("see {WORK}\n{PULL}\n");
        for command in ["az repos pr create -o tsv; git push", "cat notes.md"] {
            assert!(found(command, &output).is_empty(), "{command}");
        }
        // Ending the line, it owns the last thing printed and nothing before it.
        assert_eq!(
            found("git push && az repos pr create -o tsv", &output),
            [PULL]
        );
        assert_eq!(found("az repos pr create -o tsv", PULL), [PULL]);
    }

    #[test]
    fn an_answer_too_large_to_parse_gives_nothing() {
        let answer = json!({"url": WORK, "text": "x".repeat(1024 * 1024)});
        assert!(found("az boards work-item show", &answer.to_string()).is_empty());
    }
}
