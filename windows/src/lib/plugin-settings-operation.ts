let pending: Promise<unknown> | undefined

/** Keep async account work and other provider settings actions in call order. */
export function runPluginSettingsOperation<T>(action: () => T | PromiseLike<T>): Promise<T> {
  // Idle operations start synchronously so ordinary controls still update immediately.
  const operation = pending ? pending.then(action, action) : start(action)
  pending = operation
  const done = () => {
    if (pending === operation) pending = undefined
  }
  void operation.then(done, done)
  return operation
}

function start<T>(action: () => T | PromiseLike<T>): Promise<T> {
  try {
    return Promise.resolve(action())
  } catch (error) {
    return Promise.reject(error)
  }
}
