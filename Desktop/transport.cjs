'use strict'

const tls = require('node:tls')
const net = require('node:net')
const { X509Certificate } = require('node:crypto')
const { modes, mysql } = require('./sql.cjs')

const invalid = 'Couldn’t review the certificate'
const untrusted = new Set(['SELF_SIGNED_CERT_IN_CHAIN', 'UNABLE_TO_GET_ISSUER_CERT_LOCALLY',
  'UNABLE_TO_GET_ISSUER_CERT', 'UNABLE_TO_VERIFY_LEAF_SIGNATURE'])
function validate(cert) {
  if (!(Date.parse(cert.validFrom) <= Date.now() && Date.now() < Date.parse(cert.validTo))) throw Error(invalid)
  return cert
}

function parseCA(data) {
  if (!Buffer.isBuffer(data) || !data.length || data.length > 1048576) throw Error(invalid)
  // Some MySQL-generated PEM files carry a terminating NUL.
  const text = data.toString('latin1').replace(/\0$/, '')
  if (/PRIVATE KEY/.test(text)) throw Error(invalid)
  const blocks = text.match(/-----BEGIN CERTIFICATE-----[A-Za-z0-9+/=\s]+-----END CERTIFICATE-----/g)
  if (blocks && blocks.reduce((s, part) => s.replace(part, ''), text).trim()) throw Error(invalid)
  return (blocks || [data]).map(block => {
    const cert = validate(new X509Certificate(block))
    const bytes = blocks ? Buffer.from(block.split('-----')[2], 'base64') : data
    if (!cert.ca || !cert.raw.equals(bytes)) throw Error(invalid)
    return cert.toString()
  })
}

function tlsOptions(profile) {
  if (!modes.includes(profile.mode)) throw Error('Transport Security')
  if (profile.mode === modes[3]) return false
  const ca = profile.mode === modes[1] ? parseCA(profile.ca) : tls.getCACertificates('system')
  if (!ca.length) throw Error(invalid)
  return { minVersion: 'TLSv1.2', rejectUnauthorized: true, verifyIdentity: true, ca }
}

function unsupportedTLS(engine, error) {
  return mysql(engine) ? error.code === 'HANDSHAKE_NO_SSL_SUPPORT'
    : !error.code && error.message === 'The server does not support SSL connections'
}

// Retry only negotiation, never a statement or an authenticated session.
async function connect(profile, open) {
  const ssl = tlsOptions(profile)
  try {
    return { client: await open(ssl), plaintext: !ssl }
  } catch (error) {
    if (profile.mode !== modes[2] || !unsupportedTLS(profile.engine, error)) throw error
    return { client: await open(false), plaintext: true }
  }
}

function unknownAuthority(error) {
  // mysql2 replaces the original TLS error code during negotiation.
  return untrusted.has(error.code) || (error.code === 'HANDSHAKE_SSL_ERROR' &&
    /^(?:self.signed certificate in certificate chain|unable to (?:get (?:local )?issuer certificate|verify the first certificate))$/i.test(error.message))
}

function reviewChain(host, peer) {
  if (!peer.raw || tls.checkServerIdentity(host, peer)) throw Error(invalid)
  let cert = validate(new X509Certificate(peer.raw))
  let depth = 0
  while (peer.issuerCertificate && !cert.raw.equals(peer.issuerCertificate.raw)) {
    peer = peer.issuerCertificate
    const issuer = validate(new X509Certificate(peer.raw))
    if (++depth > 12 || !issuer.ca || !cert.checkIssued(issuer) || !cert.verify(issuer.publicKey)) throw Error(invalid)
    cert = issuer
  }
  if (!depth) throw Error(invalid)
  return { name: cert.subject, fingerprint: cert.fingerprint256, expires: cert.validTo, pem: cert.toString() }
}

// A separate, credential-free probe stops at the TLS handshake. Only the
// normal, fully verified driver connection can authenticate or execute SQL.
function inspectAuthority({ host, port, engine }) {
  return new Promise((resolve, reject) => {
    const socket = net.connect({ host, port })
    let secure
    const timer = setTimeout(() => finish(Error(invalid)), 9000)
    function finish(error, value) {
      clearTimeout(timer)
      secure?.destroy()
      socket.destroy()
      if (error) reject(error)
      else resolve(value)
    }
    socket.once('error', finish)
    const my = mysql(engine)
    if (!my) socket.write(Buffer.from('0000000804d2162f', 'hex'))
    let data = Buffer.alloc(0)
    socket.on('data', function receive(chunk) {
      data = Buffer.concat([data, chunk])
      if (data.length > 65536) return finish(Error(invalid))
      if (my && (data.length < 4 || data.length < data.readUIntLE(0, 3) + 4)) return
      socket.off('data', receive)
      if (my) {
        if (data[4] !== 10) return finish(Error(invalid))
        const packet = Buffer.alloc(36)
        packet[0] = 32
        packet[3] = 1
        packet.writeUInt32LE(0x8a01, 4)
        packet.writeUInt32LE(16777216, 8)
        packet[12] = 45
        socket.write(packet)
      } else if (data.length !== 1 || data[0] !== 83) return finish(Error(invalid))
      secure = tls.connect({ socket, servername: net.isIP(host) ? undefined : host,
        minVersion: 'TLSv1.2', rejectUnauthorized: false })
      secure.once('error', finish)
      secure.once('secureConnect', () => {
        try { finish(null, reviewChain(host, secure.getPeerCertificate(true))) }
        catch (error) { finish(error) }
      })
    })
  })
}

module.exports = { parseCA, connect, tlsOptions, inspectAuthority, unknownAuthority, reviewChain }
