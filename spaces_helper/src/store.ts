// A SimpleStore kept whole in one private JSON file, for one process.
// Writes are serialized, so a refresh and a login never interleave.
import { readPrivateJson, writePrivateJson, PrivateFileError } from './files.ts'
import { withFileLock } from './lock.ts'
import { dirname, basename, join } from 'node:path'

export class FileStore<V> {
  #chain: Promise<unknown> = Promise.resolve()
  constructor(readonly path: string) {}

  async #read(): Promise<Record<string, V>> {
    try {
      return await readPrivateJson<Record<string, V>>(this.path)
    } catch (err) {
      if (err instanceof PrivateFileError && err.code === 'file_missing') return {}
      throw err
    }
  }

  // Serialized in this process, and under a lock file across processes on
  // the same state folder.
  #serial<T>(fn: () => Promise<T>): Promise<T> {
    const locked = () => withFileLock(join(dirname(this.path), 'locks'), `store:${basename(this.path)}`, fn)
    const next = this.#chain.then(locked, locked)
    this.#chain = next.catch(() => {})
    return next
  }

  get(key: string): Promise<V | undefined> {
    return this.#serial(async () => (await this.#read())[key])
  }

  set(key: string, value: V): Promise<void> {
    return this.#serial(async () => {
      const all = await this.#read()
      all[key] = value
      await writePrivateJson(this.path, all)
    })
  }

  del(key: string): Promise<void> {
    return this.#serial(async () => {
      const all = await this.#read()
      if (!(key in all)) return
      delete all[key]
      await writePrivateJson(this.path, all)
    })
  }

  /** Every value, in one locked read. */
  values(): Promise<V[]> {
    return this.#serial(async () => Object.values(await this.#read()))
  }

  keys(): Promise<string[]> {
    return this.#serial(async () => Object.keys(await this.#read()))
  }

  /** The value at `key`, removed in the same locked read and write: once. */
  take(key: string): Promise<V | undefined> {
    return this.#serial(async () => {
      const all = await this.#read()
      if (!(key in all)) return undefined
      const value = all[key]
      delete all[key]
      await writePrivateJson(this.path, all)
      return value
    })
  }

  /** Removes every entry `drop` says to, in one locked read and write. */
  prune(drop: (value: V) => boolean): Promise<void> {
    return this.#serial(async () => {
      const all = await this.#read()
      const kept = Object.fromEntries(Object.entries(all).filter(([, v]) => !drop(v)))
      if (Object.keys(kept).length !== Object.keys(all).length) await writePrivateJson(this.path, kept)
    })
  }
}

/** The same interface in memory, for state that lives only during a login. */
export class MemoryStore<V> {
  #map = new Map<string, V>()
  async get(key: string) { return this.#map.get(key) }
  async set(key: string, value: V) { this.#map.set(key, value) }
  async del(key: string) { this.#map.delete(key) }
  async keys() { return [...this.#map.keys()] }
}
