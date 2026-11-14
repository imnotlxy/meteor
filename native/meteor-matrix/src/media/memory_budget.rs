//! What images being fetched and checked may hold in memory at once, all of
//! them together. Each one's own limit only bounds one of them, and a
//! timeline asks for many at a time.

use tokio::sync::{Semaphore, SemaphorePermit};

/// Permits count kibibytes, which keeps the largest budget within what a
/// semaphore can give out at once.
const UNIT: u64 = 1024;

/// What every image on its way at once may hold. An encrypted one holds its
/// ciphertext and its plaintext, so the largest original takes half of it.
const IMAGE_MEMORY_BYTES: u64 = 256 << 20;

#[cfg(not(test))]
static IMAGE_MEMORY: MemoryBudget = MemoryBudget::new(IMAGE_MEMORY_BYTES);

/// What the pixels of pictures being made smaller may hold beside that. It
/// is a budget of its own because a picture waits for its share of it while
/// still holding what it took for its bytes: taken from the same one, a few
/// of them holding their bytes could wait for each other's forever. A picture
/// whose pixels take more than all of it is not decoded at all.
const SHRINKING_MEMORY_BYTES: u64 = 128 << 20;

#[cfg(not(test))]
static SHRINKING_MEMORY: MemoryBudget = MemoryBudget::new(SHRINKING_MEMORY_BYTES);

#[cfg(not(test))]
pub(super) fn image_memory() -> &'static MemoryBudget {
    &IMAGE_MEMORY
}

#[cfg(not(test))]
pub(super) fn shrinking_memory() -> &'static MemoryBudget {
    &SHRINKING_MEMORY
}

/// The budgets of the process are a test's own, so that what another test
/// holds meanwhile does not count against it. They live as long as the
/// process, as reservations do.
#[cfg(test)]
struct TestBudgets {
    image: &'static MemoryBudget,
    shrinking: &'static MemoryBudget,
}

#[cfg(test)]
impl Default for TestBudgets {
    fn default() -> Self {
        Self {
            image: Box::leak(Box::new(MemoryBudget::new(IMAGE_MEMORY_BYTES))),
            shrinking: Box::leak(Box::new(MemoryBudget::new(SHRINKING_MEMORY_BYTES))),
        }
    }
}

#[cfg(test)]
pub(super) fn image_memory() -> &'static MemoryBudget {
    crate::testing::scope::part::<TestBudgets>().image
}

#[cfg(test)]
pub(super) fn shrinking_memory() -> &'static MemoryBudget {
    crate::testing::scope::part::<TestBudgets>().shrinking
}

pub(super) struct MemoryBudget {
    units: Semaphore,
    capacity: u32,
}

/// Memory taken from a [`MemoryBudget`], given back when dropped.
pub(super) struct Reservation {
    _permit: Option<SemaphorePermit<'static>>,
}

impl MemoryBudget {
    pub(super) const fn new(bytes: u64) -> Self {
        let capacity = bytes.div_ceil(UNIT) as u32;
        Self {
            units: Semaphore::const_new(capacity as usize),
            capacity,
        }
    }

    /// Waits until `bytes` fit beside what others hold. More than the whole
    /// budget waits for all of it, rather than forever.
    pub(super) async fn reserve(&'static self, bytes: u64) -> Reservation {
        let units = bytes.div_ceil(UNIT).clamp(1, u64::from(self.capacity)) as u32;
        Reservation {
            _permit: self.units.acquire_many(units).await.ok(),
        }
    }

    /// [`MemoryBudget::reserve`] for what has to fit whole: `None` for more
    /// than the whole budget, which no wait would make room for.
    pub(super) async fn reserve_whole(&'static self, bytes: u64) -> Option<Reservation> {
        if bytes.div_ceil(UNIT) > u64::from(self.capacity) {
            return None;
        }
        Some(self.reserve(bytes).await)
    }

    #[cfg(test)]
    pub(super) fn available(&self) -> u64 {
        self.units.available_permits() as u64 * UNIT
    }
}

#[cfg(test)]
mod tests {
    use super::MemoryBudget;
    use futures_util::FutureExt;

    const KIBIBYTE: u64 = 1024;

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn what_does_not_fit_beside_the_others_waits_for_them() {
        static BUDGET: MemoryBudget = MemoryBudget::new(10 * KIBIBYTE);
        let first = BUDGET.reserve(6 * KIBIBYTE).await;
        let mut second = Box::pin(BUDGET.reserve(5 * KIBIBYTE));
        assert!((&mut second).now_or_never().is_none());

        drop(first);

        let second = second.now_or_never();
        assert!(second.is_some());
        assert_eq!(BUDGET.available(), 5 * KIBIBYTE);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn more_than_the_whole_budget_takes_all_of_it_and_a_part_takes_a_unit() {
        static BUDGET: MemoryBudget = MemoryBudget::new(10 * KIBIBYTE);
        let all = BUDGET.reserve(100 * KIBIBYTE).await;
        assert_eq!(BUDGET.available(), 0);
        drop(all);
        let _byte = BUDGET.reserve(1).await;
        assert_eq!(BUDGET.available(), 9 * KIBIBYTE);
    }

    #[tokio::test(crate = "crate::testing::scoped")]
    async fn what_has_to_fit_whole_is_refused_when_it_is_more_than_the_whole_budget() {
        static BUDGET: MemoryBudget = MemoryBudget::new(10 * KIBIBYTE);
        let all = BUDGET.reserve_whole(10 * KIBIBYTE).await;
        assert!(all.is_some());
        assert_eq!(BUDGET.available(), 0);
        assert!(BUDGET.reserve_whole(10 * KIBIBYTE + 1).await.is_none());
    }
}
