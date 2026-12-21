'use strict'

const fs = require('node:fs')
const path = require('node:path')
const { execFileSync } = require('node:child_process')
const { createHash } = require('node:crypto')
const { version } = require('../package.json')

async function build() {
  const { packager } = await import('@electron/packager')
  const { default: toIco } = await import('png-to-ico')
  const dir = path.resolve(__dirname, '..')
  const out = path.resolve(dir, '../build/desktop')
  const icon = path.join(dir,'generated/icon.ico')
  const targets = process.argv.slice(2)
  if (targets.some(p => !['linux','win32'].includes(p))) throw Error('Use linux or win32')
  fs.writeFileSync(icon, await toIco(path.join(dir,'generated/icon.png')))
  const paths = await packager({
    dir, out, name:'Portbase', platform:targets.length ? targets : ['linux','win32'], arch:'x64',
    appVersion: version, electronVersion:require('electron/package.json').version,
    overwrite:true, prune:true, asar:false, icon, win32metadata:{CompanyName:'Kosmoneko OU'},
    ignore:[/^\/(?:tests|scripts)(?:\/|$)/, /^\/(?:ui\.js|package-lock\.json|\.gitignore)$/, /^\/generated\/(?!ui\.js|icon\.png|catalogs\.json)/]
  })
  const sums = []
  for (const folder of paths) {
    const name = path.basename(folder)
    const windows = name.includes('win32')
    const archive = 'Portbase-' + version + (windows ? '-windows-x64.zip' : '-linux-x64.tar.gz')
    const file = path.join(out,archive)
    const app = path.join(folder,'resources/app')
    for (const item of ['app.cjs','worker.cjs','generated/ui.js','generated/icon.png','generated/catalogs.json',
      'node_modules/mysql2','node_modules/pg','node_modules/pg-cursor']) fs.accessSync(path.join(app,item))
    if (fs.existsSync(path.join(app,'node_modules/electron'))) throw Error('Unpruned dependencies')
    fs.copyFileSync(path.join(dir,'../LICENSE'),path.join(folder,'LICENSE.Portbase.txt'))
    fs.copyFileSync(path.join(dir,'generated/ThirdParty.txt'),path.join(folder,'LICENSE.Desktop.txt'))
    fs.copyFileSync(path.join(dir,'README.md'),path.join(folder,'README.md'))
    if (fs.existsSync(file)) fs.unlinkSync(file)
    if (windows && process.platform !== 'win32') execFileSync('zip',['-qr',archive,name],{cwd:out})
    else execFileSync('tar',[windows ? '-acf' : '-czf',archive,name],{cwd:out,env:{...process.env,COPYFILE_DISABLE:'1'}})
    const hash = createHash('sha256')
    for await (const chunk of fs.createReadStream(file)) hash.update(chunk)
    sums.push(hash.digest('hex') + '  ' + archive)
    console.log(file)
  }
  fs.writeFileSync(path.join(out,'SHA256SUMS'),sums.join('\n') + '\n')
}

build().catch(error => { console.error(error);process.exitCode = 1 })
