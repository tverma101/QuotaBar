//! A thread-scoped engine for tests of the ordinary plugin-runtime dispatch path.

use quotabar_engine::Engine;
use std::{cell::RefCell, sync::Arc};

type SelectedEngine = (String, Arc<Engine>);
thread_local! {
    static ENGINE: RefCell<Option<SelectedEngine>> = const { RefCell::new(None) };
}

pub(crate) fn with_engine<T>(id: &str, engine: Arc<Engine>, test: impl FnOnce() -> T) -> T {
    struct Reset(Option<SelectedEngine>);
    impl Drop for Reset {
        fn drop(&mut self) {
            ENGINE.with(|slot| *slot.borrow_mut() = self.0.take());
        }
    }
    let previous = ENGINE.with(|slot| slot.borrow_mut().replace((id.into(), engine)));
    let _reset = Reset(previous);
    test()
}

pub(super) fn engine(id: &str) -> Option<Arc<Engine>> {
    ENGINE.with(|slot| {
        slot.borrow()
            .as_ref()
            .filter(|(selected, _)| selected == id)
            .map(|(_, engine)| engine.clone())
    })
}

#[test]
fn engine_override_is_thread_scoped_and_restored_after_nested_panics() {
    assert!(engine("openrouter").is_none());
    let outer = Arc::new(Engine::new(vec![]));
    with_engine("openrouter", outer.clone(), || {
        assert!(Arc::ptr_eq(&engine("openrouter").unwrap(), &outer));
        assert!(engine("hermes").is_none());
        std::thread::spawn(|| assert!(engine("openrouter").is_none()))
            .join()
            .unwrap();
        let panicked = std::panic::catch_unwind(|| {
            with_engine("zai", Arc::new(Engine::new(vec![])), || {
                assert!(engine("openrouter").is_none());
                assert!(engine("zai").is_some());
                panic!("synthetic unwind");
            });
        });
        assert!(panicked.is_err());
        assert!(Arc::ptr_eq(&engine("openrouter").unwrap(), &outer));
    });
    assert!(engine("openrouter").is_none());
}
