const { contextBridge, ipcRenderer } = require('electron')
contextBridge.exposeInMainWorld('portbase', Object.fromEntries(
  ['init', 'connect', 'query', 'cancel', 'copy', 'export'].map(action => [action, async data => {
    const response = await ipcRenderer.invoke('portbase', action, data)
    if (response.error) throw Error(response.error)
    return response.value
  }])
))
