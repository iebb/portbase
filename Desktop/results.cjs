'use strict'

const raw = value => value === null ? 'NULL' : typeof value === 'string' ? value : value.value
const numeric = value => ['integer', 'decimal'].includes(value?.type) && Number.isFinite(Number(raw(value)))
function compare(a, b) {
  if (a?.type === 'integer' && b?.type === 'integer') {
    const x = BigInt(a.value), y = BigInt(b.value)
    return x > y ? 1 : x < y ? -1 : 0
  }
  if (numeric(a) && numeric(b)) return Number(raw(a)) - Number(raw(b))
  return raw(a).localeCompare(raw(b), undefined, { numeric: true })
}

function json(value) {
  if (numeric(value) && /^-?(?:0|[1-9]\d*)(?:\.\d+)?(?:e[+-]?\d+)?$/i.test(value.value)) return value.value
  return JSON.stringify(value)
}

function csv(value) {
  if (value === null) return '\\N'
  if (numeric(value)) return raw(value)
  const text = value?.type === 'binary' ? '0x' + value.value : raw(value)
  // Guard text interpreted as a formula by spreadsheet applications.
  return '"' + (/^[\s]*[=+\-@]/.test(text) ? "'" : '') + text.replaceAll('"', '""') + '"'
}

function serialize(columns, rows, format) {
  if (format === 'json') {
    // Positional rows retain repeated column names from joins.
    return '{"columns":' + JSON.stringify(columns) + ',"rows":[\n' +
      rows.map(row => '[' + row.map(json).join(',') + ']').join(',\n') + '\n]}'
  }
  return [columns,...rows].map(row => row.map(csv).join(',')).join('\r\n')
}

function visibleRows(rows, masked, filter, sort) {
  let result = rows.map(row => row.map((cell, i) => masked.has(i) ? '••••' : cell))
  if (filter) result = result.filter(row => row.some(cell => raw(cell).toLowerCase().includes(filter.toLowerCase())))
  if (sort && !masked.has(sort.index)) result.sort((a,b) => sort.direction * compare(a[sort.index], b[sort.index]))
  return result
}

module.exports = { raw, numeric, serialize, visibleRows }
