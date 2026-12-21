'use strict'

const test = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const { compile, plan, modes, browseSQL, schemaSQL } = require('../sql.cjs')
const { connect, parseCA, tlsOptions, unknownAuthority } = require('../transport.cjs')
const { visibleRows, serialize } = require('../results.cjs')
const { DatabaseService, Result } = require('../database.cjs')
const sample = { engine: 'SQLite', readOnly: true, sample: true }
const db = new DatabaseService()
const read = (sql,parameters) => db.execute(sample,{sql,parameters},'readOnly')

test('scanner respects literals, comments, casts, JSON operators and placeholders', () => {
  const pg = compile("SELECT doc ? 'key', $q$:skip$q$, :val::text, :val /* /* */ :x */ -- :x", 'PostgreSQL')
  assert.deepEqual(pg.names,['val','val'])
  assert.match(pg.sql,/\$1::text, \$2/)
  assert.equal(pg.confirmation,undefined)
  assert.deepEqual(compile("SELECT ':x', :y # :z", 'MySQL').names,['y'])
  assert.throws(() => compile('SELECT :a, $1','PostgreSQL'))
  assert.throws(() => compile('SELECT ?','SQLite'))
  assert.throws(() => compile('SELECT /*!50001 INTO */ x','MySQL'))
  assert.throws(() => compile('SELECT /*M!100100 SQL */ 1','MariaDB'))
  assert.throws(() => compile('SELECT 1; DELETE FROM t','SQLite'))
  assert.throws(() => compile('SELECT a INTO x FROM t','PostgreSQL'))
  assert.equal(compile('DELETE FROM t WHERE id=2','MySQL').confirmation,'Confirm write')
  assert.equal(compile("UPDATE t SET a=(SELECT b FROM x WHERE c='WHERE')",'PostgreSQL').confirmation,'UPDATE without WHERE')
  assert.equal(browseSQL('SQLite','','a"b'),'SELECT * FROM "a""b" LIMIT 200')
})

test('writes need both a writable profile and explicit approval', async () => {
  const sql = 'DELETE FROM sales'
  const p = { ...sample,readOnly:false }
  for (const policy of ['readOnly','confirmed',undefined]) assert.throws(() => plan(sample,{sql},policy))
  assert.throws(() => plan(p,{sql},'readOnly'))
  assert.throws(() => plan(p,{sql, explain:true},'confirmed'))
  assert.throws(() => plan(p,{sql}))
  assert.equal(plan(p,{sql},'confirmed').readOnly,false)
  await assert.rejects(read('SELECT load_extension(:file)',{file:'x'}))
  await assert.rejects(read('ATTACH DATABASE :db AS x',{db:'x'}))
})

test('SQLite retains types, precision, null, empty strings and binary bytes', async () => {
  const result = await read("SELECT :v, :v, :empty, :nil, 9223372036854775807 AS n, x'00ff' AS b", {v:"a';--",empty:'',nil:null})
  assert.deepEqual(result.rows[0],["a';--","a';--",'',null,{type:'integer',value:'9223372036854775807'},{type:'binary',value:'00ff'}])
  const json = serialize(result.columns,result.rows,'json')
  assert.match(json, /"",null,9223372036854775807,/)
  assert.equal(JSON.parse(json).rows[0][5].value,'00ff')
  assert.match(serialize(result.columns,result.rows,'csv'),/"",\\N,9223372036854775807,"0x00ff"/)
  await assert.rejects(read('SELECT :missing'))
})

test('on-disk SQLite opens, writes only after confirmation, browses and explains', async t => {
  const dir = fs.mkdtempSync(require('node:path').join(require('node:os').tmpdir(),'pb-db-'))
  t.after(() => fs.rmSync(dir,{recursive:true,force:true}))
  const p = { engine:'SQLite',path:dir + '/db.sqlite',readOnly:false }
  const run = (sql,parameters) => db.execute(p,{sql,parameters},'confirmed')
  await run('CREATE TABLE amounts(id int, text text)')
  assert.equal((await run('INSERT INTO amounts VALUES (1,:text)',{text:"a';--"})).affected,1)
  const result = await run(schemaSQL('SQLite'))
  assert.deepEqual(result.rows,[['','amounts','table']])
  assert.equal((await run(browseSQL('SQLite','','amounts'))).rows[0][1],"a';--")
  assert.ok((await db.execute(p,{sql:'SELECT * FROM amounts',explain:true},'readOnly')).rows.length)
  await assert.rejects(run('CREATE VIRTUAL TABLE test USING fts5(a)'))
})

test('results stop at 10,000 rows or 32 MiB', async () => {
  const r = await read('WITH RECURSIVE n(x) AS (VALUES(1) UNION ALL SELECT x+1 FROM n WHERE x<12000) SELECT x FROM n')
  assert.equal(r.rows.length,10000)
  assert.ok(r.truncated)
  const limit = new Result()
  limit.bytes = 32 * 1024 * 1024
  assert.equal(limit.add([null]),false)
  assert.ok(limit.truncated)
})

test('masked values cannot be filtered or exported and CSV text cannot start a formula', () => {
  const rows = [['private','=SUM(1)']]
  const masked = new Set([0])
  assert.equal(visibleRows(rows,masked,'private').length,0)
  const safe = visibleRows(rows,masked,'')
  assert.ok(!serialize(['id','x'],safe,'json').includes('private'))
  assert.match(serialize(['id','x'],safe,'csv'),/"'=SUM/)
})

test('only explicit TLS unsupported responses allow a Prefer TLS retry', async () => {
  for (const engine of ['PostgreSQL','MySQL','MariaDB']) {
    const unsupported = engine === 'PostgreSQL' ? Error('The server does not support SSL connections')
      : Object.assign(Error(),{code:'HANDSHAKE_NO_SSL_SUPPORT'})
    for (const error of [unsupported,Error('expired'),Error('bad password'),Error('timeout'),
      Object.assign(Error('The server does not support SSL connections'),{code:'28000'})]) {
      let attempts = 0
      const run = mode => connect({mode,engine},async ssl => {
        attempts++
        if (ssl) throw error
        return 'connected'
      })
      if (error === unsupported) {
        assert.equal((await run(modes[2])).plaintext,true)
        assert.equal(attempts,2)
      } else {
        await assert.rejects(run(modes[2]))
        assert.equal(attempts,1)
      }
      await assert.rejects(run(modes[0]))
    }
  }
  assert.equal(unknownAuthority({code:'HANDSHAKE_SSL_ERROR',message:'certificate has expired'}),false)
})

test('private CA input must contain only valid CA certificates', () => {
  const { X509Certificate } = require('node:crypto')
  const cert = require('node:tls').rootCertificates.map(pem => new X509Certificate(pem))
    .find(cert => cert.ca && Date.parse(cert.validTo) > Date.now() && Date.parse(cert.validFrom) < Date.now())
  const options = tlsOptions({mode:modes[1],ca:cert.raw})
  assert.deepEqual(options.ca,[cert.toString()])
  assert.ok(options.rejectUnauthorized && options.verifyIdentity)
  assert.throws(() => parseCA(Buffer.alloc(1048577)))
  assert.throws(() => parseCA(Buffer.from(cert + '-----BEGIN PRIVATE KEY-----')))
  assert.throws(() => parseCA(Buffer.from(cert + 'garbage')))
  assert.throws(() => parseCA(Buffer.concat([cert.raw,Buffer.from('more')])))
  assert.throws(() => tlsOptions({mode:'off'}))
})
