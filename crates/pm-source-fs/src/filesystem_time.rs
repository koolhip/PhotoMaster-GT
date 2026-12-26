//! Canonical photo-file modification times, including dates before 1970.
use std::time::{SystemTime, UNIX_EPOCH};

pub fn system_time_to_ns(time: SystemTime) -> Result<i128, String> {
    match time.duration_since(UNIX_EPOCH) {
        Ok(duration) => i128::try_from(duration.as_nanos())
            .map_err(|_| "filesystem modification time out of range".into()),
        Err(before) => i128::try_from(before.duration().as_nanos())
            .map(|nanos| -nanos)
            .map_err(|_| "filesystem modification time out of range".into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;
    #[test]
    fn signed_nanoseconds_preserve_pre_epoch_dates() {
        assert_eq!(system_time_to_ns(UNIX_EPOCH).unwrap(), 0);
        assert_eq!(
            system_time_to_ns(UNIX_EPOCH - Duration::from_nanos(1)).unwrap(),
            -1
        );
        assert_eq!(
            system_time_to_ns(UNIX_EPOCH + Duration::from_nanos(1)).unwrap(),
            1
        );
        assert_eq!(
            system_time_to_ns(UNIX_EPOCH - Duration::from_secs(315619200)).unwrap(),
            -315619200000000000
        );
    }
}
