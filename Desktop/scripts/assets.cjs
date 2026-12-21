const fs = require('node:fs')
const path = require('node:path')
process.chdir(path.join(__dirname, '..'))
fs.mkdirSync('generated', { recursive: true })
fs.copyFileSync('../logo.png', 'generated/icon.png')
const catalogs = {}
for (const locale of ['en','de','es','fr','ja','ko','pt-BR','ru','zh-Hans','zh-Hant']) {
  const source = fs.readFileSync('../PortSQL/' + locale + '.lproj/Localizable.strings', 'utf8')
  const pairs = [...source.matchAll(/^("(?:[^"\\]|\\.)*")\s*=\s*("(?:[^"\\]|\\.)*");/gm)]
  const extra = require('../labels.json')[locale]
  const shared = Object.fromEntries(pairs.map(([,key,value]) => [JSON.parse(key),JSON.parse(value)]))
  catalogs[locale] = { ...extra, ...shared }
  if (Object.keys(catalogs.en).some(key => !catalogs[locale][key])) throw Error('Incomplete locale ' + locale)
}
fs.writeFileSync('generated/catalogs.json', JSON.stringify(catalogs))
const built = require('esbuild').buildSync({ entryPoints: ['ui.js'], outfile: 'generated/ui.js', metafile: true,
  bundle: true, platform: 'browser', minify: true, legalComments: 'external' })

const packages = new Set()
for (const input of Object.keys(built.metafile.inputs)) {
  const root = input.match(/^(.+?node_modules\/(?:@[^/]+\/)?[^/]+|node_modules\/(?:@[^/]+\/)?[^/]+)/)?.[1]
  if (root) packages.add(root)
}
const licenses = []
for (const root of [...packages].sort()) {
  const manifest = JSON.parse(fs.readFileSync(path.join(root,'package.json'),'utf8'))
  const file = fs.readdirSync(root).find(f => /^licen[cs]e(?:\.(?:md|txt))?$/i.test(f))
  licenses.push([manifest.name + ' ' + manifest.version, manifest.license,
    file && fs.readFileSync(path.join(root,file),'utf8')].filter(Boolean).join('\n'))
}
fs.writeFileSync('generated/ThirdParty.txt',licenses.join('\n\n'))
