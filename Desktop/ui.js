import { basicSetup } from 'codemirror'
import { EditorView, keymap } from '@codemirror/view'
import { EditorState, Compartment, Prec } from '@codemirror/state'
import { sql, SQLite, PostgreSQL, MySQL, MariaSQL } from '@codemirror/lang-sql'
import { format } from 'sql-formatter'
import { Database, ChevronsUpDown, Plus, Search, RefreshCw, BookmarkPlus, Bookmark, Trash2, Play, Square,
  Workflow, AlignLeft, Timer, Table2, ChartColumn, EyeOff, Copy, X, History, FileCode2, Columns3 } from 'lucide'
import { engines, modes, compile, browseSQL, schemaSQL, reports } from './sql.cjs'
import { raw, visibleRows, serialize, numeric } from './results.cjs'
import catalogs from './generated/catalogs.json'

const icons = { Database, ChevronsUpDown, Plus, Search, RefreshCw, BookmarkPlus, Bookmark, Trash2, Play, Square,
  Workflow, AlignLeft, Timer, Table2, ChartColumn, EyeOff, Copy, X, History, FileCode2, Columns3 }
const $ = selector => document.querySelector(selector)
const make = (tag, text, className) => {
  const el = document.createElement(tag)
  if (text != null) el.textContent = text
  if (className) el.className = className
  return el
}
function icon(name) {
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg')
  for (const [key,value] of Object.entries({viewBox:'0 0 24 24',stroke:'currentColor',fill:'none',
    'stroke-width':1.8,'stroke-linecap':'round','stroke-linejoin':'round','aria-hidden':true})) svg.setAttribute(key,value)
  for (const [tag,attrs] of icons[name]) {
    const el = document.createElementNS(svg.namespaceURI,tag)
    for (const [key,value] of Object.entries(attrs)) el.setAttribute(key,value)
    svg.append(el)
  }
  return svg
}

const api = window.portbase
let profile, locale, view, current, tables = [], tabs = [], recent = [], counter = 0, busy = false
const t = key => catalogs[locale]?.[key] ?? key
const sampleSQL = 'SELECT region, orders, revenue, customers\nFROM sales\nORDER BY revenue DESC;'
const language = new Compartment()
const dialects = { SQLite, PostgreSQL, MySQL, MariaDB: MariaSQL }
const grammar = () => sql({ dialect: dialects[profile.engine], upperCaseKeywords: true,
  schema: Object.fromEntries(tables.map(row => [row[1], []])) })
const saved = JSON.parse(localStorage.getItem('queries') || '[]')

function status(message, error = false) {
  $('#status').textContent = $('#status').title = message
  $('#status').className = error ? 'error' : ''
}
function fail(error) {
  if ($('#login').open) $('#problem').textContent = t(error.message)
  else status(t(error.message),true)
}
function waiting(state) {
  busy = state
  $('#run').hidden = state
  $('#cancel').hidden = !state
  for (const el of document.querySelectorAll('#connect,#create,#sample,#explain,#refresh,#monitor,#new,#connection')) el.disabled = state
}
function button(label, symbol, handler) {
  const el = make('button')
  if (symbol) el.append(icon(symbol))
  if (label) el.append(make('span',label))
  el.onclick = handler
  el.title = label ?? t('Close')
  el.setAttribute('aria-label', el.title)
  return el
}
function entry(parent, label, symbol, click, remove) {
  const div = make('div',null,'entry')
  div.append(button(label,symbol,click))
  if (remove) {
    const del = button(null,'Trash2',remove)
    del.title = t('Delete')
    del.setAttribute('aria-label', del.title)
    div.append(del)
  }
  $(parent).append(div)
}

function sidebar() {
  $('#database').textContent = profile.sample ? t(profile.name) : profile.name
  $('#connection').title = $('#database').textContent
  $('#engine').textContent = profile.engine
  const warning = profile.plaintext || profile.mode === modes[3]
  $('#security').className = warning ? 'warning' : ''
  $('#security').textContent = [profile.readOnly && t('Read-only'), warning ? t(modes[3]) : profile.mode && t(profile.mode)].filter(Boolean).join(' · ')
  $('#tables').replaceChildren()
  for (const [schema, table, type] of tables) {
    const label = (schema && schema !== profile.name ? schema + '.' : '') + table
    if (label.toLowerCase().includes($('#search').value.toLowerCase())) {
      entry('#tables', label, type.toLowerCase().includes('view') ? 'Columns3' : 'Table2', () => {
        if (busy) return
        newTab(browseSQL(profile.engine,schema,table),label)
        execute(false,true)
      })
    }
  }
  $('#saved').replaceChildren()
  saved.forEach(({name,query},i) => entry('#saved',name,'Bookmark',() => newTab(query,name),() => {
    saved.splice(i,1)
    localStorage.setItem('queries',JSON.stringify(saved))
    sidebar()
  }))
  $('#history').replaceChildren()
  for (const query of recent) entry('#history',query,'History',() => newTab(query))
  const monitor = $('#monitor')
  monitor.hidden = profile.engine === 'SQLite'
  monitor.replaceChildren(new Option(t('Server Monitor'),''))
  for (const [key,query] of Object.entries(reports(profile.engine))) monitor.add(new Option(t(key),query))
}

function displayTabs() {
  $('#tabs').replaceChildren()
  for (const tab of tabs) {
    const div = make('div',null,'tab' + (tab === current ? ' current' : ''))
    div.append(button(tab.title,'FileCode2',() => focusTab(tab)),button(null,'X',() => {
      if (busy) return
      tabs.splice(tabs.indexOf(tab),1)
      if (current !== tab) displayTabs()
      else if (tabs.length) focusTab(tabs.at(-1))
      else newTab('')
    }))
    $('#tabs').append(div)
  }
  $('.current').scrollIntoView({block:'nearest',inline:'nearest'})
}
function focusTab(tab) {
  if (busy) return
  if (current) current.state = view.state
  current = tab
  view.setState(tab.state)
  view.dispatch({effects: language.reconfigure(grammar())})
  $('#filter').value = ''
  displayTabs()
  render()
  view.focus()
}
function newTab(doc, title) {
  if (busy) return
  const state = EditorState.create({doc, extensions: [
    basicSetup, language.of(grammar()), EditorView.contentAttributes.of({'aria-label': t('SQL Editor')}),
    Prec.high(keymap.of([{key:'Mod-Enter',run:() => { execute();return true }},
      {key:'Mod-s',run:() => { save();return true }}]))
  ]})
  const tab = { state, title: title || t('Console %d').replace('%d', ++counter), masked: new Set() }
  tabs.push(tab)
  focusTab(tab)
}
function promptFields(title, fields, submit) {
  const dialog = $('#popup')
  $('#fields h2').textContent = t(title)
  $('#inputs').replaceChildren(...fields)
  $('#fields').onsubmit = event => { event.preventDefault(); dialog.close(); submit() }
  dialog.showModal()
}
function save() {
  const query = view.state.doc.toString()
  if (!query.trim()) return
  const name = make('input')
  name.required = true
  name.placeholder = t('Name')
  name.maxLength = 120
  promptFields('Save Query',[name],() => {
    saved.unshift({name: name.value, query})
    localStorage.setItem('queries',JSON.stringify(saved))
    sidebar()
  })
}
function execute(explain = false, readOnly = false) {
  if (busy) return
  const range = view.state.selection.main
  const sql = range.empty ? view.state.doc.toString() : view.state.sliceDoc(range.from,range.to)
  if (!sql.trim()) return
  let names
  try { names = [...new Set(compile(sql,profile.engine).names)] }
  catch (error) { fail(error); return }
  const run = async parameters => {
    waiting(true)
    status(t('Running…'))
    try {
      const response = await api.query({sql, parameters, explain, readOnly, timeout:Number($('#timeout').value)})
      profile = response.profile
      const result = response.result
      if (JSON.stringify(result.columns) !== JSON.stringify(current.result?.columns)) current.masked.clear()
      Object.assign(current,{result, page:0, sort:null, chart:false})
      $('#filter').value = ''
      recent = [sql, ...recent.filter(x => x !== sql)].slice(0,20)
      render()
      sidebar()
    } catch (error) { fail(error) }
    finally { waiting(false) }
  }
  if (!names.length) return run({})
  const fields = names.map(name => {
    const row = make('label', ':' + name)
    const input = make('input')
    const check = make('input')
    check.type = 'checkbox'
    check.onchange = () => { input.disabled = check.checked }
    row.append(input,check,t('NULL'))
    return {name,row,input,check}
  })
  promptFields('Query Parameters',fields.map(f => f.row),() =>
    run(Object.fromEntries(fields.map(f => [f.name,f.check.checked ? null : f.input.value]))))
}

async function refresh() {
  if (busy) return
  waiting(true)
  try {
    const response = await api.query({sql:schemaSQL(profile.engine),readOnly:true})
    profile = response.profile
    tables = response.result.rows
    view.dispatch({effects:language.reconfigure(grammar())})
    sidebar()
  } catch (error) { fail(error) }
  finally { waiting(false) }
}

async function connect(create, sample = false) {
  if (busy) return
  $('#problem').textContent = ''
  waiting(true)
  try {
    const response = await api.connect({ engine:$('#type').value, host:$('#host').value.trim(),
      port:Number($('#port').value), user:$('#user').value, password:$('#password').value,
      database:$('#db').value, mode:$('#mode').value, readOnly:$('#readonly').checked, create, sample })
    if (!response) return
    profile = response.profile
    tables = response.result.rows
    $('#login').close()
    $('#search').value = ''
    recent = []
    // Keep SQL drafts when switching databases, discard stale result data.
    for (const tab of tabs) Object.assign(tab,{ result:null, masked:new Set(), chart:false, sort:null })
    if (current?.state && current.title === t('Sample Database') && view.state.doc.toString() === sampleSQL) tabs.splice(tabs.indexOf(current),1)
    waiting(false)
    sidebar()
    newTab(sample ? sampleSQL : '',sample ? t('Sample Database') : undefined)
    if (sample) return await execute(false,true)
  } catch (e) { fail(e) }
  finally { $('#password').value = ''; waiting(false) }
}
function typeChanged() {
  const local = $('#type').value === 'SQLite'
  $('#remote').hidden = local
  $('#create').hidden = !local
  for (const el of document.querySelectorAll('#remote input,#remote select')) el.disabled = local
  $('#port').value = $('#type').value === 'PostgreSQL' ? 5432 : 3306
  $('#connect').textContent = t(local ? 'Open' : 'Connect')
}

function rows() {
  return visibleRows(current.result.rows,current.masked,$('#filter').value,current.sort)
}
function plot(data, indices) {
  const {columns} = current.result
  const x = make('select'), y = make('select')
  columns.forEach((name,i) => {
    if (!current.masked.has(i)) x.add(new Option(name,i))
    if (indices.includes(i)) y.add(new Option(name,i))
  })
  x.setAttribute('aria-label','X')
  y.setAttribute('aria-label','Y')
  const bar = make('div',null,'chart-tools'), body = make('div',null,'plot')
  bar.append(x,y)
  function draw() {
    const points = data.filter(row => numeric(row[y.value])).slice(0,100)
    const max = Math.max(1,...points.map(row => Math.abs(Number(raw(row[y.value])))))
    body.replaceChildren()
    for (const row of points) {
      const label = raw(row[x.value]), value = raw(row[y.value])
      const line = make('div'), rect = make('b')
      rect.style.width = Math.abs(Number(value))/max*100 + '%'
      if (Number(value) < 0) rect.style.background = '#c94834'
      line.append(make('span',label),rect,make('span',value))
      body.append(line)
    }
    if (data.length > 100) body.append(make('span',t('Result truncated'),'warning'))
  }
  x.onchange = y.onchange = draw
  $('#result').append(bar,body)
  draw()
}
function render() {
  const result = current.result
  const panel = $('#result')
  panel.replaceChildren()
  const indices = result?.columns.map((_,i) => i).filter(i =>
    !current.masked.has(i) && result.rows.some(row => numeric(row[i]))) ?? []
  if (!indices.length) current.chart = false
  $('#chart').disabled = !indices.length
  $('#chart').classList.toggle('active',!!current.chart)
  $('#grid').classList.toggle('active',!current.chart)
  for (const id of ['#mask','#copy','#filter','#export']) $(id).disabled = !result?.columns.length
  if (!result) { status('');return }
  const data = rows()
  const count = result.columns.length ? t('Rows: %d').replace('%d',data.length)
    : t('Statement executed successfully. Affected %@.').replace('%@',result.affected ?? 0)
  status([count,result.elapsed + ' ms',result.truncated && t('Result truncated')].filter(Boolean).join('  ·  '))
  if (result.truncated) $('#status').className = 'warning'
  if (!result.columns.length) return
  if (current.chart) return plot(data,indices)
  const table = make('table'), head = table.createTHead().insertRow(), body = table.createTBody()
  head.append(make('th','#'))
  result.columns.forEach((name,i) => {
    const th = make('th')
    const sorted = current.sort?.index === i
    const text = name + (sorted ? current.sort.direction === 1 ? ' ↑' : ' ↓' : '')
    const sort = button(text,null,() => {
      current.sort = {index:i,direction:sorted ? -current.sort.direction : 1}
      current.page = 0
      render()
    })
    sort.disabled = current.masked.has(i)
    th.append(sort)
    head.append(th)
  })
  const start = current.page * 200
  data.slice(start,start+200).forEach((cells,i) => {
    const row = body.insertRow()
    row.append(make('td',start+i+1))
    for (const value of cells) {
      const text = value === '' ? t('Empty text') : value?.type === 'binary' ? '0x' + raw(value) : raw(value)
      const td = make('td',text,numeric(value) ? 'number' : value === '' || value === null ? 'muted' : '')
      td.title = text
      row.append(td)
    }
  })
  panel.append(table)
  if (!data.length) panel.append(make('div',t('No rows'),'empty'))
  if (data.length > 200) {
    const controls = make('div',null,'buttons')
    const turn = n => { current.page += n;render();panel.scrollTop = 0 }
    if (start) controls.append(button('‹',null,() => turn(-1)))
    controls.append(make('span',(current.page+1) + ' / ' + Math.ceil(data.length/200)))
    if (start+200 < data.length) controls.append(button('›',null,() => turn(1)))
    panel.append(controls)
  }
}

async function start() {
  const init = await api.init()
  locale = init.locale
  profile = init.profile
  document.documentElement.lang = locale
  for (const el of document.querySelectorAll('[data-t]')) el.textContent = t(el.dataset.t)
  for (const el of document.querySelectorAll('[data-icon]')) el.prepend(icon(el.dataset.icon))
  for (const el of document.querySelectorAll('[data-tip],[data-placeholder]')) {
    el.title = t(el.dataset.tip || el.dataset.placeholder)
    el.setAttribute('aria-label',el.title)
    if (el.dataset.placeholder) el.placeholder = el.title
  }
  for (const engine of engines) $('#type').add(new Option(engine,engine))
  for (const mode of modes) $('#mode').add(new Option(t(mode),mode))
  $('#mode').onchange = () => {
    $('#warning').textContent = t(['','Import Certificate',
      'Prefer TLS can fall back to plaintext only when the server does not support TLS. Certificate errors never trigger a downgrade.',
      'Plaintext sends database credentials and data without encryption. Use it only for legacy servers on a trusted network.'][$('#mode').selectedIndex])
  }
  $('#connection').onclick = $('#new').onclick = () => {
    $('#connectForm').reset()
    $('#problem').textContent = ''
    typeChanged()
    $('#mode').onchange()
    $('#login').showModal()
  }
  $('#type').onchange = typeChanged
  $('#login').onclose = () => { $('#password').value = '' }
  $('#login').oncancel = () => { if (busy) api.cancel() }
  $('#connectForm').onsubmit = event => { event.preventDefault();connect(event.submitter === $('#create')) }
  $('#sample').onclick = () => connect(false,true)
  $('#dismiss').onclick = () => { if (busy) api.cancel();$('#login').close() }
  $('#back').onclick = () => $('#popup').close()
  $('#run').onclick = () => execute()
  $('#cancel').onclick = () => api.cancel()
  $('#explain').onclick = () => execute(true,true)
  $('#format').onclick = () => {
    try {
      const language = {SQLite:'sqlite',PostgreSQL:'postgresql',MySQL:'mysql',MariaDB:'mariadb'}[profile.engine]
      const doc = view.state.doc.toString()
      view.dispatch({changes:{from:0,to:doc.length,insert:format(doc,{language,keywordCase:'upper',paramTypes:{named:[':']}})}})
    } catch (error) { fail(error) }
  }
  $('#add').onclick = () => newTab('')
  $('#save').onclick = $('#bookmark').onclick = save
  $('#search').oninput = sidebar
  $('#refresh').onclick = refresh
  $('#clear').onclick = () => { recent = [];sidebar() }
  $('#monitor').onchange = event => {
    if (event.target.value) {
      newTab(event.target.value,event.target.selectedOptions[0].text)
      event.target.selectedIndex = 0
      execute(false,true)
    }
  }
  $('#filter').oninput = () => { current.page = 0;render() }
  $('#chart').onclick = () => { current.chart = true;render() }
  $('#grid').onclick = () => { current.chart = false;render() }
  $('#mask').onclick = () => {
    const masked = new Set(current.masked)
    promptFields('Mask Columns',current.result.columns.map((name,i) => {
      const label = make('label',name), box = make('input')
      box.type = 'checkbox'
      box.checked = masked.has(i)
      box.onchange = () => box.checked ? masked.add(i) : masked.delete(i)
      label.prepend(box)
      return label
    }),() => { current.masked = masked;current.page = 0;render() })
  }
  $('#copy').onclick = () => api.copy(serialize(current.result.columns,rows(),'csv')).catch(fail)
  $('#export').onchange = event => {
    const format = event.target.value
    event.target.value = ''
    if (format) api.export({format,text:serialize(current.result.columns,rows(),format)}).catch(fail)
  }
  $('#splitter').onpointerdown = e => {
    const splitter = e.target
    splitter.setPointerCapture(e.pointerId)
    splitter.onpointermove = e => {
      const size = Math.max(92,Math.min(innerHeight-310,e.clientY-100))
      $('main').style.setProperty('--editor',size+'px')
    }
    splitter.onlostpointercapture = () => { splitter.onpointermove = null }
  }
  view = new EditorView({parent:$('#editor')})
  newTab(sampleSQL,t('Sample Database'))
  sidebar()
  await refresh()
  await execute(false,true)
}
start().catch(fail)
