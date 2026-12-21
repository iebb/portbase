'use strict'

const test = require('node:test')
const assert = require('node:assert/strict')
const { DatabaseService } = require('../database.cjs')
const { modes, schemaSQL } = require('../sql.cjs')

for (const [engine, variable] of [['PostgreSQL','PG_TEST_PORT'], ['MySQL','MYSQL_TEST_PORT'], ['MariaDB','MARIA_TEST_PORT']]) {
  test(engine + ' disposable local server', { skip: !process.env[variable] }, async () => {
    const service = new DatabaseService()
    const pg = engine === 'PostgreSQL'
    const p = { host: '127.0.0.1', port: Number(process.env[variable]), engine,
      database: pg ? 'postgres' : 'mysql', user: pg ? 'portbase' : 'root', password: '', mode: modes[2], readOnly: true }
    const run = (sql, parameters, profile = p, policy = 'readOnly') => service.execute(profile, { sql, parameters }, policy)
    if (!pg && process.env.MYSQL_TEST_CA && engine === 'MySQL') {
      await assert.rejects(run('SELECT 1'), /cert|issuer|self.signed/i)
      p.ca = require('node:fs').readFileSync(process.env.MYSQL_TEST_CA)
      p.mode = modes[1]
      await assert.rejects(run('SELECT 1'), /ip|hostname|altname/i)
      p.mode = modes[3]
    }
    const result = await run('SELECT :text AS value, CAST(9007199254740993 AS SIGNED) AS big'.replace('SIGNED',pg?'BIGINT':'SIGNED'), { text: "a';--" })
    assert.equal(result.rows[0][0], "a';--")
    assert.equal(result.rows[0][1].value, '9007199254740993')
    assert.equal(result.plaintext, true)
    assert.equal((await run(schemaSQL(engine))).columns.length, 3)
    const mode = await run(pg ? 'SHOW transaction_read_only' : 'SELECT @@session.transaction_read_only')
    assert.equal(pg ? mode.rows[0][0] : mode.rows[0][0].value, pg ? 'on' : '1')
    const table = 'pb_test_' + process.pid
    const write = (sql, parameters) => run(sql, parameters, { ...p, readOnly: false }, 'confirmed')
    await write('CREATE TABLE ' + table + '(id int)')
    try {
      assert.equal((await write('INSERT INTO ' + table + ' VALUES (:id)', { id: '9' })).affected, 1)
      assert.equal((await run('SELECT * FROM ' + table)).rows[0][0].value, '9')
    } finally { await write('DROP TABLE ' + table) }
  })
}
