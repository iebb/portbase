'use strict'

const { DatabaseSync, constants: C } = require('node:sqlite')
const { plan, mysql } = require('./sql.cjs')
const { connect } = require('./transport.cjs')


const seed = "CREATE TABLE sales(region TEXT PRIMARY KEY, orders INTEGER, revenue REAL, customers INTEGER);" +
  "INSERT INTO sales VALUES ('Tokyo', 184, 31740.50, 151), ('London', 168, 28690, 143), ('Singapore', 154, 24710, 119)," +
  "('Berlin', 129, 21930, 105), ('Vancouver', 108, 18250, 90), ('Sydney', 93, 15240, 72), ('Paris', 84, 14780, 65);" +
  "CREATE VIEW order_values AS SELECT region, ROUND(revenue / orders, 2) AS average_order FROM sales;"

function cell(value, type) {
  if (value == null) return null
  if (value instanceof Uint8Array) return { type: 'binary', value: Buffer.from(value).toString('hex') }
  if (type === 'binary' && value.startsWith('\\x')) return { type, value: value.slice(2) }
  if (typeof value === 'bigint') type = 'integer'
  if (typeof value === 'number' && !type) type = 'decimal'
  return type ? { type, value: String(value) } : String(value)
}

function columnType(pg, code) {
  if ((pg ? [20,21,23,26] : [1,2,3,8,9,13]).includes(code)) return 'integer'
  if ((pg ? [700,701,1700] : [0,4,5,246]).includes(code)) return 'decimal'
  if ((pg ? [1082,1083,1114,1184,1266,1186] : [7,10,11,12,14]).includes(code)) return 'temporal'
  if (pg && code === 17) return 'binary'
}

class Result {
  columns = []
  rows = []
  bytes = 0
  truncated = false
  affected = null
  plaintext = false
  add(row, types = []) {
    if (this.truncated) return false
    const cells = row.map((value, i) => cell(value, types[i]))
    this.bytes += Buffer.byteLength(JSON.stringify(cells))
    if (this.rows.length >= 10000 || this.bytes > 32 * 1024 * 1024) {
      this.truncated = true
      return false
    }
    this.rows.push(cells)
    return true
  }
}

function sqlite(profile, query, result) {
  const db = new DatabaseSync(profile.sample ? ':memory:' : profile.path,
    { readOnly: !profile.sample && query.readOnly, allowExtension: false, timeout: 5000 })
  try {
    db.exec('PRAGMA trusted_schema=OFF; PRAGMA foreign_keys=ON')
    if (profile.sample) db.exec(seed)
    if (query.readOnly) db.exec('PRAGMA query_only=ON')
    const alwaysDeny = [C.SQLITE_ATTACH, C.SQLITE_DETACH, C.SQLITE_PRAGMA, C.SQLITE_CREATE_VTABLE, C.SQLITE_DROP_VTABLE]
    const allowRead = [C.SQLITE_READ, C.SQLITE_SELECT, C.SQLITE_FUNCTION, C.SQLITE_RECURSIVE]
    db.setAuthorizer((action, a, b) => {
      if (alwaysDeny.includes(action) || (query.readOnly && !allowRead.includes(action))) return C.SQLITE_DENY
      if (action === C.SQLITE_FUNCTION && ['load_extension', 'readfile', 'writefile'].includes(b?.toLowerCase())) return C.SQLITE_DENY
      return C.SQLITE_OK
    })
    const stmt = db.prepare(query.sql)
    stmt.setReturnArrays(true)
    stmt.setReadBigInts(true)
    result.columns = stmt.columns().map(c => c.name)
    if (!result.columns.length) result.affected = Number(stmt.run(...query.values).changes)
    else for (const row of stmt.iterate(...query.values)) {
      if (!result.add(row) && query.readOnly) break
    }
  } finally { db.close() }
}

function credentials(p) {
  return { host: p.host, port: p.port, database: p.database, user: p.user, password: p.password }
}

async function postgres(profile, query, result) {
  const { Client } = require('pg')
  const Cursor = require('pg-cursor')
  const { client, plaintext } = await connect(profile, async ssl => {
    const client = new Client({ ...credentials(profile), password: async () => profile.password,
      ssl, connectionTimeoutMillis: 15000, application_name: 'Portbase' })
    client.on('error', () => {})
    try { await client.connect(); return client }
    catch (e) { await client.end().catch(() => {}); throw e }
  })
  result.plaintext = plaintext
  try {
    if (query.readOnly) await client.query('BEGIN READ ONLY')
    const cursor = client.query(new Cursor(query.sql, query.values, {
      rowMode: 'array', types: { getTypeParser: () => value => value }
    }))
    try {
      for (;;) {
        const page = await new Promise((resolve, reject) => cursor.read(256, (error, rows, meta) =>
          error ? reject(error) : resolve({ rows, meta })))
        const fields = page.meta.fields ?? []
        result.columns = fields.map(f => f.name)
        const types = fields.map(f => columnType(true, f.dataTypeID))
        for (const row of page.rows) if (!result.add(row, types) && query.readOnly) return
        if (page.rows.length < 256) {
          if (!query.readOnly) result.affected = page.meta.rowCount
          break
        }
      }
    } finally { await cursor.close() }
  } finally { await client.end() }
}

async function mySQL(profile, query, result) {
  const driver = require('mysql2')
  const { client, plaintext } = await connect(profile, ssl => new Promise((resolve, reject) => {
    const config = { ...credentials(profile), ssl, connectTimeout: 15000, flags: '-LOCAL_FILES',
      dateStrings: true, rowsAsArray: true, supportBigNumbers: true, bigNumberStrings: true,
      jsonStrings: true, multipleStatements: false }
    if (ssl && require('node:net').isIP(profile.host)) {
      // mysql2 omits SNI on IPs. Supply the literal address for Node's
      // hostname verification fallback when wrapping an existing socket.
      config.stream = () => {
        const socket = require('node:net').connect(profile.port, profile.host)
        socket._host = profile.host
        return socket
      }
    }
    const client = driver.createConnection(config)
    client.on('error', reject)
    client.connect(error => {
      if (error) { client.destroy(); reject(error) } else resolve(client)
    })
  }))
  result.plaintext = plaintext
  try {
    if (query.readOnly) await client.promise().query('SET SESSION TRANSACTION READ ONLY')
    await new Promise((resolve, reject) => {
      let types = []
      const stream = query.values.length ? client.execute(query.sql, query.values) : client.query(query.sql)
      stream.on('fields', fields => {
        if (!fields) return
        result.columns = fields.map(f => f.name)
        types = fields.map(f => columnType(false, f.columnType))
      })
      stream.on('result', row => {
        if (!Array.isArray(row)) result.affected = row.affectedRows
        else if (!result.add(row, types) && query.readOnly) { client.destroy(); resolve() }
      })
      stream.on('error', reject)
      stream.on('end', resolve)
    })
  } finally { client.destroy() }
}

class DatabaseService {
  async execute(profile, request, policy) {
    const query = plan(profile, request, policy)
    const result = new Result()
    const start = performance.now()
    const run = profile.engine === 'SQLite' ? sqlite : mysql(profile.engine) ? mySQL : postgres
    await run(profile, query, result)
    result.elapsed = Math.round(performance.now() - start)
    return result
  }
}

module.exports = { DatabaseService, Result }
