import { after, before } from 'node:test'

// A stalled request holds a socket open, and a stand-in for one holds nothing.
// AbortSignal.timeout doesn't keep the process alive either, so without this
// Node may end a test file while a read still waits out its time.
export function stayAwake() {
  let timer: NodeJS.Timeout
  before(() => { timer = setInterval(() => {}, 1000) })
  after(() => clearInterval(timer))
}
