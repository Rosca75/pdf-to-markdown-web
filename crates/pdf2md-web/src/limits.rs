//! Admission control: per-user in-flight cap, a bounded wait queue and a
//! server-wide limit on conversions running at once.
//!
//! Every count is held by an RAII [`Ticket`], so a request that ends for any
//! reason (success, error, client gone, panic) gives its share back.

use std::collections::HashMap;
use std::sync::{Arc, Mutex, MutexGuard};

use tokio::sync::{OwnedSemaphorePermit, Semaphore};

use crate::errors::ApiError;

struct Counters {
    per_user: HashMap<String, usize>,
    queued: usize,
}

struct Inner {
    counters: Mutex<Counters>,
    max_queued: usize,
    max_per_user: usize,
}

/// Admission state shared by every request.
pub struct Admission {
    inner: Arc<Inner>,
    slots: Arc<Semaphore>,
    /// Upload memory budget, in KiB (semaphore permits are counted in KiB so
    /// one reservation of up to 4 TiB fits the `u32` acquire count).
    memory: Arc<Semaphore>,
    memory_kib: usize,
}

/// Upload memory reserved for one request; released on drop.
pub type MemoryReservation = OwnedSemaphorePermit;

fn kib(bytes: u64) -> u32 {
    u32::try_from(bytes.div_ceil(1024)).unwrap_or(u32::MAX)
}

/// A permit to run one conversion; released on drop.
pub type SlotPermit = OwnedSemaphorePermit;

/// One admitted request. Counts toward its user until dropped, and toward
/// the queue until it gets a slot.
pub struct Ticket {
    inner: Arc<Inner>,
    user_key: String,
    queued: bool,
}

fn lock(m: &Mutex<Counters>) -> MutexGuard<'_, Counters> {
    m.lock().unwrap_or_else(|p| p.into_inner())
}

impl Admission {
    pub fn new(max_concurrent: usize, max_queued: usize, max_per_user: usize) -> Self {
        Self::with_memory(
            max_concurrent,
            max_queued,
            max_per_user,
            u64::from(u32::MAX) * 1024,
        )
    }

    /// As [`Admission::new`], with `max_buffered_bytes` of upload memory to share.
    pub fn with_memory(
        max_concurrent: usize,
        max_queued: usize,
        max_per_user: usize,
        max_buffered_bytes: u64,
    ) -> Self {
        let memory_kib = kib(max_buffered_bytes) as usize;
        Self {
            memory: Arc::new(Semaphore::new(memory_kib)),
            memory_kib,
            inner: Arc::new(Inner {
                counters: Mutex::new(Counters {
                    per_user: HashMap::new(),
                    queued: 0,
                }),
                max_queued,
                max_per_user,
            }),
            slots: Arc::new(Semaphore::new(max_concurrent.max(1))),
        }
    }

    /// Admit a request for `user_key`, or refuse it with 429 (per-user limit)
    /// or 503 (queue full). Called before the body is read.
    pub fn admit(&self, user_key: &str) -> Result<Ticket, ApiError> {
        let mut c = lock(&self.inner.counters);
        let mine = c.per_user.get(user_key).copied().unwrap_or(0);
        if mine >= self.inner.max_per_user {
            return Err(ApiError::too_many_requests());
        }
        if c.queued >= self.inner.max_queued {
            return Err(ApiError::server_busy());
        }
        *c.per_user.entry(user_key.to_string()).or_insert(0) += 1;
        c.queued += 1;
        Ok(Ticket {
            inner: self.inner.clone(),
            user_key: user_key.to_string(),
            queued: true,
        })
    }

    /// Reserve `bytes` of upload memory before the body is read, or refuse
    /// with 503 `server_busy` (the client retries) when the budget is spent.
    pub fn reserve_memory(&self, bytes: u64) -> Result<MemoryReservation, ApiError> {
        self.memory
            .clone()
            .try_acquire_many_owned(kib(bytes))
            .map_err(|_| ApiError::server_busy())
    }

    /// Upload memory currently free, in bytes (rounded to KiB).
    pub fn free_memory(&self) -> u64 {
        self.memory.available_permits() as u64 * 1024
    }

    /// The whole upload memory budget, in bytes (rounded to KiB).
    pub fn memory_budget(&self) -> u64 {
        self.memory_kib as u64 * 1024
    }

    /// Wait for a conversion slot. On acquisition the ticket leaves the queue;
    /// it keeps counting toward its user until dropped. Cancel-safe.
    pub async fn slot(&self, ticket: &mut Ticket) -> SlotPermit {
        let permit = self
            .slots
            .clone()
            .acquire_owned()
            .await
            .expect("the slot semaphore is never closed");
        ticket.leave_queue();
        permit
    }

    /// `(queued, in-flight across all users, users tracked)`, for tests and logs.
    pub fn counts(&self) -> (usize, usize, usize) {
        let c = lock(&self.inner.counters);
        (c.queued, c.per_user.values().sum(), c.per_user.len())
    }

    /// Conversion slots currently free.
    pub fn free_slots(&self) -> usize {
        self.slots.available_permits()
    }
}

impl Ticket {
    fn leave_queue(&mut self) {
        if self.queued {
            self.queued = false;
            let mut c = lock(&self.inner.counters);
            c.queued = c.queued.saturating_sub(1);
        }
    }
}

impl Drop for Ticket {
    fn drop(&mut self) {
        let mut c = lock(&self.inner.counters);
        if self.queued {
            c.queued = c.queued.saturating_sub(1);
        }
        if let Some(n) = c.per_user.get_mut(&self.user_key) {
            *n = n.saturating_sub(1);
            if *n == 0 {
                c.per_user.remove(&self.user_key);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn per_user_limit_is_enforced() {
        let a = Admission::new(2, 32, 2);
        let _t1 = a.admit("u").unwrap();
        let _t2 = a.admit("u").unwrap();
        let err = a.admit("u").err().unwrap();
        assert_eq!(err.code, "too_many_requests");
        assert_eq!(err.retry_after, Some(5));
        // Another user is unaffected.
        assert!(a.admit("v").is_ok());
    }

    #[test]
    fn queue_limit_is_enforced() {
        let a = Admission::new(1, 2, 10);
        let _t1 = a.admit("a").unwrap();
        let _t2 = a.admit("b").unwrap();
        let err = a.admit("c").err().unwrap();
        assert_eq!(err.code, "server_busy");
        assert_eq!(err.status.as_u16(), 503);
    }

    #[test]
    fn counters_return_to_zero_after_drops() {
        let a = Admission::new(2, 32, 4);
        let t1 = a.admit("u").unwrap();
        let t2 = a.admit("v").unwrap();
        assert_eq!(a.counts(), (2, 2, 2));
        drop(t1);
        drop(t2);
        assert_eq!(a.counts(), (0, 0, 0));
    }

    #[test]
    fn memory_budget_is_enforced_and_released() {
        let a = Admission::with_memory(2, 32, 4, 10 * 1024);
        let r1 = a.reserve_memory(6 * 1024).unwrap();
        let err = a.reserve_memory(6 * 1024).err().unwrap();
        assert_eq!(err.code, "server_busy");
        assert_eq!(err.retry_after, Some(5));
        let r2 = a.reserve_memory(4 * 1024).unwrap();
        assert_eq!(a.free_memory(), 0);
        drop(r1);
        drop(r2);
        assert_eq!(a.free_memory(), a.memory_budget());
    }

    #[tokio::test]
    async fn slot_leaves_the_queue_but_keeps_the_user_share() {
        let a = Admission::new(1, 1, 4);
        let mut t = a.admit("u").unwrap();
        assert!(a.admit("v").is_err(), "queue is full");
        let permit = a.slot(&mut t).await;
        assert_eq!(a.counts(), (0, 1, 1));
        assert!(a.admit("v").is_ok(), "the queue has room again");
        drop(permit);
        drop(t);
        assert_eq!(a.counts(), (0, 0, 0));
        assert_eq!(a.free_slots(), 1);
    }

    #[tokio::test]
    async fn dropping_during_the_wait_releases_everything() {
        let a = Arc::new(Admission::new(1, 4, 4));
        let mut holder = a.admit("h").unwrap();
        let held = a.slot(&mut holder).await;

        let a2 = a.clone();
        let waiter = tokio::spawn(async move {
            let mut t = a2.admit("w").unwrap();
            let _p = a2.slot(&mut t).await;
        });
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert_eq!(a.counts(), (1, 2, 2));
        waiter.abort();
        let _ = waiter.await;
        assert_eq!(a.counts(), (0, 1, 1));
        drop(held);
        drop(holder);
        assert_eq!(a.counts(), (0, 0, 0));
        assert_eq!(a.free_slots(), 1);
    }
}
