'use strict'
const assert = require('node:assert/strict')
const { _electron } = require('playwright-core')
const os = require('node:os')
const fs = require('node:fs/promises')
const path = require('node:path')

async function smoke() {
  const tmp = await fs.mkdtemp(path.join(os.tmpdir(),'portbase-ui-'))
  const packaged = process.env.PORTBASE_EXECUTABLE
  const app = await _electron.launch({
    executablePath: packaged || require('electron'),
    args: ['--lang=en-US','--user-data-dir=' + tmp,...(packaged ? [] : [path.resolve(process.env.PORTBASE_APP_DIR || path.join(__dirname,'..'))])]
  })
  try {
    const page = await app.firstWindow()
    page.setDefaultTimeout(8000)
    page.on('pageerror', e => console.error(e.message.slice(0,300)))
    page.on('console', msg => { if (msg.type() === 'error') console.error(msg.text().slice(0,300)) })
    const click = selector => page.locator(selector).first().click()
    const wait = selector => page.locator(selector).first().waitFor()
    const run = async text => {
      await click('.cm-content')
      await page.keyboard.press('ControlOrMeta+a')
      await page.keyboard.insertText(text)
      await click('#run')
    }
    try {
      await wait('tbody tr:nth-child(7)')
    } catch (e) {
      console.error('Launch status',await page.locator('#status').textContent())
      throw e
    }
    if (process.env.PORTBASE_SCREENSHOT) await page.screenshot({path:process.env.PORTBASE_SCREENSHOT})
    assert.equal(await page.locator('#tables .entry').count(),2)
    await click('#chart')
    await wait('.plot b')
    await click('#grid')
    await click('#mask')
    await click('#inputs input')
    await click('#fields .primary')
    assert.equal(await page.locator('tbody').innerText().then(x=>x.includes('Tokyo')),false)
    const file = path.join(tmp,'export.json')
    await app.evaluate(({dialog,clipboard},file) => {
      clipboard.writeText = text => { globalThis.copiedText = text }
      dialog.showSaveDialog = async () => ({canceled:false,filePath:file})
    }, file)
    await page.selectOption('#export','json')
    await click('#copy')
    await page.waitForFunction(() => document.querySelector('#export').value === '')
    const clipboard = await app.evaluate(() => globalThis.copiedText)
    assert.ok(clipboard.includes('••••') && !clipboard.includes('Tokyo'))
    assert.ok(!(await fs.readFile(file,'utf8')).includes('Tokyo'))
    await run("SELECT :city AS city, :number AS number")
    await page.locator('#inputs input:not([type=checkbox])').first().fill('Lisbon')
    await page.locator('#inputs input[type=checkbox]').last().check()
    await click('#fields .primary')
    await wait('td:text-is("Lisbon")')
    await wait('td:text-is("NULL")')
    await run('DROP TABLE sales')
    await wait('#status.error')
    await run('SELECT * FROM sales')
    await wait('td:text-is("Tokyo")')
    await click('#explain')
    await wait('th:has-text("detail")')
    await run('WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n) SELECT sum(i) FROM n')
    await click('#cancel')
    await wait('#status.error')
    await click('#new')
    await page.selectOption('#type','PostgreSQL')
    assert.equal(await page.inputValue('#port'),'5432')
    assert.equal(await page.isChecked('#readonly'),true)
    await click('#dismiss')
    await click('#tables .entry button')
    await wait('tbody tr:nth-child(7)')
    const sqlite = path.join(tmp,'new.sqlite')
    await app.evaluate(({dialog},sqlite) => {
      dialog.showSaveDialog = async () => ({canceled:false,filePath:sqlite})
      dialog.showMessageBox = async () => ({ response:0 })
    }, sqlite)
    await click('#new')
    await page.uncheck('#readonly')
    await click('#create')
    await wait('#database:text-is("new.sqlite")')
    await run('CREATE TABLE inventory(id int)')
    await wait('#status.error')
    await app.evaluate(({dialog}) => { dialog.showMessageBox = async () => ({ response:1 }) })
    await run('CREATE TABLE inventory(id int)')
    await wait('#status:not(.error):has-text("ms")')
    await run('INSERT INTO inventory VALUES (23)')
    await wait('#status:not(.error):has-text("ms")')
    await run('SELECT * FROM inventory')
    await wait('td:text-is("23")')
    await page.fill('#timeout','1')
    await run('WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n) SELECT sum(i) FROM n')
    await wait('#status.error:has-text("timed out")')
    console.log('Desktop smoke passed on ' + process.platform)
  } finally {
    await app.close()
    await fs.rm(tmp,{recursive:true,force:true})
  }
}
smoke().catch(error => { console.error(error);process.exitCode = 1 })
