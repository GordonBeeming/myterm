//! Privacy grants as the session owner sees them.
//!
//! macOS attributes a shell's privacy requests to the signed bundle that launched the server,
//! not to the MyTerm app a person clicks in. Answering from this process (and requesting from
//! it or its children) is the only way to report what a shell will actually get.

use std::io;
use std::process::{Child, Command, Stdio};
use std::sync::{mpsc, Mutex};
use std::time::{Duration, Instant};

pub(crate) const ACCESSIBILITY: u8 = 1;
pub(crate) const SCREEN_RECORDING: u8 = 2;
pub(crate) const AUTOMATION: u8 = 3;

pub(crate) const CHECK: u8 = 0;
pub(crate) const REQUEST: u8 = 1;

/// Wire values of a permission state. They are part of the app-to-server protocol.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum State {
    Unknown = 0,
    Granted = 1,
    /// Off, but macOS does not say whether it was never asked or turned down.
    NotGranted = 2,
    Denied = 3,
    NotDetermined = 4,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct Request {
    pub(crate) request: bool,
    pub(crate) permission: u8,
}

impl Request {
    /// A request frame is `[action, permission]`. Anything else is a protocol error.
    pub(crate) fn parse(payload: &[u8]) -> io::Result<Self> {
        let invalid = || io::Error::other("Invalid permission request");
        let [action, permission] = *payload else {
            return Err(invalid());
        };
        if !matches!(permission, ACCESSIBILITY | SCREEN_RECORDING | AUTOMATION) {
            return Err(invalid());
        }
        match action {
            CHECK => Ok(Self {
                request: false,
                permission,
            }),
            REQUEST => Ok(Self {
                request: true,
                permission,
            }),
            _ => Err(invalid()),
        }
    }
}

/// The reply frame is `[permission, state]`.
pub(crate) fn reply(permission: u8, state: State) -> [u8; 2] {
    [permission, state as u8]
}

fn flag(permission: u8) -> Option<&'static str> {
    match permission {
        ACCESSIBILITY => Some("accessibility"),
        SCREEN_RECORDING => Some("screen-recording"),
        AUTOMATION => Some("automation"),
        _ => None,
    }
}

fn permission_for(name: &str) -> Option<u8> {
    [ACCESSIBILITY, SCREEN_RECORDING, AUTOMATION]
        .into_iter()
        .find(|permission| flag(*permission) == Some(name))
}

/// Permissions with work in flight. One slot per permission bounds the threads and child
/// processes a client can cause, however often it asks.
struct Slots(Mutex<u8>);

struct Slot<'a> {
    slots: &'a Slots,
    bit: u8,
}

impl Slots {
    const fn new() -> Self {
        Self(Mutex::new(0))
    }

    fn claim(&self, permission: u8) -> Option<Slot<'_>> {
        let bit = 1 << permission;
        let mut held = self.0.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
        if *held & bit != 0 {
            return None;
        }
        *held |= bit;
        Some(Slot { slots: self, bit })
    }
}

impl Drop for Slot<'_> {
    fn drop(&mut self) {
        let mut held = self
            .slots
            .0
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        *held &= !self.bit;
    }
}

static CHECKS: Slots = Slots::new();
static REQUESTS: Slots = Slots::new();

/// How long a status check may take before it reports `Unknown`.
const CHECK_DEADLINE: Duration = Duration::from_millis(750);

/// A status check running off the owner's event loop. The loop starts it, keeps servicing
/// terminals, and asks `poll` on each pass until the worker answers or the deadline passes.
/// A check still running when asked again, or one that misses the deadline, reports `Unknown`.
pub(crate) struct PendingCheck {
    permission: u8,
    deadline: Instant,
    answer: Option<mpsc::Receiver<State>>,
}

impl PendingCheck {
    pub(crate) fn start(request: Request) -> io::Result<Self> {
        // The Accessibility prompt is asynchronous. Submit it from the long-lived owner
        // before replying so Settings cannot race a helper that has yet to start.
        // Blocking prompts still need a separate process until the user answers.
        if request.request && request.permission == ACCESSIBILITY {
            return Ok(Self::accessibility_request(platform::prompt_accessibility));
        }
        if request.request {
            begin_request(request.permission)?;
        }
        Ok(Self::start_with(&CHECKS, request.permission, CHECK_DEADLINE, platform::check))
    }

    fn accessibility_request(prompt: impl FnOnce() -> State + Send + 'static) -> Self {
        // A refresh may already hold CHECKS. Give an explicit click its own slot
        // and time to contact the system prompt service.
        Self::start_with(&REQUESTS, ACCESSIBILITY, Duration::from_secs(2), move |_| prompt())
    }

    fn start_with(
        slots: &'static Slots,
        permission: u8,
        deadline: Duration,
        read: impl FnOnce(u8) -> State + Send + 'static,
    ) -> Self {
        let mut pending = Self {
            permission,
            deadline: Instant::now() + deadline,
            answer: None,
        };
        let Some(slot) = slots.claim(permission) else {
            return pending;
        };
        let (reply, answer) = mpsc::channel();
        let worker = std::thread::Builder::new()
            .name("permission-check".into())
            .spawn(move || {
                let _slot = slot;
                let _ = reply.send(read(permission));
            });
        match worker {
            Ok(_) => pending.answer = Some(answer),
            Err(error) => log_error!("Could not start the permission check: {error}"),
        }
        pending
    }

    pub(crate) fn permission(&self) -> u8 {
        self.permission
    }

    /// The answer once it is known, `None` while the worker may still reply in time.
    pub(crate) fn poll(&mut self) -> Option<State> {
        let Some(answer) = &self.answer else {
            return Some(State::Unknown);
        };
        match answer.try_recv() {
            Ok(state) => Some(state),
            Err(mpsc::TryRecvError::Disconnected) => Some(State::Unknown),
            Err(mpsc::TryRecvError::Empty) => {
                (Instant::now() >= self.deadline).then_some(State::Unknown)
            }
        }
    }
}

/// Ask macOS to prompt for a permission from a child of this process.
///
/// The Automation prompt blocks until the person answers, and the owner's event loop must keep
/// serving terminals meanwhile. A child inherits the same responsible process, so macOS shows
/// the same bundle identity a shell would get. A request already waiting on the person is not
/// repeated.
fn begin_request(permission: u8) -> io::Result<()> {
    let name = flag(permission).ok_or_else(|| io::Error::other("Invalid permission request"))?;
    begin_request_with(permission, || {
        Command::new(std::env::current_exe()?)
            .arg("--permission-request")
            .arg(name)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
    })
}

/// The waiter thread starts before the child, so a failure to create the thread leaves no child
/// to track and a failure to start the child leaves no thread waiting: either way the slot is
/// released and the caller gets the error instead of a panic on the owner's event loop.
fn begin_request_with(
    permission: u8,
    spawn_child: impl FnOnce() -> io::Result<Child>,
) -> io::Result<()> {
    let Some(slot) = REQUESTS.claim(permission) else {
        return Ok(());
    };
    let (send, receive) = mpsc::channel::<Child>();
    // Reap the child when the person answers; the owner never joins it.
    std::thread::Builder::new()
        .name("permission-request".into())
        .spawn(move || {
            let _slot = slot;
            // A closed channel means the child never started.
            let Ok(mut child) = receive.recv() else {
                return;
            };
            if let Err(error) = child.wait() {
                log_error!("Could not wait for the permission request: {error}");
            }
        })?;
    let child = spawn_child()?;
    if let Err(mpsc::SendError(mut orphan)) = send.send(child) {
        // The waiter is gone, so nothing would reap the child.
        let _ = orphan.kill();
        let _ = orphan.wait();
        return Err(io::Error::other("The permission request waiter stopped"));
    }
    Ok(())
}

/// Entry point of the `--permission-request <name>` child.
pub(crate) fn run_request(name: &str) -> io::Result<()> {
    let permission =
        permission_for(name).ok_or_else(|| io::Error::other("Invalid permission request"))?;
    platform::request(permission);
    Ok(())
}

#[cfg(target_os = "macos")]
mod platform {
    use super::{State, ACCESSIBILITY, AUTOMATION, SCREEN_RECORDING};
    use std::ffi::c_void;
    use std::ptr;

    type CFTypeRef = *const c_void;

    #[repr(C)]
    struct AEDesc {
        descriptor_type: u32,
        data_handle: *mut c_void,
    }

    const TYPE_APPLICATION_BUNDLE_ID: u32 = u32::from_be_bytes(*b"bund");
    const CORE_EVENT_CLASS: u32 = u32::from_be_bytes(*b"aevt");
    const EVENT_GET_DATA: u32 = u32::from_be_bytes(*b"getd");
    const SYSTEM_EVENTS: &[u8] = b"com.apple.systemevents";

    const NO_ERR: i32 = 0;
    const ERR_AE_EVENT_NOT_PERMITTED: i32 = -1743;
    const ERR_AE_EVENT_WOULD_REQUIRE_USER_CONSENT: i32 = -1744;

    #[link(name = "ApplicationServices", kind = "framework")]
    #[link(name = "CoreServices", kind = "framework")]
    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        static kAXTrustedCheckOptionPrompt: CFTypeRef;
        fn AXIsProcessTrusted() -> u8;
        fn AXIsProcessTrustedWithOptions(options: CFTypeRef) -> u8;
        fn CGPreflightScreenCaptureAccess() -> bool;
        fn CGRequestScreenCaptureAccess() -> bool;
        fn AECreateDesc(
            descriptor_type: u32,
            data: *const c_void,
            size: isize,
            result: *mut AEDesc,
        ) -> i16;
        fn AEDisposeDesc(descriptor: *mut AEDesc) -> i16;
        fn AEDeterminePermissionToAutomateTarget(
            target: *const AEDesc,
            event_class: u32,
            event_id: u32,
            ask_user_if_needed: u8,
        ) -> i32;
    }

    // authentication.rs declares the same functions with typed callback tables. Both are plain
    // pointers at the C ABI, so the clash is only in Rust's view of the types.
    #[allow(clashing_extern_declarations)]
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFBooleanTrue: CFTypeRef;
        static kCFTypeDictionaryKeyCallBacks: u8;
        static kCFTypeDictionaryValueCallBacks: u8;
        fn CFDictionaryCreate(
            allocator: CFTypeRef,
            keys: *const CFTypeRef,
            values: *const CFTypeRef,
            count: isize,
            key_callbacks: *const u8,
            value_callbacks: *const u8,
        ) -> CFTypeRef;
        fn CFRelease(value: CFTypeRef);
    }

    pub(super) fn check(permission: u8) -> State {
        match permission {
            // SAFETY: These calls take no arguments and only read the caller's own grant.
            ACCESSIBILITY => boolean(unsafe { AXIsProcessTrusted() } != 0),
            SCREEN_RECORDING => boolean(unsafe { CGPreflightScreenCaptureAccess() }),
            AUTOMATION => automation(false),
            _ => State::Unknown,
        }
    }

    pub(super) fn request(permission: u8) {
        match permission {
            ACCESSIBILITY => {
                prompt_accessibility();
            }
            SCREEN_RECORDING => {
                // SAFETY: No arguments; macOS shows its own prompt.
                let _ = unsafe { CGRequestScreenCaptureAccess() };
            }
            AUTOMATION => {
                let _ = automation(true);
            }
            _ => {}
        }
    }

    fn boolean(granted: bool) -> State {
        if granted {
            State::Granted
        } else {
            State::NotGranted
        }
    }

    pub(super) fn prompt_accessibility() -> State {
        // SAFETY: The key and value are immortal CoreFoundation constants and the standard type
        // callbacks retain them, so the dictionary stays valid until it is released below.
        unsafe {
            let keys = [kAXTrustedCheckOptionPrompt];
            let values = [kCFBooleanTrue];
            let options = CFDictionaryCreate(
                ptr::null(),
                keys.as_ptr(),
                values.as_ptr(),
                1,
                &kCFTypeDictionaryKeyCallBacks,
                &kCFTypeDictionaryValueCallBacks,
            );
            if options.is_null() {
                return State::Unknown;
            }
            let trusted = AXIsProcessTrustedWithOptions(options);
            CFRelease(options);
            boolean(trusted != 0)
        }
    }

    /// Asking blocks until the person answers, so only the request child passes `ask`.
    fn automation(ask: bool) -> State {
        let mut target = AEDesc {
            descriptor_type: 0,
            data_handle: ptr::null_mut(),
        };
        // SAFETY: `SYSTEM_EVENTS` outlives the call, and `target` is disposed on every path
        // that created it.
        let created = unsafe {
            AECreateDesc(
                TYPE_APPLICATION_BUNDLE_ID,
                SYSTEM_EVENTS.as_ptr().cast(),
                SYSTEM_EVENTS.len() as isize,
                &mut target,
            )
        };
        if created != 0 {
            return State::Unknown;
        }
        // SAFETY: `target` is a descriptor created above.
        let status = unsafe {
            AEDeterminePermissionToAutomateTarget(
                &target,
                CORE_EVENT_CLASS,
                EVENT_GET_DATA,
                u8::from(ask),
            )
        };
        // SAFETY: Balances the successful `AECreateDesc`.
        unsafe { AEDisposeDesc(&mut target) };
        automation_state(status)
    }

    pub(super) fn automation_state(status: i32) -> State {
        match status {
            NO_ERR => State::Granted,
            ERR_AE_EVENT_NOT_PERMITTED => State::Denied,
            ERR_AE_EVENT_WOULD_REQUIRE_USER_CONSENT => State::NotDetermined,
            // System Events is not running, so macOS cannot say.
            _ => State::Unknown,
        }
    }
}

#[cfg(not(target_os = "macos"))]
mod platform {
    use super::State;

    pub(super) fn check(_: u8) -> State {
        State::Unknown
    }

    pub(super) fn prompt_accessibility() -> State {
        State::Unknown
    }

    pub(super) fn request(_: u8) {}
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_check_and_request_frames() {
        assert_eq!(
            Request::parse(&[CHECK, ACCESSIBILITY]).unwrap(),
            Request {
                request: false,
                permission: ACCESSIBILITY
            }
        );
        assert_eq!(
            Request::parse(&[REQUEST, AUTOMATION]).unwrap(),
            Request {
                request: true,
                permission: AUTOMATION
            }
        );
    }

    #[test]
    fn rejects_malformed_frames() {
        for payload in [
            &[][..],
            &[CHECK][..],
            &[CHECK, 0][..],
            &[CHECK, 4][..],
            &[2, ACCESSIBILITY][..],
            &[CHECK, ACCESSIBILITY, 0][..],
        ] {
            assert!(Request::parse(payload).is_err(), "{payload:?}");
        }
    }

    #[test]
    fn replies_carry_the_permission_and_stable_state_value() {
        assert_eq!(reply(SCREEN_RECORDING, State::Granted), [2, 1]);
        assert_eq!(reply(AUTOMATION, State::NotDetermined), [3, 4]);
        assert_eq!(reply(ACCESSIBILITY, State::Unknown), [1, 0]);
    }

    #[test]
    fn request_names_round_trip() {
        for permission in [ACCESSIBILITY, SCREEN_RECORDING, AUTOMATION] {
            assert_eq!(permission_for(flag(permission).unwrap()), Some(permission));
        }
        assert_eq!(permission_for("camera"), None);
    }

    #[test]
    fn a_permission_holds_one_slot_until_its_work_ends() {
        let slots = Slots::new();
        let first = slots.claim(AUTOMATION).expect("first claim");
        assert!(slots.claim(AUTOMATION).is_none());
        assert!(slots.claim(ACCESSIBILITY).is_some());
        drop(first);
        assert!(slots.claim(AUTOMATION).is_some());
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: app")]
    fn a_stalled_check_never_blocks_the_caller_and_reports_unknown_at_the_deadline() {
        let (release, wait) = mpsc::channel::<()>();
        let started = Instant::now();
        let mut pending = PendingCheck::start_with(&CHECKS, SCREEN_RECORDING, Duration::from_millis(80), move |_| {
            let _ = wait.recv();
            State::Granted
        });
        assert!(started.elapsed() < Duration::from_millis(60), "starting must not wait");
        assert_eq!(pending.poll(), None);
        std::thread::sleep(Duration::from_millis(100));
        assert_eq!(pending.poll(), Some(State::Unknown));
        // The stalled worker still holds the slot, so a second check starts no further thread.
        let mut second = PendingCheck::start_with(&CHECKS, SCREEN_RECORDING, Duration::from_secs(1), |_| State::Granted);
        assert_eq!(second.poll(), Some(State::Unknown));
        drop(release);
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: app")]
    fn a_check_that_answers_in_time_reports_its_state() {
        let mut pending = PendingCheck::start_with(&CHECKS, AUTOMATION, Duration::from_secs(2), |_| State::Denied);
        let deadline = Instant::now() + Duration::from_secs(2);
        let state = loop {
            if let Some(state) = pending.poll() {
                break state;
            }
            assert!(Instant::now() < deadline);
            std::thread::sleep(Duration::from_millis(5));
        };
        assert_eq!(state, State::Denied);
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: app")]
    fn a_refresh_cannot_suppress_an_accessibility_request() {
        let _refresh = CHECKS.claim(ACCESSIBILITY).unwrap();
        let pending = PendingCheck::accessibility_request(|| State::NotGranted);
        let answer = pending.answer.expect("the prompt must have its own slot");
        assert_eq!(answer.recv_timeout(Duration::from_secs(2)), Ok(State::NotGranted));
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: app")]
    fn a_child_that_cannot_start_leaves_no_waiter_and_releases_the_slot() {
        let error = begin_request_with(SCREEN_RECORDING, || Err(io::Error::other("no child")))
            .expect_err("the failure is reported");
        assert_eq!(error.to_string(), "no child");
        // The waiter sees the closed channel and drops its slot.
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            if let Some(slot) = REQUESTS.claim(SCREEN_RECORDING) {
                drop(slot);
                break;
            }
            assert!(Instant::now() < deadline, "the slot was never released");
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    #[test]
    #[cfg_attr(not(feature = "offline-tests"), ignore = "offline: app")]
    fn a_started_child_is_reaped_and_its_slot_released() {
        begin_request_with(AUTOMATION, || Command::new("/usr/bin/true").spawn()).unwrap();
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            if let Some(slot) = REQUESTS.claim(AUTOMATION) {
                drop(slot);
                break;
            }
            assert!(Instant::now() < deadline, "the slot was never released");
            std::thread::sleep(Duration::from_millis(5));
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn automation_statuses_map_to_states() {
        assert_eq!(platform::automation_state(0), State::Granted);
        assert_eq!(platform::automation_state(-1743), State::Denied);
        assert_eq!(platform::automation_state(-1744), State::NotDetermined);
        assert_eq!(platform::automation_state(-600), State::Unknown);
    }
}
