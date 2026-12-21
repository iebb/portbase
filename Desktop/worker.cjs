'use strict'

const { DatabaseService } = require('./database.cjs')
const { inspectAuthority, unknownAuthority } = require('./transport.cjs')
const { modes } = require('./sql.cjs')

process.parentPort.once('message', async ({ data: { profile, request, policy } }) => {
  if (profile.ca) profile.ca = Buffer.from(profile.ca)
  try {
    const result = await new DatabaseService().execute(profile, request, policy)
    process.parentPort.postMessage({ result })
  } catch (error) {
    let authority
    if (profile.mode === modes[0] && unknownAuthority(error)) {
      authority = await inspectAuthority(profile).catch(() => undefined)
    }
    process.parentPort.postMessage({ error: error.message, authority })
  }
})
