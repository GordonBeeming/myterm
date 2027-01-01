//! The devices and servers on the account, and removing one.

use super::enroll::{random_bytes, Server};
use super::{lock, Failure, Record, Result};
use crate::enrollment::{
    Authority, ManagementRequest, MembershipEvent, MembershipOperation, Signed, SigningIdentity,
};
use std::path::Path;

pub(super) struct Member {
    pub(super) identity: SigningIdentity,
    pub(super) id: String,
    pub(super) server_name: Option<String>,
}

/// Everyone admitted and not since removed, from the authority's history.
pub(super) fn members(authority: &Authority) -> Result<Vec<Member>> {
    let mut members: Vec<Member> = Vec::new();
    let mut sequence = 0;
    loop {
        let page = authority.events_after(sequence)?;
        let Some(last) = page.last() else {
            return Ok(members);
        };
        sequence = last.read::<MembershipEvent>()?.sequence;
        for signed in page {
            let (identity, server_name) = match signed.read::<MembershipEvent>()?.change {
                MembershipOperation::Admit(admission) => {
                    (admission.request.server, Some(admission.request.name))
                }
                MembershipOperation::AdmitClient(admission) => (admission.client, None),
                MembershipOperation::RemoveIdentity(identity) => {
                    members.retain(|member| member.identity != identity);
                    continue;
                }
                _ => continue,
            };
            members.retain(|member| member.identity != identity);
            members.push(Member { id: identity.id()?, identity, server_name });
        }
    }
}

pub(super) fn list(account: &Path) -> Result<serde_json::Value> {
    let record = Record::load(account)?;
    let (authority, _) = record.authority()?;
    let own = super::enroll::ready_endpoint(&record)?;
    let mut names = authority.client_names()?;
    let devices: Vec<_> = members(&authority)?
        .into_iter()
        .map(|member| {
            let kind = if member.server_name.is_some() { "server" } else { "client" };
            let current = own.as_deref() == Some(member.id.as_str());
            let name = member
                .server_name
                .or_else(|| names.remove(&member.id))
                .unwrap_or_else(|| format!("Device {}", &member.id[..8]));
            let mut device = serde_json::json!({
                "id": member.id, "name": name, "kind": kind, "current": current,
                "signingKey": member.identity,
            });
            // Only this machine's own is known here; each server says its own in the layout.
            if current {
                device["platform"] = super::layout::platform_name().into();
            }
            device
        })
        .collect();
    Ok(serde_json::json!({ "devices": devices }))
}

pub(super) fn remove(account: &Path, endpoint: &str) -> Result<serde_json::Value> {
    let _lock = lock(account)?;
    let mut server = Server::open(account)?;
    if endpoint == server.enrollment.server.id()? {
        return Err(Failure::new("A server cannot remove itself."));
    }
    // A repeat of an interrupted removal finds the member gone and finishes the rest.
    match members(&server.authority)?.into_iter().find(|member| member.id == endpoint) {
        Some(member) => {
            super::notify::owe_rotation(account, endpoint)?;
            let request = Signed::sign(
                &server.founder,
                &ManagementRequest {
                    account: server.record.anchor.clone(),
                    operation: hex::encode(random_bytes::<16>()),
                    actor: SigningIdentity::from_key(&server.founder),
                    change: MembershipOperation::RemoveIdentity(member.identity),
                },
            )?;
            server.authority.manage(&request)?;
        }
        None if was_removed(&server.authority, endpoint)? => {}
        None => return Err(Failure::new("No device with that identifier is on this account.")),
    }
    server.publish_membership()?;
    server.sync_local_membership()?;
    let key = super::notify::rotate_layout_key(account)?;
    super::notify::tell_other_servers(account, &server);
    Ok(serde_json::json!({ "removed": endpoint, "layoutKeyGeneration": key.generation }))
}

/// Servers that were removed and not admitted again.
pub(super) fn removed(authority: &Authority) -> Result<Vec<String>> {
    let admitted: Vec<String> = members(authority)?.into_iter().map(|member| member.id).collect();
    let mut removed = Vec::new();
    let mut sequence = 0;
    loop {
        let page = authority.events_after(sequence)?;
        let Some(last) = page.last() else {
            return Ok(removed);
        };
        sequence = last.read::<MembershipEvent>()?.sequence;
        for signed in page {
            if let MembershipOperation::RemoveIdentity(identity) =
                signed.read::<MembershipEvent>()?.change
            {
                let id = identity.id()?;
                if !admitted.contains(&id) {
                    removed.push(id);
                }
            }
        }
    }
}

fn was_removed(authority: &Authority, endpoint: &str) -> Result<bool> {
    let mut sequence = 0;
    loop {
        let page = authority.events_after(sequence)?;
        let Some(last) = page.last() else {
            return Ok(false);
        };
        sequence = last.read::<MembershipEvent>()?.sequence;
        for signed in page {
            if let MembershipOperation::RemoveIdentity(identity) =
                signed.read::<MembershipEvent>()?.change
            {
                if identity.id()? == endpoint {
                    return Ok(true);
                }
            }
        }
    }
}
