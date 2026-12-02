use super::{Error, Result};

/// A local timestamp that can be compared across helper processes in the same OS boot.
pub(super) struct LeaseClock {
    pub(super) boot_id: String,
    pub(super) elapsed_ms: u64,
}

impl LeaseClock {
    #[cfg(target_os = "macos")]
    pub(super) fn current() -> Result<Self> {
        use std::ffi::CStr;
        use std::ptr;

        let mut uuid = [0_u8; 37];
        let mut length = uuid.len();
        // The kernel writes at most length bytes into uuid and reports the length used.
        let status = unsafe {
            libc::sysctlbyname(
                c"kern.bootsessionuuid".as_ptr(),
                uuid.as_mut_ptr().cast(),
                &mut length,
                ptr::null_mut(),
                0,
            )
        };
        if status != 0 || length != uuid.len() {
            return Err(Error::Clock);
        }
        let boot_id = CStr::from_bytes_with_nul(&uuid)
            .ok()
            .and_then(|id| id.to_str().ok())
            .ok_or(Error::Clock)?;
        if !boot_id
            .bytes()
            .enumerate()
            .all(|(index, byte)| match index {
                8 | 13 | 18 | 23 => byte == b'-',
                _ => byte.is_ascii_hexdigit(),
            })
        {
            return Err(Error::Clock);
        }

        let mut sample = libc::timespec {
            tv_sec: 0,
            tv_nsec: 0,
        };
        // On macOS this clock is equivalent to mach_continuous_time and advances through sleep.
        if unsafe { libc::clock_gettime(libc::CLOCK_MONOTONIC_RAW, &mut sample) } != 0
            || !(0..1_000_000_000).contains(&sample.tv_nsec)
        {
            return Err(Error::Clock);
        }
        let elapsed_ms = u64::try_from(sample.tv_sec)
            .ok()
            .and_then(|seconds| seconds.checked_mul(1_000))
            .and_then(|milliseconds| milliseconds.checked_add(sample.tv_nsec as u64 / 1_000_000))
            .ok_or(Error::Clock)?;
        Ok(Self {
            boot_id: boot_id.to_ascii_lowercase(),
            elapsed_ms,
        })
    }

    #[cfg(not(target_os = "macos"))]
    pub(super) fn current() -> Result<Self> {
        Err(Error::Clock)
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::*;

    #[test]
    fn samples_use_the_same_boot_and_advance_monotonically() {
        let first = LeaseClock::current().unwrap();
        let second = LeaseClock::current().unwrap();
        assert_eq!(first.boot_id.len(), 36);
        assert_eq!(first.boot_id, second.boot_id);
        assert!(second.elapsed_ms >= first.elapsed_ms);
    }
}
