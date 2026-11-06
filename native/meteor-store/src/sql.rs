//! Conversions between SQLite values and the Matrix types rows hold.

use ruma::{MilliSecondsSinceUnixEpoch, UInt, serde::Raw};
use rusqlite::types::{FromSql, FromSqlError, FromSqlResult, ValueRef};
use serde_json::value::RawValue;
use std::error::Error;

/// A text column parsed into `T`, typically a Matrix identifier. A value that
/// doesn't parse fails the read as [`crate::StoreError::Decode`].
pub(crate) struct Parsed<T>(pub(crate) T);

impl<T> FromSql for Parsed<T>
where
    T: TryFrom<String>,
    T::Error: Error + Send + Sync + 'static,
{
    fn column_result(value: ValueRef<'_>) -> FromSqlResult<Self> {
        let text = value.as_str()?.to_owned();
        T::try_from(text)
            .map(Self)
            .map_err(|error| FromSqlError::Other(Box::new(error)))
    }
}

/// A blob column holding the JSON of a Matrix event or similar.
pub(crate) struct Json<T>(pub(crate) Raw<T>);

impl<T> FromSql for Json<T> {
    fn column_result(value: ValueRef<'_>) -> FromSqlResult<Self> {
        serde_json::from_slice::<Box<RawValue>>(value.as_blob()?)
            .map(|json| Self(Raw::from_json(json)))
            .map_err(|error| FromSqlError::Other(Box::new(error)))
    }
}

/// The bytes a [`Raw`] is stored as.
pub(crate) fn json_bytes<T>(raw: &Raw<T>) -> &[u8] {
    raw.json().get().as_bytes()
}

/// Defines an enum persisted as an integer. The numbers are on disk, so a
/// variant keeps its number for good.
macro_rules! stored_enum {
    (
        $(#[$attributes:meta])*
        pub enum $name:ident {
            $($(#[$variant_attributes:meta])* $variant:ident = $code:literal,)+
        }
    ) => {
        $(#[$attributes])*
        #[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
        pub enum $name {
            $($(#[$variant_attributes])* $variant = $code,)+
        }

        impl rusqlite::ToSql for $name {
            fn to_sql(&self) -> rusqlite::Result<rusqlite::types::ToSqlOutput<'_>> {
                Ok((*self as i64).into())
            }
        }

        impl rusqlite::types::FromSql for $name {
            fn column_result(
                value: rusqlite::types::ValueRef<'_>,
            ) -> rusqlite::types::FromSqlResult<Self> {
                match value.as_i64()? {
                    $($code => Ok(Self::$variant),)+
                    other => Err(rusqlite::types::FromSqlError::OutOfRange(other)),
                }
            }
        }
    };
}
pub(crate) use stored_enum;

/// A non-negative integer column. SQLite integers are signed, so a value
/// beyond `i64::MAX` is stored as that; no count here gets near it.
pub(crate) struct Count(pub(crate) u64);

impl FromSql for Count {
    fn column_result(value: ValueRef<'_>) -> FromSqlResult<Self> {
        let stored = value.as_i64()?;
        u64::try_from(stored)
            .map(Self)
            .map_err(|_| FromSqlError::OutOfRange(stored))
    }
}

pub(crate) fn stored_count(count: u64) -> i64 {
    i64::try_from(count).unwrap_or(i64::MAX)
}

/// A column of milliseconds since the epoch.
pub(crate) struct Timestamp(pub(crate) MilliSecondsSinceUnixEpoch);

impl FromSql for Timestamp {
    fn column_result(value: ValueRef<'_>) -> FromSqlResult<Self> {
        let stored = value.as_i64()?;
        u64::try_from(stored)
            .ok()
            .and_then(UInt::new)
            .map(|millis| Self(MilliSecondsSinceUnixEpoch(millis)))
            .ok_or(FromSqlError::OutOfRange(stored))
    }
}

pub(crate) fn stored_timestamp(ts: MilliSecondsSinceUnixEpoch) -> i64 {
    stored_count(ts.get().into())
}
