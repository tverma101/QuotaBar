//! Drop queued publications before shutting down their background workers.

use super::publication::Publication;
use std::sync::mpsc::{self, Receiver, Sender};
use tokio::runtime::{Handle, Runtime};

pub(super) enum ProbeMsg {
    Progress {
        current: usize,
        total: usize,
    },
    Done(usize, Publication),
    /// Sent only after every result in this batch has been consumed or discarded.
    BatchComplete,
}

pub(super) struct ProbeSession {
    receiver: Option<Receiver<ProbeMsg>>,
    sender: Sender<ProbeMsg>,
    runtime: Option<Runtime>,
}

impl ProbeSession {
    pub(super) fn new() -> std::io::Result<Self> {
        let runtime = Runtime::new()?;
        let (sender, receiver) = mpsc::channel();
        Ok(Self {
            receiver: Some(receiver),
            sender,
            runtime: Some(runtime),
        })
    }

    pub(super) fn receiver(&self) -> &Receiver<ProbeMsg> {
        self.receiver.as_ref().unwrap()
    }

    pub(super) fn sender(&self) -> &Sender<ProbeMsg> {
        &self.sender
    }

    pub(super) fn handle(&self) -> &Handle {
        self.runtime.as_ref().unwrap().handle()
    }
}

impl Drop for ProbeSession {
    fn drop(&mut self) {
        // On error and unwind too: release acknowledgements before runtime shutdown.
        drop(self.receiver.take());
        if let Some(runtime) = self.runtime.take() {
            // Timed-out provider workers may still run; quitting must not wait for them.
            runtime.shutdown_background();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::probe_history::{
        account_tests::{checking_plugin, saved},
        tests::{account_test_key, TestData},
        PendingProbe,
    };
    use quotabar_core::provider_accounts;
    use std::{fs::OpenOptions, time::Duration};

    #[test]
    fn errors_and_unwinding_discard_queued_results_and_release_account_locks() {
        let _key = account_test_key();
        for unwind in [false, true] {
            let data = TestData::new();
            provider_accounts::upsert_account(&data.0, saved("mock")).unwrap();
            let pending = PendingProbe::collect(&checking_plugin(), &data.0, "test", None);
            let (finished, complete) = mpsc::channel();
            let result =
                std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| -> anyhow::Result<()> {
                    let session = ProbeSession::new().unwrap();
                    let sender = session.sender().clone();
                    let path = data.0.clone();
                    let (queued, ready) = mpsc::channel();
                    session.handle().spawn_blocking(move || {
                        let sent =
                            super::super::publication::send(pending, &path, "mock", |message| {
                                let sent = sender.send(ProbeMsg::Done(0, message)).is_ok();
                                queued.send(()).unwrap();
                                sent
                            });
                        finished.send(sent).unwrap();
                    });
                    ready.recv_timeout(Duration::from_secs(10)).unwrap();
                    if unwind {
                        panic!("dashboard fixture panic");
                    }
                    anyhow::bail!("dashboard fixture error")
                }));
            if unwind {
                assert!(result.is_err());
            } else {
                assert!(result.unwrap().is_err());
            }
            assert!(complete.recv_timeout(Duration::from_secs(10)).unwrap());
            let lock = OpenOptions::new()
                .read(true)
                .write(true)
                .open(provider_accounts::store_path(&data.0).with_extension("lock"))
                .unwrap();
            lock.try_lock().unwrap();
            lock.unlock().unwrap();
        }
    }
}
