import { useSyncExternalStore } from 'react'
import { appStore, type AppState } from '../store/appStore'

export function useApp(): AppState {
  return useSyncExternalStore(appStore.subscribe, appStore.getState)
}

const NARROW = '(max-width: 899px)'
export function useIsNarrow(): boolean {
  return useSyncExternalStore(
    (cb) => {
      const mq = window.matchMedia(NARROW)
      mq.addEventListener('change', cb)
      return () => mq.removeEventListener('change', cb)
    },
    () => window.matchMedia(NARROW).matches,
  )
}
