import { api } from '../api/api';

export function watchUserActivity() {
  const listeners = new AbortController();
  const options = { signal: listeners.signal, capture: true, passive: true };
  let paused = false;
  let pending = false;
  let nextAttempt = 0;

  async function record() {
    const now = Date.now();
    if (paused || document.visibilityState !== 'visible' || !navigator.onLine || pending || now < nextAttempt) return;
    pending = true;
    try {
      await api.recordActivity();
      nextAttempt = Date.now() + 5 * 60_000;
    } catch {
      nextAttempt = Date.now() + 10_000;
    } finally {
      pending = false;
    }
  }

  for (const event of ['pointerdown', 'keydown', 'wheel']) {
    document.addEventListener(event, record, options);
  }
  document.addEventListener('visibilitychange', record, options);
  window.addEventListener('focus', record, options);
  window.addEventListener('online', record, options);
  window.addEventListener('hongsi-pause', () => { paused = true; }, options);
  window.addEventListener('hongsi-resume', () => { paused = false; void record(); }, options);
  void record();
  return () => listeners.abort();
}
