use super::*;
use std::collections::VecDeque;
use std::sync::atomic::AtomicUsize;
use std::sync::Mutex as StdMutex;

fn quick() -> Timing {
    Timing {
        first: Duration::from_millis(2),
        longest: Duration::from_millis(16),
        locked: Duration::from_millis(4),
        refused: Duration::from_millis(400),
        poll: Duration::from_millis(2),
        steady: Duration::from_secs(60),
    }
}

/// Runs the supervisor over the given endings, and says how long all of them took to be tried.
async fn run_through(endings: Vec<Outcome>) -> (usize, Duration) {
    let total = endings.len();
    let endings = StdMutex::new(VecDeque::from(endings));
    let tried = Arc::new(AtomicUsize::new(0));
    let (stop, permission) = watch::channel(true);
    let count = Arc::clone(&tried);
    let started = std::time::Instant::now();
    let link = supervise(
        quick(),
        permission,
        || Fingerprint::default(),
        move || {
            let next = endings.lock().unwrap().pop_front();
            count.fetch_add(1, Ordering::SeqCst);
            async move {
                match next {
                    Some(outcome) => outcome,
                    None => std::future::pending().await,
                }
            }
        },
    );
    let watch = async {
        while tried.load(Ordering::SeqCst) <= total {
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    };
    tokio::select! {
        _ = link => panic!("the link stopped on its own"),
        result = tokio::time::timeout(Duration::from_secs(5), watch) => result.expect("retries stopped"),
    }
    drop(stop);
    (total, started.elapsed())
}

#[tokio::test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
async fn the_link_is_tried_again_after_every_way_it_can_end() {
    let busy = EnrollmentError::Store(rusqlite::Error::SqliteFailure(
        rusqlite::ffi::Error::new(rusqlite::ffi::SQLITE_BUSY),
        None,
    ));
    let endings = [
        Ok(()),
        Err(busy.into()),
        Err(EnrollmentError::RelayDeliveryUnavailable.into()),
        Err(EnrollmentError::InvalidRelayResponse.into()),
        Err(EnrollmentError::Clock.into()),
        Err(EnrollmentError::Io(io::ErrorKind::BrokenPipe.into()).into()),
        Err(EnrollmentError::Io(io::ErrorKind::WouldBlock.into()).into()),
        Err(EnrollmentError::RelayLocationChanged.into()),
    ];
    run_through(endings.into()).await;
}

#[tokio::test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
async fn a_server_the_relay_refuses_waits_long_before_asking_again() {
    assert!(matches!(
        Problem::from(EnrollmentError::RelayDeliveryRejected),
        Problem::Refused
    ));
    let (_, taken) = run_through(vec![Err(Problem::Refused)]).await;
    assert!(taken >= quick().refused, "asked again after {taken:?}");
}

#[tokio::test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
async fn a_change_to_the_enrollment_ends_a_long_wait() {
    let directory = tempfile::tempdir().unwrap();
    let watched = directory.path().to_path_buf();
    let tried = Arc::new(AtomicUsize::new(0));
    let count = Arc::clone(&tried);
    let (stop, permission) = watch::channel(true);
    let link = supervise(
        Timing {
            refused: Duration::from_secs(600),
            ..quick()
        },
        permission,
        move || fingerprint(&watched),
        move || {
            count.fetch_add(1, Ordering::SeqCst);
            async { Err(Problem::Refused) }
        },
    );
    let enroll = async {
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(tried.load(Ordering::SeqCst), 1);
        std::fs::write(directory.path().join("relay-access.sqlite3"), b"setting").unwrap();
        while tried.load(Ordering::SeqCst) < 2 {
            tokio::time::sleep(Duration::from_millis(1)).await;
        }
    };
    tokio::select! {
        _ = link => panic!("the link stopped on its own"),
        result = tokio::time::timeout(Duration::from_secs(5), enroll) => result.expect("no retry"),
    }
    drop(stop);
}

#[tokio::test]
#[cfg_attr(not(feature = "offline-tests"), ignore = "offline: relay")]
async fn shutdown_ends_the_wait_at_once() {
    let (stop, permission) = watch::channel(true);
    let link = supervise(
        Timing {
            refused: Duration::from_secs(600),
            ..quick()
        },
        permission,
        || Fingerprint::default(),
        || async { Err(Problem::Refused) },
    );
    let stopper = async {
        tokio::time::sleep(Duration::from_millis(20)).await;
        stop.send(false).unwrap();
        std::future::pending::<()>().await
    };
    tokio::select! {
        _ = link => {}
        _ = stopper => {}
        _ = tokio::time::sleep(Duration::from_secs(5)) => panic!("the link did not stop"),
    }
}

fn header_of(frame: &[u8]) -> Option<(Generation, bool, Option<u32>, usize)> {
    carrier_header(frame).map(|c| (c.generation, c.starts, c.sequence, c.header))
}

fn lane(pump: JoinHandle<io::Result<()>>) -> (Lane, Arc<AtomicBool>) {
    let authorized = Arc::new(AtomicBool::new(true));
    let (input, _) = mpsc::unbounded_channel();
    let lane = Lane {
        input,
        waiting: Arc::new(AtomicUsize::new(0)),
        pump,
        authorized: authorized.clone(),
        pin: [0; 32],
        next_seq: 0,
    };
    (lane, authorized)
}

#[tokio::test]
async fn each_generation_of_a_device_is_its_own_lane_up_to_the_limits() {
    // Mirrors the UUID byte order and start flag used by the Swift carrier.
    let generation: Generation = std::array::from_fn(|index| index as u8);
    let mut client_hello = Vec::from([1]);
    client_hello.extend_from_slice(&generation);
    client_hello.extend_from_slice(&[0x16, 0x03, 0x01]);
    assert_eq!(header_of(&client_hello), Some((generation, true, None, CARRIER_HEADER)));
    assert_eq!(header_of(&client_hello[..CARRIER_HEADER]), None);

    let peer = [1; 32];
    let mut lanes = BTreeMap::new();
    let (first, authorized) = lane(tokio::spawn(std::future::pending()));
    lanes.insert((peer, [0; 16]), first);
    let route = |lanes: &_, generation, starts| carrier_route(lanes, peer, generation, starts);
    assert_eq!(route(&lanes, [0; 16], true), CarrierRoute::Ignore);
    assert_eq!(route(&lanes, [0; 16], false), CarrierRoute::Continue);
    assert_eq!(route(&lanes, generation, false), CarrierRoute::Gone);
    let notice = gone_notice(generation);
    assert_eq!(notice.len(), CARRIER_HEADER);
    assert_eq!((notice[0], &notice[1..]), (0, &generation[..]));
    // A second lane opens beside the first, which stays.
    assert_eq!(route(&lanes, generation, true), CarrierRoute::Start);

    for index in 1..MAX_PEER_LANES as u8 {
        lanes.insert((peer, [index; 16]), lane(tokio::spawn(std::future::pending())).0);
    }
    // Past the limit a few are opened to be refused, and then none.
    assert_eq!(route(&lanes, [200; 16], true), CarrierRoute::Refuse);
    for index in 0..REFUSAL_LANES as u8 {
        lanes.insert((peer, [100 + index; 16]), lane(tokio::spawn(std::future::pending())).0);
    }
    assert_eq!(route(&lanes, [200; 16], true), CarrierRoute::Ignore);
    lanes.retain(|(_, generation), _| generation[0] < 100);
    assert_eq!(
        carrier_route(&lanes, [2; 32], [200; 16], true),
        CarrierRoute::Start
    );
    for other in 2..=4_u8 {
        for index in 0..MAX_PEER_LANES as u8 {
            lanes.insert(([other; 32], [index; 16]), lane(tokio::spawn(std::future::pending())).0);
        }
    }
    assert_eq!(lanes.len(), MAX_RELAY_LANES);
    assert_eq!(
        carrier_route(&lanes, [9; 32], [200; 16], true),
        CarrierRoute::Refuse
    );
    drop(lanes);
    assert!(!authorized.load(Ordering::Acquire));
}

#[tokio::test]
async fn numbered_chunks_are_taken_once_and_in_order() {
    let mut frame = Vec::from([2]);
    frame.extend_from_slice(&[7; 16]);
    frame.extend_from_slice(&258_u32.to_be_bytes());
    assert_eq!(header_of(&frame), None, "a number with no chunk is not a frame");
    frame.push(0xaa);
    assert_eq!(header_of(&frame), Some(([7; 16], false, Some(258), NUMBERED_HEADER)));
    frame.resize(NUMBERED_HEADER + MAX_CHUNK, 0);
    assert!(header_of(&frame).is_some());
    frame.push(0);
    assert_eq!(header_of(&frame), None);

    let (mut lane, _) = lane(tokio::spawn(std::future::pending()));
    assert!(!lane.takes(Some(1)), "ahead of its turn");
    assert!(lane.takes(Some(0)));
    assert!(!lane.takes(Some(0)), "a repeat");
    assert!(lane.takes(None), "unnumbered chunks are unaffected");
    // A whole batch sent again after its second chunk was deferred.
    assert!([0, 1, 2].map(|number| lane.takes(Some(number))) == [false, true, true]);
}

/// A client with ten downloads on one lane sends its credit in bursts, faster than the lane is
/// read. Closing the lane for that cut the end off every download.
#[tokio::test]
async fn a_burst_of_small_chunks_waits_for_its_lane_instead_of_closing_it() {
    let (mut lane, _) = lane(tokio::spawn(std::future::pending()));
    let (input, mut unread) = mpsc::unbounded_channel();
    lane.input = input;
    for number in 0..1_000_u32 {
        assert!(lane.push(number.to_be_bytes().to_vec()), "chunk {number} closed the lane");
    }
    for number in 0..1_000_u32 {
        assert_eq!(unread.try_recv().ok(), Some(number.to_be_bytes().to_vec()));
    }
}

#[tokio::test]
async fn a_lane_that_is_never_read_is_still_given_up() {
    let (mut lane, _) = lane(tokio::spawn(std::future::pending()));
    let (input, _unread) = mpsc::unbounded_channel();
    lane.input = input;
    let taken = std::iter::repeat_with(|| vec![0; MAX_CHUNK])
        .take(2 * LANE_BACKLOG / MAX_CHUNK)
        .take_while(|chunk| lane.push(chunk.clone()))
        .count();
    assert_eq!(taken, LANE_BACKLOG / (MAX_CHUNK + CHUNK_COST));
}
