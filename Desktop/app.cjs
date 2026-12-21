'use strict'

const { app, BrowserWindow, dialog, ipcMain, utilityProcess, session } = require('electron')
const fs = require('node:fs/promises')
const path = require('node:path')
const { pathToFileURL } = require('node:url')
const { engines, modes, compile, schemaSQL, readOnlyError } = require('./sql.cjs')
const { parseCA } = require('./transport.cjs')
const catalogs = require('./generated/catalogs.json')
const url = pathToFileURL(path.join(__dirname, 'index.html')).href
const sample = () => ({ sample: true, name: 'Sample Database', engine: 'SQLite', readOnly: true })
let current = sample()
let win, job, locale
let busy = false
const t = key => catalogs[locale]?.[key] ?? key
const publicProfile = ({ name, engine, readOnly, mode, sample, plaintext }) =>
  ({ name, engine, readOnly, mode, sample, plaintext })

function execute(profile, request, policy) {
  return new Promise((resolve, reject) => {
    const env = Object.fromEntries(Object.entries(process.env).filter(([key]) =>
      /^(PATH|SystemRoot|WINDIR|TEMP|TMP|TMPDIR|LANG|LC_ALL|TZ)$/i.test(key)))
    const child = utilityProcess.fork(path.join(__dirname, 'worker.cjs'), [], { env, stdio: 'ignore' })
    const seconds = Math.min(300, Math.max(1, Number(request.timeout) || 30))
    const timer = setTimeout(() => finish('The database query timed out and its connection was closed.'), seconds * 1000)
    function finish(error, response) {
      if (job !== finish) return
      job = undefined
      clearTimeout(timer)
      child.kill()
      if (error) reject(Error(error))
      else resolve(response)
    }
    job = finish
    child.once('exit', () => finish('Query failed'))
    child.once('error', () => finish('Query failed'))
    child.once('message', message => finish(null, message))
    child.postMessage({ profile, request, policy })
  })
}

async function run(profile, request, policy) {
  const response = await execute(profile, request, policy)
  if (response.authority && profile.mode === modes[0] && policy === 'readOnly') {
    const ca = response.authority
    const { response: choice } = await dialog.showMessageBox(win, {
      type: 'warning', message: t('Trust this server’s certificate authority?'),
      buttons: [t('Cancel'), t('Trust and Connect')], defaultId: 0, cancelId: 0,
      detail: [profile.name, ca.name, 'SHA-256 ' + ca.fingerprint, t('Expires') + ' ' + ca.expires].join('\n\n')
    })
    if (choice === 1) {
      profile.ca = Buffer.from(ca.pem)
      profile.mode = modes[1]
      return run(profile, request, policy)
    }
  }
  if (response.error) throw Error(response.error)
  profile.plaintext = response.result.plaintext
  return { result: response.result, profile: publicProfile(profile) }
}

async function chooseProfile(input) {
  const { engine, mode, host, port, user, password, database } = input
  if (input.sample) return sample()
  if (!engines.includes(engine)) throw Error('Connection failed')
  if (engine === 'SQLite') {
    const filters = [{ name: 'SQLite', extensions: ['sqlite', 'sqlite3', 'db'] }]
    let file
    if (input.create) {
      const result = await dialog.showSaveDialog(win, { filters, defaultPath: 'Portbase.sqlite' })
      if (result.canceled) return
      file = result.filePath
      await (await fs.open(file, 'wx', 0o600)).close()
    } else {
      const result = await dialog.showOpenDialog(win, { filters, properties: ['openFile'] })
      if (result.canceled) return
      file = result.filePaths[0]
      if (!(await fs.stat(file)).isFile()) throw Error('Choose an unencrypted SQLite database file.')
    }
    return { engine, name: path.basename(file), path: file, readOnly: input.readOnly !== false }
  }
  if (!modes.includes(mode) || typeof host !== 'string' || !host || /[\s/\\\0]/.test(host)
      || !Number.isInteger(port) || port < 1 || port > 65535 || !user || !database
      || ![user,password,database].every(x => typeof x === 'string' && !x.includes('\0'))) throw Error('Connection failed')
  const profile = { engine, mode, host, port, user, password, database, name: database + ' @ ' + host + ':' + port,
    readOnly: input.readOnly !== false }
  if (mode === modes[1]) {
    const result = await dialog.showOpenDialog(win, { properties: ['openFile'],
      filters: [{ name: t('Private CA Certificate'), extensions: ['pem','cer','crt','der'] }] })
    if (result.canceled) return
    const file = await fs.open(result.filePaths[0], 'r')
    try {
      const stat = await file.stat()
      if (!stat.isFile() || stat.size > 1048576) throw Error('Couldn’t review the certificate')
      profile.ca = await file.readFile()
      parseCA(profile.ca)
    } finally { await file.close() }
  }
  return profile
}

async function handle(action, data) {
  if (action === 'init') return { locale, profile: publicProfile(current) }
  if (action === 'cancel') { job?.('Cancelled'); return }
  if (busy) throw Error('Query blocked')
  busy = true
  try {
    if (action === 'connect') {
      const profile = await chooseProfile(data)
      if (!profile) return
      const response = await run(profile, { sql: schemaSQL(profile.engine) }, 'readOnly')
      current = profile
      return response
    }
    if (action === 'query') {
      const { confirmation } = compile(data.sql, current.engine)
      let policy = 'readOnly'
      if (confirmation) {
        if (current.readOnly || data.explain || data.readOnly) throw Error(readOnlyError)
        const { response } = await dialog.showMessageBox(win, {
          type: 'warning', message: t(confirmation), buttons: [t('Cancel'), t('Run')],
          defaultId: 0, cancelId: 0, detail: current.name + '\n\n' + data.sql
        })
        if (response !== 1) throw Error('Cancelled')
        policy = 'confirmed'
      }
      return await run(current, data, policy)
    }
    if (action === 'copy' && typeof data === 'string') {
      require('electron').clipboard.writeText(data)
      return
    }
    if (action === 'export') {
      if (!['csv','json'].includes(data.format) || typeof data.text !== 'string') throw Error('Export')
      const { canceled, filePath } = await dialog.showSaveDialog(win, { defaultPath: 'Portbase.' + data.format,
        filters: [{ name: data.format.toUpperCase(), extensions: [data.format] }] })
      if (!canceled && path.extname(filePath).toLowerCase() === '.' + data.format) {
        await fs.writeFile(filePath, data.text, { mode: 0o600 })
      }
    }
  } finally { busy = false }
}

app.setName('Portbase')
app.whenReady().then(() => {
  const lang = app.getLocale()
  locale = lang.startsWith('zh') ? (/TW|HK|Hant/.test(lang) ? 'zh-Hant' : 'zh-Hans')
    : lang.startsWith('pt') ? 'pt-BR' : lang.split('-')[0]
  session.defaultSession.setPermissionRequestHandler((_wc, _permission, reply) => reply(false))
  win = new BrowserWindow({ width: 1250, height: 830, minWidth: 850, minHeight: 560,
    title: 'Portbase', icon: path.join(__dirname, 'generated/icon.png'), autoHideMenuBar: true,
    webPreferences: { preload: path.join(__dirname, 'preload.cjs'), sandbox: true,
      contextIsolation: true, nodeIntegration: false, spellcheck: false }
  })
  win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }))
  win.webContents.on('will-navigate', event => event.preventDefault())
  win.on('closed', () => { job?.('Cancelled'); app.quit() })
  ipcMain.handle('portbase', async (event, action, data) => {
    if (event.senderFrame !== win.webContents.mainFrame || event.senderFrame.url !== url) return { error: 'Query blocked' }
    try { return { value: await handle(action, data) } }
    catch (error) { return { error: t(error.message) } }
  })
  win.loadURL(url)
})
