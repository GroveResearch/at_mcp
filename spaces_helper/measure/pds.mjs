// The reference PDS and its PLC directory on localhost, for group_reads.ts:
// `fork`ed, so its CPU time is its own. Argument: a built atproto checkout.
import { pathToFileURL } from 'node:url'
const { TestNetworkNoAppView } = await import(pathToFileURL(`${process.argv[2]}/packages/dev-env/dist/index.js`).href)
const network = await TestNetworkNoAppView.create({})
process.on('message', async (m) => {
  if (m === 'cpu') {
    const { user, system } = process.cpuUsage()
    process.send({ cpuMs: (user + system) / 1000 })
  } else {
    await network.close()
    process.exit(0)
  }
})
process.on('disconnect', () => process.exit(0))
process.send({ pds: network.pds.url, plc: network.plc.url })
