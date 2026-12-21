'use strict'

const engines = ['SQLite', 'PostgreSQL', 'MySQL', 'MariaDB']
const modes = ['TLS Required (System CAs)', 'TLS Required (Private CA)', 'Prefer TLS', 'Plaintext Only']
const mysql = engine => engine === 'MySQL' || engine === 'MariaDB'
const unsupported = 'This database command is not supported. Use a query or an individual document operation.'
const readOnlyError = 'This operation only accepts read-only queries.'
const mixed = 'Named parameters cannot be mixed with native positional placeholders in the same query.'
const writes = new Set('INSERT UPDATE DELETE REPLACE CREATE ALTER DROP TRUNCATE RENAME MERGE UPSERT'.split(' '))
const ddl = new Set(['CREATE', 'ALTER', 'DROP', 'TRUNCATE', 'RENAME'])

function compile(sql, engine) {
  if (!engines.includes(engine) || typeof sql !== 'string' || sql.length > 2_097_152 || sql.includes('\0')) throw Error(unsupported)
  const pg = engine === 'PostgreSQL'
  const my = mysql(engine)
  const names = []
  const words = []
  const top = []
  let native = false
  let compiled = ''
  let start = 0
  let depth = 0
  let ended = false
  let index = 0
  const identifier = /[a-zA-Z_][a-zA-Z_0-9$]*/y
  const dollarQuote = /\$(?:[a-zA-Z_][a-zA-Z_0-9]*)?\$/y
  while (index < sql.length) {
    const char = sql[index]
    const next = sql[index + 1]
    if (/\s/.test(char)) { index++; continue }
    if ((char === '-' && next === '-' && (!my || /\s/.test(sql[index + 2] ?? ' '))) || (my && char === '#')) {
      while (index < sql.length && !/[\r\n]/.test(sql[index])) index++
      continue
    }
    if (char === '/' && next === '*') {
      if (my && /^\/\*(?:!|M!)/i.test(sql.slice(index, index + 4))) throw Error(unsupported)
      let nesting = 1
      index += 2
      while (index < sql.length && nesting) {
        if (pg && sql.startsWith('/*', index)) { nesting++; index += 2 }
        else if (sql.startsWith('*/', index)) { nesting--; index += 2 }
        else index++
      }
      if (nesting) throw Error('Query blocked')
      continue
    }
    if (ended) throw Error('Run parameterized statements individually.')
    if (char === ';') { ended = true; index++; continue }
    if (char === "'" || char === '"' || (!pg && char === String.fromCharCode(96)) || (engine === 'SQLite' && char === '[')) {
      const closing = char === '[' ? ']' : char
      const escape = pg && char === "'" && /(?:^|[^a-z0-9_])e$/i.test(sql.slice(Math.max(0, index - 2), index))
      index++
      for (;;) {
        if (index >= sql.length) throw Error('Query blocked')
        if (sql[index] === '\\' && escape) { index += 2; continue }
        if (sql[index] === '\\' && my && char !== String.fromCharCode(96)) throw Error('Query blocked')
        if (sql[index++] !== closing) continue
        if (sql[index] !== closing || char === '[') break
        index++
      }
      continue
    }
    if (char === '$' && pg) {
      dollarQuote.lastIndex = index
      const tag = dollarQuote.exec(sql)?.[0]
      if (tag) {
        const end = sql.indexOf(tag, index + tag.length)
        if (end < 0) throw Error('Query blocked')
        index = end + tag.length
        continue
      }
      if (/\d/.test(next)) native = true
    }
    if ((char === '?' && !pg) || (engine === 'SQLite' && (char === '$' || char === '@'))) native = true
    if (char === ':' && next === ':') { index += 2; continue }
    if (char === ':' && /[a-zA-Z_]/.test(next ?? '')) {
      identifier.lastIndex = index + 1
      const name = identifier.exec(sql)[0]
      names.push(name)
      if (names.length > 4096) throw Error(unsupported)
      compiled += sql.slice(start, index) + (pg ? '$' + names.length : '?')
      index = start = identifier.lastIndex
      continue
    }
    if (char === '(') depth++
    if (char === ')') depth--
    if (depth < 0) throw Error('Query blocked')
    identifier.lastIndex = index
    const token = identifier.exec(sql)
    if (token) {
      const word = token[0].toUpperCase()
      words.push(word)
      if (!depth) top.push(word)
      index = identifier.lastIndex
    } else index++
  }
  if (native) throw Error(names.length ? mixed : 'Query Parameters')
  const first = top[0]
  if (depth || !first || (!writes.has(first) && !['SELECT', 'WITH', 'VALUES', 'SHOW', 'DESCRIBE', 'DESC', 'EXPLAIN'].includes(first))) {
    throw Error(unsupported)
  }
  if (words.includes('INTO') && !['INSERT', 'REPLACE', 'MERGE'].includes(first)) throw Error('Query blocked')
  const mutation = words.find(word => writes.has(word))
  let confirmation
  if (mutation) {
    confirmation = ddl.has(mutation) ? 'Confirm schema change' : 'Confirm write'
    if (['DELETE', 'UPDATE'].includes(mutation) && !top.includes('WHERE')) confirmation = mutation + ' without WHERE'
  }
  return { sql: compiled + sql.slice(start), names, confirmation }
}

function plan(profile, request, policy) {
  const { engine } = profile
  const { sql, names, confirmation } = compile(request.sql, engine)
  if (confirmation && (profile.readOnly || policy === 'readOnly' || request.explain)) throw Error(readOnlyError)
  if (confirmation && policy !== 'confirmed') throw Error(confirmation)
  const values = names.map(name => {
    if (!Object.hasOwn(request.parameters ?? {}, name)) throw Error('Query Parameters')
    const value = request.parameters[name]
    if (value !== null && typeof value !== 'string') throw Error('Query Parameters')
    return value
  })
  const prefix = request.explain ? (engine === 'SQLite' ? 'EXPLAIN QUERY PLAN ' : 'EXPLAIN ') : ''
  return { sql: prefix + sql, values, readOnly: !confirmation }
}

function schemaSQL(engine) {
  if (engine === 'SQLite') return "SELECT '', name, type FROM sqlite_schema WHERE type IN ('table','view') AND name NOT LIKE 'sqlite_%' ORDER BY name"
  if (engine === 'PostgreSQL') return "SELECT table_schema, table_name, table_type FROM information_schema.tables WHERE table_schema NOT IN ('pg_catalog','information_schema') ORDER BY 1,2"
  return 'SELECT TABLE_SCHEMA, TABLE_NAME, TABLE_TYPE FROM information_schema.tables WHERE TABLE_SCHEMA = DATABASE() ORDER BY 2'
}

function browseSQL(engine, schema, table) {
  const quote = mysql(engine) ? String.fromCharCode(96) : '"'
  const identifier = name => quote + name.replaceAll(quote, quote + quote) + quote
  return 'SELECT * FROM ' + (schema ? identifier(schema) + '.' : '') + identifier(table) + ' LIMIT 200'
}

function reports(engine) {
  if (engine === 'PostgreSQL') return {
    'Running Queries': "SELECT pid,datname,usename,now()-query_start AS elapsed,wait_event,query FROM pg_catalog.pg_stat_activity WHERE state='active' AND pid<>pg_backend_pid() ORDER BY query_start",
    'Connections': 'SELECT pid,datname,usename,state,client_addr,backend_start FROM pg_catalog.pg_stat_activity',
    'Locks': 'SELECT pid,locktype,mode,granted,relation,pg_blocking_pids(pid) AS blockers FROM pg_catalog.pg_locks ORDER BY granted,pid',
    'Replication': 'SELECT application_name,state,write_lag,flush_lag,replay_lag FROM pg_catalog.pg_stat_replication'
  }
  if (mysql(engine)) return {
    'Running Queries': "SELECT ID,USER,DB,TIME,STATE,INFO FROM information_schema.PROCESSLIST WHERE COMMAND <> 'Sleep' AND ID <> CONNECTION_ID() ORDER BY TIME DESC",
    'Connections': 'SHOW FULL PROCESSLIST',
    'Locks': engine === 'MySQL' ? 'SELECT * FROM performance_schema.data_lock_waits' : 'SELECT * FROM information_schema.INNODB_LOCK_WAITS',
    'Replication': engine === 'MySQL' ? 'SHOW REPLICA STATUS' : 'SHOW SLAVE STATUS'
  }
  return {}
}

module.exports = { engines, modes, mysql, compile, plan, schemaSQL, browseSQL, reports, readOnlyError }
