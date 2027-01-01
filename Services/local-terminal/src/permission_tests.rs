use super::*;
use crate::tests::{receive, send, TestDirectory};

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: app")]
fn a_permission_check_answers_with_the_owner_grant_and_leaves_no_session() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let path = directory.0.join("s");
    let mut server = Server::bind(&path, |_| Ok(()), Shell::for_test())?;
    let mut socket = UnixStream::connect(&path)?;
    socket.set_read_timeout(Some(Duration::from_millis(20)))?;
    send(
        &mut socket,
        PERMISSION_STATUS,
        &[permissions::CHECK, permissions::SCREEN_RECORDING],
    )?;
    // The reply is queued on a later pass, once the worker has answered. A busy Mac can take seconds.
    let mut reply = receive(&mut socket);
    for _ in 0..500 {
        if reply.is_ok() {
            break;
        }
        server.step(20)?;
        reply = receive(&mut socket);
    }
    let (kind, payload) = reply?;
    assert_eq!(kind, PERMISSION_STATUS_REPLY);
    assert_eq!(payload.len(), 2);
    assert_eq!(payload[0], permissions::SCREEN_RECORDING);
    assert!(payload[1] <= permissions::State::NotDetermined as u8);
    assert!(server.sessions.is_empty());
    Ok(())
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: app")]
fn a_malformed_permission_request_ends_the_connection() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let path = directory.0.join("s");
    let mut server = Server::bind(&path, |_| Ok(()), Shell::for_test())?;
    let mut socket = UnixStream::connect(&path)?;
    socket.set_read_timeout(Some(Duration::from_secs(1)))?;
    send(&mut socket, PERMISSION_STATUS, &[permissions::CHECK, 9])?;
    server.step(100)?;
    server.step(100)?;
    assert_eq!(receive(&mut socket)?.0, END);
    Ok(())
}

#[test]
fn permission_requests_are_not_accepted_from_remote_clients() {
    let client = [1; 16];
    assert!(!valid_relay_request(
        PERMISSION_STATUS,
        &[permissions::CHECK, permissions::ACCESSIBILITY],
        &client
    ));
}

#[test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: app")]
fn a_second_permission_request_on_a_pending_connection_is_rejected() -> io::Result<()> {
    let directory = TestDirectory::new()?;
    let path = directory.0.join("s");
    let mut server = Server::bind(&path, |_| Ok(()), Shell::for_test())?;
    let mut socket = UnixStream::connect(&path)?;
    socket.set_read_timeout(Some(Duration::from_secs(1)))?;
    let request = [permissions::CHECK, permissions::ACCESSIBILITY];
    send(&mut socket, PERMISSION_STATUS, &request)?;
    send(&mut socket, PERMISSION_STATUS, &request)?;
    for _ in 0..20 {
        server.step(20)?;
    }
    let first = receive(&mut socket)?.0;
    assert!(first == PERMISSION_STATUS_REPLY || first == END);
    Ok(())
}
